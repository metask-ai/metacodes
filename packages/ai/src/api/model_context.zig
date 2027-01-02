//! 模型上下文窗口表(auto-compact 阈值用)。
//!
//! 源自 models.dev,精简成内置表与可选 `<state root>/models.toml`(极简 TOML:`[models]` 段 + `"key" = N`)。
//!
//! 查找:exact 优先,再 substring(长 key 优先,防 "gpt-4" 盖 "gpt-4o")。
//! precedence(见 client.resolveMaxInputTokens):本表命中 > /v1/models probe > 200K 默认。

const std = @import("std");
const builtin = @import("builtin");
const pfs = @import("platform").fs;
const log = @import("metacodes-base").util.log;
const model_name = @import("metacodes-base").api.model_name;

pub const BUNDLED = @embedFile("model_context_default.toml");

pub const BundledRevision = struct {
    commit: []const u8,
    len: usize,
    sha256: [64]u8,
};

pub const KNOWN_BUNDLED_REVISIONS = [_]BundledRevision{
    .{
        .commit = "2c7832efa8",
        .len = 1267,
        .sha256 = "afe0128fd3817840859a742782933faa16bb918825dbdc64e1d2abaa74711ef2".*,
    },
    .{
        .commit = "0bbe106089",
        .len = 1308,
        .sha256 = "7ae4e3826f81ca0f67323ac7e325b8ff214b79563752da06c7bdf2a6edb99d76".*,
    },
    .{
        .commit = "95f3a8dac3",
        .len = 1231,
        .sha256 = "9f6dff2143731a8c13a992f5b860f8d08962b3eb2668e2dc804c742fb348d382".*,
    },
};

pub const FileFormat = enum {
    legacy,
    extends_builtin,
    extends_none,
};

pub const LoadSource = enum {
    builtin_missing,
    builtin_matched_stock,
    builtin_read_error,
    extends_builtin,
    legacy_standalone,
    legacy_custom,
};

pub const LEGACY_MIGRATION_NOTICE =
    "models.toml uses the legacy replace-all format, so built-in context window updates do not apply. " ++
    "To keep only your own overrides and receive built-in updates, add `extends = \"builtin\"` above `[models]` and remove unchanged entries (or add `extends = \"none\"` to silence this notice).";

const MAX_FILE_BYTES: usize = 4 * 1024 * 1024;
var legacy_notice_logged: std.atomic.Value(bool) = .init(false);

pub fn isKnownBundledBytes(bytes: []const u8) bool {
    if (std.mem.eql(u8, bytes, BUNDLED)) return true;
    var length_matched = false;
    for (KNOWN_BUNDLED_REVISIONS) |rev| {
        if (rev.len == bytes.len) {
            length_matched = true;
            break;
        }
    }
    if (!length_matched) return false;
    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);
    for (KNOWN_BUNDLED_REVISIONS) |rev| {
        if (rev.len == bytes.len and std.mem.eql(u8, &hex, &rev.sha256)) return true;
    }
    return false;
}

pub fn parseFileFormat(source: []const u8) FileFormat {
    const body = if (std.mem.startsWith(u8, source, "\xef\xbb\xbf")) source[3..] else source;
    var it = std.mem.splitScalar(u8, body, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        if (line[0] == '[') break;
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        const key = std.mem.trim(u8, line[0..eq], " \t");
        if (!std.mem.eql(u8, key, "extends")) continue;
        const value = parseQuotedRootString(std.mem.trim(u8, line[eq + 1 ..], " \t")) orelse return .legacy;
        if (std.mem.eql(u8, value, "builtin")) return .extends_builtin;
        if (std.mem.eql(u8, value, "none")) return .extends_none;
        return .legacy;
    }
    return .legacy;
}

fn parseQuotedRootString(raw: []const u8) ?[]const u8 {
    if (raw.len < 2 or raw[0] != '"') return null;
    const end = std.mem.indexOfScalarPos(u8, raw, 1, '"') orelse return null;
    const rest = std.mem.trim(u8, raw[end + 1 ..], " \t");
    if (rest.len > 0 and rest[0] != '#') return null;
    return raw[1..end];
}

const ReadResult = union(enum) {
    ok: []u8,
    not_found,
    read_error,
};

