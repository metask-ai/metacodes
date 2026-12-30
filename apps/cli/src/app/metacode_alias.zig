const std = @import("std");
const builtin = @import("builtin");
const platform = @import("platform");
const pfs = platform.fs;
const launcher = @import("metacodes-base").app.launcher;

const is_windows = builtin.os.tag == .windows;

const old_source = "website-install-script";
const identity_prefix = "\"format\":\"metacode-distribution-identity-v1\",\"product_version\":\"";
const max_record_bytes = 64 << 10;
const max_launcher_bytes = 64 << 10;
const scan_chunk_bytes = 64 << 10;

pub const RegistryTarget = struct {
    user_hkey: usize = 0x80000001,
    user_subkey: []const u8 = "Environment",
    machine_hkey: usize = 0x80000002,
    machine_subkey: []const u8 = "SYSTEM\\CurrentControlSet\\Control\\Session Manager\\Environment",
    value_name: []const u8 = "Path",
    broadcast: bool = true,
};

pub const WriteAliasFn = *const fn (std.mem.Allocator, std.Io, []const u8, []const u8, bool) anyerror!void;

pub const ApplyOptions = struct {
    prefix: []const u8,
    executable: []const u8,
    state_root: []const u8,
    is_checkout: bool = false,
    no_alias: bool = false,
    no_path: bool = false,
    link_dir: ?[]const u8 = null,
    link_name: []const u8 = "metacodes",
    home: ?[]const u8 = null,
    local_app_data: ?[]const u8 = null,
    metacode_data_dir: ?[]const u8 = null,
    path_env: ?[]const u8 = null,
    launcher_env: ?[]const u8 = null,
    ensure_user_path: bool = false,
    has_sign_in: ?*const fn (std.mem.Allocator, []const u8) bool = null,
    windows_registry: ?RegistryTarget = null,
    write_alias_override: ?WriteAliasFn = null,
};

pub const CleanupOptions = struct {
    prefix: []const u8,
    executable: []const u8,
    launcher: ?[]const u8 = null,
    home: ?[]const u8 = null,
    metacode_data_dir: ?[]const u8 = null,
    log_prefix: []const u8 = "uninstall",
};

pub const WindowsPathPlan = union(enum) {
    old_in_machine_path,
    old_not_on_path,
    already_before,
    our_bin_not_on_path,
    rewrite: struct {
        new_value: []const u8,
        inserted: bool,
    },
};

pub const ExpandFn = *const fn (?*anyopaque, std.mem.Allocator, []const u8) error{OutOfMemory}![]const u8;

const OldInstallRecord = struct {
    source: []const u8 = "",
    install_dir: []const u8 = "",
    installed_version: []const u8 = "",
};

const ProvenRecord = struct {
    install_dir: []const u8,
    version: []const u8,
};

fn isSafeVersion(version: []const u8) bool {
    if (version.len == 0 or version.len > 128) return false;
    if (std.mem.eql(u8, version, ".") or std.mem.eql(u8, version, "..")) return false;
    if (std.mem.indexOf(u8, version, "..") != null) return false;
    for (version) |c| {
        if (c == '/' or c == '\\' or c == 0 or c < 0x20 or c >= 0x7f) return false;
    }
    return true;
}

fn resolveDataDir(arena: std.mem.Allocator, home: ?[]const u8, explicit: ?[]const u8) !?[]const u8 {
    if (explicit) |dir| {
        if (dir.len > 0) return dir;
    } else if (try platform.paths.envOwned(arena, "METACODE_DATA_DIR")) |env_dir| {
        if (env_dir.len > 0) return env_dir;
    }
    const home_dir = home orelse platform.paths.homeDir() orelse return null;
    if (home_dir.len == 0) return null;
    return try std.fs.path.join(arena, &.{ home_dir, ".metacode" });
}

fn readRegularFileLimited(arena: std.mem.Allocator, path_z: [*:0]const u8, limit: usize) !?[]u8 {
    const flags: pfs.O = if (is_windows)
        .{ .ACCMODE = .RDONLY }
    else
        .{ .ACCMODE = .RDONLY, .NONBLOCK = true, .CLOEXEC = true };
    const fd = pfs.open(path_z, flags, 0);
    if (fd < 0) return null;
    defer pfs.close(fd);
    const info = pfs.fileInfo(fd) catch return null;
    if (!info.is_regular) return null;
    var out: std.ArrayList(u8) = .empty;
    var buf: [4096]u8 = undefined;
    while (true) {
        const n = pfs.read(fd, &buf);
        if (n < 0) return null;
        if (n == 0) break;
        const len: usize = @intCast(n);
        if (out.items.len + len > limit) return null;
        try out.appendSlice(arena, buf[0..len]);
    }
    return out.items;
}

fn readOldInstallRecord(arena: std.mem.Allocator, _: std.Io, home: ?[]const u8, metacode_data_dir: ?[]const u8) !?ProvenRecord {
    const data_dir = (try resolveDataDir(arena, home, metacode_data_dir)) orelse return null;
    const record_path = try std.fs.path.join(arena, &.{ data_dir, "install.json" });
    const record_z = try arena.dupeZ(u8, record_path);
    const bytes = (try readRegularFileLimited(arena, record_z.ptr, max_record_bytes)) orelse return null;
    const parsed = std.json.parseFromSliceLeaky(OldInstallRecord, arena, bytes, .{ .ignore_unknown_fields = true }) catch return null;
    if (!std.mem.eql(u8, parsed.source, old_source)) return null;
    if (parsed.install_dir.len == 0 or !std.fs.path.isAbsolute(parsed.install_dir)) return null;
    if (!isSafeVersion(parsed.installed_version)) return null;
    return .{
        .install_dir = parsed.install_dir,
        .version = parsed.installed_version,
    };
}

fn stripVerbatim(path: []const u8) []const u8 {
    return if (std.mem.startsWith(u8, path, "\\\\?\\")) path[4..] else path;
}

fn normalizeWindowsPath(arena: std.mem.Allocator, raw: []const u8) error{OutOfMemory}![]const u8 {
    var trimmed = std.mem.trim(u8, raw, " \t");
    if (trimmed.len >= 2 and trimmed[0] == '"' and trimmed[trimmed.len - 1] == '"') {
        trimmed = std.mem.trim(u8, trimmed[1 .. trimmed.len - 1], " \t");
    }
    const plain = stripVerbatim(trimmed);
    const copy = try arena.dupe(u8, plain);
    for (copy) |*ch| {
        if (ch.* == '/') ch.* = '\\';
    }
    var end = copy.len;
    while (end > 1 and copy[end - 1] == '\\') : (end -= 1) {
        if (end == 3 and std.ascii.isAlphabetic(copy[0]) and copy[1] == ':') break;
    }
    return copy[0..end];
}

fn sameWindowsPath(arena: std.mem.Allocator, a: []const u8, b: []const u8) error{OutOfMemory}!bool {
    const na = try normalizeWindowsPath(arena, a);
    const nb = try normalizeWindowsPath(arena, b);
    return std.ascii.eqlIgnoreCase(na, nb);
}

fn canonicalPath(arena: std.mem.Allocator, path: []const u8) error{OutOfMemory}![]const u8 {
    if (is_windows) {
        const path_z = try arena.dupeZ(u8, path);
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        if (pfs.finalPath(path_z.ptr, &buf)) |ptr| {
            return normalizeWindowsPath(arena, std.mem.span(ptr));
        }
        return normalizeWindowsPath(arena, path);
    }
    const path_z = try arena.dupeZ(u8, path);
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    if (pfs.finalPath(path_z.ptr, &buf)) |ptr| {
        return arena.dupe(u8, std.mem.trimEnd(u8, std.mem.span(ptr), "/"));
    }
    const resolved = std.fs.path.resolve(arena, &.{path}) catch return std.mem.trimEnd(u8, path, "/");
    return if (resolved.len > 1) std.mem.trimEnd(u8, resolved, "/") else resolved;
}

fn sameDirPath(arena: std.mem.Allocator, a: []const u8, b: []const u8) error{OutOfMemory}!bool {
    const ca = try canonicalPath(arena, a);
    const cb = try canonicalPath(arena, b);
    return if (is_windows) std.ascii.eqlIgnoreCase(ca, cb) else std.mem.eql(u8, ca, cb);
}

pub fn fileContainsBytesChunked(
    _: std.Io,
    path_z: [*:0]const u8,
    needle: []const u8,
    comptime chunk_size: usize,
) !bool {
    if (needle.len == 0) return false;
    const st = pfs.statNoFollow(path_z) catch return false;
    if (st.kind != .regular) return false;
    const flags: pfs.O = if (is_windows)
        .{ .ACCMODE = .RDONLY }
    else
        .{ .ACCMODE = .RDONLY, .NOFOLLOW = true, .NONBLOCK = true, .CLOEXEC = true };
    const fd = pfs.open(path_z, flags, 0);
    if (fd < 0) return false;
    defer pfs.close(fd);
    const info = pfs.fileInfo(fd) catch return false;
    if (!info.is_regular) return false;

    const overlap_cap = 512;
    if (needle.len > overlap_cap) return false;
    var buf: [overlap_cap + chunk_size]u8 = undefined;
    var carry: usize = 0;
    while (true) {
        const n = pfs.read(fd, buf[carry .. carry + chunk_size]);
        if (n < 0) return false;
        if (n == 0) return false;
        const total = carry + @as(usize, @intCast(n));
        if (std.mem.indexOf(u8, buf[0..total], needle) != null) return true;
        if (total >= needle.len - 1) {
            carry = needle.len - 1;
            std.mem.copyForwards(u8, buf[0..carry], buf[total - carry .. total]);
        } else {
            carry = total;
        }
    }
}

pub fn proveOldProgram(
    arena: std.mem.Allocator,
    io: std.Io,
    target_path: []const u8,
    target_dir: []const u8,
    home: ?[]const u8,
    metacode_data_dir: ?[]const u8,
) !?[]const u8 {
    const record = (try readOldInstallRecord(arena, io, home, metacode_data_dir)) orelse return null;
    if (!try sameDirPath(arena, record.install_dir, target_dir)) return null;
    const target_z = try arena.dupeZ(u8, target_path);
    const st = pfs.statNoFollow(target_z.ptr) catch return null;
    if (st.kind != .regular) return null;
    const needle = try std.fmt.allocPrint(arena, "{s}{s}\"", .{ identity_prefix, record.version });
    if (!try fileContainsBytesChunked(io, target_z.ptr, needle, scan_chunk_bytes)) return null;
    return record.version;
}

