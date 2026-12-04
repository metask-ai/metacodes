const std = @import("std");
const pfs = @import("platform").fs;
const loader = @import("loader.zig");
const settings = @import("settings.zig");
const sandbox = @import("../sandbox/config.zig");

pub const Loaded = struct {
    allocator: std.mem.Allocator,
    merged: settings.MergedSettings,
    additional_dirs: []const []const u8,
    sandbox_settings: ?sandbox.SandboxSettings,
    sandbox_source: ?[]u8,
    diagnostics: loader.Diagnostics,
    fingerprint: [32]u8 = [_]u8{0} ** 32,

    pub fn takeMerged(self: *Loaded) settings.MergedSettings {
        const merged = self.merged;
        self.merged = .{ .allocator = self.allocator, .layers = &.{} };
        return merged;
    }

    pub fn takeDirectories(self: *Loaded) []const []const u8 {
        const dirs = self.additional_dirs;
        self.additional_dirs = &.{};
        return dirs;
    }

    pub fn takeSandbox(self: *Loaded) ?sandbox.SandboxSettings {
        const config = self.sandbox_settings;
        self.sandbox_settings = null;
        return config;
    }

    pub fn deinit(self: *Loaded) void {
        self.merged.deinit();
        for (self.additional_dirs) |dir| self.allocator.free(dir);
        self.allocator.free(self.additional_dirs);
        if (self.sandbox_settings) |*config| config.deinit();
        if (self.sandbox_source) |path| self.allocator.free(path);
        self.diagnostics.deinit();
    }
};

pub fn load(allocator: std.mem.Allocator, input: loader.Paths, cwd: []const u8) !Loaded {
    var diagnostics = loader.Diagnostics.init(allocator);
    errdefer diagnostics.deinit();
    var paths = input;
    paths.home = input.home orelse @import("platform").paths.homeDir();
    paths.diagnostics = &diagnostics;
    var merged = try loader.load(allocator, paths);
    errdefer merged.deinit();
    const raw_dirs = try merged.collectAdditionalDirs(allocator);
    defer allocator.free(raw_dirs);
    const dirs = settings.resolveAdditionalDirs(allocator, raw_dirs, cwd, paths.home orelse "") catch |err| dirs: {
        if (err == error.OutOfMemory) return err;
        try diagnostics.add(paths.project_root orelse cwd, "additionalDirectories", @errorName(err));
        break :dirs try allocator.alloc([]const u8, 0);
    };
    errdefer {
        for (dirs) |dir| allocator.free(dir);
        allocator.free(dirs);
    }
    const project_file = if (paths.project_root) |dir| try std.fmt.allocPrint(allocator, "{s}/.claude/settings.json", .{dir}) else null;
    defer if (project_file) |path| allocator.free(path);
    const home_file = if (paths.home) |dir| try std.fmt.allocPrint(allocator, "{s}/.claude/settings.json", .{dir}) else null;
    defer if (home_file) |path| allocator.free(path);
    var result: Loaded = .{
        .allocator = allocator,
        .merged = merged,
        .additional_dirs = dirs,
        .sandbox_settings = null,
        .sandbox_source = null,
        .diagnostics = diagnostics,
    };
    for ([_]?[]const u8{ paths.cli, project_file, home_file }) |maybe_path| {
        const path = maybe_path orelse continue;
        const content = readFile(allocator, path) catch |err| {
            if (err == error.OutOfMemory) return err;
            continue;
        };
        defer allocator.free(content);
        var parsed = std.json.parseFromSlice(std.json.Value, allocator, content, .{}) catch |err| {
            if (err == error.OutOfMemory) return err;
            continue;
        };
        defer parsed.deinit();
        var config = sandbox.parse(allocator, parsed.value) catch |err| {
            if (err == error.OutOfMemory) return err;
            continue;
        };
        if (!config.enabled) {
            config.deinit();
            continue;
        }
        const source = allocator.dupe(u8, path) catch |err| {
            config.deinit();
            return err;
        };
        result.sandbox_settings = config;
        result.sandbox_source = source;
        break;
    }
    result.fingerprint = snapshotFingerprint(&result);
    return result;
}

fn snapshotFingerprint(loaded: *const Loaded) [32]u8 {
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    hash.update("metacodes-settings-files-v1\x00");
    hashCount(&hash, loaded.merged.layers.len);
    for (loaded.merged.layers) |layer| {
        hashBytes(&hash, @tagName(layer.source));
        inline for (.{ "allow", "ask", "deny" }) |field| {
            hashBytes(&hash, field);
            hashCount(&hash, @field(layer, field).len);
            for (@field(layer, field)) |rule| hashBytes(&hash, rule.raw);
        }
        hash.update(&.{ @intFromBool(layer.disable_auto_mode), @intFromBool(layer.disable_bypass_permissions_mode) });
    }
    hashBytes(&hash, "directories");
    hashCount(&hash, loaded.additional_dirs.len);
    for (loaded.additional_dirs) |dir| hashBytes(&hash, dir);
    hashBytes(&hash, "sandbox");
    hash.update(&.{@intFromBool(loaded.sandbox_settings != null)});
    if (loaded.sandbox_settings) |config| {
        hash.update(&.{ @intFromBool(config.enabled), @intFromBool(config.fail_if_unavailable), @intFromBool(config.allow_unsandboxed_commands), @intFromBool(config.auto_allow_bash_if_sandboxed) });
        inline for (.{ "allow_write", "deny_write", "allow_read", "deny_read", "allowed_domains", "denied_domains", "excluded_commands" }) |field| {
            hashBytes(&hash, field);
            hashCount(&hash, @field(config, field).len);
            for (@field(config, field)) |entry| hashBytes(&hash, entry);
        }
    }
    return hash.finalResult();
}

