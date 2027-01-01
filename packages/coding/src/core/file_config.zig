//! 用户配置持久化：<state root>/config.json
//!
//! 字段（全部可选，缺失用默认）：
//!   {
//!     "model": "claude-sonnet-4-20250514",
//!     "max_turns": 50,
//!     "verbose": false,
//!     "no_theme": false
//!   }
//!
//! 优先级：CLI 参数 > 环境变量 > 文件 > 默认。
//! 本模块只负责"从文件加载" + "保存到文件"。CLI 和 env 合并由 main.zig 控制。

const std = @import("std");
const json_depth = @import("metacodes-base").util.json_depth;
const tt = @import("metacodes-base").tools.test_tmp; // 测试 fixture 唯一路径(并发隔离)
const pfs = @import("platform").fs;
const ppaths = @import("platform").paths;
const log = @import("metacodes-base").util.log;
const session_autotitle = @import("session_autotitle.zig");
const util_json = @import("metacodes-base").util.json;
const json_merge = @import("metacodes-base").util.json_merge;
const Features = @import("metacodes-ai").preview.Features;
const Feature = @import("metacodes-ai").preview.Feature;

pub const FileConfig = struct {
    model: ?[]const u8 = null,
    max_turns: ?u32 = null,
    verbose: ?bool = null,
    no_theme: ?bool = null,
    auto_title: ?bool = null,
    preview: ?Features = null,

    pub fn deinit(self: FileConfig, allocator: std.mem.Allocator) void {
        if (self.model) |m| allocator.free(m);
    }
};

/// Schema version of `<state root>/config.json` this build reads and writes
/// (doc/API.md); `--version --json` reports it as `contract.config_schema_version`
/// and the release manifest carries the same number (`packages/base/src/release_contract.zig`).
pub const SCHEMA_VERSION: u32 = @import("metacodes-base").release_contract.CONFIG_SCHEMA_VERSION;

/// 从 <state_root>/config.json 加载。文件不存在返回全默认（null 字段）。
pub fn loadFromHome(allocator: std.mem.Allocator, state_root: []const u8) !FileConfig {
    const path = try homePath(allocator, state_root);
    defer allocator.free(path);
    return loadFromFile(allocator, path);
}

/// Shared by App initialization and command dispatch before App exists.
/// Explicit CLI settings win; only inherit consults the root FileConfig.
pub fn resolvePreview(gpa: std.mem.Allocator, state_root: []const u8, setting: @import("metacodes-ai").preview.Setting) !@import("metacodes-ai").preview.Setting {
    if (setting.isComplete()) return setting;
    const saved = if (state_root.len > 0) try loadFromHome(gpa, state_root) else FileConfig{};
    defer saved.deinit(gpa);
    return setting.resolve(saved.preview);
}

pub fn loadFromFile(allocator: std.mem.Allocator, path: []const u8) !FileConfig {
    const path_z = try allocator.dupeZ(u8, path);
    defer allocator.free(path_z);

    const fd = pfs.open(path_z, .{ .ACCMODE = .RDONLY }, @as(std.c.mode_t, 0));
    if (fd < 0) return .{}; // 不存在 = 空配置

    defer _ = pfs.close(fd);

    var buf: [16384]u8 = undefined;
    var contents = std.ArrayList(u8).empty;
    defer contents.deinit(allocator);

    while (true) {
        const n = pfs.read(fd, &buf);
        if (n <= 0) break;
        try contents.appendSlice(allocator, buf[0..@as(usize, @intCast(n))]);
    }

    return parseJson(allocator, contents.items);
}

/// 保存到 <state_root>/config.json（覆盖写 + fsync）。
pub fn saveToHome(config: FileConfig, allocator: std.mem.Allocator, state_root: []const u8) !void {
    const path = try homePath(allocator, state_root);
    defer allocator.free(path);
    return saveToFile(config, allocator, path);
}

