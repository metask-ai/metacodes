//! The state root: the one directory that holds this install's user state
//! (config, auth, kg store, projects/transcripts, teams, plans, history, ...).
//!
//! Several metacodes installs may coexist on one machine, each with its own
//! store and Lean rules, so the root belongs to the install, not to $HOME.
//! Resolution, first match wins:
//!
//!   1. `--state-dir <dir>` (`setFlagOverride`, made absolute by the CLI);
//!   2. `METACODES_HOME` (absolute; empty = unset);
//!   3. `<prefix>/etc/metacodes/install.json` beside the physical executable,
//!      written by scripts/install.sh: `{"schema_version":"metacodes-install-v1",
//!      "state_root":"state"}` — a relative root is relative to `<prefix>`, so
//!      an install directory can be moved as a whole;
//!   4. `$HOME/.metacodes` (development builds and installs predating this).
//!
//! `legacyDefault(home)` is the same `$HOME/.metacodes` for hosts that only
//! know a home directory (the AgentCore ABI's `workspace_home`).
//!
//! An install.json that exists but cannot be read or validated is an error,
//! never a fallback: silently using `$HOME/.metacodes` would merge an isolated
//! install's state into the default one.
//!
//! This policy belongs to the host. The CLI calls `resolve()` once at startup,
//! refuses to start on an error, and passes the result down explicitly (App,
//! ToolContext, swarm, KG, every subsystem constructor). `metacodes-core`
//! modules never call `resolve()`: an embedding application decides where its
//! sessions keep state (`WorkspaceConfig.state_root`), and two sessions in one
//! process may use different roots.

const std = @import("std");
const builtin = @import("builtin");
const is_windows = builtin.os.tag == .windows;
const platform = @import("platform");
const pfs = platform.fs;
const sync = platform.sync;

pub const env_variable = "METACODES_HOME";
pub const sessions_env_variable = "METACODES_SESSIONS_DIR";
pub const metask_env_variable = "METASK_HOME";
pub const shared_home_dir_name = ".metask";
pub const shared_sessions_subdir = "sessions";
pub const manifest_relative_path = "etc/metacodes/install.json";
pub const manifest_schema = "metacodes-install-v1";
const default_dir_name = ".metacodes";
const max_manifest_bytes = 16 * 1024;

pub const Source = enum {
    flag,
    env,
    install,
    home,

    pub fn label(source: Source) []const u8 {
        return switch (source) {
            .flag => "flag",
            .env => "env",
            .install => "install",
            .home => "home",
        };
    }
};

/// A state root, as a type of its own. A home directory and the state root
/// below it are both absolute paths, so the functions that lay files out under
/// the root (`transcript.sessionDir`, `transcript.Writer.init`,
/// `transcript.listSessions`) take this rather than a bare `[]const u8`: a
/// path passed where the root belongs no longer compiles. Building one is a
/// deliberate step that the type cannot check — `.{ .path = home }` compiles
/// and is wrong — so take it from `WorkspacePolicy.stateRoot()` (an embedding
/// Host) or `resolve()` (the CLI) rather than spelling it.
pub const StateRoot = struct {
    /// Absolute path, borrowed from whoever resolved it.
    path: []const u8,
};

pub const Resolved = struct {
    path: []const u8,
    source: Source,
};

pub const SessionRootSource = enum {
    flag,
    env,
    metask_home,
    state_root,
    default_shared,

    pub fn label(source: SessionRootSource) []const u8 {
        return switch (source) {
            .flag => "flag",
            .env => "env",
            .metask_home => "metask_home",
            .state_root => "state_root",
            .default_shared => "default_shared",
        };
    }
};

pub const ResolvedSessionRoot = struct {
    path: []const u8,
    source: SessionRootSource,
};

pub const SessionInputs = struct {
    flag: ?[]const u8 = null,
    env: ?[]const u8 = null,
    metask_home: ?[]const u8 = null,
    state_inputs: Inputs = .{},
};

pub const AdoptError = Error || error{
    StateRootAlreadyResolved,
    SessionsRootAlreadyResolved,
};

pub const Error = error{
    /// `--state-dir` / `METACODES_HOME` / a manifest root that is not absolute.
    StateRootNotAbsolute,
    StateRootVerbatimUnsupported,
    /// install.json exists but cannot be read.
    InstallManifestUnreadable,
    /// install.json is not a `metacodes-install-v1` document with a non-empty `state_root`.
    InstallManifestInvalid,
    /// Nothing configured and no $HOME.
    NoStateRoot,
    PathTooLong,
};

pub const Inputs = struct {
    flag: ?[]const u8 = null,
    env: ?[]const u8 = null,
    /// Physical path of the running executable; its grandparent is the prefix.
    exe_path: ?[]const u8 = null,
    home: ?[]const u8 = null,
};

/// Pure resolution over explicit inputs (the filesystem is consulted only for
/// install.json). The result's `path` lives in `buf`.
/// Trailing separators are dropped (`/x/` is `/x`), so every path built from
/// the root, and every prefix check against it, sees one spelling.
pub fn resolveFrom(inputs: Inputs, buf: []u8) Error!Resolved {
    const resolved = try resolveRaw(inputs, buf);
    return .{ .path = trimTrailingSeparators(try plain(resolved.path)), .source = resolved.source };
}

pub fn resolveSessionsFrom(inputs: SessionInputs, buf: []u8) Error!ResolvedSessionRoot {
    if (nonEmpty(inputs.flag)) |dir| {
        const path = trimTrailingSeparators(try absoluteInto(dir, buf));
        return .{ .path = path, .source = .flag };
    }
    if (nonEmpty(inputs.env)) |dir| {
        const path = trimTrailingSeparators(try absoluteInto(dir, buf));
        return .{ .path = path, .source = .env };
    }
    if (nonEmpty(inputs.metask_home)) |dir| {
        var base_buf: [std.fs.max_path_bytes]u8 = undefined;
        const base = trimTrailingSeparators(try absoluteInto(dir, &base_buf));
        const path = try joinInto(buf, &.{ base, shared_sessions_subdir });
        return .{ .path = trimTrailingSeparators(path), .source = .metask_home };
    }
    var state_buf: [std.fs.max_path_bytes]u8 = undefined;
    const state = try resolveFrom(inputs.state_inputs, &state_buf);
    if (state.source == .flag or state.source == .env) {
        return .{ .path = try copyInto(state.path, buf), .source = .state_root };
    }
    var home_buf: [std.fs.max_path_bytes]u8 = undefined;
    const home_input = if (is_windows) platform.paths.windowsHomeFrom(inputs.state_inputs.home, null, null, null, &home_buf) else inputs.state_inputs.home;
    if (nonEmpty(home_input)) |home| {
        var plain_home_buf: [std.fs.max_path_bytes]u8 = undefined;
        const plain_home = trimTrailingSeparators(try plain(try copyInto(home, &plain_home_buf)));
        const path = try joinInto(buf, &.{ plain_home, shared_home_dir_name, shared_sessions_subdir });
        return .{ .path = trimTrailingSeparators(path), .source = .default_shared };
    }
    return .{ .path = try copyInto(state.path, buf), .source = .state_root };
}