fn readFile(allocator: std.mem.Allocator, path: []const u8) ReadResult {
    const path_z = allocator.dupeZ(u8, path) catch return .read_error;
    defer allocator.free(path_z);
    const fd = pfs.open(path_z, .{ .ACCMODE = .RDONLY }, @as(std.c.mode_t, 0));
    if (fd < 0) return if (pfs.lastErrnoIs(.NOENT)) .not_found else .read_error;
    defer _ = pfs.close(fd);
    var buf: [4096]u8 = undefined;
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(allocator);
    while (true) {
        const n = pfs.read(fd, &buf);
        if (n == 0) break;
        if (n < 0) {
            if (builtin.os.tag != .windows and pfs.lastErrnoIs(.INTR)) continue;
            out.deinit(allocator);
            return .read_error;
        }
        const chunk: usize = @intCast(n);
        if (out.items.len + chunk > MAX_FILE_BYTES) {
            out.deinit(allocator);
            return .read_error;
        }
        out.appendSlice(allocator, buf[0..chunk]) catch {
            out.deinit(allocator);
            return .read_error;
        };
    }
    const owned = out.toOwnedSlice(allocator) catch return .read_error;
    return .{ .ok = owned };
}

fn emitLegacyNoticeOnce(path: []const u8) void {
    if (legacy_notice_logged.cmpxchgStrong(false, true, .acq_rel, .acquire) == null) {
        log.warn("model_ctx", "{s}: {s}", .{ path, LEGACY_MIGRATION_NOTICE });
    }
}

pub fn legacyNoticeForStateRoot(allocator: std.mem.Allocator, state_root: []const u8) ?[]u8 {
    if (state_root.len == 0) return null;
    const full = std.fs.path.join(allocator, &.{ state_root, "models.toml" }) catch return null;
    defer allocator.free(full);
    switch (readFile(allocator, full)) {
        .not_found, .read_error => return null,
        .ok => |bytes| {
            defer allocator.free(bytes);
            if (isKnownBundledBytes(bytes)) return null;
            if (parseFileFormat(bytes) != .legacy) return null;
            return std.fmt.allocPrint(allocator, "{s}: {s}", .{ full, LEGACY_MIGRATION_NOTICE }) catch null;
        },
    }
}