fn filesEqualBytes(arena: std.mem.Allocator, a: []const u8, b: []const u8) bool {
    const az = arena.dupeZ(u8, a) catch return false;
    const bz = arena.dupeZ(u8, b) catch return false;
    const sa = pfs.statNoFollow(az.ptr) catch return false;
    const sb = pfs.statNoFollow(bz.ptr) catch return false;
    if (sa.kind != .regular or sb.kind != .regular or sa.size != sb.size) return false;
    const flags: pfs.O = if (is_windows)
        .{ .ACCMODE = .RDONLY }
    else
        .{ .ACCMODE = .RDONLY, .NOFOLLOW = true, .NONBLOCK = true, .CLOEXEC = true };
    const fa = pfs.open(az.ptr, flags, 0);
    if (fa < 0) return false;
    defer pfs.close(fa);
    const ia = pfs.fileInfo(fa) catch return false;
    if (!ia.is_regular) return false;
    const fb = pfs.open(bz.ptr, flags, 0);
    if (fb < 0) return false;
    defer pfs.close(fb);
    const ib = pfs.fileInfo(fb) catch return false;
    if (!ib.is_regular) return false;
    var ba: [scan_chunk_bytes]u8 = undefined;
    var bb: [scan_chunk_bytes]u8 = undefined;
    while (true) {
        const na = readFullChunk(fa, &ba);
        const nb = readFullChunk(fb, &bb);
        if (na < 0 or nb < 0 or na != nb) return false;
        if (na == 0) return true;
        const len: usize = @intCast(na);
        if (!std.mem.eql(u8, ba[0..len], bb[0..len])) return false;
    }
}

fn readFullChunk(fd: pfs.Fd, out: []u8) isize {
    var total: usize = 0;
    while (total < out.len) {
        const n = pfs.read(fd, out[total..]);
        if (n < 0) return -1;
        if (n == 0) break;
        total += @intCast(n);
    }
    return @intCast(total);
}

fn writePosixScriptAtomic(arena: std.mem.Allocator, io: std.Io, path: []const u8, body: []const u8, replace: bool) !void {
    const dir = std.fs.path.dirname(path) orelse return error.InvalidPath;
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(io, dir);
    var raw: [8]u8 = undefined;
    if (!platform.rng.randomBytes(&raw)) return error.Unexpected;
    const hex = std.fmt.bytesToHex(raw, .lower);
    const tmp_path = try std.fmt.allocPrint(arena, "{s}.metacodes-tmp-{s}", .{ path, &hex });
    const tmp_z = try arena.dupeZ(u8, tmp_path);
    const dst_z = try arena.dupeZ(u8, path);
    errdefer cwd.deleteFile(io, tmp_path) catch {};
    try cwd.writeFile(io, .{ .sub_path = tmp_path, .data = body });
    if (!is_windows) _ = pfs.chmod(tmp_z.ptr, 0o755);
    if (replace) {
        try pfs.replaceFile(tmp_z.ptr, dst_z.ptr);
    } else {
        try pfs.renameNoReplace(tmp_z.ptr, dst_z.ptr);
    }
}

fn isOwnPosixLauncher(arena: std.mem.Allocator, io: std.Io, path: []const u8, executable: []const u8) bool {
    const path_z = arena.dupeZ(u8, path) catch return false;
    const st = pfs.statNoFollow(path_z.ptr) catch return false;
    if (st.kind != .regular or st.size > max_launcher_bytes) return false;
    const body = std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(max_launcher_bytes)) catch return false;
    const target = (launcher.launcherTarget(arena, body) catch return false) orelse return false;
    const target_bin = std.fs.path.dirname(target) orelse return false;
    const own_bin = std.fs.path.dirname(executable) orelse return false;
    return sameDirPath(arena, target_bin, own_bin) catch false;
}

fn resolvePosixAliasDir(arena: std.mem.Allocator, io: std.Io, options: ApplyOptions, home: []const u8) !?[]const u8 {
    if (options.link_dir) |dir| {
        if (!std.mem.eql(u8, options.link_name, "metacodes")) return null;
        return dir;
    }
    const env_launcher = options.launcher_env orelse platform.paths.launcherEnv();
    if (env_launcher) |path| {
        if (std.mem.eql(u8, std.fs.path.basename(path), "metacodes") and isOwnPosixLauncher(arena, io, path, options.executable)) {
            return std.fs.path.dirname(path);
        }
    }
    const default_launcher = try std.fs.path.join(arena, &.{ home, ".local", "bin", "metacodes" });
    if (isOwnPosixLauncher(arena, io, default_launcher, options.executable)) {
        return std.fs.path.dirname(default_launcher);
    }
    return null;
}

fn earlierOnPosixPath(arena: std.mem.Allocator, path_env: []const u8, alias_dir: []const u8) !?[]const u8 {
    var it = std.mem.splitScalar(u8, path_env, ':');
    while (it.next()) |raw| {
        if (raw.len == 0) continue;
        if (try sameDirPath(arena, raw, alias_dir)) return null;
        const candidate = try std.fs.path.join(arena, &.{ raw, "metacode" });
        if (isPosixExecutableFile(arena, candidate)) return candidate;
    }
    return null;
}

fn isPosixExecutableFile(arena: std.mem.Allocator, path: []const u8) bool {
    if (is_windows) return false;
    const path_z = arena.dupeZ(u8, path) catch return false;
    const fd = pfs.open(path_z.ptr, .{ .ACCMODE = .RDONLY, .NONBLOCK = true, .CLOEXEC = true }, 0);
    if (fd < 0) return false;
    defer pfs.close(fd);
    const info = pfs.fileInfo(fd) catch return false;
    if (!info.is_regular) return false;
    return std.c.access(path_z.ptr, std.c.X_OK) == 0;
}

fn hasSignIn(arena: std.mem.Allocator, io: std.Io, state_root: []const u8, checker: ?*const fn (std.mem.Allocator, []const u8) bool) bool {
    if (checker) |func| return func(arena, state_root);
    return hasSignInFallback(arena, io, state_root);
}

fn hasSignInFallback(arena: std.mem.Allocator, io: std.Io, state_root: []const u8) bool {
    if (state_root.len == 0) return false;
    const cwd = std.Io.Dir.cwd();

    if (std.fs.path.join(arena, &.{ state_root, "auth.json" })) |auth_path| {
        if (cwd.readFileAlloc(io, auth_path, arena, .limited(64 << 10))) |bytes| {
            defer std.crypto.secureZero(u8, bytes);
            if (std.json.parseFromSlice(std.json.Value, arena, bytes, .{})) |parsed| {
                defer parsed.deinit();
                if (parsed.value == .object) {
                    if (parsed.value.object.get("api_key")) |val| {
                        if (val == .string and std.mem.trim(u8, val.string, " \t\r\n").len > 0) return true;
                    }
                    if (parsed.value.object.get("oauth")) |val| {
                        if (val == .object) return true;
                    }
                }
            } else |_| {}
        } else |_| {}
    } else |_| {}

    if (std.fs.path.join(arena, &.{ state_root, "oauth" })) |oauth_dir| {
        if (cwd.openDir(io, oauth_dir, .{ .iterate = true })) |opened| {
            var dir = opened;
            defer dir.close(io);
            var it = dir.iterate();
            while (it.next(io) catch null) |entry| {
                if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".json")) continue;
                const file_path = std.fs.path.join(arena, &.{ oauth_dir, entry.name }) catch continue;
                const bytes = cwd.readFileAlloc(io, file_path, arena, .limited(64 << 10)) catch continue;
                defer std.crypto.secureZero(u8, bytes);
                if (std.json.parseFromSlice(std.json.Value, arena, bytes, .{})) |parsed| {
                    defer parsed.deinit();
                    if (parsed.value == .object) {
                        const has_access = if (parsed.value.object.get("access_token")) |v| v == .string and v.string.len > 0 else false;
                        const has_refresh = if (parsed.value.object.get("refresh_token")) |v| v == .string and v.string.len > 0 else false;
                        if (has_access or has_refresh) return true;
                    }
                } else |_| {}
            }
        } else |_| {}
    } else |_| {}

    if (std.fs.path.join(arena, &.{ state_root, "keys" })) |keys_dir| {
        if (cwd.openDir(io, keys_dir, .{ .iterate = true })) |opened| {
            var dir = opened;
            defer dir.close(io);
            var it = dir.iterate();
            while (it.next(io) catch null) |entry| {
                if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".json")) continue;
                const file_path = std.fs.path.join(arena, &.{ keys_dir, entry.name }) catch continue;
                const bytes = cwd.readFileAlloc(io, file_path, arena, .limited(64 << 10)) catch continue;
                defer std.crypto.secureZero(u8, bytes);
                if (std.json.parseFromSlice(std.json.Value, arena, bytes, .{})) |parsed| {
                    defer parsed.deinit();
                    if (parsed.value == .object) {
                        if (parsed.value.object.get("key")) |v| {
                            if (v == .string and v.string.len > 0) return true;
                        }
                    }
                } else |_| {}
            }
        } else |_| {}
    } else |_| {}

    if (std.fs.path.join(arena, &.{ state_root, ".env" })) |env_path| {
        if (cwd.readFileAlloc(io, env_path, arena, .limited(64 << 10))) |bytes| {
            defer std.crypto.secureZero(u8, bytes);
            var lines = std.mem.splitScalar(u8, bytes, '\n');
            while (lines.next()) |raw| {
                var line = std.mem.trim(u8, raw, " \t\r");
                if (line.len == 0 or line[0] == '#') continue;
                if (std.mem.startsWith(u8, line, "export ")) line = std.mem.trimStart(u8, line["export ".len..], " \t");
                const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
                const name = std.mem.trimEnd(u8, line[0..eq], " \t");
                const val = std.mem.trim(u8, line[eq + 1 ..], " \t\"'");
                if (val.len == 0) continue;
                if (std.mem.endsWith(u8, name, "_API_KEY") or std.mem.endsWith(u8, name, "_TOKEN") or std.mem.endsWith(u8, name, "_KEY")) {
                    return true;
                }
            }
        } else |_| {}
    } else |_| {}

    return false;
}

pub fn planWindowsPathReorder(
    arena: std.mem.Allocator,
    machine_path: ?[]const u8,
    user_path: ?[]const u8,
    old_dir: []const u8,
    our_bin: []const u8,
    insert_if_missing: bool,
    expand_ctx: ?*anyopaque,
    expand_fn: ExpandFn,
) !WindowsPathPlan {
    const norm_old = try normalizeWindowsPath(arena, old_dir);
    const norm_our = try normalizeWindowsPath(arena, our_bin);

    if (machine_path) |mpath| {
        var it = std.mem.splitScalar(u8, mpath, ';');
        while (it.next()) |raw| {
            if (std.mem.trim(u8, raw, " \t").len == 0) continue;
            const expanded = try expand_fn(expand_ctx, arena, raw);
            if (try sameWindowsPath(arena, expanded, norm_old)) return .old_in_machine_path;
        }
    }

    var entries: std.ArrayList([]const u8) = .empty;
    var old_idx: ?usize = null;
    var our_idx: ?usize = null;
    if (user_path) |upath| {
        var it = std.mem.splitScalar(u8, upath, ';');
        while (it.next()) |raw| {
            if (raw.len == 0) continue;
            const idx = entries.items.len;
            try entries.append(arena, raw);
            const expanded = try expand_fn(expand_ctx, arena, raw);
            if (old_idx == null and try sameWindowsPath(arena, expanded, norm_old)) old_idx = idx;
            if (our_idx == null and try sameWindowsPath(arena, expanded, norm_our)) our_idx = idx;
        }
    }

    const old_pos = old_idx orelse return .old_not_on_path;
    if (our_idx) |our_pos| {
        if (our_pos < old_pos) return .already_before;
        const moving = entries.items[our_pos];
        var reordered: std.ArrayList([]const u8) = .empty;
        for (entries.items, 0..) |entry, idx| {
            if (idx == our_pos) continue;
            if (idx == old_pos) try reordered.append(arena, moving);
            try reordered.append(arena, entry);
        }
        return .{ .rewrite = .{
            .new_value = try std.mem.join(arena, ";", reordered.items),
            .inserted = false,
        } };
    }
    if (!insert_if_missing) return .our_bin_not_on_path;
    var reordered: std.ArrayList([]const u8) = .empty;
    for (entries.items, 0..) |entry, idx| {
        if (idx == old_pos) try reordered.append(arena, our_bin);
        try reordered.append(arena, entry);
    }
    return .{ .rewrite = .{
        .new_value = try std.mem.join(arena, ";", reordered.items),
        .inserted = true,
    } };
}

