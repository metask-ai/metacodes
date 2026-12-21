const std = @import("std");
const pfs = @import("platform").fs;
const ppaths = @import("platform").paths;
const session_autotitle = @import("../core/session_autotitle.zig");

pub const CONFIG_KEY = "lean_kernel";
pub const env_auto_download = "METACODES_LEAN_KERNEL_AUTO_DOWNLOAD";
const max_config_bytes: usize = 1 << 20;

pub const Config = struct {
    auto_download: bool = true,
};

pub const Source = enum {
    default,
    file,
    env,
    file_and_env,
};

pub const Resolved = struct {
    auto_download: bool,
    source: Source,
};

pub const FileError = error{
    OutOfMemory,
    ConfigUnreadable,
    ConfigNotJson,
    InvalidLeanKernelSection,
};

pub const EnvError = error{
    InvalidAutoDownloadEnv,
};

pub fn parseJson(arena: std.mem.Allocator, bytes: []const u8) FileError!Config {
    return (try parseJsonWithPresence(arena, bytes)).config;
}

const ParsedFile = struct {
    config: Config,
    has_auto_download: bool,
};

fn parseJsonWithPresence(arena: std.mem.Allocator, bytes: []const u8) FileError!ParsedFile {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.ConfigNotJson,
    };
    if (parsed != .object) return error.ConfigNotJson;
    const section = parsed.object.get(CONFIG_KEY) orelse return .{ .config = .{}, .has_auto_download = false };
    switch (section) {
        .null => return .{ .config = .{}, .has_auto_download = false },
        .object => {},
        else => return error.InvalidLeanKernelSection,
    }
    var cfg: Config = .{};
    var has_auto_download = false;
    var it = section.object.iterator();
    while (it.next()) |entry| {
        const key = entry.key_ptr.*;
        const value = entry.value_ptr.*;
        if (std.mem.eql(u8, key, "auto_download")) {
            if (value != .bool) return error.InvalidLeanKernelSection;
            cfg.auto_download = value.bool;
            has_auto_download = true;
        } else {
            return error.InvalidLeanKernelSection;
        }
    }
    return .{ .config = cfg, .has_auto_download = has_auto_download };
}

pub fn loadFromFile(arena: std.mem.Allocator, path: []const u8) FileError!Config {
    return (try loadFileWithPresence(arena, path)).config;
}

fn loadFileWithPresence(arena: std.mem.Allocator, path: []const u8) FileError!ParsedFile {
    const path_z = arena.dupeZ(u8, path) catch return error.OutOfMemory;
    const fd = pfs.open(path_z.ptr, .{ .ACCMODE = .RDONLY }, @as(std.c.mode_t, 0));
    if (fd < 0) {
        if (pfs.lastErrnoIs(.NOENT)) return .{ .config = .{}, .has_auto_download = false };
        return error.ConfigUnreadable;
    }
    defer _ = pfs.close(fd);
    var out: std.ArrayList(u8) = .empty;
    var buf: [16384]u8 = undefined;
    while (true) {
        const n = pfs.read(fd, &buf);
        if (n < 0) return error.ConfigUnreadable;
        if (n == 0) break;
        const count: usize = @intCast(n);
        if (out.items.len + count > max_config_bytes) return error.ConfigUnreadable;
        out.appendSlice(arena, buf[0..count]) catch return error.OutOfMemory;
    }
    return parseJsonWithPresence(arena, out.items);
}

pub fn loadFromHome(arena: std.mem.Allocator, state_root: []const u8) FileError!Config {
    if (state_root.len == 0) return .{};
    const path = std.fs.path.join(arena, &.{ state_root, "config.json" }) catch return error.OutOfMemory;
    return loadFromFile(arena, path);
}

pub fn autoDownloadFromEnv() EnvError!?bool {
    var buf: [64]u8 = undefined;
    return switch (ppaths.envRaw(env_auto_download, &buf)) {
        .unset, .empty => null,
        .too_long => error.InvalidAutoDownloadEnv,
        .value => |raw| session_autotitle.parseEnvBool(raw) orelse error.InvalidAutoDownloadEnv,
    };
}