pub const ModelContext = struct {
    allocator: std.mem.Allocator,
    entries: std.ArrayList(Entry) = .empty,
    fallback_entries: std.ArrayList(Entry) = .empty,
    load_source: LoadSource = .builtin_missing,

    pub const Entry = struct {
        key: []u8, // owned
        window: u32,
    };

    pub fn init(allocator: std.mem.Allocator) ModelContext {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *ModelContext) void {
        self.clearEntries(&self.entries);
        self.entries.deinit(self.allocator);
        self.clearEntries(&self.fallback_entries);
        self.fallback_entries.deinit(self.allocator);
    }

    fn clearEntries(self: *ModelContext, list: *std.ArrayList(Entry)) void {
        for (list.items) |e| self.allocator.free(e.key);
        list.clearRetainingCapacity();
    }

    pub fn loadOrBundle(self: *ModelContext, state_root: []const u8) void {
        self.clearEntries(&self.entries);
        self.clearEntries(&self.fallback_entries);
        if (state_root.len == 0) {
            self.load_source = .builtin_missing;
            self.parseInto(&self.entries, BUNDLED);
            return;
        }
        const full = std.fs.path.join(self.allocator, &.{ state_root, "models.toml" }) catch {
            self.load_source = .builtin_read_error;
            self.parseInto(&self.entries, BUNDLED);
            return;
        };
        defer self.allocator.free(full);

        switch (readFile(self.allocator, full)) {
            .not_found => {
                self.load_source = .builtin_missing;
                self.parseInto(&self.entries, BUNDLED);
            },
            .read_error => {
                self.load_source = .builtin_read_error;
                log.warn("model_ctx", "failed to read {s}; using built-in model context table in memory without modifying the file", .{full});
                self.parseInto(&self.entries, BUNDLED);
            },
            .ok => |bytes| {
                defer self.allocator.free(bytes);
                if (isKnownBundledBytes(bytes)) {
                    self.load_source = .builtin_matched_stock;
                    log.info("model_ctx", "{s} matches a known bundled revision; using built-in model context table in memory without modifying the file", .{full});
                    self.parseInto(&self.entries, BUNDLED);
                    return;
                }
                switch (parseFileFormat(bytes)) {
                    .extends_builtin => {
                        self.load_source = .extends_builtin;
                        self.parseInto(&self.entries, bytes);
                        self.parseInto(&self.fallback_entries, BUNDLED);
                    },
                    .extends_none => {
                        self.load_source = .legacy_standalone;
                        self.parseInto(&self.entries, bytes);
                    },
                    .legacy => {
                        self.load_source = .legacy_custom;
                        self.parseInto(&self.entries, bytes);
                        emitLegacyNoticeOnce(full);
                    },
                }
            },
        }
    }

    /// 极简 TOML 解析:`# 注释` / 空行 / `[section]`(只认 [models]) / `"key" = 12345`。
    pub fn parse(self: *ModelContext, source: []const u8) void {
        self.parseInto(&self.entries, source);
        if (parseFileFormat(source) == .extends_builtin and self.fallback_entries.items.len == 0) {
            self.parseInto(&self.fallback_entries, BUNDLED);
        }
    }

    fn parseInto(self: *ModelContext, list: *std.ArrayList(Entry), source: []const u8) void {
        const body = if (std.mem.startsWith(u8, source, "\xef\xbb\xbf")) source[3..] else source;
        var in_models = false;
        var it = std.mem.splitScalar(u8, body, '\n');
        while (it.next()) |raw| {
            const line = std.mem.trim(u8, raw, " \t\r");
            if (line.len == 0 or line[0] == '#') continue;
            if (line[0] == '[') {
                const sec = std.mem.trim(u8, line, "[]");
                in_models = std.mem.eql(u8, sec, "models");
                continue;
            }
            if (!in_models) continue;
            const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
            const key = std.mem.trim(u8, std.mem.trim(u8, line[0..eq], " \t"), "\"");
            if (key.len == 0) continue;
            const val_str = std.mem.trim(u8, line[eq + 1 ..], " \t");
            const window = std.fmt.parseInt(u32, val_str, 10) catch continue;
            const key_owned = self.allocator.dupe(u8, key) catch continue;
            list.append(self.allocator, .{ .key = key_owned, .window = window }) catch {
                self.allocator.free(key_owned);
            };
        }
    }

    /// 查 model 的上下文窗口。exact 优先;再 substring(命中 model 含该 key,长 key 优先)。
    /// 无命中返 null(调用方落 catalog/默认)。
    pub fn windowFor(self: *const ModelContext, model: []const u8) ?u32 {
        if (lookupEntries(self.entries.items, model)) |w| return w;
        if (self.fallback_entries.items.len > 0) {
            return lookupEntries(self.fallback_entries.items, model);
        }
        return null;
    }
};

fn lookupEntries(entries: []const ModelContext.Entry, model: []const u8) ?u32 {
    // exact 优先。
    for (entries) |e| {
        if (model_name.eqlIgnoreCase(e.key, model)) return e.window;
    }
    // substring:model 含 key;多个命中取最长 key(最具体)。
    var best: ?u32 = null;
    var best_len: usize = 0;
    for (entries) |e| {
        if (model_name.containsIgnoreCase(model, e.key) and e.key.len > best_len) {
            best = e.window;
            best_len = e.key.len;
        }
    }
    return best;
}

// ============================================================================
// Tests
// ============================================================================

const testing = std.testing;

const HISTORICAL_V1_2C7832EFA8 =
    \\# metacode 模型上下文窗口表(auto-compact 阈值用)。源自 models.dev,极度精简。
    \\# 格式:"<model-id-substring>" = <context_window_tokens>
    \\# 匹配:exact 优先,再 substring(长 key 优先)。命中此表 > /v1/models probe > 200000 默认。
    \\# 用户可编辑本文件(~/.metacode/models.toml)覆盖/新增。
    \\[models]
    \\
    \\# ── Claude(Anthropic)──
    \\"claude-opus-4-8" = 1000000
    \\"claude-opus-4-7" = 1000000
    \\"claude-opus-4-6" = 1000000
    \\"claude-opus-4-5" = 200000
    \\"claude-opus-4-1" = 200000
    \\"claude-opus-4" = 200000
    \\"claude-sonnet-4-6" = 1000000
    \\"claude-sonnet-4-5" = 200000
    \\"claude-sonnet-4" = 200000
    \\"claude-haiku-4" = 200000
    \\"claude-3-5-haiku" = 200000
    \\"claude-3-5-sonnet" = 200000
    \\"opus" = 200000
    \\"sonnet" = 200000
    \\"haiku" = 200000
    \\
    \\# ── OpenAI ──
    \\"gpt-5" = 400000
    \\"gpt-4.1" = 1047576
    \\"gpt-4o" = 128000
    \\"o3" = 200000
    \\"o1" = 200000
    \\
    \\# ── Google Gemini ──
    \\"gemini-2.5-pro" = 1000000
    \\"gemini-2.0-flash" = 1000000
    \\"gemini" = 1000000
    \\
    \\# ── DeepSeek ──
    \\"deepseek-v4" = 1048576
    \\"deepseek-reasoner" = 128000
    \\"deepseek-chat" = 128000
    \\"deepseek" = 128000
    \\
    \\# ── Qwen ──
    \\"qwen3-max" = 256000
    \\"qwen-plus" = 1000000
    \\"qwen-flash" = 1000000
    \\"qwen" = 128000
    \\
    \\# ── MiniMax(metacode 常用代理后端)──
    \\"minimax" = 1000000
    \\