pub fn apply(arena: std.mem.Allocator, io: std.Io, options: ApplyOptions, log: *std.Io.Writer) void {
    if (options.no_alias or options.is_checkout) return;
    if (is_windows) {
        applyWindows(arena, io, options, log) catch |err| {
            log.print("warning: could not set up the `metacode` command ({s})\n", .{@errorName(err)}) catch {};
        };
    } else {
        applyPosix(arena, io, options, log) catch |err| {
            log.print("warning: could not set up the `metacode` command ({s})\n", .{@errorName(err)}) catch {};
        };
    }
}

fn applyPosix(arena: std.mem.Allocator, io: std.Io, options: ApplyOptions, log: *std.Io.Writer) !void {
    const home = options.home orelse platform.paths.homeDir() orelse return;
    if (home.len == 0) return;
    const default_prefix = try std.fs.path.join(arena, &.{ home, ".local", "opt", "metacodes" });
    if (!try sameDirPath(arena, options.prefix, default_prefix)) return;

    const alias_dir = (try resolvePosixAliasDir(arena, io, options, home)) orelse return;
    const alias_path = try std.fs.path.join(arena, &.{ alias_dir, "metacode" });
    const sibling_metacodes = try std.fs.path.join(arena, &.{ alias_dir, "metacodes" });
    const legacy_path = try std.fs.path.join(arena, &.{ alias_dir, "metacode-legacy" });
    const desired_body = try launcher.posixAliasBody(arena, options.executable, sibling_metacodes, legacy_path);
    const write_fn = options.write_alias_override orelse writePosixScriptAtomic;

    const alias_z = try arena.dupeZ(u8, alias_path);
    var took_over = false;
    var backup_name: []const u8 = "metacode-legacy";
    var backup_path: []const u8 = legacy_path;

    if (pfs.statNoFollow(alias_z.ptr)) |st| {
        if (st.kind == .symlink) {
            try log.print("warning: left {s} alone: it is a symbolic link, not replaced by metacodes\n", .{alias_path});
            return;
        }
        if (st.kind != .regular) {
            try log.print("warning: left {s} alone: it is not a regular file\n", .{alias_path});
            return;
        }
        var handled_as_ours = false;
        if (st.size <= max_launcher_bytes) {
            if (std.Io.Dir.cwd().readFileAlloc(io, alias_path, arena, .limited(max_launcher_bytes))) |existing| {
                if (std.mem.eql(u8, existing, desired_body)) {
                    handled_as_ours = true;
                } else if (try launcher.launcherTarget(arena, existing)) |target| {
                    const target_bin = std.fs.path.dirname(target) orelse "";
                    const own_bin = std.fs.path.dirname(options.executable) orelse "";
                    if (target_bin.len > 0 and own_bin.len > 0 and try sameDirPath(arena, target_bin, own_bin)) {
                        write_fn(arena, io, alias_path, desired_body, true) catch |err| {
                            try log.print("warning: could not update {s} ({s})\n", .{ alias_path, @errorName(err) });
                            return;
                        };
                        handled_as_ours = true;
                    } else {
                        try log.print("warning: left {s} alone: it belongs to another metacodes install\n", .{alias_path});
                        return;
                    }
                }
            } else |_| {}
        }
        if (!handled_as_ours) {
            const old_version = (try proveOldProgram(arena, io, alias_path, alias_dir, home, options.metacode_data_dir)) orelse {
                try log.print("warning: left {s} alone: it is not a metacodes launcher or a verified MetaCode CLI installation\n", .{alias_path});
                return;
            };
            var moved_to: ?[]const u8 = null;
            var replace_existing = false;
            const legacy_z = try arena.dupeZ(u8, legacy_path);
            if (pfs.renameNoReplace(alias_z.ptr, legacy_z.ptr)) |_| {
                moved_to = legacy_path;
                backup_name = "metacode-legacy";
                backup_path = legacy_path;
            } else |err| switch (err) {
                error.PathAlreadyExists => {
                    if (filesEqualBytes(arena, alias_path, legacy_path)) {
                        replace_existing = true;
                        backup_name = "metacode-legacy";
                        backup_path = legacy_path;
                    } else {
                        const versioned_name = try std.fmt.allocPrint(arena, "metacode-legacy-{s}", .{old_version});
                        const versioned_path = try std.fs.path.join(arena, &.{ alias_dir, versioned_name });
                        const versioned_z = try arena.dupeZ(u8, versioned_path);
                        if (pfs.renameNoReplace(alias_z.ptr, versioned_z.ptr)) |_| {
                            moved_to = versioned_path;
                            backup_name = versioned_name;
                            backup_path = versioned_path;
                        } else |verr| switch (verr) {
                            error.PathAlreadyExists => {
                                if (filesEqualBytes(arena, alias_path, versioned_path)) {
                                    replace_existing = true;
                                    backup_name = versioned_name;
                                    backup_path = versioned_path;
                                } else {
                                    try log.print("warning: left {s} alone: {s} already exists with different contents\n", .{ alias_path, versioned_path });
                                    return;
                                }
                            },
                            else => {
                                try log.print("warning: left {s} alone: could not move the previous MetaCode CLI aside ({s})\n", .{ alias_path, @errorName(verr) });
                                return;
                            },
                        }
                    }
                },
                else => {
                    try log.print("warning: left {s} alone: could not move the previous MetaCode CLI aside ({s})\n", .{ alias_path, @errorName(err) });
                    return;
                },
            }

            write_fn(arena, io, alias_path, desired_body, replace_existing) catch |err| {
                if (moved_to) |moved| {
                    const moved_z = try arena.dupeZ(u8, moved);
                    pfs.renameNoReplace(moved_z.ptr, alias_z.ptr) catch {};
                }
                try log.print("warning: could not write {s} ({s}); kept the previous MetaCode CLI in place\n", .{ alias_path, @errorName(err) });
                return;
            };
            took_over = true;
        }
    } else |err| switch (err) {
        error.NotFound => {
            write_fn(arena, io, alias_path, desired_body, false) catch |werr| {
                try log.print("warning: could not write {s} ({s})\n", .{ alias_path, @errorName(werr) });
                return;
            };
        },
        else => {
            try log.print("warning: left {s} alone ({s})\n", .{ alias_path, @errorName(err) });
            return;
        },
    }

    if (took_over) {
        try log.print(
            "warning: `metacode` now starts MetaCodes; the previous MetaCode CLI is kept as `{s}` (to remove it, delete {s}; do not run `{s} uninstall`)\n",
            .{ backup_name, backup_path, backup_name },
        );
        if (!hasSignIn(arena, io, options.state_root, options.has_sign_in)) {
            try log.writeAll("warning: MetaCodes is not signed in yet; sign in with `metacodes login` (your previous MetaCode account does not work directly)\n");
        }
    }

    const path_env = options.path_env orelse (try platform.paths.envOwned(arena, "PATH")) orelse "";
    if (path_env.len > 0) {
        if (try earlierOnPosixPath(arena, path_env, alias_dir)) |earlier| {
            const earlier_dir = std.fs.path.dirname(earlier) orelse "";
            const earlier_is_old = if (earlier_dir.len > 0)
                (try proveOldProgram(arena, io, earlier, earlier_dir, home, options.metacode_data_dir)) != null
            else
                false;
            if (earlier_is_old) {
                try log.print("warning: {s} comes before {s} on PATH, so `metacode` still starts the previous MetaCode CLI\n", .{ earlier, alias_dir });
            } else {
                try log.print("warning: {s} comes before {s} on PATH, so `metacode` still starts {s}\n", .{ earlier, alias_dir, earlier });
            }
        }
    }
}

fn writeWindowsFileAtomic(arena: std.mem.Allocator, io: std.Io, path: []const u8, body: []const u8) !void {
    const dir = std.fs.path.dirname(path) orelse return error.InvalidPath;
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(io, dir);
    var raw: [8]u8 = undefined;
    if (!platform.rng.randomBytes(&raw)) return error.Unexpected;
    const hex = std.fmt.bytesToHex(raw, .lower);
    const tmp_path = try std.fmt.allocPrint(arena, "{s}.metacodes-tmp-{s}", .{ path, &hex });
    errdefer cwd.deleteFile(io, tmp_path) catch {};
    try cwd.writeFile(io, .{ .sub_path = tmp_path, .data = body });
    const tmp_z = try arena.dupeZ(u8, tmp_path);
    const dst_z = try arena.dupeZ(u8, path);
    try pfs.replaceFile(tmp_z.ptr, dst_z.ptr);
}