pub fn resolve(arena: std.mem.Allocator, state_root: []const u8) (FileError || EnvError)!Resolved {
    const file_state: ParsedFile = if (state_root.len == 0)
        .{ .config = .{}, .has_auto_download = false }
    else blk: {
        const path = std.fs.path.join(arena, &.{ state_root, "config.json" }) catch return error.OutOfMemory;
        break :blk try loadFileWithPresence(arena, path);
    };
    const env_override = try autoDownloadFromEnv();
    if (env_override) |val| {
        return .{
            .auto_download = val,
            .source = if (file_state.has_auto_download) .file_and_env else .env,
        };
    }
    return .{
        .auto_download = file_state.config.auto_download,
        .source = if (file_state.has_auto_download) .file else .default,
    };
}

const testing = std.testing;

test "lean_config defaults auto_download to true when absent or null" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try testing.expect((try parseJson(arena, "{}")).auto_download);
    try testing.expect((try parseJson(arena, "{\"model\":\"x\"}")).auto_download);
    try testing.expect((try parseJson(arena, "{\"lean_kernel\":null}")).auto_download);
    try testing.expect((try parseJson(arena, "{\"lean_kernel\":{}}")).auto_download);
    try testing.expect((try parseJson(arena, "{\"lean_kernel\":{\"auto_download\":true}}")).auto_download);
    try testing.expect(!(try parseJson(arena, "{\"lean_kernel\":{\"auto_download\":false}}")).auto_download);
}

test "lean_config rejects invalid values, unknown keys, and non-object sections" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try testing.expectError(error.ConfigNotJson, parseJson(arena, "not json"));
    try testing.expectError(error.ConfigNotJson, parseJson(arena, "[]"));
    try testing.expectError(error.InvalidLeanKernelSection, parseJson(arena, "{\"lean_kernel\":true}"));
    try testing.expectError(error.InvalidLeanKernelSection, parseJson(arena, "{\"lean_kernel\":false}"));
    try testing.expectError(error.InvalidLeanKernelSection, parseJson(arena, "{\"lean_kernel\":\"off\"}"));
    try testing.expectError(error.InvalidLeanKernelSection, parseJson(arena, "{\"lean_kernel\":{\"auto_download\":\"false\"}}"));
    try testing.expectError(error.InvalidLeanKernelSection, parseJson(arena, "{\"lean_kernel\":{\"auto_download\":0}}"));
    try testing.expectError(error.InvalidLeanKernelSection, parseJson(arena, "{\"lean_kernel\":{\"auto_download\":null}}"));
    try testing.expectError(error.InvalidLeanKernelSection, parseJson(arena, "{\"lean_kernel\":{\"unknown_key\":true}}"));
    try testing.expectError(error.InvalidLeanKernelSection, parseJson(arena, "{\"lean_kernel\":{\"auto_download\":false,\"extra\":1}}"));
}

test "lean_config resolve handles file, env override, and invalid env" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];

    defer ppaths.setEnvUtf8(env_auto_download, null) catch {};
    try ppaths.setEnvUtf8(env_auto_download, null);

    const def = try resolve(arena, root);
    try testing.expect(def.auto_download);
    try testing.expectEqual(Source.default, def.source);

    try tmp.dir.writeFile(testing.io, .{ .sub_path = "config.json", .data = "{\"lean_kernel\":{\"auto_download\":false}}" });
    const from_file = try resolve(arena, root);
    try testing.expect(!from_file.auto_download);
    try testing.expectEqual(Source.file, from_file.source);

    try ppaths.setEnvUtf8(env_auto_download, "1");
    const env_win = try resolve(arena, root);
    try testing.expect(env_win.auto_download);
    try testing.expectEqual(Source.file_and_env, env_win.source);

    try ppaths.setEnvUtf8(env_auto_download, "maybe");
    try testing.expectError(error.InvalidAutoDownloadEnv, resolve(arena, root));

    try ppaths.setEnvUtf8(env_auto_download, null);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "config.json", .data = "{\"lean_kernel\":{\"bogus\":1}}" });
    try testing.expectError(error.InvalidLeanKernelSection, resolve(arena, root));
}