;

const HISTORICAL_V2_0BBE106089 =
    \\# metacode 模型上下文窗口表(auto-compact 阈值用)。源自 models.dev,极度精简。
    \\# 格式:"<model-id-substring>" = <context_window_tokens>
    \\# 匹配:exact 优先,再 substring(长 key 优先)。命中此表 > /v1/models probe > 200000 默认。
    \\# 用户可编辑本文件(~/.metacode/models.toml)覆盖/新增。
    \\[models]
    \\
    \\# ── Claude(Anthropic)──
    \\"claude-opus-4-8" = 1000000
    \\"claude-opus-4-7" = 1000000
    \\"claude-opus-4-6" = 1000000
    \\"claude-opus-4-5" = 200000
    \\"claude-opus-4-1" = 200000
    \\"claude-opus-4" = 200000
    \\"claude-sonnet-4-6" = 1000000
    \\"claude-sonnet-4-5" = 200000
    \\"claude-sonnet-4" = 200000
    \\"claude-haiku-4" = 200000
    \\"claude-3-5-haiku" = 200000
    \\"claude-3-5-sonnet" = 200000
    \\"opus" = 200000
    \\"sonnet" = 200000
    \\"haiku" = 200000
    \\
    \\# ── OpenAI ──
    \\"gpt-5" = 400000
    \\"gpt-4.1" = 1047576
    \\"gpt-4o" = 128000
    \\"o3" = 200000
    \\"o1" = 200000
    \\
    \\# ── Google Gemini ──
    \\"gemini-2.5-pro" = 1000000
    \\"gemini-2.0-flash" = 1000000
    \\"gemini" = 1000000
    \\
    \\# ── DeepSeek ──
    \\"deepseek-v4" = 1048576
    \\"deepseek-flash" = 1048576
    \\"deepseek-reasoner" = 128000
    \\"deepseek-chat" = 128000
    \\
    \\# ── Qwen ──
    \\"qwen3.8-max" = 1000000
    \\"qwen3.8-flash" = 1000000
    \\"qwen3-max" = 256000
    \\"qwen-plus" = 1000000
    \\"qwen-flash" = 1000000
    \\
    \\# ── MiniMax(metacode 常用代理后端)──
    \\"minimax" = 1000000
    \\
;

test "TOML 解析 + windowFor exact/substring" {
    var mc = ModelContext.init(testing.allocator);
    defer mc.deinit();
    mc.parse(
        \\# comment
        \\[other]
        \\"ignored" = 999
        \\[models]
        \\"claude-opus-4-6" = 1000000
        \\"opus" = 200000
        \\"gpt-4o" = 128000
        \\"gpt-4" = 8192
        \\
    );
    // exact 命中。
    try testing.expectEqual(@as(?u32, 1000000), mc.windowFor("claude-opus-4-6"));
    // substring + 长 key 优先:含 "claude-opus-4-6" 取 1M 而非 "opus"。
    try testing.expectEqual(@as(?u32, 1000000), mc.windowFor("claude-opus-4-6-20991231"));
    // 只含 "opus"。
    try testing.expectEqual(@as(?u32, 200000), mc.windowFor("claude-opus-3"));
    // 长 key 防盖:gpt-4o-2024 含 gpt-4o(6) 和 gpt-4(5)→ 取 gpt-4o。
    try testing.expectEqual(@as(?u32, 128000), mc.windowFor("gpt-4o-2024-08"));
    // [other] 段被忽略。
    try testing.expectEqual(@as(?u32, null), mc.windowFor("ignored"));
    // 无命中。
    try testing.expectEqual(@as(?u32, null), mc.windowFor("llama-3"));
}