pub const SessionsOrigin = enum {
    flag,
    env,
    metask_home,
    default_shared,
    state_flag,
    state_env,
    state_install,
    state_home,

    pub fn of(sessions: SessionRootSource, state: Source) SessionsOrigin {
        return switch (sessions) {
            .flag => .flag,
            .env => .env,
            .metask_home => .metask_home,
            .default_shared => .default_shared,
            .state_root => switch (state) {
                .flag => .state_flag,
                .env => .state_env,
                .install => .state_install,
                .home => .state_home,
            },
        };
    }
};

pub const SessionsDirectory = struct {
    path: []const u8,
    origin: SessionsOrigin,

    pub fn resolveFrom(inputs: SessionInputs, buf: []u8) Error!SessionsDirectory {
        const sessions = try resolveSessionsFrom(inputs, buf);
        if (sessions.source != .state_root) return .{ .path = sessions.path, .origin = .of(sessions.source, .home) };
        var state_buf: [std.fs.max_path_bytes]u8 = undefined;
        const state = try state_root_namespace.resolveFrom(inputs.state_inputs, &state_buf);
        return .{ .path = sessions.path, .origin = .of(.state_root, state.source) };
    }
};

const state_root_namespace = @This();

pub const Directories = struct {
    shared: Error!SessionsDirectory,
    metacodes: Error!SessionsDirectory,
    legacy_state: ?[]const u8,

    pub const Buffers = struct {
        shared: [std.fs.max_path_bytes]u8 = undefined,
        metacodes: [std.fs.max_path_bytes]u8 = undefined,
        state: [std.fs.max_path_bytes]u8 = undefined,
    };

    pub fn resolveFrom(inputs: SessionInputs, buffers: *Buffers) Directories {
        const metacodes = SessionsDirectory.resolveFrom(inputs, &buffers.metacodes);
        return .{
            .shared = SessionsDirectory.resolveFrom(.{
                .metask_home = inputs.metask_home,
                .state_inputs = .{ .home = inputs.state_inputs.home },
            }, &buffers.shared),
            .metacodes = metacodes,
            .legacy_state = legacy: {
                const sessions = metacodes catch break :legacy null;
                const source: SessionRootSource = switch (sessions.origin) {
                    .default_shared => .default_shared,
                    .metask_home => .metask_home,
                    else => break :legacy null,
                };
                const state = state_root_namespace.resolveFrom(inputs.state_inputs, &buffers.state) catch break :legacy null;
                break :legacy legacyStateRootFor(state, .{ .path = sessions.path, .source = source });
            },
        };
    }
};

pub fn describeDirectories(buffers: *Directories.Buffers) Directories {
    _ = init_mutex.lock();
    defer _ = init_mutex.unlock();
    var exe_buf: [std.fs.max_path_bytes]u8 = undefined;
    return .resolveFrom(.{
        .env = sessionsEnvValue(),
        .metask_home = metaskEnvValue(),
        .state_inputs = .{
            .env = envValue(),
            .exe_path = platform.paths.selfExeRealPath(&exe_buf),
            .home = platform.paths.homeDir(),
        },
    }, buffers);
}

pub fn legacyStateRootFor(state: Resolved, sessions: ResolvedSessionRoot) ?[]const u8 {
    switch (sessions.source) {
        .default_shared => {},
        .metask_home => if (state.source == .flag or state.source == .env) return null,
        else => return null,
    }
    if (std.mem.eql(u8, state.path, sessions.path)) return null;
    return state.path;
}

const RawResolved = struct {
    path: []u8,
    source: Source,
};

fn resolveRaw(inputs: Inputs, buf: []u8) Error!RawResolved {
    if (nonEmpty(inputs.flag)) |dir| return .{ .path = try absoluteInto(dir, buf), .source = .flag };
    if (nonEmpty(inputs.env)) |dir| return .{ .path = try absoluteInto(dir, buf), .source = .env };
    if (inputs.exe_path) |exe| if (prefixOf(exe)) |prefix| {
        if (try manifestRoot(prefix, buf)) |path| return .{ .path = path, .source = .install };
    };
    var home_buf: [std.fs.max_path_bytes]u8 = undefined;
    const home_input = if (is_windows) platform.paths.windowsHomeFrom(inputs.home, null, null, null, &home_buf) else inputs.home;
    const home = nonEmpty(home_input) orelse return error.NoStateRoot;
    return .{ .path = try joinInto(buf, &.{ home, default_dir_name }), .source = .home };
}

/// `/x//` → `/x`; a filesystem root (`/`, `C:\`) is kept as is.
fn trimTrailingSeparators(path: []const u8) []const u8 {
    var end = path.len;
    while (end > 1 and (path[end - 1] == '/' or path[end - 1] == '\\')) : (end -= 1) {
        if (end == 3 and path[1] == ':') break; // `C:\`
    }
    return path[0..end];
}

/// `<prefix>` of an executable installed at `<prefix>/bin/<exe>`.
pub fn prefixOf(exe_path: []const u8) ?[]const u8 {
    const bin_dir = std.fs.path.dirname(exe_path) orelse return null;
    return std.fs.path.dirname(bin_dir);
}

fn openManifest(path: [*:0]const u8) pfs.Fd {
    return pfs.openReadShared(path);
}

fn manifestRoot(prefix: []const u8, buf: []u8) Error!?[]u8 {
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const manifest_path = try joinZ(&path_buf, &.{ prefix, manifest_relative_path });
    const fd = openManifest(manifest_path.ptr);
    if (fd < 0) {
        if (!pfs.exists(manifest_path.ptr)) return null;
        return error.InstallManifestUnreadable;
    }
    defer pfs.close(fd);
    var bytes_buf: [max_manifest_bytes]u8 = undefined;
    var len: usize = 0;
    while (len < bytes_buf.len) {
        const n = pfs.read(fd, bytes_buf[len..]);
        if (n < 0) return error.InstallManifestUnreadable;
        if (n == 0) break;
        len += @intCast(n);
    }
    if (len == bytes_buf.len) return error.InstallManifestInvalid;

    var parse_buf: [max_manifest_bytes]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&parse_buf);
    const Manifest = struct { schema_version: []const u8, state_root: []const u8 };
    const manifest = std.json.parseFromSliceLeaky(Manifest, fba.allocator(), bytes_buf[0..len], .{
        .ignore_unknown_fields = true,
    }) catch return error.InstallManifestInvalid;
    if (!std.mem.eql(u8, manifest.schema_version, manifest_schema)) return error.InstallManifestInvalid;
    if (manifest.state_root.len == 0) return error.InstallManifestInvalid;
    switch (pfs.win32VerbatimForm(manifest.state_root)) {
        .not_verbatim => {},
        .drive, .unc => return try absoluteInto(manifest.state_root, buf),
        .unsupported => return error.StateRootVerbatimUnsupported,
    }
    if (std.fs.path.isAbsolute(manifest.state_root)) return try copyInto(manifest.state_root, buf);
    return try joinInto(buf, &.{ prefix, manifest.state_root });
}