pub fn saveToFile(config: FileConfig, allocator: std.mem.Allocator, path: []const u8) !void {
    // 确保父目录
    if (std.mem.lastIndexOfScalar(u8, path, '/')) |slash| {
        const parent = path[0..slash];
        if (parent.len > 0) {
            const parent_z = try allocator.dupeZ(u8, parent);
            defer allocator.free(parent_z);
            _ = pfs.mkdir(parent_z, 0o700);
        }
    }

    const path_z = try allocator.dupeZ(u8, path);
    defer allocator.free(path_z);

    // Read-modify-write. `config.json` has several independent owners
    // (theme, mcp_servers, permission_rules, model_tiers, and the issue #16
    // provider control plane). Serializing only this struct's fields would
    // delete every other owner's data, so replace exactly these keys and keep
    // the rest of the document — and its key order — intact.
    const existing = try readWhole(allocator, path_z);
    defer allocator.free(existing);

    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();

    var fields: std.ArrayList(json_merge.Field) = .empty;
    if (config.model) |v| {
        var buf: std.ArrayList(u8) = .empty;
        try util_json.serializeString(v, &buf, arena);
        try fields.append(arena, .{ .key = "model", .json = buf.items });
    }
    if (config.max_turns) |v| {
        try fields.append(arena, .{
            .key = "max_turns",
            .json = try std.fmt.allocPrint(arena, "{d}", .{v}),
        });
    }
    if (config.verbose) |v| {
        try fields.append(arena, .{ .key = "verbose", .json = if (v) "true" else "false" });
    }
    if (config.no_theme) |v| {
        try fields.append(arena, .{ .key = "no_theme", .json = if (v) "true" else "false" });
    }
    if (config.auto_title) |v| {
        try fields.append(arena, .{ .key = "auto_title", .json = if (v) "true" else "false" });
    }
    if (config.preview) |v| {
        try fields.append(arena, .{ .key = "preview", .json = try previewJson(arena, v) });
    }

    const merged = json_merge.mergeObjectFields(allocator, existing, fields.items) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // A document we cannot parse must not be overwritten: that would turn
        // a hand-edit typo into silent data loss.
        else => return error.MalformedExistingConfig,
    };
    defer allocator.free(merged);

    const fd = pfs.open(path_z, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, @as(std.c.mode_t, 0o600));
    if (fd < 0) return error.WriteError;
    defer _ = pfs.close(fd);
    const written = pfs.write(fd, merged);
    if (written < 0 or @as(usize, @intCast(written)) != merged.len) return error.WriteError;
    _ = pfs.fsync(fd);
}

fn readWhole(allocator: std.mem.Allocator, path_z: [:0]const u8) ![]u8 {
    const fd = pfs.open(path_z, .{ .ACCMODE = .RDONLY }, @as(std.c.mode_t, 0));
    if (fd < 0) {
        // Only an absent file is an empty document. Descriptor exhaustion, an
        // I/O error, or a transient permission failure must not be read as
        // "nothing here" — the caller merges onto this result and writes it
        // back, so a wrong empty read truncates every other writer's data.
        if (!pfs.lastErrnoIs(.NOENT)) return error.ConfigUnreadable;
        return allocator.dupe(u8, "");
    }
    defer _ = pfs.close(fd);
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(allocator);
    var buf: [16384]u8 = undefined;
    while (true) {
        const n = pfs.read(fd, &buf);
        if (n == 0) break;
        if (n < 0) return error.ConfigUnreadable;
        try out.appendSlice(allocator, buf[0..@as(usize, @intCast(n))]);
    }
    return out.toOwnedSlice(allocator);
}

fn parseJson(allocator: std.mem.Allocator, data: []const u8) !FileConfig {
    var cfg = FileConfig{};
    errdefer cfg.deinit(allocator);
    const parsed = json_depth.parseFromSlice(std.json.Value, allocator, data, .{}) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return cfg,
    };
    defer parsed.deinit();
    if (util_json.extractStringField(data, "model")) |v| {
        cfg.model = try allocator.dupe(u8, v);
    }
    cfg.max_turns = parseUintField(data, "max_turns");
    cfg.verbose = parseBoolField(data, "verbose");
    cfg.no_theme = parseBoolField(data, "no_theme");
    if (parsed.value == .object) {
        if (parsed.value.object.get("preview")) |value| cfg.preview = parsePreview(value);
        if (parsed.value.object.get("auto_title")) |value| {
            if (value == .bool) cfg.auto_title = value.bool;
        }
    }
    return cfg;
}

pub fn autoTitleEnvOverride() ?bool {
    var buf: [64]u8 = undefined;
    return switch (ppaths.envRaw("METACODES_AUTO_TITLE", &buf)) {
        .unset, .empty => null,
        .too_long => {
            log.warn("config", "ignoring invalid METACODES_AUTO_TITLE", .{});
            return null;
        },
        .value => |raw| session_autotitle.parseEnvBool(raw) orelse {
            log.warn("config", "ignoring invalid METACODES_AUTO_TITLE", .{});
            return null;
        },
    };
}