test "bundled 默认可解析且含主力模型" {
    var mc = ModelContext.init(testing.allocator);
    defer mc.deinit();
    mc.parse(BUNDLED);
    try testing.expect(mc.entries.items.len > 5);
    // opus-4-8 = 1M(用户主模型)。
    try testing.expectEqual(@as(?u32, 1000000), mc.windowFor("claude-opus-4-8"));
    // sonnet-4(20250514)= 200K。
    try testing.expectEqual(@as(?u32, 200000), mc.windowFor("claude-sonnet-4-20250514"));
    try testing.expectEqual(@as(?u32, null), mc.windowFor("qwen3.8-max"));
    try testing.expectEqual(@as(?u32, null), mc.windowFor("qwen3.8-flash"));
    try testing.expectEqual(@as(?u32, null), mc.windowFor("deepseek-flash"));
    try testing.expectEqual(@as(?u32, 1048576), mc.windowFor("deepseek-v4-pro"));
    try testing.expectEqual(@as(?u32, 128000), mc.windowFor("deepseek-chat"));
    try testing.expectEqual(@as(?u32, 128000), mc.windowFor("deepseek-reasoner"));
    try testing.expectEqual(@as(?u32, null), mc.windowFor("qwen-future-model"));
    try testing.expectEqual(@as(?u32, null), mc.windowFor("deepseek-future-model"));
}

test "容错:畸形行 + 空表 windowFor null" {
    var mc = ModelContext.init(testing.allocator);
    defer mc.deinit();
    mc.parse("[models]\ngarbage line no equals\n\"k\" = notanumber\n\"valid\" = 100\n");
    try testing.expectEqual(@as(?u32, 100), mc.windowFor("valid"));
    try testing.expectEqual(@as(?u32, null), mc.windowFor("k"));
}

test "fresh install reads built-in table without writing models.toml" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(root);

    var mc = ModelContext.init(testing.allocator);
    defer mc.deinit();
    mc.loadOrBundle(root);

    try testing.expectEqual(LoadSource.builtin_missing, mc.load_source);
    try testing.expectEqual(@as(?u32, 1000000), mc.windowFor("claude-opus-4-8"));
    try testing.expectEqual(@as(?u32, null), mc.windowFor("qwen3.8-max"));
    try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, "models.toml", .{}));
    try testing.expect(legacyNoticeForStateRoot(testing.allocator, root) == null);
}

test "unmodified historical stock models.toml upgrades in memory without modifying disk" {
    for ([_][]const u8{ HISTORICAL_V1_2C7832EFA8, HISTORICAL_V2_0BBE106089, BUNDLED }) |stock| {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.writeFile(testing.io, .{ .sub_path = "models.toml", .data = stock });
        try tmp.dir.writeFile(testing.io, .{ .sub_path = "config.json", .data = "{\"keep\":true}\n" });
        const before_models = try tmp.dir.statFile(testing.io, "models.toml", .{});
        const before_config = try tmp.dir.statFile(testing.io, "config.json", .{});
        const root = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
        defer testing.allocator.free(root);

        var mc = ModelContext.init(testing.allocator);
        defer mc.deinit();
        mc.loadOrBundle(root);

        try testing.expectEqual(LoadSource.builtin_matched_stock, mc.load_source);
        try testing.expectEqual(@as(?u32, 1000000), mc.windowFor("claude-opus-4-8"));
        try testing.expectEqual(@as(?u32, null), mc.windowFor("qwen3.8-max"));
        try testing.expectEqual(@as(?u32, null), mc.windowFor("deepseek-flash"));
        try testing.expectEqual(@as(?u32, null), mc.windowFor("qwen-future-model"));
        try testing.expectEqual(@as(?u32, null), mc.windowFor("deepseek-future-model"));
        try testing.expect(legacyNoticeForStateRoot(testing.allocator, root) == null);

        const after_models = try tmp.dir.statFile(testing.io, "models.toml", .{});
        const after_config = try tmp.dir.statFile(testing.io, "config.json", .{});
        try testing.expectEqual(before_models.mtime, after_models.mtime);
        try testing.expectEqual(before_config.mtime, after_config.mtime);
        const bytes = try tmp.dir.readFileAlloc(testing.io, "models.toml", testing.allocator, .limited(64 * 1024));
        defer testing.allocator.free(bytes);
        try testing.expectEqualStrings(stock, bytes);
    }
}