fn nonEmpty(value: ?[]const u8) ?[]const u8 {
    const text = value orelse return null;
    return if (text.len == 0) null else text;
}

fn absoluteInto(dir: []const u8, buf: []u8) Error![]u8 {
    const path = try plain(try copyInto(dir, buf));
    if (!std.fs.path.isAbsolute(path)) return error.StateRootNotAbsolute;
    return path;
}

fn plain(path: []u8) Error![]u8 {
    return pfs.stripWin32Verbatim(path) catch error.StateRootVerbatimUnsupported;
}

fn copyInto(text: []const u8, buf: []u8) Error![]u8 {
    if (text.len > buf.len) return error.PathTooLong;
    @memcpy(buf[0..text.len], text);
    return buf[0..text.len];
}

fn joinInto(buf: []u8, parts: []const []const u8) Error![]u8 {
    var fba = std.heap.FixedBufferAllocator.init(buf);
    return std.fs.path.join(fba.allocator(), parts) catch error.PathTooLong;
}

fn joinZ(buf: []u8, parts: []const []const u8) Error![:0]const u8 {
    var fba = std.heap.FixedBufferAllocator.init(buf);
    return std.fs.path.joinZ(fba.allocator(), parts) catch error.PathTooLong;
}

// ── process-wide resolution ────────────────────────────────────────────────

var flag_override_buf: [std.fs.max_path_bytes]u8 = undefined;
var flag_override: ?[]const u8 = null;
var sessions_flag_override_buf: [std.fs.max_path_bytes]u8 = undefined;
var sessions_flag_override: ?[]const u8 = null;
var init_mutex: sync.Mutex = .{};
var resolved_buf: [std.fs.max_path_bytes]u8 = undefined;
var cached: ?(Error!Resolved) = null;
var resolved_sessions_buf: [std.fs.max_path_bytes]u8 = undefined;
var cached_sessions: ?(Error!ResolvedSessionRoot) = null;
var legacy_sessions_root_buf: [std.fs.max_path_bytes]u8 = undefined;
var legacy_sessions_root: ?[]const u8 = null;

/// Records `--state-dir`. Must run before the first `resolve()`/`get()`;
/// `dir` must already be absolute (the CLI resolves it against the cwd).
pub fn setFlagOverride(dir: []const u8) Error!void {
    _ = init_mutex.lock();
    defer _ = init_mutex.unlock();
    std.debug.assert(cached == null);
    flag_override = trimTrailingSeparators(try absoluteInto(dir, &flag_override_buf));
}

pub fn setSessionsFlagOverride(dir: []const u8) Error!void {
    _ = init_mutex.lock();
    defer _ = init_mutex.unlock();
    std.debug.assert(cached_sessions == null);
    sessions_flag_override = trimTrailingSeparators(try absoluteInto(dir, &sessions_flag_override_buf));
}

pub fn adoptFlagOverride(dir: []const u8) (Error || error{AlreadyResolved})!void {
    adoptFlagOverrides(dir, "") catch |err| return switch (err) {
        error.StateRootAlreadyResolved, error.SessionsRootAlreadyResolved => error.AlreadyResolved,
        else => |e| e,
    };
}

pub fn adoptSessionsFlagOverride(dir: []const u8) (Error || error{AlreadyResolved})!void {
    adoptFlagOverrides("", dir) catch |err| return switch (err) {
        error.StateRootAlreadyResolved, error.SessionsRootAlreadyResolved => error.AlreadyResolved,
        else => |e| e,
    };
}

pub fn adoptFlagOverrides(state_dir: []const u8, sessions_dir: []const u8) AdoptError!void {
    _ = init_mutex.lock();
    defer _ = init_mutex.unlock();
    var state_tmp: [std.fs.max_path_bytes]u8 = undefined;
    var sessions_tmp: [std.fs.max_path_bytes]u8 = undefined;
    const state_plain: ?[]const u8 = if (state_dir.len != 0)
        trimTrailingSeparators(try absoluteInto(state_dir, &state_tmp))
    else
        null;
    const sessions_plain: ?[]const u8 = if (sessions_dir.len != 0)
        trimTrailingSeparators(try absoluteInto(sessions_dir, &sessions_tmp))
    else
        null;
    if (state_plain) |plain_state| {
        if (cached) |result| {
            const resolved = result catch return error.StateRootAlreadyResolved;
            if (!std.mem.eql(u8, resolved.path, plain_state)) return error.StateRootAlreadyResolved;
        }
    }
    if (sessions_plain) |plain_sessions| {
        if (cached_sessions) |result| {
            const resolved = result catch return error.SessionsRootAlreadyResolved;
            if (!std.mem.eql(u8, resolved.path, plain_sessions)) return error.SessionsRootAlreadyResolved;
        }
    }
    if (state_plain) |plain_state| {
        if (cached == null) {
            @memcpy(flag_override_buf[0..plain_state.len], plain_state);
            flag_override = flag_override_buf[0..plain_state.len];
        }
    }
    if (sessions_plain) |plain_sessions| {
        if (cached_sessions == null) {
            @memcpy(sessions_flag_override_buf[0..plain_sessions.len], plain_sessions);
            sessions_flag_override = sessions_flag_override_buf[0..plain_sessions.len];
        }
    }
}

pub fn resetForTest() void {
    _ = init_mutex.lock();
    defer _ = init_mutex.unlock();
    flag_override = null;
    cached = null;
    sessions_flag_override = null;
    cached_sessions = null;
    legacy_sessions_root = null;
}

fn resolveStateLocked() Error!Resolved {
    if (cached) |result| return result;
    var exe_buf: [std.fs.max_path_bytes]u8 = undefined;
    const result = resolveFrom(.{
        .flag = flag_override,
        .env = envValue(),
        .exe_path = platform.paths.selfExeRealPath(&exe_buf),
        .home = platform.paths.homeDir(),
    }, &resolved_buf);
    cached = result;
    return result;
}

/// The process's state root, resolved once and cached (errors included).
/// Host entry points only (apps/cli/src/main.zig); see the module comment.
pub fn resolve() Error!Resolved {
    _ = init_mutex.lock();
    defer _ = init_mutex.unlock();
    return resolveStateLocked();
}