pub fn isTtySkipModelEnv() bool {
    var buf: [64]u8 = undefined;
    return switch (ppaths.envRaw("TTY_SKIP_MODEL", &buf)) {
        .value => |raw| std.mem.eql(u8, std.mem.trim(u8, raw, " \t\r\n"), "1"),
        else => false,
    };
}

fn parsePreview(value: std.json.Value) ?Features {
    switch (value) {
        .bool => |on| return if (on) .all else .none,
        .object => |object| {
            var features: Features = .none;
            var it = object.iterator();
            while (it.next()) |entry| {
                const feature = Feature.parse(entry.key_ptr.*) orelse continue;
                if (entry.value_ptr.* == .bool) features = features.with(feature, entry.value_ptr.bool);
            }
            return features;
        },
        else => return null,
    }
}

fn previewJson(arena: std.mem.Allocator, features: Features) ![]const u8 {
    if (features.eql(.all)) return "true";
    if (features.eql(.none)) return "false";
    var out: std.ArrayList(u8) = .empty;
    try out.append(arena, '{');
    for (std.enums.values(Feature), 0..) |feature, i| {
        if (i > 0) try out.append(arena, ',');
        try out.print(arena, "\"{s}\":{s}", .{ @tagName(feature), if (features.has(feature)) "true" else "false" });
    }
    try out.append(arena, '}');
    return out.items;
}

fn parseUintField(data: []const u8, field: []const u8) ?u32 {
    var buf: [128]u8 = undefined;
    if (field.len > 100) return null;
    buf[0] = '"';
    @memcpy(buf[1..][0..field.len], field);
    buf[1 + field.len] = '"';
    buf[2 + field.len] = ':';
    const pattern = buf[0 .. 3 + field.len];
    const idx = std.mem.indexOf(u8, data, pattern) orelse return null;
    var start = idx + pattern.len;
    while (start < data.len and data[start] == ' ') : (start += 1) {}
    var end = start;
    while (end < data.len and data[end] >= '0' and data[end] <= '9') : (end += 1) {}
    if (end == start) return null;
    return std.fmt.parseInt(u32, data[start..end], 10) catch null;
}

fn parseBoolField(data: []const u8, field: []const u8) ?bool {
    var buf: [128]u8 = undefined;
    if (field.len > 100) return null;
    buf[0] = '"';
    @memcpy(buf[1..][0..field.len], field);
    buf[1 + field.len] = '"';
    buf[2 + field.len] = ':';
    const pattern = buf[0 .. 3 + field.len];
    const idx = std.mem.indexOf(u8, data, pattern) orelse return null;
    var start = idx + pattern.len;
    while (start < data.len and data[start] == ' ') : (start += 1) {}
    if (start >= data.len) return null;
    if (std.mem.startsWith(u8, data[start..], "true")) return true;
    if (std.mem.startsWith(u8, data[start..], "false")) return false;
    return null;
}