test "edited, empty, and unknown legacy models.toml preserve legacy rules and emit migration notice without modifying disk" {
    const cases = [_]struct {
        content: []const u8,
        custom_hit: ?u32,
        builtin_hit: ?u32,
    }{
        .{ .content = "[models]\n\"custom-local\" = 65536\n", .custom_hit = 65536, .builtin_hit = null },
        .{ .content = "", .custom_hit = null, .builtin_hit = null },
        .{ .content = "# unknown origin\n[models]\n\"other\" = 32768\n", .custom_hit = null, .builtin_hit = null },
    };
    for (cases) |c| {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.writeFile(testing.io, .{ .sub_path = "models.toml", .data = c.content });
        try tmp.dir.writeFile(testing.io, .{ .sub_path = "config.json", .data = "{}\n" });
        const before_models = try tmp.dir.statFile(testing.io, "models.toml", .{});
        const before_config = try tmp.dir.statFile(testing.io, "config.json", .{});
        const root = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
        defer testing.allocator.free(root);

        var mc = ModelContext.init(testing.allocator);
        defer mc.deinit();
        mc.loadOrBundle(root);

        try testing.expectEqual(LoadSource.legacy_custom, mc.load_source);
        try testing.expectEqual(c.custom_hit, mc.windowFor("custom-local"));
        try testing.expectEqual(c.builtin_hit, mc.windowFor("claude-opus-4-8"));

        const notice = legacyNoticeForStateRoot(testing.allocator, root) orelse return error.TestExpectedNotice;
        defer testing.allocator.free(notice);
        try testing.expect(std.mem.indexOf(u8, notice, "extends = \"builtin\"") != null);

        const after_models = try tmp.dir.statFile(testing.io, "models.toml", .{});
        const after_config = try tmp.dir.statFile(testing.io, "config.json", .{});
        try testing.expectEqual(before_models.mtime, after_models.mtime);
        try testing.expectEqual(before_config.mtime, after_config.mtime);
        const bytes = try tmp.dir.readFileAlloc(testing.io, "models.toml", testing.allocator, .limited(64 * 1024));
        defer testing.allocator.free(bytes);
        try testing.expectEqualStrings(c.content, bytes);
    }
}

test "extends = builtin format checks user overrides before built-in table without notice" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const content =
        \\extends = "builtin" # keep built-in updates
        \\
        \\[models]
        \\"custom-x" = 64000
        \\"claude-opus-4-8" = 500000
        \\"opus" = 300000
        \\
    ;
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "models.toml", .data = content });
    const before = try tmp.dir.statFile(testing.io, "models.toml", .{});
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(root);

    var mc = ModelContext.init(testing.allocator);
    defer mc.deinit();
    mc.loadOrBundle(root);

    try testing.expectEqual(LoadSource.extends_builtin, mc.load_source);
    try testing.expectEqual(@as(?u32, 64000), mc.windowFor("custom-x"));
    try testing.expectEqual(@as(?u32, 500000), mc.windowFor("claude-opus-4-8"));
    try testing.expectEqual(@as(?u32, 300000), mc.windowFor("claude-opus-4-6"));
    try testing.expectEqual(@as(?u32, 400000), mc.windowFor("gpt-5"));
    try testing.expectEqual(@as(?u32, null), mc.windowFor("qwen3.8-max"));
    try testing.expect(legacyNoticeForStateRoot(testing.allocator, root) == null);

    const after = try tmp.dir.statFile(testing.io, "models.toml", .{});
    try testing.expectEqual(before.mtime, after.mtime);
    const bytes = try tmp.dir.readFileAlloc(testing.io, "models.toml", testing.allocator, .limited(64 * 1024));
    defer testing.allocator.free(bytes);
    try testing.expectEqualStrings(content, bytes);
}

test "extends = none format keeps standalone table without migration notice" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const content = "extends = \"none\"\n[models]\n\"only-mine\" = 77777\n";
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "models.toml", .data = content });
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(root);

    var mc = ModelContext.init(testing.allocator);
    defer mc.deinit();
    mc.loadOrBundle(root);

    try testing.expectEqual(LoadSource.legacy_standalone, mc.load_source);
    try testing.expectEqual(@as(?u32, 77777), mc.windowFor("only-mine"));
    try testing.expectEqual(@as(?u32, null), mc.windowFor("claude-opus-4-8"));
    try testing.expect(legacyNoticeForStateRoot(testing.allocator, root) == null);
}