fn resolveSessionsLocked() Error!ResolvedSessionRoot {
    if (cached_sessions) |result| return result;
    const result: Error!ResolvedSessionRoot = blk: {
        if (nonEmpty(sessions_flag_override)) |dir| {
            const path = trimTrailingSeparators(absoluteInto(dir, &resolved_sessions_buf) catch |err| break :blk err);
            break :blk .{ .path = path, .source = .flag };
        }
        if (nonEmpty(sessionsEnvValue())) |dir| {
            const path = trimTrailingSeparators(absoluteInto(dir, &resolved_sessions_buf) catch |err| break :blk err);
            break :blk .{ .path = path, .source = .env };
        }
        if (nonEmpty(metaskEnvValue())) |dir| {
            var base_buf: [std.fs.max_path_bytes]u8 = undefined;
            const base = trimTrailingSeparators(absoluteInto(dir, &base_buf) catch |err| break :blk err);
            const path = joinInto(&resolved_sessions_buf, &.{ base, shared_sessions_subdir }) catch |err| break :blk err;
            break :blk .{ .path = trimTrailingSeparators(path), .source = .metask_home };
        }
        const state = resolveStateLocked() catch |err| break :blk err;
        if (state.source == .flag or state.source == .env) {
            const path = copyInto(state.path, &resolved_sessions_buf) catch |err| break :blk err;
            break :blk .{ .path = path, .source = .state_root };
        }
        if (nonEmpty(platform.paths.homeDir())) |home| {
            var plain_home_buf: [std.fs.max_path_bytes]u8 = undefined;
            const copied = copyInto(home, &plain_home_buf) catch |err| break :blk err;
            const plain_home = trimTrailingSeparators(plain(copied) catch |err| break :blk err);
            const path = joinInto(&resolved_sessions_buf, &.{ plain_home, shared_home_dir_name, shared_sessions_subdir }) catch |err| break :blk err;
            break :blk .{ .path = trimTrailingSeparators(path), .source = .default_shared };
        }
        const path = copyInto(state.path, &resolved_sessions_buf) catch |err| break :blk err;
        break :blk .{ .path = path, .source = .state_root };
    };
    cached_sessions = result;
    return result;
}

pub fn resolveSessionsRoot() Error!ResolvedSessionRoot {
    _ = init_mutex.lock();
    defer _ = init_mutex.unlock();
    return resolveSessionsLocked();
}

pub fn setLegacySessionsRoot(dir: ?[]const u8) Error!void {
    _ = init_mutex.lock();
    defer _ = init_mutex.unlock();
    if (dir) |raw| {
        if (raw.len == 0) {
            legacy_sessions_root = null;
            return;
        }
        legacy_sessions_root = trimTrailingSeparators(try absoluteInto(raw, &legacy_sessions_root_buf));
    } else {
        legacy_sessions_root = null;
    }
}

pub fn fallbackSessionsRootToStateRoot() Error!ResolvedSessionRoot {
    _ = init_mutex.lock();
    defer _ = init_mutex.unlock();
    const state = try resolveStateLocked();
    const path = try copyInto(state.path, &resolved_sessions_buf);
    const resolved: ResolvedSessionRoot = .{ .path = path, .source = .state_root };
    cached_sessions = resolved;
    legacy_sessions_root = null;
    return resolved;
}

pub fn legacySessionsRoot() ?[]const u8 {
    _ = init_mutex.lock();
    defer _ = init_mutex.unlock();
    if (legacy_sessions_root) |path| return path;
    const sessions = resolveSessionsLocked() catch return null;
    const state = resolveStateLocked() catch return null;
    if (legacyStateRootFor(state, sessions)) |legacy| return legacy;
    if (sessions.source == .flag and
        nonEmpty(sessionsEnvValue()) == null and
        nonEmpty(metaskEnvValue()) == null and
        nonEmpty(envValue()) == null and
        !std.mem.eql(u8, state.path, sessions.path))
    {
        if (nonEmpty(platform.paths.homeDir())) |home| {
            var plain_home_buf: [std.fs.max_path_bytes]u8 = undefined;
            const copied = copyInto(home, &plain_home_buf) catch return null;
            const plain_home = trimTrailingSeparators(plain(copied) catch return null);
            var default_shared_buf: [std.fs.max_path_bytes]u8 = undefined;
            const default_shared = trimTrailingSeparators(joinInto(&default_shared_buf, &.{ plain_home, shared_home_dir_name, shared_sessions_subdir }) catch return null);
            if (std.mem.eql(u8, sessions.path, default_shared)) {
                var default_state_buf: [std.fs.max_path_bytes]u8 = undefined;
                var exe_buf: [std.fs.max_path_bytes]u8 = undefined;
                const inferred_state = resolveFrom(.{
                    .exe_path = platform.paths.selfExeRealPath(&exe_buf),
                    .home = home,
                }, &default_state_buf) catch return null;
                if (std.mem.eql(u8, state.path, inferred_state.path)) {
                    return state.path;
                }
            }
        }
    }
    return null;
}

pub fn sharedDefault(allocator: std.mem.Allocator, home: []const u8) error{OutOfMemory}![]u8 {
    return std.fs.path.join(allocator, &.{ home, shared_home_dir_name, shared_sessions_subdir });
}

/// `<home>/.metacodes`, owned by the caller. For hosts that configure a home
/// but no state root.
pub fn legacyDefault(allocator: std.mem.Allocator, home: []const u8) error{OutOfMemory}![]u8 {
    return std.fs.path.join(allocator, &.{ home, default_dir_name });
}

fn envValue() ?[]const u8 {
    return platform.paths.metacodesHomeEnv();
}

fn sessionsEnvValue() ?[]const u8 {
    return platform.paths.metacodesSessionsDirEnv();
}

fn metaskEnvValue() ?[]const u8 {
    return platform.paths.metaskHomeEnv();
}

// ── tests ──────────────────────────────────────────────────────────────────

const TestInstall = struct {
    tmp: std.testing.TmpDir,
    root_buf: [std.fs.max_path_bytes]u8 = undefined,
    root: []const u8 = "",
    exe_buf: [std.fs.max_path_bytes]u8 = undefined,
    exe: []const u8 = "",

    fn init(self: *TestInstall) !void {
        self.tmp = std.testing.tmpDir(.{});
        const len = try self.tmp.dir.realPath(std.testing.io, &self.root_buf);
        self.root = self.root_buf[0..len];
        try self.tmp.dir.createDirPath(std.testing.io, "bin");
        self.exe = try std.fmt.bufPrint(&self.exe_buf, "{s}/bin/metacodes", .{self.root});
    }

    fn writeManifest(self: *TestInstall, bytes: []const u8) !void {
        try self.tmp.dir.createDirPath(std.testing.io, "etc/metacodes");
        try self.tmp.dir.writeFile(std.testing.io, .{ .sub_path = manifest_relative_path, .data = bytes });
    }
};

test "no manifest falls back to $HOME/.metacodes; no home is an error" {
    if (is_windows) return error.SkipZigTest;
    var install: TestInstall = .{ .tmp = undefined };
    try install.init();
    defer install.tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const resolved = try resolveFrom(.{ .exe_path = install.exe, .home = "/home/u" }, &buf);
    try std.testing.expectEqualStrings("/home/u/.metacodes", resolved.path);
    try std.testing.expectEqual(Source.home, resolved.source);
    try std.testing.expectError(error.NoStateRoot, resolveFrom(.{ .exe_path = install.exe }, &buf));
    try std.testing.expectError(error.NoStateRoot, resolveFrom(.{ .exe_path = install.exe, .home = "" }, &buf));
}