pub fn ignoredNotice(gpa: std.mem.Allocator, state_root: []const u8) error{OutOfMemory}!?[]u8 {
    const path = homePath(gpa, state_root) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    defer gpa.free(path);
    const path_z = try gpa.dupeZ(u8, path);
    defer gpa.free(path_z);
    const data = readWhole(gpa, path_z) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    defer gpa.free(data);
    const parsed = json_depth.parseFromSlice(std.json.Value, gpa, data, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    defer parsed.deinit();
    if (parsed.value != .object or !parsed.value.object.contains("permission_mode")) return null;
    return try std.fmt.allocPrint(gpa, "{s}: permission_mode is ignored; set the start mode with --permission or permissions.defaultMode in .claude/settings.json", .{path});
}

fn homePath(allocator: std.mem.Allocator, state_root: []const u8) ![]u8 {
    if (state_root.len == 0) return error.NoHome;
    return std.fs.path.join(allocator, &.{ state_root, "config.json" });
}

// ============================================================================
// Tests
// ============================================================================

const testing = std.testing;

test "FileConfig: load missing file returns empty" {
    const cfg = try loadFromFile(testing.allocator, "/tmp/cc-zig-nonexistent-config-xxxxx.json");
    try testing.expect(cfg.model == null);
    try testing.expect(cfg.max_turns == null);
}

test "FileConfig: save + load roundtrip" {
    var path_buf: [512]u8 = undefined;
    const path = tt.path(&path_buf, "config-roundtrip.json");
    defer pfs.unlinkPath(path.ptr) catch {};

    const src = FileConfig{
        .model = "claude-test",
        .max_turns = 25,
        .verbose = true,
        .no_theme = false,
    };
    try saveToFile(src, testing.allocator, path);

    const loaded = try loadFromFile(testing.allocator, path);
    defer loaded.deinit(testing.allocator);

    try testing.expectEqualStrings("claude-test", loaded.model.?);
    try testing.expect(loaded.max_turns.? == 25);
    try testing.expect(loaded.verbose.? == true);
    try testing.expect(loaded.no_theme.? == false);
}

test "FileConfig: partial fields" {
    var path_buf: [512]u8 = undefined;
    const path = tt.path(&path_buf, "config-partial.json");
    defer pfs.unlinkPath(path.ptr) catch {};
    const src = FileConfig{ .model = "only-model" };
    try saveToFile(src, testing.allocator, path);
    const loaded = try loadFromFile(testing.allocator, path);
    defer loaded.deinit(testing.allocator);
    try testing.expectEqualStrings("only-model", loaded.model.?);
    try testing.expect(loaded.max_turns == null);
}

test "config.json permission_mode is not read, survives a save, and is named in one notice" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];

    try testing.expect(try ignoredNotice(testing.allocator, root) == null);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "config.json", .data = "{\"model\":\"m\",\"permission_mode\":\"bypassPermissions\"}" });

    const loaded = try loadFromHome(testing.allocator, root);
    defer loaded.deinit(testing.allocator);
    try testing.expectEqualStrings("m", loaded.model.?);
    try saveToHome(.{ .model = "n", .max_turns = 3 }, testing.allocator, root);

    const notice = (try ignoredNotice(testing.allocator, root)).?;
    defer testing.allocator.free(notice);
    const path = try std.fs.path.join(testing.allocator, &.{ root, "config.json" });
    defer testing.allocator.free(path);
    const expected = try std.fmt.allocPrint(testing.allocator, "{s}: permission_mode is ignored; set the start mode with --permission or permissions.defaultMode in .claude/settings.json", .{path});
    defer testing.allocator.free(expected);
    try testing.expectEqualStrings(expected, notice);

    try tmp.dir.writeFile(testing.io, .{ .sub_path = "config.json", .data = "{\"model\":\"m\",\"nested\":{\"permission_mode\":\"auto\"}}" });
    try testing.expect(try ignoredNotice(testing.allocator, root) == null);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "config.json", .data = "not json" });
    try testing.expect(try ignoredNotice(testing.allocator, root) == null);
}

test "FileConfig: parseJson handles formatted JSON" {
    // 严格紧凑格式（无空格）——我们自己 save 的也是这种
    const data = "{\"model\":\"formatted\",\"max_turns\":7,\"verbose\":false}";
    const cfg = try parseJson(testing.allocator, data);
    defer cfg.deinit(testing.allocator);
    try testing.expectEqualStrings("formatted", cfg.model.?);
    try testing.expect(cfg.max_turns.? == 7);
    try testing.expect(cfg.verbose.? == false);
}

test "saving preserves keys owned by other writers" {
    const a = std.testing.allocator;
    var path_buf: [512]u8 = undefined;
    const path = tt.path(&path_buf, "config-preserve-test.json");
    const path_z: [:0]const u8 = path;
    defer _ = pfs.unlinkPath(path_z) catch {};

    {
        const fd = pfs.open(path_z, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, @as(std.c.mode_t, 0o600));
        try std.testing.expect(fd >= 0);
        defer _ = pfs.close(fd);
        const existing =
            \\{"model":"old","mcp_servers":[{"name":"kg"}],"permission_rules":[{"tool":"Bash"}],
            \\ "schema_version":1,"providers":{"metask":{"enabled":true}}}
        ;
        _ = pfs.write(fd, existing);
    }

    try saveToFile(.{ .model = "glm-4.6", .verbose = true }, a, path);

    const written = try readWhole(a, path_z);
    defer a.free(written);
    try std.testing.expect(std.mem.indexOf(u8, written, "glm-4.6") != null);
    try std.testing.expect(std.mem.indexOf(u8, written, "\"old\"") == null);
    // Every other owner's data survived the write.
    for ([_][]const u8{ "mcp_servers", "permission_rules", "schema_version", "providers", "metask" }) |needle| {
        try std.testing.expect(std.mem.indexOf(u8, written, needle) != null);
    }

    const reloaded = try loadFromFile(a, path);
    defer reloaded.deinit(a);
    try std.testing.expectEqualStrings("glm-4.6", reloaded.model.?);
    try std.testing.expectEqual(@as(?bool, true), reloaded.verbose);
}