fn applyWindows(arena: std.mem.Allocator, io: std.Io, options: ApplyOptions, log: *std.Io.Writer) !void {
    if (!is_windows) return;
    if (!std.mem.eql(u8, options.link_name, "metacodes")) return;
    const local_app_data = options.local_app_data orelse (try platform.paths.envOwned(arena, "LOCALAPPDATA")) orelse return;
    if (local_app_data.len == 0) return;
    const default_prefix = try std.fs.path.join(arena, &.{ local_app_data, "Programs", "metacodes" });
    if (!try sameDirPath(arena, options.prefix, default_prefix)) return;

    const bin_dir = try std.fs.path.join(arena, &.{ options.prefix, "bin" });
    const alias_path = try std.fs.path.join(arena, &.{ bin_dir, "metacode.cmd" });
    const alias_z = try arena.dupeZ(u8, alias_path);
    const alias_body = try launcher.windowsAliasBody(arena);

    var can_write_alias = true;
    var alias_was_ours = false;
    if (pfs.statNoFollow(alias_z.ptr)) |st| {
        if (st.kind != .regular) {
            try log.print("warning: left {s} alone: it is not a regular file\n", .{alias_path});
            can_write_alias = false;
        } else if (st.size > max_launcher_bytes) {
            try log.print("warning: left {s} alone: it is not a metacodes command shim\n", .{alias_path});
            can_write_alias = false;
        } else {
            const existing = std.Io.Dir.cwd().readFileAlloc(io, alias_path, arena, .limited(max_launcher_bytes)) catch "";
            if (!launcher.isWindowsAlias(existing)) {
                try log.print("warning: left {s} alone: it is not a metacodes command shim\n", .{alias_path});
                can_write_alias = false;
            } else {
                alias_was_ours = true;
            }
        }
    } else |err| switch (err) {
        error.NotFound => {},
        else => {
            try log.print("warning: left {s} alone ({s})\n", .{ alias_path, @errorName(err) });
            can_write_alias = false;
        },
    }
    if (!can_write_alias) return;
    try writeWindowsFileAtomic(arena, io, alias_path, alias_body);

    const record = (try readOldInstallRecord(arena, io, options.home, options.metacode_data_dir)) orelse return;
    const old_exe = try std.fs.path.join(arena, &.{ record.install_dir, "metacode.exe" });
    if ((try proveOldProgram(arena, io, old_exe, record.install_dir, options.home, options.metacode_data_dir)) == null) return;

    const reg = options.windows_registry orelse RegistryTarget{};
    const machine_val = try winreg.readPathValue(arena, reg.machine_hkey, reg.machine_subkey, reg.value_name);
    const user_val = try winreg.readPathValue(arena, reg.user_hkey, reg.user_subkey, reg.value_name);
    const plan = try planWindowsPathReorder(
        arena,
        if (machine_val) |m| m.value else null,
        if (user_val) |u| u.value else null,
        record.install_dir,
        bin_dir,
        options.ensure_user_path and !options.no_path,
        null,
        winreg.expandEnv,
    );

    if (options.no_path) {
        switch (plan) {
            .old_in_machine_path, .rewrite, .our_bin_not_on_path => {
                try log.print("warning: the previous MetaCode CLI ({s}) is on PATH, so `metacode` still starts it (PATH was not changed)\n", .{record.install_dir});
            },
            .already_before, .old_not_on_path => {},
        }
        return;
    }

    const legacy_cmd = try std.fs.path.join(arena, &.{ bin_dir, "metacode-legacy.cmd" });
    switch (plan) {
        .old_in_machine_path => {
            try log.print("warning: the previous MetaCode CLI ({s}) is on the system PATH, so `metacode` still starts it; PATH was not changed\n", .{record.install_dir});
        },
        .our_bin_not_on_path => {
            try log.print("warning: the previous MetaCode CLI ({s}) is on PATH, so `metacode` still starts it (PATH was not changed)\n", .{record.install_dir});
        },
        .rewrite => |rw| {
            const legacy_z = try arena.dupeZ(u8, legacy_cmd);
            var write_legacy = true;
            if (pfs.statNoFollow(legacy_z.ptr)) |st| {
                if (st.kind != .regular or st.size > max_launcher_bytes) {
                    write_legacy = false;
                } else {
                    const existing = std.Io.Dir.cwd().readFileAlloc(io, legacy_cmd, arena, .limited(max_launcher_bytes)) catch "";
                    if (!launcher.isWindowsLegacyAlias(existing)) write_legacy = false;
                }
            } else |err| switch (err) {
                error.NotFound => {},
                else => write_legacy = false,
            }
            if (write_legacy) {
                try writeWindowsFileAtomic(arena, io, legacy_cmd, try launcher.windowsLegacyAliasBody(arena, old_exe));
            }
            const reg_type: u32 = if (user_val) |u| u.reg_type else winreg.REG_EXPAND_SZ;
            try winreg.writePathValue(arena, reg.user_hkey, reg.user_subkey, reg.value_name, rw.new_value, reg_type, reg.broadcast);
            try log.writeAll("warning: `metacode` will start MetaCodes in new terminals (open a new terminal for the PATH change to take effect); use `metacode-legacy` to start the previous MetaCode CLI\n");
            if (!hasSignIn(arena, io, options.state_root, options.has_sign_in)) {
                try log.writeAll("warning: MetaCodes is not signed in yet; sign in with `metacodes login` (your previous MetaCode account does not work directly)\n");
            }
        },
        .already_before => {
            const legacy_z = try arena.dupeZ(u8, legacy_cmd);
            if (pfs.statNoFollow(legacy_z.ptr)) |st| {
                if (st.kind == .regular and st.size <= max_launcher_bytes) {
                    const existing = std.Io.Dir.cwd().readFileAlloc(io, legacy_cmd, arena, .limited(max_launcher_bytes)) catch "";
                    if (launcher.isWindowsLegacyAlias(existing)) {
                        try writeWindowsFileAtomic(arena, io, legacy_cmd, try launcher.windowsLegacyAliasBody(arena, old_exe));
                    }
                }
            } else |err| switch (err) {
                error.NotFound => try writeWindowsFileAtomic(arena, io, legacy_cmd, try launcher.windowsLegacyAliasBody(arena, old_exe)),
                else => {},
            }
            if (!alias_was_ours) {
                try log.writeAll("warning: `metacode` now starts MetaCodes; use `metacode-legacy` to start the previous MetaCode CLI\n");
                if (!hasSignIn(arena, io, options.state_root, options.has_sign_in)) {
                    try log.writeAll("warning: MetaCodes is not signed in yet; sign in with `metacodes login` (your previous MetaCode account does not work directly)\n");
                }
            }
        },
        .old_not_on_path => {},
    }
}

pub fn removeAndRestorePosix(arena: std.mem.Allocator, io: std.Io, options: CleanupOptions, log: *std.Io.Writer) void {
    if (is_windows) return;
    removeAndRestorePosixInner(arena, io, options, log) catch {};
}

fn removeAndRestorePosixInner(arena: std.mem.Allocator, io: std.Io, options: CleanupOptions, log: *std.Io.Writer) !void {
    var dirs: std.ArrayList([]const u8) = .empty;
    if (options.launcher) |path| {
        if (std.mem.eql(u8, std.fs.path.basename(path), "metacodes")) {
            if (std.fs.path.dirname(path)) |dir| try dirs.append(arena, dir);
        }
    }
    const home = options.home orelse platform.paths.homeDir();
    if (home) |h| {
        if (h.len > 0) {
            const default_prefix = try std.fs.path.join(arena, &.{ h, ".local", "opt", "metacodes" });
            if (try sameDirPath(arena, options.prefix, default_prefix)) {
                const default_bin = try std.fs.path.join(arena, &.{ h, ".local", "bin" });
                var dup = false;
                for (dirs.items) |existing| {
                    if (try sameDirPath(arena, existing, default_bin)) {
                        dup = true;
                        break;
                    }
                }
                if (!dup) try dirs.append(arena, default_bin);
            }
        }
    }

    const cwd = std.Io.Dir.cwd();
    for (dirs.items) |alias_dir| {
        const alias_path = try std.fs.path.join(arena, &.{ alias_dir, "metacode" });
        const alias_z = try arena.dupeZ(u8, alias_path);
        var alias_absent = false;
        if (pfs.statNoFollow(alias_z.ptr)) |_| {
            if (isOwnPosixLauncher(arena, io, alias_path, options.executable)) {
                cwd.deleteFile(io, alias_path) catch continue;
                try log.print("{s}: removed the alias {s}\n", .{ options.log_prefix, alias_path });
                alias_absent = true;
            }
        } else |err| switch (err) {
            error.NotFound => alias_absent = true,
            else => {},
        }
        if (!alias_absent) continue;

        const legacy_path = try std.fs.path.join(arena, &.{ alias_dir, "metacode-legacy" });
        if (try readOldInstallRecord(arena, io, home, options.metacode_data_dir)) |record| {
            if (try sameDirPath(arena, record.install_dir, alias_dir)) {
                const versioned = try std.fs.path.join(arena, &.{ alias_dir, try std.fmt.allocPrint(arena, "metacode-legacy-{s}", .{record.version}) });
                const needle = try std.fmt.allocPrint(arena, "{s}{s}\"", .{ identity_prefix, record.version });
                for ([_][]const u8{ legacy_path, versioned }) |cand| {
                    const cand_z = try arena.dupeZ(u8, cand);
                    if (try fileContainsBytesChunked(io, cand_z.ptr, needle, scan_chunk_bytes)) {
                        if (pfs.renameNoReplace(cand_z.ptr, alias_z.ptr)) |_| {
                            try log.print("{s}: restored {s} from {s}\n", .{ options.log_prefix, alias_path, cand });
                            break;
                        } else |rerr| {
                            try log.print("{s}: could not restore {s} from {s} ({s}); the previous MetaCode CLI remains at {s}\n", .{ options.log_prefix, alias_path, cand, @errorName(rerr), cand });
                        }
                    }
                }
                continue;
            }
        }
        const legacy_z = try arena.dupeZ(u8, legacy_path);
        if (pfs.statNoFollow(legacy_z.ptr)) |st| {
            if (st.kind == .regular) {
                try log.print("{s}: left {s} in place (no MetaCode CLI install record proves it); remove it yourself if you no longer need it\n", .{ options.log_prefix, legacy_path });
            }
        } else |_| {}
    }
}

pub fn ownedWindowsAliases(arena: std.mem.Allocator, io: std.Io, prefix: []const u8) ![]const []const u8 {
    var owned: std.ArrayList([]const u8) = .empty;
    const cwd = std.Io.Dir.cwd();
    const alias_path = try std.fs.path.join(arena, &.{ prefix, "bin", "metacode.cmd" });
    const alias_z = try arena.dupeZ(u8, alias_path);
    if (pfs.statNoFollow(alias_z.ptr)) |st| {
        if (st.kind == .regular and st.size <= max_launcher_bytes) {
            if (cwd.readFileAlloc(io, alias_path, arena, .limited(max_launcher_bytes))) |body| {
                if (launcher.isWindowsAlias(body)) try owned.append(arena, alias_path);
            } else |_| {}
        }
    } else |_| {}

    const legacy_path = try std.fs.path.join(arena, &.{ prefix, "bin", "metacode-legacy.cmd" });
    const legacy_z = try arena.dupeZ(u8, legacy_path);
    if (pfs.statNoFollow(legacy_z.ptr)) |st| {
        if (st.kind == .regular and st.size <= max_launcher_bytes) {
            if (cwd.readFileAlloc(io, legacy_path, arena, .limited(max_launcher_bytes))) |body| {
                if (launcher.isWindowsLegacyAlias(body)) try owned.append(arena, legacy_path);
            } else |_| {}
        }
    } else |_| {}

    return owned.items;
}

pub fn cleanupOnDowngrade(arena: std.mem.Allocator, io: std.Io, options: CleanupOptions, log: *std.Io.Writer) void {
    if (is_windows) {
        const owned = ownedWindowsAliases(arena, io, options.prefix) catch return;
        const cwd = std.Io.Dir.cwd();
        for (owned) |path| {
            cwd.deleteFile(io, path) catch continue;
            log.print("{s}: removed {s}\n", .{ options.log_prefix, path }) catch {};
        }
    } else {
        removeAndRestorePosix(arena, io, options, log);
    }
}