fn hashBytes(hash: *std.crypto.hash.sha2.Sha256, bytes: []const u8) void {
    hashCount(hash, bytes.len);
    hash.update(bytes);
}

fn hashCount(hash: *std.crypto.hash.sha2.Sha256, count: usize) void {
    var length: [8]u8 = undefined;
    std.mem.writeInt(u64, &length, @intCast(count), .little);
    hash.update(&length);
}

fn readFile(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    const path_z = try allocator.dupeZ(u8, path);
    defer allocator.free(path_z);
    const fd = pfs.open(path_z.ptr, .{ .ACCMODE = .RDONLY }, @as(std.c.mode_t, 0));
    if (fd < 0) return error.FileNotFound;
    defer _ = pfs.close(fd);
    var content: std.ArrayList(u8) = .empty;
    errdefer content.deinit(allocator);
    var buffer: [4096]u8 = undefined;
    while (true) {
        const read = pfs.read(fd, &buffer);
        if (read < 0) return error.ReadFailed;
        if (read == 0) break;
        const count: usize = @intCast(read);
        if (content.items.len + count > 4 * 1024 * 1024) return error.FileTooLarge;
        try content.appendSlice(allocator, buffer[0..count]);
    }
    return content.toOwnedSlice(allocator);
}

test "settings files share permission layers, directories, sandbox precedence and owned transfers" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "project/.claude");
    try tmp.dir.createDirPath(std.testing.io, "home/.claude");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "project/.claude/settings.json", .data =
        \\{"permissions":{"allow":["Read"],"additionalDirectories":["extra"],"disableAutoMode":true},"sandbox":{"enabled":true,"filesystem":{"allowWrite":["one"],"denyRead":["private"]},"network":{"allowedDomains":["service.test"]}}}
    });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "project/.claude/settings.local.json", .data = "{broken" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "home/.claude/settings.json", .data =
        \\{"permissions":{"deny":["Write"]},"sandbox":{"enabled":true,"allowUnsandboxedCommands":false}}
    });
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buf);
    const root = root_buf[0..root_len];
    const project = try std.fs.path.join(allocator, &.{ root, "project" });
    defer allocator.free(project);
    const home = try std.fs.path.join(allocator, &.{ root, "home" });
    defer allocator.free(home);
    var loaded = try load(allocator, .{ .project_root = project, .home = home }, project);
    defer loaded.deinit();
    try std.testing.expectEqual(@as(usize, 2), loaded.merged.layers.len);
    try std.testing.expect(!loaded.merged.allowsMode(.auto));
    try std.testing.expectEqualStrings("Read", loaded.merged.layers[0].allow[0].raw);
    try std.testing.expectEqualStrings("Write", loaded.merged.layers[1].deny[0].raw);
    try std.testing.expectEqualStrings("extra", std.fs.path.basename(loaded.additional_dirs[0]));
    try std.testing.expectEqual(@as(usize, 1), loaded.diagnostics.problems.items.len);
    try std.testing.expect(loaded.sandbox_settings.?.allow_unsandboxed_commands);
    try std.testing.expectEqualStrings("service.test", loaded.sandbox_settings.?.allowed_domains[0]);
    const Allocation = struct {
        fn run(child: std.mem.Allocator, project_dir: []const u8, home_dir: []const u8) !void {
            var snapshot = try load(child, .{ .project_root = project_dir, .home = home_dir }, project_dir);
            defer snapshot.deinit();
        }
    };
    try std.testing.checkAllAllocationFailures(allocator, Allocation.run, .{ project, home });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "project/.claude/settings.json", .data = "{\"permissions\":{\"allow\":[\"ask\"]}}" });
    var allow_snapshot = try load(allocator, .{ .project_root = project, .home = home }, project);
    defer allow_snapshot.deinit();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "project/.claude/settings.json", .data = "{\"permissions\":{\"ask\":[\"ask\"]}}" });
    var ask_snapshot = try load(allocator, .{ .project_root = project, .home = home }, project);
    defer ask_snapshot.deinit();
    try std.testing.expect(!std.mem.eql(u8, &allow_snapshot.fingerprint, &ask_snapshot.fingerprint));
    var merged = loaded.takeMerged();
    defer merged.deinit();
    const dirs = loaded.takeDirectories();
    defer {
        for (dirs) |dir| allocator.free(dir);
        allocator.free(dirs);
    }
    var config = loaded.takeSandbox().?;
    defer config.deinit();
    try std.testing.expectEqual(@as(usize, 0), loaded.merged.layers.len);
    try std.testing.expectEqual(@as(usize, 0), loaded.additional_dirs.len);
    try std.testing.expect(loaded.sandbox_settings == null);
}