test "read failure falls back to built-in table in memory without truncating or modifying path" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "models.toml");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "models.toml/keep.txt", .data = "do-not-touch" });
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(root);

    var mc = ModelContext.init(testing.allocator);
    defer mc.deinit();
    mc.loadOrBundle(root);

    try testing.expectEqual(LoadSource.builtin_read_error, mc.load_source);
    try testing.expectEqual(@as(?u32, 1000000), mc.windowFor("claude-opus-4-8"));
    try testing.expect(legacyNoticeForStateRoot(testing.allocator, root) == null);
    const kept = try tmp.dir.readFileAlloc(testing.io, "models.toml/keep.txt", testing.allocator, .limited(64));
    defer testing.allocator.free(kept);
    try testing.expectEqualStrings("do-not-touch", kept);

    if (builtin.os.tag != .windows and std.c.geteuid() != 0) {
        var tmp2 = testing.tmpDir(.{});
        defer tmp2.cleanup();
        const sentinel = "[models]\n\"keep-me\" = 42000\n";
        try tmp2.dir.writeFile(testing.io, .{ .sub_path = "models.toml", .data = sentinel });
        const root2 = try tmp2.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
        defer testing.allocator.free(root2);
        const path_z = try std.fmt.allocPrintSentinel(testing.allocator, "{s}/models.toml", .{root2}, 0);
        defer testing.allocator.free(path_z);
        try testing.expectEqual(@as(c_int, 0), pfs.chmod(path_z.ptr, 0o000));
        defer _ = pfs.chmod(path_z.ptr, 0o644);

        var mc2 = ModelContext.init(testing.allocator);
        defer mc2.deinit();
        mc2.loadOrBundle(root2);

        try testing.expectEqual(LoadSource.builtin_read_error, mc2.load_source);
        try testing.expectEqual(@as(?u32, 1000000), mc2.windowFor("claude-opus-4-8"));
        try testing.expectEqual(@as(c_int, 0), pfs.chmod(path_z.ptr, 0o644));
        const after = try tmp2.dir.readFileAlloc(testing.io, "models.toml", testing.allocator, .limited(64));
        defer testing.allocator.free(after);
        try testing.expectEqualStrings(sentinel, after);
    }
}

test "bundled revision registry matches current model_context_default.toml and retains all shipped revisions" {
    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(BUNDLED, &digest, .{});
    const current_hex = std.fmt.bytesToHex(digest, .lower);
    const latest = KNOWN_BUNDLED_REVISIONS[KNOWN_BUNDLED_REVISIONS.len - 1];
    if (latest.len != BUNDLED.len or !std.mem.eql(u8, &latest.sha256, &current_hex)) {
        std.debug.print(
            "model_context_default.toml changed (len={d}, sha256={s}); keep all prior entries in KNOWN_BUNDLED_REVISIONS and append the new revision.\n",
            .{ BUNDLED.len, &current_hex },
        );
        return error.UnregisteredBundledModelContextRevision;
    }

    const required_shipped = [_][64]u8{
        "afe0128fd3817840859a742782933faa16bb918825dbdc64e1d2abaa74711ef2".*,
        "7ae4e3826f81ca0f67323ac7e325b8ff214b79563752da06c7bdf2a6edb99d76".*,
        "9f6dff2143731a8c13a992f5b860f8d08962b3eb2668e2dc804c742fb348d382".*,
    };
    for (required_shipped) |req| {
        var found = false;
        for (KNOWN_BUNDLED_REVISIONS) |rev| {
            if (std.mem.eql(u8, &rev.sha256, &req)) {
                found = true;
                break;
            }
        }
        try testing.expect(found);
    }

    for (KNOWN_BUNDLED_REVISIONS, 0..) |a, i| {
        for (KNOWN_BUNDLED_REVISIONS[i + 1 ..]) |b| {
            try testing.expect(!std.mem.eql(u8, &a.sha256, &b.sha256));
        }
    }

    try testing.expect(isKnownBundledBytes(HISTORICAL_V1_2C7832EFA8));
    try testing.expect(isKnownBundledBytes(HISTORICAL_V2_0BBE106089));
    try testing.expect(isKnownBundledBytes(BUNDLED));
}