const winreg = if (is_windows) struct {
    const HKEY = ?*anyopaque;
    const ERROR_SUCCESS: u32 = 0;
    const ERROR_FILE_NOT_FOUND: u32 = 2;
    const ERROR_MORE_DATA: u32 = 234;
    const max_reg_bytes: u32 = 1 << 20;
    const KEY_READ: u32 = 0x20019;
    const KEY_SET_VALUE: u32 = 0x0002;
    const KEY_ALL_ACCESS: u32 = 0xF003F;
    const REG_SZ: u32 = 1;
    const REG_EXPAND_SZ: u32 = 2;
    const WM_SETTINGCHANGE: u32 = 0x001A;
    const SMTO_ABORTIFHUNG: u32 = 0x0002;

    extern "advapi32" fn RegOpenKeyExW(hKey: HKEY, lpSubKey: [*:0]const u16, ulOptions: u32, samDesired: u32, phkResult: *HKEY) callconv(.winapi) u32;
    extern "advapi32" fn RegCreateKeyExW(hKey: HKEY, lpSubKey: [*:0]const u16, Reserved: u32, lpClass: ?[*:0]const u16, dwOptions: u32, samDesired: u32, lpSecurityAttributes: ?*anyopaque, phkResult: *HKEY, lpdwDisposition: ?*u32) callconv(.winapi) u32;
    extern "advapi32" fn RegQueryValueExW(hKey: HKEY, lpValueName: [*:0]const u16, lpReserved: ?*u32, lpType: ?*u32, lpData: ?[*]u8, lpcbData: ?*u32) callconv(.winapi) u32;
    extern "advapi32" fn RegSetValueExW(hKey: HKEY, lpValueName: [*:0]const u16, Reserved: u32, dwType: u32, lpData: [*]const u8, cbData: u32) callconv(.winapi) u32;
    extern "advapi32" fn RegCloseKey(hKey: HKEY) callconv(.winapi) u32;
    extern "advapi32" fn RegDeleteTreeW(hKey: HKEY, lpSubKey: ?[*:0]const u16) callconv(.winapi) u32;
    extern "kernel32" fn ExpandEnvironmentStringsW(lpSrc: [*:0]const u16, lpDst: ?[*]u16, nSize: u32) callconv(.winapi) u32;
    extern "user32" fn SendMessageTimeoutW(hWnd: ?*anyopaque, Msg: u32, wParam: usize, lParam: usize, fuFlags: u32, uTimeout: u32, lpdwResult: ?*usize) callconv(.winapi) isize;

    const RegValue = struct {
        value: []const u8,
        reg_type: u32,
    };

    fn readPathValue(arena: std.mem.Allocator, root_hkey: usize, subkey: []const u8, value_name: []const u8) !?RegValue {
        const subkey_w = try std.unicode.utf8ToUtf16LeAllocZ(arena, subkey);
        const name_w = try std.unicode.utf8ToUtf16LeAllocZ(arena, value_name);
        var key: HKEY = null;
        const open_rc = RegOpenKeyExW(@ptrFromInt(root_hkey), subkey_w.ptr, 0, KEY_READ, &key);
        if (open_rc == ERROR_FILE_NOT_FOUND) return null;
        if (open_rc != ERROR_SUCCESS) return error.RegistryReadFailed;
        defer _ = RegCloseKey(key);

        var reg_type: u32 = 0;
        var byte_len: u32 = 0;
        const probe_rc = RegQueryValueExW(key, name_w.ptr, null, &reg_type, null, &byte_len);
        if (probe_rc == ERROR_FILE_NOT_FOUND) return null;
        if (probe_rc != ERROR_SUCCESS) return error.RegistryReadFailed;
        if (reg_type != REG_SZ and reg_type != REG_EXPAND_SZ) return error.RegistryReadFailed;
        if (byte_len > max_reg_bytes) return error.RegistryReadFailed;
        if (byte_len == 0) return .{ .value = "", .reg_type = reg_type };

        var attempts: usize = 0;
        while (attempts < 4) : (attempts += 1) {
            if (byte_len > max_reg_bytes) return error.RegistryReadFailed;
            const unit_count = (byte_len + 1) / 2;
            const units = try arena.alloc(u16, unit_count + 1);
            var actual_bytes: u32 = @intCast(units.len * 2);
            reg_type = 0;
            const read_rc = RegQueryValueExW(key, name_w.ptr, null, &reg_type, @ptrCast(units.ptr), &actual_bytes);
            if (read_rc == ERROR_MORE_DATA) {
                byte_len = actual_bytes;
                continue;
            }
            if (read_rc != ERROR_SUCCESS) return error.RegistryReadFailed;
            if (reg_type != REG_SZ and reg_type != REG_EXPAND_SZ) return error.RegistryReadFailed;
            if (actual_bytes > max_reg_bytes) return error.RegistryReadFailed;
            var used_units = actual_bytes / 2;
            while (used_units > 0 and units[used_units - 1] == 0) : (used_units -= 1) {}
            const utf8 = try std.unicode.utf16LeToUtf8Alloc(arena, units[0..used_units]);
            return .{ .value = utf8, .reg_type = reg_type };
        }
        return error.RegistryReadFailed;
    }

    fn writePathValue(arena: std.mem.Allocator, root_hkey: usize, subkey: []const u8, value_name: []const u8, value: []const u8, reg_type: u32, broadcast: bool) !void {
        const subkey_w = try std.unicode.utf8ToUtf16LeAllocZ(arena, subkey);
        const name_w = try std.unicode.utf8ToUtf16LeAllocZ(arena, value_name);
        var key: HKEY = null;
        const create_rc = RegCreateKeyExW(@ptrFromInt(root_hkey), subkey_w.ptr, 0, null, 0, KEY_SET_VALUE, null, &key, null);
        if (create_rc != ERROR_SUCCESS) return error.RegistryWriteFailed;
        defer _ = RegCloseKey(key);

        const value_w = try std.unicode.utf8ToUtf16LeAllocZ(arena, value);
        const byte_len: u32 = @intCast((value_w.len + 1) * 2);
        const set_rc = RegSetValueExW(key, name_w.ptr, 0, reg_type, @ptrCast(value_w.ptr), byte_len);
        if (set_rc != ERROR_SUCCESS) return error.RegistryWriteFailed;

        if (broadcast) {
            const env_w = std.unicode.utf8ToUtf16LeStringLiteral("Environment");
            var result: usize = 0;
            _ = SendMessageTimeoutW(@ptrFromInt(0xffff), WM_SETTINGCHANGE, 0, @intFromPtr(env_w), SMTO_ABORTIFHUNG, 5000, &result);
        }
    }

    fn deleteTree(arena: std.mem.Allocator, root_hkey: usize, subkey: []const u8) void {
        const subkey_w = std.unicode.utf8ToUtf16LeAllocZ(arena, subkey) catch return;
        _ = RegDeleteTreeW(@ptrFromInt(root_hkey), subkey_w.ptr);
    }

    fn expandEnv(_: ?*anyopaque, arena: std.mem.Allocator, raw: []const u8) error{OutOfMemory}![]const u8 {
        const raw_w = std.unicode.utf8ToUtf16LeAllocZ(arena, raw) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return raw,
        };
        const needed = ExpandEnvironmentStringsW(raw_w.ptr, null, 0);
        if (needed == 0) return raw;
        const out_w = try arena.alloc(u16, needed);
        const written = ExpandEnvironmentStringsW(raw_w.ptr, out_w.ptr, needed);
        if (written == 0 or written > needed) return raw;
        const slice = if (written > 0 and out_w[written - 1] == 0) out_w[0 .. written - 1] else out_w[0..written];
        return std.unicode.utf16LeToUtf8Alloc(arena, slice) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return raw,
        };
    }
} else struct {
    const REG_SZ: u32 = 1;
    const REG_EXPAND_SZ: u32 = 2;
    const RegValue = struct { value: []const u8, reg_type: u32 };
    fn readPathValue(_: std.mem.Allocator, _: usize, _: []const u8, _: []const u8) !?RegValue {
        return null;
    }
    fn writePathValue(_: std.mem.Allocator, _: usize, _: []const u8, _: []const u8, _: []const u8, _: u32, _: bool) !void {}
    fn expandEnv(_: ?*anyopaque, _: std.mem.Allocator, raw: []const u8) error{OutOfMemory}![]const u8 {
        return raw;
    }
};

const testing = std.testing;

const AliasFixture = struct {
    tmp: testing.TmpDir,
    root_buf: [std.fs.max_path_bytes]u8 = undefined,
    root: []const u8 = "",
    home: []const u8 = "",
    prefix: []const u8 = "",
    executable: []const u8 = "",
    link_dir: []const u8 = "",
    state_root: []const u8 = "",
    metacode_data: []const u8 = "",

    fn init(self: *AliasFixture, arena: std.mem.Allocator) !void {
        self.tmp = testing.tmpDir(.{});
        const io = testing.io;
        const len = try self.tmp.dir.realPath(io, &self.root_buf);
        self.root = self.root_buf[0..len];
        self.home = try std.fs.path.join(arena, &.{ self.root, "home" });
        self.prefix = try std.fs.path.join(arena, &.{ self.home, ".local", "opt", "metacodes" });
        self.executable = try std.fs.path.join(arena, &.{ self.prefix, "bin", "metacodes" });
        self.link_dir = try std.fs.path.join(arena, &.{ self.home, ".local", "bin" });
        self.state_root = try std.fs.path.join(arena, &.{ self.home, ".metacodes" });
        self.metacode_data = try std.fs.path.join(arena, &.{ self.home, ".metacode" });
        const cwd = std.Io.Dir.cwd();
        try cwd.createDirPath(io, std.fs.path.dirname(self.executable).?);
        try cwd.createDirPath(io, self.link_dir);
        try cwd.createDirPath(io, self.state_root);
        try cwd.writeFile(io, .{ .sub_path = self.executable, .data = "#!/bin/sh\necho ok\n" });
        if (!is_windows) {
            _ = pfs.chmod((try arena.dupeZ(u8, self.executable)).ptr, 0o755);
            const sibling = try std.fs.path.join(arena, &.{ self.link_dir, "metacodes" });
            const body = try launcher.launcherBody(arena, self.executable);
            try cwd.writeFile(io, .{ .sub_path = sibling, .data = body });
            _ = pfs.chmod((try arena.dupeZ(u8, sibling)).ptr, 0o755);
        }
    }

    fn deinit(self: *AliasFixture) void {
        self.tmp.cleanup();
    }

    fn writeOldProgram(self: *const AliasFixture, arena: std.mem.Allocator, dir: []const u8, version: []const u8, padding_len: usize) ![]const u8 {
        const io = testing.io;
        const cwd = std.Io.Dir.cwd();
        try cwd.createDirPath(io, dir);
        try cwd.createDirPath(io, self.metacode_data);
        const record = try std.json.Stringify.valueAlloc(arena, .{
            .source = "website-install-script",
            .install_dir = dir,
            .installed_version = version,
        }, .{});
        try cwd.writeFile(io, .{
            .sub_path = try std.fs.path.join(arena, &.{ self.metacode_data, "install.json" }),
            .data = record,
        });
        const bin_path = try std.fs.path.join(arena, &.{ dir, if (is_windows) "metacode.exe" else "metacode" });
        const marker = try std.fmt.allocPrint(arena, "\"format\":\"metacode-distribution-identity-v1\",\"product_version\":\"{s}\"", .{version});
        const buf = try arena.alloc(u8, padding_len + marker.len + 16);
        @memset(buf, 'X');
        @memcpy(buf[padding_len .. padding_len + marker.len], marker);
        try cwd.writeFile(io, .{ .sub_path = bin_path, .data = buf });
        if (!is_windows) _ = pfs.chmod((try arena.dupeZ(u8, bin_path)).ptr, 0o755);
        return bin_path;
    }
};

fn alwaysSignedIn(_: std.mem.Allocator, _: []const u8) bool {
    return true;
}

fn neverSignedIn(_: std.mem.Allocator, _: []const u8) bool {
    return false;
}

fn failWrite(_: std.mem.Allocator, _: std.Io, _: []const u8, _: []const u8, _: bool) anyerror!void {
    return error.AccessDenied;
}