test "a malformed existing document is never silently overwritten" {
    const a = std.testing.allocator;
    var path_buf: [512]u8 = undefined;
    const path = tt.path(&path_buf, "config-malformed-test.json");
    const path_z: [:0]const u8 = path;
    defer _ = pfs.unlinkPath(path_z) catch {};
    {
        const fd = pfs.open(path_z, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, @as(std.c.mode_t, 0o600));
        try std.testing.expect(fd >= 0);
        defer _ = pfs.close(fd);
        _ = pfs.write(fd, "{ this is not json");
    }
    try std.testing.expectError(error.MalformedExistingConfig, saveToFile(.{ .model = "x" }, a, path));
    const untouched = try readWhole(a, path_z);
    defer a.free(untouched);
    try std.testing.expectEqualStrings("{ this is not json", untouched);
}

test "a config.json nested 300 levels deep reads as defaults and is never overwritten" {
    const a = std.testing.allocator;
    var path_buf: [512]u8 = undefined;
    const path = tt.path(&path_buf, "config-deep-test.json");
    const path_z: [:0]const u8 = path;
    defer _ = pfs.unlinkPath(path_z) catch {};
    const deep = try json_depth.nested(a, "{\"model\":\"deep-model\",\"max_turns\":9,\"verbose\":true,\"no_theme\":true,\"auto_title\":false,\"preview\":true,\"x\":", 300, "}");
    defer a.free(deep);
    {
        const fd = pfs.open(path_z, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, @as(std.c.mode_t, 0o600));
        try std.testing.expect(fd >= 0);
        defer _ = pfs.close(fd);
        try std.testing.expect(pfs.writeAll(fd, deep));
    }
    var cfg = try parseJson(a, deep);
    defer cfg.deinit(a);
    try std.testing.expect(cfg.model == null);
    try std.testing.expect(cfg.max_turns == null);
    try std.testing.expect(cfg.verbose == null);
    try std.testing.expect(cfg.no_theme == null);
    try std.testing.expect(cfg.preview == null);
    try std.testing.expect(cfg.auto_title == null);
    try std.testing.expectError(error.MalformedExistingConfig, saveToFile(.{ .model = "x" }, a, path));
    const untouched = try readWhole(a, path_z);
    defer a.free(untouched);
    try std.testing.expectEqualStrings(deep, untouched);
}

test "an unreadable existing document is never treated as empty" {
    const a = std.testing.allocator;
    // A directory in place of the config file makes `open` fail with something
    // other than ENOENT, which must not be read as "no configuration yet".
    var dir_path_buf: [512]u8 = undefined;
    const dir_path = tt.path(&dir_path_buf, "config-unreadable-test");
    const dir_z: [:0]const u8 = dir_path;
    _ = pfs.mkdir(dir_z.ptr, 0o700);
    defer _ = pfs.rmdir(dir_z.ptr);

    try std.testing.expectError(error.ConfigUnreadable, readWhole(a, dir_z));
    try std.testing.expectError(error.ConfigUnreadable, saveToFile(.{ .model = "x" }, a, dir_path));
}

test "FileConfig: auto_title reads only root boolean field and ignores nested keys" {
    const a = std.testing.allocator;

    const root_false = try parseJson(a, "{\"auto_title\":false,\"model\":\"m\"}");
    defer root_false.deinit(a);
    try testing.expectEqual(@as(?bool, false), root_false.auto_title);

    const root_true = try parseJson(a, "{\"auto_title\":true}");
    defer root_true.deinit(a);
    try testing.expectEqual(@as(?bool, true), root_true.auto_title);

    const nested_only = try parseJson(a, "{\"other\":{\"auto_title\":false},\"model\":\"m\"}");
    defer nested_only.deinit(a);
    try testing.expectEqual(@as(?bool, null), nested_only.auto_title);

    const wrong_type = try parseJson(a, "{\"auto_title\":\"false\"}");
    defer wrong_type.deinit(a);
    try testing.expectEqual(@as(?bool, null), wrong_type.auto_title);

    var path_buf: [512]u8 = undefined;
    const path = tt.path(&path_buf, "config-autotitle-roundtrip.json");
    defer pfs.unlinkPath(path.ptr) catch {};
    try saveToFile(.{ .auto_title = false }, a, path);
    const loaded = try loadFromFile(a, path);
    defer loaded.deinit(a);
    try testing.expectEqual(@as(?bool, false), loaded.auto_title);
}