test "install manifest roots state relative to the prefix or absolutely" {
    if (is_windows) return error.SkipZigTest;
    var install: TestInstall = .{ .tmp = undefined };
    try install.init();
    defer install.tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    var expected_buf: [std.fs.max_path_bytes]u8 = undefined;

    try install.writeManifest("{\"schema_version\":\"metacodes-install-v1\",\"version\":\"x\",\"state_root\":\"state\"}");
    const relative = try resolveFrom(.{ .exe_path = install.exe, .home = "/home/u" }, &buf);
    try std.testing.expectEqualStrings(try std.fmt.bufPrint(&expected_buf, "{s}/state", .{install.root}), relative.path);
    try std.testing.expectEqual(Source.install, relative.source);

    try install.writeManifest("{\"schema_version\":\"metacodes-install-v1\",\"state_root\":\"/srv/mc-a\"}");
    const absolute = try resolveFrom(.{ .exe_path = install.exe, .home = "/home/u" }, &buf);
    try std.testing.expectEqualStrings("/srv/mc-a", absolute.path);
}

test "a verbatim install manifest root is never joined to the prefix" {
    if (is_windows) return error.SkipZigTest;
    var install: TestInstall = .{ .tmp = undefined };
    try install.init();
    defer install.tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const inputs: Inputs = .{ .exe_path = install.exe, .home = "/home/u" };
    try install.writeManifest("{\"schema_version\":\"metacodes-install-v1\",\"state_root\":\"\\\\\\\\?\\\\Volume{0b3d8a4e-0000-0000-0000-100000000000}\\\\state\"}");
    try std.testing.expectError(error.StateRootVerbatimUnsupported, resolveFrom(inputs, &buf));
    try install.writeManifest("{\"schema_version\":\"metacodes-install-v1\",\"state_root\":\"\\\\\\\\?\\\\C:\\\\mc-state\"}");
    try std.testing.expectError(error.StateRootNotAbsolute, resolveFrom(inputs, &buf));
}

test "an install replaces the manifest while a reader still holds it open, and that reader keeps the bytes it opened" {
    var install: TestInstall = .{ .tmp = undefined };
    try install.init();
    defer install.tmp.cleanup();
    const old_record = "{\"schema_version\":\"metacodes-install-v1\",\"state_root\":\"state-a\"}";
    try install.writeManifest(old_record);
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try joinZ(&path_buf, &.{ install.root, manifest_relative_path });
    const reader = openManifest(path.ptr);
    try std.testing.expect(reader >= 0);
    defer pfs.close(reader);

    try @import("fs.zig").writeAtomicMode(std.testing.allocator, path, "{\"schema_version\":\"metacodes-install-v1\",\"state_root\":\"state-b\"}", 0o644);

    var held_buf: [256]u8 = undefined;
    const held = pfs.read(reader, &held_buf);
    try std.testing.expect(held >= 0);
    try std.testing.expectEqualStrings(old_record, held_buf[0..@intCast(held)]);
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const resolved = try resolveFrom(.{ .exe_path = install.exe, .home = install.root }, &buf);
    try std.testing.expectEqual(Source.install, resolved.source);
    try std.testing.expectEqualStrings("state-b", std.fs.path.basename(resolved.path));
}

test "a broken manifest fails closed instead of falling back to home" {
    if (is_windows) return error.SkipZigTest;
    var install: TestInstall = .{ .tmp = undefined };
    try install.init();
    defer install.tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const inputs: Inputs = .{ .exe_path = install.exe, .home = "/home/u" };
    for ([_][]const u8{
        "not json",
        "{\"schema_version\":\"metacodes-install-v2\",\"state_root\":\"state\"}",
        "{\"schema_version\":\"metacodes-install-v1\",\"state_root\":\"\"}",
        "{\"schema_version\":\"metacodes-install-v1\"}",
    }) |bytes| {
        try install.writeManifest(bytes);
        try std.testing.expectError(error.InstallManifestInvalid, resolveFrom(inputs, &buf));
    }
}

test "flag beats env beats install manifest; both must be absolute" {
    if (is_windows) return error.SkipZigTest;
    var install: TestInstall = .{ .tmp = undefined };
    try install.init();
    defer install.tmp.cleanup();
    try install.writeManifest("{\"schema_version\":\"metacodes-install-v1\",\"state_root\":\"state\"}");
    var buf: [std.fs.max_path_bytes]u8 = undefined;

    const from_env = try resolveFrom(.{ .env = "/env/root", .exe_path = install.exe, .home = "/home/u" }, &buf);
    try std.testing.expectEqualStrings("/env/root", from_env.path);
    try std.testing.expectEqual(Source.env, from_env.source);

    const from_flag = try resolveFrom(.{ .flag = "/flag/root", .env = "/env/root", .exe_path = install.exe }, &buf);
    try std.testing.expectEqualStrings("/flag/root", from_flag.path);
    try std.testing.expectEqual(Source.flag, from_flag.source);

    // An empty variable is unset, not a root.
    const empty_env = try resolveFrom(.{ .env = "", .exe_path = install.exe, .home = "/home/u" }, &buf);
    try std.testing.expectEqual(Source.install, empty_env.source);

    try std.testing.expectError(error.StateRootNotAbsolute, resolveFrom(.{ .env = "rel/root" }, &buf));
    try std.testing.expectError(error.StateRootNotAbsolute, resolveFrom(.{ .flag = "rel/root" }, &buf));
}

test "the resolved root has one spelling: no trailing separator" {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    try std.testing.expectEqualStrings("/x", (try resolveFrom(.{ .flag = "/x/" }, &buf)).path);
    try std.testing.expectEqualStrings("/x", (try resolveFrom(.{ .env = "/x//" }, &buf)).path);
    try std.testing.expectEqualStrings("/", (try resolveFrom(.{ .env = "/" }, &buf)).path);
    if (is_windows) {
        try std.testing.expectEqualStrings("C:\\home\\u\\.metacodes", (try resolveFrom(.{ .home = "C:\\home\\u\\" }, &buf)).path);
    } else {
        try std.testing.expectEqualStrings("/home/u/.metacodes", (try resolveFrom(.{ .home = "/home/u/" }, &buf)).path);
    }
}

test "a verbatim --state-dir or METACODES_HOME resolves to its plain spelling; one without a plain spelling is refused" {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const volume = "\\\\?\\Volume{0b3d8a4e-0000-0000-0000-100000000000}\\state";
    try std.testing.expectError(error.StateRootVerbatimUnsupported, resolveFrom(.{ .flag = volume }, &buf));
    try std.testing.expectError(error.StateRootVerbatimUnsupported, resolveFrom(.{ .env = volume }, &buf));
    try std.testing.expectError(error.StateRootVerbatimUnsupported, resolveFrom(.{ .env = "\\\\?\\C:\\state.\\x" }, &buf));
    if (!is_windows) {
        try std.testing.expectError(error.StateRootNotAbsolute, resolveFrom(.{ .flag = "\\\\?\\C:\\state" }, &buf));
        return;
    }
    const flag = try resolveFrom(.{ .flag = "\\\\?\\C:\\state\\" }, &buf);
    try std.testing.expectEqualStrings("C:\\state", flag.path);
    try std.testing.expectEqual(Source.flag, flag.source);
    try std.testing.expectEqualStrings("\\\\srv\\share\\state", (try resolveFrom(.{ .env = "\\\\?\\UNC\\srv\\share\\state" }, &buf)).path);
    try std.testing.expectEqualStrings("C:\\Users\\me\\.metacodes", (try resolveFrom(.{ .home = "\\\\?\\C:\\Users\\me" }, &buf)).path);
}