test "metacode_alias: proveOldProgram matches across chunk borders and rejects bad proof" {
    if (is_windows) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fx: AliasFixture = .{ .tmp = undefined };
    try fx.init(arena);
    defer fx.deinit();

    const old_bin = try fx.writeOldProgram(arena, fx.link_dir, "0.2.33", 65_520);
    const proven = try proveOldProgram(arena, testing.io, old_bin, fx.link_dir, fx.home, fx.metacode_data);
    try testing.expectEqualStrings("0.2.33", proven.?);

    const old_z = try arena.dupeZ(u8, old_bin);
    try testing.expect(try fileContainsBytesChunked(testing.io, old_z.ptr, "\"format\":\"metacode-distribution-identity-v1\",\"product_version\":\"0.2.33\"", 128));

    const io = testing.io;
    const cwd = std.Io.Dir.cwd();
    const record_path = try std.fs.path.join(arena, &.{ fx.metacode_data, "install.json" });
    try cwd.writeFile(io, .{ .sub_path = record_path, .data = try std.json.Stringify.valueAlloc(arena, .{ .source = "homebrew", .install_dir = fx.link_dir, .installed_version = "0.2.33" }, .{}) });
    try testing.expectEqual(@as(?[]const u8, null), try proveOldProgram(arena, testing.io, old_bin, fx.link_dir, fx.home, fx.metacode_data));

    try cwd.writeFile(io, .{ .sub_path = record_path, .data = try std.json.Stringify.valueAlloc(arena, .{ .source = "website-install-script", .install_dir = fx.home, .installed_version = "0.2.33" }, .{}) });
    try testing.expectEqual(@as(?[]const u8, null), try proveOldProgram(arena, testing.io, old_bin, fx.link_dir, fx.home, fx.metacode_data));

    try cwd.writeFile(io, .{ .sub_path = record_path, .data = try std.json.Stringify.valueAlloc(arena, .{ .source = "website-install-script", .install_dir = fx.link_dir, .installed_version = "0.2.31" }, .{}) });
    try testing.expectEqual(@as(?[]const u8, null), try proveOldProgram(arena, testing.io, old_bin, fx.link_dir, fx.home, fx.metacode_data));

    try cwd.writeFile(io, .{ .sub_path = record_path, .data = try std.json.Stringify.valueAlloc(arena, .{ .source = "website-install-script", .install_dir = fx.link_dir, .installed_version = "0.2.33" }, .{}) });
    const real_copy = try std.fs.path.join(arena, &.{ fx.root, "real-old" });
    try cwd.rename(old_bin, cwd, real_copy, testing.io);
    try cwd.symLink(testing.io, real_copy, old_bin, .{});
    try testing.expectEqual(@as(?[]const u8, null), try proveOldProgram(arena, testing.io, old_bin, fx.link_dir, fx.home, fx.metacode_data));
}

test "metacode_alias: POSIX free slot, rerun, foreign file, symlink, and earlier PATH shadowing" {
    if (is_windows) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cwd = std.Io.Dir.cwd();

    var fx: AliasFixture = .{ .tmp = undefined };
    try fx.init(arena);
    defer fx.deinit();

    const alias_path = try std.fs.path.join(arena, &.{ fx.link_dir, "metacode" });
    var log: std.Io.Writer.Allocating = .init(arena);
    apply(arena, testing.io, .{
        .prefix = fx.prefix,
        .executable = fx.executable,
        .state_root = fx.state_root,
        .link_dir = fx.link_dir,
        .home = fx.home,
        .metacode_data_dir = fx.metacode_data,
        .path_env = fx.link_dir,
        .has_sign_in = alwaysSignedIn,
    }, &log.writer);
    const written = try cwd.readFileAlloc(testing.io, alias_path, arena, .limited(64 << 10));
    try testing.expectEqualStrings(fx.executable, (try launcher.launcherTarget(arena, written)).?);

    try cwd.writeFile(testing.io, .{ .sub_path = alias_path, .data = "foreign-tool" });
    log.clearRetainingCapacity();
    apply(arena, testing.io, .{
        .prefix = fx.prefix,
        .executable = fx.executable,
        .state_root = fx.state_root,
        .link_dir = fx.link_dir,
        .home = fx.home,
        .metacode_data_dir = fx.metacode_data,
        .path_env = fx.link_dir,
        .has_sign_in = alwaysSignedIn,
    }, &log.writer);
    try testing.expectEqualStrings("foreign-tool", try cwd.readFileAlloc(testing.io, alias_path, arena, .limited(64 << 10)));
    try testing.expect(std.mem.indexOf(u8, log.written(), "warning: ") != null);

    try cwd.deleteFile(testing.io, alias_path);
    try cwd.symLink(testing.io, fx.executable, alias_path, .{});
    log.clearRetainingCapacity();
    apply(arena, testing.io, .{
        .prefix = fx.prefix,
        .executable = fx.executable,
        .state_root = fx.state_root,
        .link_dir = fx.link_dir,
        .home = fx.home,
        .metacode_data_dir = fx.metacode_data,
        .path_env = fx.link_dir,
        .has_sign_in = alwaysSignedIn,
    }, &log.writer);
    try testing.expect(pfs.isSymlink((try arena.dupeZ(u8, alias_path)).ptr));
    try testing.expect(std.mem.indexOf(u8, log.written(), "warning: ") != null);

    try cwd.deleteFile(testing.io, alias_path);
    const earlier_dir = try std.fs.path.join(arena, &.{ fx.root, "earlier" });
    const earlier_old = try fx.writeOldProgram(arena, earlier_dir, "0.2.33", 64);
    const path_env = try std.fmt.allocPrint(arena, "{s}:{s}", .{ earlier_dir, fx.link_dir });
    log.clearRetainingCapacity();
    apply(arena, testing.io, .{
        .prefix = fx.prefix,
        .executable = fx.executable,
        .state_root = fx.state_root,
        .link_dir = fx.link_dir,
        .home = fx.home,
        .metacode_data_dir = fx.metacode_data,
        .path_env = path_env,
        .has_sign_in = alwaysSignedIn,
    }, &log.writer);
    try cwd.access(testing.io, earlier_old, .{});
    try testing.expect(std.mem.indexOf(u8, log.written(), "warning: ") != null);
    try testing.expect(std.mem.indexOf(u8, log.written(), earlier_old) != null);
    try testing.expect(std.mem.indexOf(u8, log.written(), "still starts") != null);
}

test "metacode_alias: POSIX takeover, duplicate dedup, versioned backup, rollback, interrupted write rerun, and sign-in notice" {
    if (is_windows) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cwd = std.Io.Dir.cwd();

    var fx: AliasFixture = .{ .tmp = undefined };
    try fx.init(arena);
    defer fx.deinit();

    const old_bin = try fx.writeOldProgram(arena, fx.link_dir, "0.2.33", 128);
    const legacy_path = try std.fs.path.join(arena, &.{ fx.link_dir, "metacode-legacy" });
    const old_bytes = try cwd.readFileAlloc(testing.io, old_bin, arena, .limited(64 << 10));

    var fail_log: std.Io.Writer.Allocating = .init(arena);
    apply(arena, testing.io, .{
        .prefix = fx.prefix,
        .executable = fx.executable,
        .state_root = fx.state_root,
        .link_dir = fx.link_dir,
        .home = fx.home,
        .metacode_data_dir = fx.metacode_data,
        .path_env = fx.link_dir,
        .has_sign_in = neverSignedIn,
        .write_alias_override = failWrite,
    }, &fail_log.writer);
    try testing.expectEqualStrings(old_bytes, try cwd.readFileAlloc(testing.io, old_bin, arena, .limited(64 << 10)));
    try testing.expectError(error.FileNotFound, cwd.access(testing.io, legacy_path, .{}));
    try testing.expect(std.mem.indexOf(u8, fail_log.written(), "warning: ") != null);

    var log_unsigned: std.Io.Writer.Allocating = .init(arena);
    apply(arena, testing.io, .{
        .prefix = fx.prefix,
        .executable = fx.executable,
        .state_root = fx.state_root,
        .link_dir = fx.link_dir,
        .home = fx.home,
        .metacode_data_dir = fx.metacode_data,
        .path_env = fx.link_dir,
        .has_sign_in = neverSignedIn,
    }, &log_unsigned.writer);
    try testing.expectEqualStrings(old_bytes, try cwd.readFileAlloc(testing.io, legacy_path, arena, .limited(64 << 10)));
    const installed_alias = try cwd.readFileAlloc(testing.io, old_bin, arena, .limited(64 << 10));
    try testing.expectEqualStrings(fx.executable, (try launcher.launcherTarget(arena, installed_alias)).?);
    try testing.expect(std.mem.indexOf(u8, log_unsigned.written(), "warning: ") != null);
    try testing.expect(std.mem.indexOf(u8, log_unsigned.written(), "metacode-legacy") != null);
    try testing.expect(std.mem.indexOf(u8, log_unsigned.written(), "sign in") != null);

    try cwd.writeFile(testing.io, .{ .sub_path = old_bin, .data = old_bytes });
    var log_same: std.Io.Writer.Allocating = .init(arena);
    apply(arena, testing.io, .{
        .prefix = fx.prefix,
        .executable = fx.executable,
        .state_root = fx.state_root,
        .link_dir = fx.link_dir,
        .home = fx.home,
        .metacode_data_dir = fx.metacode_data,
        .path_env = fx.link_dir,
        .has_sign_in = alwaysSignedIn,
    }, &log_same.writer);
    const versioned_path = try std.fs.path.join(arena, &.{ fx.link_dir, "metacode-legacy-0.2.33" });
    try testing.expectError(error.FileNotFound, cwd.access(testing.io, versioned_path, .{}));
    try testing.expect(std.mem.indexOf(u8, log_same.written(), "sign in") == null);

    const new_old_bin = try fx.writeOldProgram(arena, fx.link_dir, "0.2.34", 128);
    var log_diff: std.Io.Writer.Allocating = .init(arena);
    apply(arena, testing.io, .{
        .prefix = fx.prefix,
        .executable = fx.executable,
        .state_root = fx.state_root,
        .link_dir = fx.link_dir,
        .home = fx.home,
        .metacode_data_dir = fx.metacode_data,
        .path_env = fx.link_dir,
        .has_sign_in = alwaysSignedIn,
    }, &log_diff.writer);
    const versioned_34 = try std.fs.path.join(arena, &.{ fx.link_dir, "metacode-legacy-0.2.34" });
    try cwd.access(testing.io, versioned_34, .{});
    const after_diff = try cwd.readFileAlloc(testing.io, new_old_bin, arena, .limited(64 << 10));
    try testing.expectEqualStrings(fx.executable, (try launcher.launcherTarget(arena, after_diff)).?);

    try cwd.deleteFile(testing.io, new_old_bin);
    var log_resume: std.Io.Writer.Allocating = .init(arena);
    apply(arena, testing.io, .{
        .prefix = fx.prefix,
        .executable = fx.executable,
        .state_root = fx.state_root,
        .link_dir = fx.link_dir,
        .home = fx.home,
        .metacode_data_dir = fx.metacode_data,
        .path_env = fx.link_dir,
        .has_sign_in = alwaysSignedIn,
    }, &log_resume.writer);
    const resumed = try cwd.readFileAlloc(testing.io, new_old_bin, arena, .limited(64 << 10));
    try testing.expectEqualStrings(fx.executable, (try launcher.launcherTarget(arena, resumed)).?);
    try cwd.access(testing.io, legacy_path, .{});
}