test "Windows: adoptFlagOverride accepts the verbatim spelling of the root the process already resolved" {
    if (!is_windows) return error.SkipZigTest;
    resetForTest();
    defer resetForTest();
    try setFlagOverride("\\\\?\\C:\\mc-state");
    try std.testing.expectEqualStrings("C:\\mc-state", (try resolve()).path);
    try adoptFlagOverride("\\\\?\\C:\\mc-state");
    try adoptFlagOverride("C:\\mc-state");
    try std.testing.expectError(error.AlreadyResolved, adoptFlagOverride("C:\\other"));
}

test "prefixOf is the executable's grandparent" {
    try std.testing.expectEqualStrings("/opt/mc", prefixOf("/opt/mc/bin/metacodes").?);
    try std.testing.expectEqual(@as(?[]const u8, null), prefixOf("metacodes"));
}

test "sessions root precedence: flag beats env beats state_root; invalid explicit path fails closed" {
    if (is_windows) return error.SkipZigTest;
    var install: TestInstall = .{ .tmp = undefined };
    try install.init();
    defer install.tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;

    const fallback = try resolveSessionsFrom(.{
        .state_inputs = .{ .flag = "/state/root/", .exe_path = install.exe, .home = "/home/u" },
    }, &buf);
    try std.testing.expectEqualStrings("/state/root", fallback.path);
    try std.testing.expectEqual(SessionRootSource.state_root, fallback.source);

    const from_env = try resolveSessionsFrom(.{
        .env = "/env/sessions/",
        .state_inputs = .{ .flag = "/state/root", .exe_path = install.exe, .home = "/home/u" },
    }, &buf);
    try std.testing.expectEqualStrings("/env/sessions", from_env.path);
    try std.testing.expectEqual(SessionRootSource.env, from_env.source);

    const from_flag = try resolveSessionsFrom(.{
        .flag = "/flag/sessions//",
        .env = "/env/sessions",
        .state_inputs = .{ .flag = "/state/root", .exe_path = install.exe, .home = "/home/u" },
    }, &buf);
    try std.testing.expectEqualStrings("/flag/sessions", from_flag.path);
    try std.testing.expectEqual(SessionRootSource.flag, from_flag.source);

    const empty_env = try resolveSessionsFrom(.{
        .env = "",
        .state_inputs = .{ .flag = "/state/root", .exe_path = install.exe, .home = "/home/u" },
    }, &buf);
    try std.testing.expectEqualStrings("/state/root", empty_env.path);
    try std.testing.expectEqual(SessionRootSource.state_root, empty_env.source);

    try std.testing.expectError(error.StateRootNotAbsolute, resolveSessionsFrom(.{
        .flag = "rel/sessions",
        .state_inputs = .{ .flag = "/state/root" },
    }, &buf));
    try std.testing.expectError(error.StateRootNotAbsolute, resolveSessionsFrom(.{
        .env = "rel/sessions",
        .state_inputs = .{ .flag = "/state/root" },
    }, &buf));
    try std.testing.expectError(error.StateRootVerbatimUnsupported, resolveSessionsFrom(.{
        .flag = "\\\\?\\Volume{0b3d8a4e-0000-0000-0000-100000000000}\\sessions",
        .state_inputs = .{ .flag = "/state/root" },
    }, &buf));
}

test "adoptFlagOverrides validates state and sessions roots atomically" {
    if (is_windows) return error.SkipZigTest;
    resetForTest();
    defer resetForTest();

    try setSessionsFlagOverride("/sessions/one/");
    const resolved_sessions = try resolveSessionsRoot();
    try std.testing.expectEqualStrings("/sessions/one", resolved_sessions.path);
    try std.testing.expectEqual(SessionRootSource.flag, resolved_sessions.source);

    try std.testing.expectError(error.SessionsRootAlreadyResolved, adoptFlagOverrides("/state/new", "/sessions/two"));
    try adoptFlagOverrides("/state/accepted/", "/sessions/one/");
    try std.testing.expectEqualStrings("/state/accepted", (try resolve()).path);

    try std.testing.expectError(error.StateRootAlreadyResolved, adoptFlagOverrides("/state/other", "/sessions/one"));
}

test "sessions root precedence includes METASK_HOME/sessions before state_root and rejects invalid values" {
    if (is_windows) return error.SkipZigTest;
    var install: TestInstall = .{ .tmp = undefined };
    try install.init();
    defer install.tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;

    const from_metask = try resolveSessionsFrom(.{
        .metask_home = "/shared/metask/",
        .state_inputs = .{ .flag = "/state/root", .exe_path = install.exe, .home = "/home/u" },
    }, &buf);
    try std.testing.expectEqualStrings("/shared/metask/sessions", from_metask.path);
    try std.testing.expectEqual(SessionRootSource.metask_home, from_metask.source);

    const from_root_metask = try resolveSessionsFrom(.{
        .metask_home = "/",
        .state_inputs = .{ .flag = "/state/root" },
    }, &buf);
    try std.testing.expectEqualStrings("/sessions", from_root_metask.path);
    try std.testing.expectEqual(SessionRootSource.metask_home, from_root_metask.source);

    const env_beats_metask = try resolveSessionsFrom(.{
        .env = "/env/sessions",
        .metask_home = "/shared/metask",
        .state_inputs = .{ .flag = "/state/root" },
    }, &buf);
    try std.testing.expectEqualStrings("/env/sessions", env_beats_metask.path);
    try std.testing.expectEqual(SessionRootSource.env, env_beats_metask.source);

    const flag_beats_metask = try resolveSessionsFrom(.{
        .flag = "/flag/sessions",
        .metask_home = "/shared/metask",
        .state_inputs = .{ .flag = "/state/root" },
    }, &buf);
    try std.testing.expectEqualStrings("/flag/sessions", flag_beats_metask.path);
    try std.testing.expectEqual(SessionRootSource.flag, flag_beats_metask.source);

    const empty_metask = try resolveSessionsFrom(.{
        .metask_home = "",
        .state_inputs = .{ .flag = "/state/root" },
    }, &buf);
    try std.testing.expectEqualStrings("/state/root", empty_metask.path);
    try std.testing.expectEqual(SessionRootSource.state_root, empty_metask.source);

    try std.testing.expectError(error.StateRootNotAbsolute, resolveSessionsFrom(.{
        .metask_home = "rel/metask",
        .state_inputs = .{ .flag = "/state/root" },
    }, &buf));
    try std.testing.expectError(error.StateRootVerbatimUnsupported, resolveSessionsFrom(.{
        .metask_home = "\\\\?\\Volume{0b3d8a4e-0000-0000-0000-100000000000}\\metask",
        .state_inputs = .{ .flag = "/state/root" },
    }, &buf));
    try std.testing.expectError(error.StateRootNotAbsolute, resolveSessionsFrom(.{
        .metask_home = "\\\\?\\C:\\metask",
        .state_inputs = .{ .flag = "/state/root" },
    }, &buf));
}

test "resolveSessionsRoot reads METASK_HOME from the environment when higher overrides are absent" {
    if (is_windows) return error.SkipZigTest;
    const saved_sessions = try platform.paths.envOwnedZ(std.testing.allocator, sessions_env_variable);
    defer {
        defer if (saved_sessions) |v| std.testing.allocator.free(v);
        platform.paths.setEnvUtf8(sessions_env_variable, saved_sessions) catch {};
    }
    const saved_metask = try platform.paths.envOwnedZ(std.testing.allocator, metask_env_variable);
    defer {
        defer if (saved_metask) |v| std.testing.allocator.free(v);
        platform.paths.setEnvUtf8(metask_env_variable, saved_metask) catch {};
    }
    resetForTest();
    defer resetForTest();

    try platform.paths.setEnvUtf8(sessions_env_variable, null);
    try platform.paths.setEnvUtf8(metask_env_variable, "/tmp/metask-env-test/");
    const resolved = try resolveSessionsRoot();
    try std.testing.expectEqualStrings("/tmp/metask-env-test/sessions", resolved.path);
    try std.testing.expectEqual(SessionRootSource.metask_home, resolved.source);
    try std.testing.expectEqualStrings("metask_home", resolved.source.label());
}

test "Windows: METASK_HOME verbatim drive and UNC paths strip verbatim and append sessions" {
    if (!is_windows) return error.SkipZigTest;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const drive = try resolveSessionsFrom(.{
        .metask_home = "\\\\?\\C:\\Users\\me\\.metask\\",
        .state_inputs = .{ .flag = "C:\\state" },
    }, &buf);
    try std.testing.expectEqualStrings("C:\\Users\\me\\.metask\\sessions", drive.path);
    try std.testing.expectEqual(SessionRootSource.metask_home, drive.source);

    const unc = try resolveSessionsFrom(.{
        .metask_home = "\\\\?\\UNC\\srv\\share\\metask\\",
        .state_inputs = .{ .flag = "C:\\state" },
    }, &buf);
    try std.testing.expectEqualStrings("\\\\srv\\share\\metask\\sessions", unc.path);
    try std.testing.expectEqual(SessionRootSource.metask_home, unc.source);

    try std.testing.expectError(error.StateRootVerbatimUnsupported, resolveSessionsFrom(.{
        .metask_home = "\\\\?\\Volume{0b3d8a4e-0000-0000-0000-100000000000}\\metask",
        .state_inputs = .{ .flag = "C:\\state" },
    }, &buf));
}

test "sessions root 5-level D19 precedence defaults unset and install.json to ~/.metask/sessions while explicit state_dir/env keeps state_root" {
    if (is_windows) return error.SkipZigTest;
    var install: TestInstall = .{ .tmp = undefined };
    try install.init();
    defer install.tmp.cleanup();
    try install.writeManifest("{\"schema_version\":\"metacodes-install-v1\",\"state_root\":\"state\"}");
    var buf: [std.fs.max_path_bytes]u8 = undefined;

    const from_home_default = try resolveSessionsFrom(.{
        .state_inputs = .{ .home = "/home/u/" },
    }, &buf);
    try std.testing.expectEqualStrings("/home/u/.metask/sessions", from_home_default.path);
    try std.testing.expectEqual(SessionRootSource.default_shared, from_home_default.source);
    try std.testing.expectEqualStrings("default_shared", from_home_default.source.label());

    const from_install_default = try resolveSessionsFrom(.{
        .state_inputs = .{ .exe_path = install.exe, .home = "/home/u" },
    }, &buf);
    try std.testing.expectEqualStrings("/home/u/.metask/sessions", from_install_default.path);
    try std.testing.expectEqual(SessionRootSource.default_shared, from_install_default.source);

    const from_install_no_home = try resolveSessionsFrom(.{
        .state_inputs = .{ .exe_path = install.exe },
    }, &buf);
    var expected_install_buf: [std.fs.max_path_bytes]u8 = undefined;
    const expected_install = try std.fmt.bufPrint(&expected_install_buf, "{s}/state", .{install.root});
    try std.testing.expectEqualStrings(expected_install, from_install_no_home.path);
    try std.testing.expectEqual(SessionRootSource.state_root, from_install_no_home.source);

    const explicit_flag_state = try resolveSessionsFrom(.{
        .state_inputs = .{ .flag = "/explicit/state", .exe_path = install.exe, .home = "/home/u" },
    }, &buf);
    try std.testing.expectEqualStrings("/explicit/state", explicit_flag_state.path);
    try std.testing.expectEqual(SessionRootSource.state_root, explicit_flag_state.source);

    const explicit_env_state = try resolveSessionsFrom(.{
        .state_inputs = .{ .env = "/env/state", .exe_path = install.exe, .home = "/home/u" },
    }, &buf);
    try std.testing.expectEqualStrings("/env/state", explicit_env_state.path);
    try std.testing.expectEqual(SessionRootSource.state_root, explicit_env_state.source);

    const metask_beats_explicit_state = try resolveSessionsFrom(.{
        .metask_home = "/custom/metask",
        .state_inputs = .{ .flag = "/explicit/state", .home = "/home/u" },
    }, &buf);
    try std.testing.expectEqualStrings("/custom/metask/sessions", metask_beats_explicit_state.path);
    try std.testing.expectEqual(SessionRootSource.metask_home, metask_beats_explicit_state.source);

    const state_home: Resolved = .{ .path = "/home/u/.metacodes", .source = .home };
    try std.testing.expectEqualStrings("/home/u/.metacodes", legacyStateRootFor(state_home, from_home_default).?);
    try std.testing.expect(legacyStateRootFor(.{ .path = "/explicit/state", .source = .flag }, explicit_flag_state) == null);
    try std.testing.expectEqualStrings("/home/u/.metacodes", legacyStateRootFor(state_home, metask_beats_explicit_state).?);
    try std.testing.expect(legacyStateRootFor(.{ .path = "/explicit/state", .source = .flag }, metask_beats_explicit_state) == null);
    try std.testing.expect(legacyStateRootFor(.{ .path = "/env/state", .source = .env }, metask_beats_explicit_state) == null);

    const shared = try sharedDefault(std.testing.allocator, "/home/u");
    defer std.testing.allocator.free(shared);
    try std.testing.expectEqualStrings("/home/u/.metask/sessions", shared);
}