test "metacode_alias: POSIX removeAndRestorePosix restores proven legacy and leaves unbacked legacy" {
    if (is_windows) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cwd = std.Io.Dir.cwd();

    var fx: AliasFixture = .{ .tmp = undefined };
    try fx.init(arena);
    defer fx.deinit();

    const old_bin = try fx.writeOldProgram(arena, fx.link_dir, "0.2.33", 64);
    const old_bytes = try cwd.readFileAlloc(testing.io, old_bin, arena, .limited(64 << 10));
    const legacy_path = try std.fs.path.join(arena, &.{ fx.link_dir, "metacode-legacy" });
    var log: std.Io.Writer.Allocating = .init(arena);
    apply(arena, testing.io, .{
        .prefix = fx.prefix,
        .executable = fx.executable,
        .state_root = fx.state_root,
        .link_dir = fx.link_dir,
        .home = fx.home,
        .metacode_data_dir = fx.metacode_data,
        .path_env = fx.link_dir,
        .has_sign_in = alwaysSignedIn,
    }, &log.writer);

    log.clearRetainingCapacity();
    removeAndRestorePosix(arena, testing.io, .{
        .prefix = fx.prefix,
        .executable = fx.executable,
        .launcher = try std.fs.path.join(arena, &.{ fx.link_dir, "metacodes" }),
        .home = fx.home,
        .metacode_data_dir = fx.metacode_data,
    }, &log.writer);
    try testing.expectEqualStrings(old_bytes, try cwd.readFileAlloc(testing.io, old_bin, arena, .limited(64 << 10)));
    try testing.expectError(error.FileNotFound, cwd.access(testing.io, legacy_path, .{}));

    apply(arena, testing.io, .{
        .prefix = fx.prefix,
        .executable = fx.executable,
        .state_root = fx.state_root,
        .link_dir = fx.link_dir,
        .home = fx.home,
        .metacode_data_dir = fx.metacode_data,
        .path_env = fx.link_dir,
        .has_sign_in = alwaysSignedIn,
    }, &log.writer);
    try cwd.deleteFile(testing.io, try std.fs.path.join(arena, &.{ fx.metacode_data, "install.json" }));
    try cwd.deleteFile(testing.io, old_bin);

    log.clearRetainingCapacity();
    removeAndRestorePosix(arena, testing.io, .{
        .prefix = fx.prefix,
        .executable = fx.executable,
        .launcher = try std.fs.path.join(arena, &.{ fx.link_dir, "metacodes" }),
        .home = fx.home,
        .metacode_data_dir = fx.metacode_data,
    }, &log.writer);
    try testing.expectError(error.FileNotFound, cwd.access(testing.io, old_bin, .{}));
    try cwd.access(testing.io, legacy_path, .{});
    try testing.expect(std.mem.indexOf(u8, log.written(), legacy_path) != null);
}

test "metacode_alias: planWindowsPathReorder preserves unexpanded vars, handles machine PATH, and moves bin before old dir" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const expand = struct {
        fn call(_: ?*anyopaque, a: std.mem.Allocator, raw: []const u8) error{OutOfMemory}![]const u8 {
            var out: std.ArrayList(u8) = .empty;
            var i: usize = 0;
            while (i < raw.len) {
                if (std.mem.startsWith(u8, raw[i..], "%LOCALAPPDATA%")) {
                    try out.appendSlice(a, "C:\\Users\\Dev\\AppData\\Local");
                    i += "%LOCALAPPDATA%".len;
                } else if (std.mem.startsWith(u8, raw[i..], "%USERPROFILE%")) {
                    try out.appendSlice(a, "C:\\Users\\Dev");
                    i += "%USERPROFILE%".len;
                } else {
                    try out.append(a, raw[i]);
                    i += 1;
                }
            }
            return out.items;
        }
    }.call;

    const old_dir = "C:\\Users\\Dev\\AppData\\Local\\metacode";
    const our_bin = "C:\\Users\\Dev\\AppData\\Local\\Programs\\metacodes\\bin";

    const moved = try planWindowsPathReorder(
        arena,
        "C:\\Windows\\System32",
        "%USERPROFILE%\\bin;%LOCALAPPDATA%\\metacode;D:\\tools;%LOCALAPPDATA%\\Programs\\metacodes\\bin",
        old_dir,
        our_bin,
        false,
        null,
        expand,
    );
    try testing.expect(!moved.rewrite.inserted);
    try testing.expectEqualStrings(
        "%USERPROFILE%\\bin;%LOCALAPPDATA%\\Programs\\metacodes\\bin;%LOCALAPPDATA%\\metacode;D:\\tools",
        moved.rewrite.new_value,
    );

    const inserted = try planWindowsPathReorder(
        arena,
        "C:\\Windows\\System32",
        "%USERPROFILE%\\bin;%LOCALAPPDATA%\\metacode",
        old_dir,
        our_bin,
        true,
        null,
        expand,
    );
    try testing.expect(inserted.rewrite.inserted);
    try testing.expectEqualStrings(
        "%USERPROFILE%\\bin;C:\\Users\\Dev\\AppData\\Local\\Programs\\metacodes\\bin;%LOCALAPPDATA%\\metacode",
        inserted.rewrite.new_value,
    );

    const untouched_nopath = try planWindowsPathReorder(
        arena,
        "C:\\Windows\\System32",
        "%USERPROFILE%\\bin;%LOCALAPPDATA%\\metacode",
        old_dir,
        our_bin,
        false,
        null,
        expand,
    );
    try testing.expectEqual(WindowsPathPlan.our_bin_not_on_path, untouched_nopath);

    const machine_blocked = try planWindowsPathReorder(
        arena,
        "C:\\Windows;%LOCALAPPDATA%\\metacode",
        "%LOCALAPPDATA%\\metacode;%LOCALAPPDATA%\\Programs\\metacodes\\bin",
        old_dir,
        our_bin,
        true,
        null,
        expand,
    );
    try testing.expectEqual(WindowsPathPlan.old_in_machine_path, machine_blocked);

    const already = try planWindowsPathReorder(
        arena,
        "C:\\Windows",
        "%LOCALAPPDATA%\\Programs\\metacodes\\bin;%LOCALAPPDATA%\\metacode",
        old_dir,
        our_bin,
        false,
        null,
        expand,
    );
    try testing.expectEqual(WindowsPathPlan.already_before, already);
}

test "metacode_alias: Windows injectable registry preserves REG_EXPAND_SZ, writes shims, and cleans up" {
    if (!is_windows) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    const cwd = std.Io.Dir.cwd();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(io, &root_buf)];
    const local_app = try std.fs.path.join(arena, &.{ root, "LocalAppData" });
    const prefix = try std.fs.path.join(arena, &.{ local_app, "Programs", "metacodes" });
    const bin_dir = try std.fs.path.join(arena, &.{ prefix, "bin" });
    const old_dir = try std.fs.path.join(arena, &.{ local_app, "metacode" });
    const state_dir = try std.fs.path.join(arena, &.{ root, "state" });
    const data_dir = try std.fs.path.join(arena, &.{ root, "metacode-data" });
    try cwd.createDirPath(io, bin_dir);
    try cwd.createDirPath(io, old_dir);
    try cwd.createDirPath(io, state_dir);
    try cwd.createDirPath(io, data_dir);

    const exe = try std.fs.path.join(arena, &.{ bin_dir, "metacodes.exe" });
    try cwd.writeFile(io, .{ .sub_path = exe, .data = "exe" });
    const old_exe = try std.fs.path.join(arena, &.{ old_dir, "metacode.exe" });
    try cwd.writeFile(io, .{
        .sub_path = old_exe,
        .data = "MZ...\"format\":\"metacode-distribution-identity-v1\",\"product_version\":\"0.2.33\"...",
    });
    try cwd.writeFile(io, .{
        .sub_path = try std.fs.path.join(arena, &.{ data_dir, "install.json" }),
        .data = try std.json.Stringify.valueAlloc(arena, .{
            .source = "website-install-script",
            .install_dir = old_dir,
            .installed_version = "0.2.33",
        }, .{}),
    });

    var raw_id: [8]u8 = undefined;
    _ = platform.rng.randomBytes(&raw_id);
    const id_hex = std.fmt.bytesToHex(raw_id, .lower);
    const test_root_key = try std.fmt.allocPrint(arena, "Software\\MetaCodesTest\\alias-{s}", .{&id_hex});
    const user_key = try std.fmt.allocPrint(arena, "{s}\\UserEnv", .{test_root_key});
    const machine_key = try std.fmt.allocPrint(arena, "{s}\\MachineEnv", .{test_root_key});
    defer winreg.deleteTree(arena, 0x80000001, test_root_key);

    const initial_user = try std.fmt.allocPrint(arena, "%SystemRoot%\\System32;{s};D:\\keep;{s}", .{ old_dir, bin_dir });
    try winreg.writePathValue(arena, 0x80000001, user_key, "Path", initial_user, winreg.REG_EXPAND_SZ, false);
    try winreg.writePathValue(arena, 0x80000001, machine_key, "Path", "C:\\Windows", winreg.REG_EXPAND_SZ, false);

    const reg_target: RegistryTarget = .{
        .user_hkey = 0x80000001,
        .user_subkey = user_key,
        .machine_hkey = 0x80000001,
        .machine_subkey = machine_key,
        .value_name = "Path",
        .broadcast = false,
    };

    var log: std.Io.Writer.Allocating = .init(arena);
    apply(arena, io, .{
        .prefix = prefix,
        .executable = exe,
        .state_root = state_dir,
        .local_app_data = local_app,
        .metacode_data_dir = data_dir,
        .has_sign_in = neverSignedIn,
        .windows_registry = reg_target,
    }, &log.writer);

    const updated = (try winreg.readPathValue(arena, 0x80000001, user_key, "Path")).?;
    try testing.expectEqual(winreg.REG_EXPAND_SZ, updated.reg_type);
    const expected_path = try std.fmt.allocPrint(arena, "%SystemRoot%\\System32;{s};{s};D:\\keep", .{ bin_dir, old_dir });
    try testing.expectEqualStrings(expected_path, updated.value);
    try testing.expect(std.mem.indexOf(u8, log.written(), "new terminal") != null);
    try testing.expect(std.mem.indexOf(u8, log.written(), "sign in") != null);

    const owned = try ownedWindowsAliases(arena, io, prefix);
    try testing.expectEqual(@as(usize, 2), owned.len);

    var down_log: std.Io.Writer.Allocating = .init(arena);
    cleanupOnDowngrade(arena, io, .{ .prefix = prefix, .executable = exe, .log_prefix = "update" }, &down_log.writer);
    const owned_after = try ownedWindowsAliases(arena, io, prefix);
    try testing.expectEqual(@as(usize, 0), owned_after.len);

    const nopath_initial = try std.fmt.allocPrint(arena, "%SystemRoot%\\System32;{s};D:\\keep", .{old_dir});
    try winreg.writePathValue(arena, 0x80000001, user_key, "Path", nopath_initial, winreg.REG_EXPAND_SZ, false);
    var nopath_log: std.Io.Writer.Allocating = .init(arena);
    apply(arena, io, .{
        .prefix = prefix,
        .executable = exe,
        .state_root = state_dir,
        .local_app_data = local_app,
        .metacode_data_dir = data_dir,
        .no_path = true,
        .ensure_user_path = true,
        .has_sign_in = alwaysSignedIn,
        .windows_registry = reg_target,
    }, &nopath_log.writer);
    const after_nopath = (try winreg.readPathValue(arena, 0x80000001, user_key, "Path")).?;
    try testing.expectEqual(winreg.REG_EXPAND_SZ, after_nopath.reg_type);
    try testing.expectEqualStrings(nopath_initial, after_nopath.value);
    try cwd.access(io, try std.fs.path.join(arena, &.{ bin_dir, "metacode.cmd" }), .{});
    try testing.expectError(error.FileNotFound, cwd.access(io, try std.fs.path.join(arena, &.{ bin_dir, "metacode-legacy.cmd" }), .{}));
    try testing.expect(std.mem.indexOf(u8, nopath_log.written(), "still starts") != null);

    var update_nopath_log: std.Io.Writer.Allocating = .init(arena);
    apply(arena, io, .{
        .prefix = prefix,
        .executable = exe,
        .state_root = state_dir,
        .local_app_data = local_app,
        .metacode_data_dir = data_dir,
        .no_path = false,
        .ensure_user_path = false,
        .has_sign_in = alwaysSignedIn,
        .windows_registry = reg_target,
    }, &update_nopath_log.writer);
    const after_update_nopath = (try winreg.readPathValue(arena, 0x80000001, user_key, "Path")).?;
    try testing.expectEqual(winreg.REG_EXPAND_SZ, after_update_nopath.reg_type);
    try testing.expectEqualStrings(nopath_initial, after_update_nopath.value);
    try testing.expectError(error.FileNotFound, cwd.access(io, try std.fs.path.join(arena, &.{ bin_dir, "metacode-legacy.cmd" }), .{}));

    const nopath_with_bin = try std.fmt.allocPrint(arena, "%SystemRoot%\\System32;{s};D:\\keep;{s}", .{ old_dir, bin_dir });
    try winreg.writePathValue(arena, 0x80000001, user_key, "Path", nopath_with_bin, winreg.REG_EXPAND_SZ, false);
    var nopath_reorder_log: std.Io.Writer.Allocating = .init(arena);
    apply(arena, io, .{
        .prefix = prefix,
        .executable = exe,
        .state_root = state_dir,
        .local_app_data = local_app,
        .metacode_data_dir = data_dir,
        .no_path = true,
        .has_sign_in = alwaysSignedIn,
        .windows_registry = reg_target,
    }, &nopath_reorder_log.writer);
    const after_nopath_reorder = (try winreg.readPathValue(arena, 0x80000001, user_key, "Path")).?;
    try testing.expectEqual(winreg.REG_EXPAND_SZ, after_nopath_reorder.reg_type);
    try testing.expectEqualStrings(nopath_with_bin, after_nopath_reorder.value);
    try testing.expectError(error.FileNotFound, cwd.access(io, try std.fs.path.join(arena, &.{ bin_dir, "metacode-legacy.cmd" }), .{}));
    try testing.expect(std.mem.indexOf(u8, nopath_reorder_log.written(), "still starts") != null);

    const reg_sz_with_pct = try std.fmt.allocPrint(arena, "%SystemRoot%\\System32;{s};D:\\keep;{s}", .{ old_dir, bin_dir });
    try winreg.writePathValue(arena, 0x80000001, user_key, "Path", reg_sz_with_pct, winreg.REG_SZ, false);
    var reg_sz_log: std.Io.Writer.Allocating = .init(arena);
    apply(arena, io, .{
        .prefix = prefix,
        .executable = exe,
        .state_root = state_dir,
        .local_app_data = local_app,
        .metacode_data_dir = data_dir,
        .has_sign_in = alwaysSignedIn,
        .windows_registry = reg_target,
    }, &reg_sz_log.writer);
    const after_reg_sz = (try winreg.readPathValue(arena, 0x80000001, user_key, "Path")).?;
    try testing.expectEqual(winreg.REG_SZ, after_reg_sz.reg_type);
    try testing.expectEqualStrings(expected_path, after_reg_sz.value);

    cwd.deleteFile(io, try std.fs.path.join(arena, &.{ bin_dir, "metacode.cmd" })) catch {};
    cwd.deleteFile(io, try std.fs.path.join(arena, &.{ bin_dir, "metacode-legacy.cmd" })) catch {};
    var already_before_log: std.Io.Writer.Allocating = .init(arena);
    apply(arena, io, .{
        .prefix = prefix,
        .executable = exe,
        .state_root = state_dir,
        .local_app_data = local_app,
        .metacode_data_dir = data_dir,
        .has_sign_in = neverSignedIn,
        .windows_registry = reg_target,
    }, &already_before_log.writer);
    try testing.expect(std.mem.indexOf(u8, already_before_log.written(), "metacode-legacy") != null);
    try testing.expect(std.mem.indexOf(u8, already_before_log.written(), "sign in") != null);
    try cwd.access(io, try std.fs.path.join(arena, &.{ bin_dir, "metacode-legacy.cmd" }), .{});
}

test "metacode_alias: POSIX FIFO safety and relative install_dir rejection" {
    if (is_windows) return error.SkipZigTest;
    const posix_fifo = struct {
        extern "c" fn mkfifo(path: [*:0]const u8, mode: std.c.mode_t) c_int;
    };
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cwd = std.Io.Dir.cwd();

    var fx: AliasFixture = .{ .tmp = undefined };
    try fx.init(arena);
    defer fx.deinit();

    const earlier_dir = try std.fs.path.join(arena, &.{ fx.root, "earlier-fifo" });
    try cwd.createDirPath(testing.io, earlier_dir);
    const earlier_fifo = try std.fs.path.join(arena, &.{ earlier_dir, "metacode" });
    try testing.expectEqual(@as(c_int, 0), posix_fifo.mkfifo((try arena.dupeZ(u8, earlier_fifo)).ptr, 0o755));

    try cwd.createDirPath(testing.io, fx.metacode_data);
    const record_fifo = try std.fs.path.join(arena, &.{ fx.metacode_data, "install.json" });
    try testing.expectEqual(@as(c_int, 0), posix_fifo.mkfifo((try arena.dupeZ(u8, record_fifo)).ptr, 0o600));

    var log: std.Io.Writer.Allocating = .init(arena);
    apply(arena, testing.io, .{
        .prefix = fx.prefix,
        .executable = fx.executable,
        .state_root = fx.state_root,
        .link_dir = fx.link_dir,
        .home = fx.home,
        .metacode_data_dir = fx.metacode_data,
        .path_env = try std.fmt.allocPrint(arena, "{s}:{s}", .{ earlier_dir, fx.link_dir }),
        .has_sign_in = alwaysSignedIn,
    }, &log.writer);
    try testing.expect(std.mem.indexOf(u8, log.written(), "comes before") == null);
    const alias_path = try std.fs.path.join(arena, &.{ fx.link_dir, "metacode" });
    try cwd.access(testing.io, alias_path, .{});

    cwd.deleteFile(testing.io, record_fifo) catch {};
    const rel_record = try std.json.Stringify.valueAlloc(arena, .{
        .source = "website-install-script",
        .install_dir = "relative/bin",
        .installed_version = "0.2.33",
    }, .{});
    try cwd.writeFile(testing.io, .{ .sub_path = record_fifo, .data = rel_record });
    const fake_target = try std.fs.path.join(arena, &.{ fx.link_dir, "fake-old" });
    try cwd.writeFile(testing.io, .{
        .sub_path = fake_target,
        .data = "\"format\":\"metacode-distribution-identity-v1\",\"product_version\":\"0.2.33\"",
    });
    try testing.expect((try proveOldProgram(arena, testing.io, fake_target, "relative/bin", fx.home, fx.metacode_data)) == null);
}

test "metacode_alias: POSIX skips dev, custom prefix, custom link-name, no-alias, and auto-detects on upgrade" {
    if (is_windows) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cwd = std.Io.Dir.cwd();

    var fx: AliasFixture = .{ .tmp = undefined };
    try fx.init(arena);
    defer fx.deinit();

    const alias_path = try std.fs.path.join(arena, &.{ fx.link_dir, "metacode" });
    var log: std.Io.Writer.Allocating = .init(arena);

    apply(arena, testing.io, .{
        .prefix = fx.prefix,
        .executable = fx.executable,
        .state_root = fx.state_root,
        .is_checkout = true,
        .link_dir = fx.link_dir,
        .home = fx.home,
        .metacode_data_dir = fx.metacode_data,
        .path_env = fx.link_dir,
        .has_sign_in = alwaysSignedIn,
    }, &log.writer);
    try testing.expectError(error.FileNotFound, cwd.access(testing.io, alias_path, .{}));

    apply(arena, testing.io, .{
        .prefix = fx.prefix,
        .executable = fx.executable,
        .state_root = fx.state_root,
        .no_alias = true,
        .link_dir = fx.link_dir,
        .home = fx.home,
        .metacode_data_dir = fx.metacode_data,
        .path_env = fx.link_dir,
        .has_sign_in = alwaysSignedIn,
    }, &log.writer);
    try testing.expectError(error.FileNotFound, cwd.access(testing.io, alias_path, .{}));

    apply(arena, testing.io, .{
        .prefix = fx.prefix,
        .executable = fx.executable,
        .state_root = fx.state_root,
        .link_dir = fx.link_dir,
        .link_name = "mc",
        .home = fx.home,
        .metacode_data_dir = fx.metacode_data,
        .path_env = fx.link_dir,
        .has_sign_in = alwaysSignedIn,
    }, &log.writer);
    try testing.expectError(error.FileNotFound, cwd.access(testing.io, alias_path, .{}));

    const custom_prefix = try std.fs.path.join(arena, &.{ fx.root, "custom" });
    apply(arena, testing.io, .{
        .prefix = custom_prefix,
        .executable = fx.executable,
        .state_root = fx.state_root,
        .link_dir = fx.link_dir,
        .home = fx.home,
        .metacode_data_dir = fx.metacode_data,
        .path_env = fx.link_dir,
        .has_sign_in = alwaysSignedIn,
    }, &log.writer);
    try testing.expectError(error.FileNotFound, cwd.access(testing.io, alias_path, .{}));

    apply(arena, testing.io, .{
        .prefix = fx.prefix,
        .executable = fx.executable,
        .state_root = fx.state_root,
        .link_dir = null,
        .home = fx.home,
        .metacode_data_dir = fx.metacode_data,
        .path_env = fx.link_dir,
        .has_sign_in = alwaysSignedIn,
    }, &log.writer);
    const auto_written = try cwd.readFileAlloc(testing.io, alias_path, arena, .limited(64 << 10));
    try testing.expectEqualStrings(fx.executable, (try launcher.launcherTarget(arena, auto_written)).?);

    try cwd.writeFile(testing.io, .{ .sub_path = alias_path, .data = "foreign" });
    log.clearRetainingCapacity();
    removeAndRestorePosix(arena, testing.io, .{
        .prefix = fx.prefix,
        .executable = fx.executable,
        .launcher = try std.fs.path.join(arena, &.{ fx.link_dir, "metacodes" }),
        .home = fx.home,
        .metacode_data_dir = fx.metacode_data,
    }, &log.writer);
    try testing.expectEqualStrings("foreign", try cwd.readFileAlloc(testing.io, alias_path, arena, .limited(64 << 10)));
}