test "fallbackSessionsRootToStateRoot switches cached sessions root to state root and clears legacy root" {
    if (is_windows) return error.SkipZigTest;
    const saved_home = try platform.paths.envOwnedZ(std.testing.allocator, "HOME");
    defer {
        defer if (saved_home) |v| std.testing.allocator.free(v);
        platform.paths.setEnvUtf8("HOME", saved_home) catch {};
    }
    const saved_mc_home = try platform.paths.envOwnedZ(std.testing.allocator, env_variable);
    defer {
        defer if (saved_mc_home) |v| std.testing.allocator.free(v);
        platform.paths.setEnvUtf8(env_variable, saved_mc_home) catch {};
    }
    const saved_sessions = try platform.paths.envOwnedZ(std.testing.allocator, sessions_env_variable);
    defer {
        defer if (saved_sessions) |v| std.testing.allocator.free(v);
        platform.paths.setEnvUtf8(sessions_env_variable, saved_sessions) catch {};
    }
    const saved_metask = try platform.paths.envOwnedZ(std.testing.allocator, metask_env_variable);
    defer {
        defer if (saved_metask) |v| std.testing.allocator.free(v);
        platform.paths.setEnvUtf8(metask_env_variable, saved_metask) catch {};
    }
    resetForTest();
    defer resetForTest();

    try platform.paths.setEnvUtf8(env_variable, null);
    try platform.paths.setEnvUtf8(sessions_env_variable, null);
    try platform.paths.setEnvUtf8(metask_env_variable, null);
    try platform.paths.setEnvUtf8("HOME", "/tmp/mc-pr3-fallback-home");

    const initial = try resolveSessionsRoot();
    try std.testing.expectEqualStrings("/tmp/mc-pr3-fallback-home/.metask/sessions", initial.path);
    try std.testing.expectEqual(SessionRootSource.default_shared, initial.source);
    try std.testing.expectEqualStrings("/tmp/mc-pr3-fallback-home/.metacodes", legacySessionsRoot().?);

    const fb = try fallbackSessionsRootToStateRoot();
    try std.testing.expectEqualStrings("/tmp/mc-pr3-fallback-home/.metacodes", fb.path);
    try std.testing.expectEqual(SessionRootSource.state_root, fb.source);
    try std.testing.expect(legacySessionsRoot() == null);
    try std.testing.expectEqualStrings("/tmp/mc-pr3-fallback-home/.metacodes", (try resolveSessionsRoot()).path);
    try adoptFlagOverrides("/tmp/mc-pr3-fallback-home/.metacodes", "/tmp/mc-pr3-fallback-home/.metacodes");
    try std.testing.expectError(error.SessionsRootAlreadyResolved, adoptFlagOverrides("/tmp/mc-pr3-fallback-home/.metacodes", "/tmp/mc-pr3-fallback-home/.metask/sessions"));
    try std.testing.expectEqualStrings("/tmp/mc-pr3-fallback-home/.metacodes", (try resolveSessionsRoot()).path);
}

test "Windows: unset default sessions root resolves to %USERPROFILE%\\.metask\\sessions while explicit state_dir stays state_root" {
    if (!is_windows) return error.SkipZigTest;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const default_shared = try resolveSessionsFrom(.{
        .state_inputs = .{ .home = "C:\\Users\\me\\" },
    }, &buf);
    try std.testing.expectEqualStrings("C:\\Users\\me\\.metask\\sessions", default_shared.path);
    try std.testing.expectEqual(SessionRootSource.default_shared, default_shared.source);

    const explicit_state = try resolveSessionsFrom(.{
        .state_inputs = .{ .flag = "C:\\isolated", .home = "C:\\Users\\me" },
    }, &buf);
    try std.testing.expectEqualStrings("C:\\isolated", explicit_state.path);
    try std.testing.expectEqual(SessionRootSource.state_root, explicit_state.source);
}

test "the shared root ignores what only metacodes reads, and each root says where it comes from" {
    if (is_windows) return error.SkipZigTest;
    const Case = struct {
        inputs: SessionInputs,
        shared: []const u8,
        shared_origin: SessionsOrigin,
        metacodes: []const u8,
        metacodes_origin: SessionsOrigin,
        legacy: ?[]const u8,
    };
    for ([_]Case{
        .{ .inputs = .{ .state_inputs = .{ .home = "/h" } }, .shared = "/h/.metask/sessions", .shared_origin = .default_shared, .metacodes = "/h/.metask/sessions", .metacodes_origin = .default_shared, .legacy = "/h/.metacodes" },
        .{ .inputs = .{ .metask_home = "/m", .state_inputs = .{ .home = "/h" } }, .shared = "/m/sessions", .shared_origin = .metask_home, .metacodes = "/m/sessions", .metacodes_origin = .metask_home, .legacy = "/h/.metacodes" },
        .{ .inputs = .{ .metask_home = "/m", .state_inputs = .{ .env = "/state", .home = "/h" } }, .shared = "/m/sessions", .shared_origin = .metask_home, .metacodes = "/m/sessions", .metacodes_origin = .metask_home, .legacy = null },
        .{ .inputs = .{ .env = "/own", .state_inputs = .{ .home = "/h" } }, .shared = "/h/.metask/sessions", .shared_origin = .default_shared, .metacodes = "/own", .metacodes_origin = .env, .legacy = null },
        .{ .inputs = .{ .state_inputs = .{ .env = "/state", .home = "/h" } }, .shared = "/h/.metask/sessions", .shared_origin = .default_shared, .metacodes = "/state", .metacodes_origin = .state_env, .legacy = null },
    }) |case| {
        var buffers: Directories.Buffers = .{};
        const found = Directories.resolveFrom(case.inputs, &buffers);
        const shared = try found.shared;
        const metacodes = try found.metacodes;
        try std.testing.expectEqualStrings(case.shared, shared.path);
        try std.testing.expectEqual(case.shared_origin, shared.origin);
        try std.testing.expectEqualStrings(case.metacodes, metacodes.path);
        try std.testing.expectEqual(case.metacodes_origin, metacodes.origin);
        if (case.legacy) |legacy| try std.testing.expectEqualStrings(legacy, found.legacy_state.?) else try std.testing.expect(found.legacy_state == null);
    }
}

test "an install record names the root only without a home, and one root that cannot be resolved leaves the other alone" {
    if (is_windows) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const prefix = dir_buf[0..try tmp.dir.realPath(std.testing.io, &dir_buf)];
    try tmp.dir.createDirPath(std.testing.io, "etc/metacodes");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = manifest_relative_path, .data = "{\"schema_version\":\"" ++ manifest_schema ++ "\",\"state_root\":\"state\"}" });
    var exe_buf: [std.fs.max_path_bytes]u8 = undefined;
    const exe = try std.fmt.bufPrint(&exe_buf, "{s}/bin/metacodes", .{prefix});
    var buffers: Directories.Buffers = .{};
    const installed = Directories.resolveFrom(.{ .state_inputs = .{ .exe_path = exe } }, &buffers);
    try std.testing.expectError(error.NoStateRoot, installed.shared);
    try std.testing.expectEqual(SessionsOrigin.state_install, (try installed.metacodes).origin);

    var other: Directories.Buffers = .{};
    const relative = Directories.resolveFrom(.{ .env = "relative", .state_inputs = .{ .home = "/h" } }, &other);
    try std.testing.expectError(error.StateRootNotAbsolute, relative.metacodes);
    try std.testing.expectEqualStrings("/h/.metask/sessions", (try relative.shared).path);
}
