//! Settings 聚合 + 优先级合并 + 评估。
//!
//! 5 层优先级(高 → 低):
//!   1. Managed       /Library/Application Support/ClaudeCode/managed-settings.json
//!                    /etc/claude-code/managed-settings.json
//!   2. CLI           --settings <path>(显式)+ --allowedTools / --disallowedTools
//!   3. Local project <project>/.claude/settings.local.json
//!   4. Shared project <project>/.claude/settings.json
//!   5. User          ~/.claude/settings.json
//!
//! 评估语义(对齐 Claude Code permissions.md):
//!   - **Deny 优先**:任意层 deny 命中 → 整体 deny,搜索停止
//!   - 否则寻找 allow:任意层 allow → 整体 allow
//!   - 否则寻找 ask:任意层 ask → 整体 ask
//!   - 都没命中 → 由 mode 默认(undecided,交回 mode-decision)
//!
//! 不在本模块:
//!   - mode 默认决策(.default/.accept_edits/...):见 permission/decision.zig
//!   - protected paths 内建清单(Edit/Write to .git/.bashrc):见 settings.zig
//!     的 PROTECTED_PATHS + evaluate() 入口前置短路
//!   - sandbox 配置:同 settings 文件里 sandbox.* 段(Stage C 再处理)

const std = @import("std");
const rule_spec = @import("rule_spec.zig");
const mode_mod = @import("mode.zig");

// ============================================================================
// Settings 数据结构
// ============================================================================

/// 单条规则字符串 + 来源层级(便于 debug)。
pub const Rule = struct {
    raw: []const u8,
    spec: rule_spec.RuleSpec,
    source: Source,
};

pub const Source = enum { managed, cli, local_project, shared_project, user, builtin, host };

pub const RuleSetInput = struct {
    allow: []const []const u8 = &.{},
    ask: []const []const u8 = &.{},
    deny: []const []const u8 = &.{},

    pub fn isEmpty(self: RuleSetInput) bool {
        return self.allow.len == 0 and self.ask.len == 0 and self.deny.len == 0;
    }
};

pub const RuleSetLimits = struct {
    max_rules: usize = 1024,
    max_rule_bytes: usize = 64 * 1024,
    max_total_bytes: usize = 1024 * 1024,
};

pub const RuleSetError = error{
    OutOfMemory,
    ResourceLimit,
    InvalidRule,
};

/// 单层 permissions 段(从一个 JSON 文件里解析)。
pub const Layer = struct {
    source: Source,
    allow: []const Rule,
    ask: []const Rule,
    deny: []const Rule,
    additional_directories: []const []const u8 = &.{},
    disable_bypass_permissions_mode: bool = false,
    disable_auto_mode: bool = false,
    default_mode: ?mode_mod.Mode = null,

    pub fn deinit(self: Layer, allocator: std.mem.Allocator) void {
        freeRules(allocator, self.allow);
        freeRules(allocator, self.ask);
        freeRules(allocator, self.deny);
        for (self.additional_directories) |dir| allocator.free(dir);
        allocator.free(self.additional_directories);
    }
};

/// 聚合后的 settings(所有层合在一起,按 source 区分)。
pub const MergedSettings = struct {
    layers: []const Layer,
    allocator: std.mem.Allocator,

    pub fn deinit(self: *MergedSettings) void {
        for (self.layers) |layer| layer.deinit(self.allocator);
        self.allocator.free(self.layers);
    }

    /// 是否设置了 disableBypassPermissionsMode(任意层)
    pub fn isBypassDisabled(self: *const MergedSettings) bool {
        for (self.layers) |L| if (L.disable_bypass_permissions_mode) return true;
        return false;
    }

    pub fn isAutoModeDisabled(self: *const MergedSettings) bool {
        for (self.layers) |L| if (L.disable_auto_mode) return true;
        return false;
    }

    fn defaultMode(self: *const MergedSettings) ?mode_mod.Mode {
        for (self.layers) |L| if (L.default_mode) |m| return m;
        return null;
    }

    /// Whether these settings let anything run in mode `m`.
    /// `disableBypassPermissionsMode` and `disableAutoMode` (any layer) are
    /// hard constraints, and `disableBypassPermissionsMode` (or a broken
    /// layer) refuses `auto` too; historical aliases are judged by what they mean
    /// (`bypass` is bypass_permissions). The single rule behind both
    /// `PermissionContext.modeAllowed` (setters refuse such a mode) and
    /// `decision.effectiveMode` (a decision never runs under it).
    pub fn allowsMode(self: *const MergedSettings, m: mode_mod.Mode) bool {
        return switch (mode_mod.canonical(m)) {
            .bypass_permissions => !self.isBypassDisabled(),
            .auto => !self.isAutoModeDisabled() and !self.isBypassDisabled(),
            else => true,
        };
    }

    /// 收集所有 additionalDirectories
    pub fn collectAdditionalDirs(self: *const MergedSettings, alloc: std.mem.Allocator) ![]const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        errdefer out.deinit(alloc);
        for (self.layers) |L| {
            for (L.additional_directories) |d| {
                try out.append(alloc, d);
            }
        }
        return try out.toOwnedSlice(alloc);
    }
};

/// Strict owned builder for Host-imported Session rules. Product settings
/// loading remains tolerant of malformed local files; an ABI transaction must
/// instead reject the entire borrowed input before publication.
pub fn buildRuleSet(
    allocator: std.mem.Allocator,
    input: RuleSetInput,
    limits: RuleSetLimits,
) RuleSetError!MergedSettings {
    var rule_count: usize = 0;
    var total_bytes: usize = 0;
    for ([_][]const []const u8{ input.allow, input.ask, input.deny }) |rules| {
        rule_count = std.math.add(usize, rule_count, rules.len) catch
            return error.ResourceLimit;
        if (rule_count > limits.max_rules) return error.ResourceLimit;
        for (rules) |raw| {
            if (raw.len == 0 or raw.len > limits.max_rule_bytes or
                !std.unicode.utf8ValidateSlice(raw))
                return error.InvalidRule;
            total_bytes = std.math.add(usize, total_bytes, raw.len) catch
                return error.ResourceLimit;
            if (total_bytes > limits.max_total_bytes)
                return error.ResourceLimit;
        }
    }

    const allow = try buildStrictRules(allocator, input.allow);
    errdefer freeRules(allocator, allow);
    const ask = try buildStrictRules(allocator, input.ask);
    errdefer freeRules(allocator, ask);
    const deny = try buildStrictRules(allocator, input.deny);
    errdefer freeRules(allocator, deny);
    const layers = allocator.alloc(Layer, 1) catch return error.OutOfMemory;
    layers[0] = .{
        .source = .host,
        .allow = allow,
        .ask = ask,
        .deny = deny,
    };
    return .{ .layers = layers, .allocator = allocator };
}

fn buildStrictRules(
    allocator: std.mem.Allocator,
    borrowed: []const []const u8,
) RuleSetError![]const Rule {
    var rules: std.ArrayList(Rule) = .empty;
    errdefer {
        for (rules.items) |rule| allocator.free(rule.raw);
        rules.deinit(allocator);
    }
    for (borrowed) |raw| {
        const owned = allocator.dupe(u8, raw) catch return error.OutOfMemory;
        errdefer allocator.free(owned);
        const spec = rule_spec.parseRule(owned) catch return error.InvalidRule;
        rules.append(allocator, .{
            .raw = owned,
            .spec = spec,
            .source = .host,
        }) catch return error.OutOfMemory;
    }
    return rules.toOwnedSlice(allocator) catch return error.OutOfMemory;
}

fn freeRules(allocator: std.mem.Allocator, rules: []const Rule) void {
    for (rules) |rule| allocator.free(rule.raw);
    allocator.free(rules);
}

/// 把 raw additionalDirectories 解析为绝对路径 owned 列表(元素与外层 slice 都由
/// alloc 分配,caller 逐项 free)。规则:绝对原样 / `~` `~/x` 按 home / 相对按 cwd
/// join;无 cwd 可锚定的相对路径**跳过**(留在集外比猜错安全)。不 realpath
/// (目录可以尚不存在;词法归一化由消费侧 rule_spec.isInWorkingDirs 做)。
/// App.rebuildAdditionalDirs 的可测 seam。
pub fn resolveAdditionalDirs(
    alloc: std.mem.Allocator,
    raw: []const []const u8,
    cwd: []const u8,
    home: []const u8,
) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (out.items) |d| alloc.free(d);
        out.deinit(alloc);
    }
    for (raw) |d| {
        if (d.len == 0) continue;
        const abs: []const u8 = blk: {
            if (std.fs.path.isAbsolute(d)) break :blk try alloc.dupe(u8, d);
            if (std.mem.eql(u8, d, "~") and home.len > 0) break :blk try alloc.dupe(u8, home);
            if (std.mem.startsWith(u8, d, "~/") and home.len > 0)
                break :blk try std.fmt.allocPrint(alloc, "{s}/{s}", .{ home, d[2..] });
            if (cwd.len > 0)
                break :blk try std.fmt.allocPrint(alloc, "{s}/{s}", .{ cwd, d });
            continue;
        };
        errdefer alloc.free(abs);
        try out.append(alloc, abs);
    }
    return try out.toOwnedSlice(alloc);
}

// ============================================================================
// Protected paths(内建,不可被 settings 覆盖)
// ============================================================================

/// 即便没 deny 规则,Edit/Write 命中这些 path → 必须 ask(无 auto-allow)。
/// 对齐 Claude Code 文档"Protected paths"段。
pub const PROTECTED_PATHS = [_][]const u8{
    ".git/",
    ".gitignore",
    ".vscode/",
    ".idea/",
    ".env",
    ".env.local",
    ".env.production",
    ".bashrc",
    ".bash_profile",
    ".zshrc",
    ".zprofile",
    ".profile",
    ".npmrc",
    ".yarnrc",
    ".ssh/",
    ".aws/",
    ".docker/config.json",
    ".kube/config",
    ".gnupg/",
    ".pypirc",
};

pub fn isProtectedPath(path: []const u8) bool {
    inline for (PROTECTED_PATHS) |entry| {
        const matched = if (comptime std.mem.endsWith(u8, entry, "/"))
            hasProtectedSegment(path, entry[0 .. entry.len - 1])
        else
            endsWithProtectedSegments(path, entry);
        if (matched) return true;
    }
    return false;
}

pub fn isProtectedSessionPath(sessions_root: []const u8, path: []const u8) bool {
    if (sessions_root.len == 0 or path.len == 0) return false;
    const root_kind = sessionPathRootKind(sessions_root);
    const path_kind = sessionPathRootKind(path);
    if (root_kind == .relative or root_kind != path_kind) return false;
    var sfa = std.heap.stackFallback(4096, std.heap.page_allocator);
    const alloc = sfa.get();
    var root_segs = collectSessionSegments(alloc, sessions_root, root_kind) catch return true;
    defer root_segs.deinit(alloc);
    var path_segs = collectSessionSegments(alloc, path, path_kind) catch return true;
    defer path_segs.deinit(alloc);
    const root_items = root_segs.items;
    const path_items = path_segs.items;
    if (root_items.len == 0 or path_items.len < root_items.len + 3) return false;
    for (root_items, path_items[0..root_items.len], 0..) |expected, got, i| {
        const matches = if (root_kind == .drive and i == 0)
            std.ascii.eqlIgnoreCase(got, expected)
        else
            segmentNames(got, expected);
        if (!matches) return false;
    }
    if (!segmentNames(path_items[root_items.len], "projects")) return false;
    const leaf = path_items[path_items.len - 1];
    return segmentNames(leaf, "meta.json") or segmentNames(leaf, "session.lock");
}

const SessionPathRootKind = enum { relative, posix, drive, unc };

fn stripSessionVerbatim(path: []const u8) []const u8 {
    if (!std.mem.startsWith(u8, path, "\\\\?\\")) return path;
    if (path.len >= 8 and std.ascii.eqlIgnoreCase(path[4..8], "UNC\\")) return path[8..];
    return path[4..];
}

fn sessionPathRootKind(path: []const u8) SessionPathRootKind {
    if (std.mem.startsWith(u8, path, "\\\\?\\")) {
        if (path.len >= 8 and std.ascii.eqlIgnoreCase(path[4..8], "UNC\\")) return .unc;
        const rest = path[4..];
        if (rest.len >= 2 and std.ascii.isAlphabetic(rest[0]) and rest[1] == ':') return .drive;
        return .relative;
    }
    if (path.len >= 2 and std.ascii.isAlphabetic(path[0]) and path[1] == ':') {
        if (path.len >= 3 and isPathSeparator(path[2])) return .drive;
        return .relative;
    }
    if (path.len >= 2 and isPathSeparator(path[0]) and isPathSeparator(path[1])) return .unc;
    if (path.len >= 1 and path[0] == '/') return .posix;
    return .relative;
}

fn collectSessionSegments(
    alloc: std.mem.Allocator,
    path: []const u8,
    root_kind: SessionPathRootKind,
) error{OutOfMemory}!std.ArrayList([]const u8) {
    const trimmed = stripSessionVerbatim(path);
    const min_pop: usize = switch (root_kind) {
        .drive => 1,
        .unc => 2,
        .posix, .relative => 0,
    };
    var out: std.ArrayList([]const u8) = .empty;
    errdefer out.deinit(alloc);
    var it = std.mem.tokenizeAny(u8, trimmed, "/\\");
    while (it.next()) |seg| {
        if (std.mem.eql(u8, seg, ".")) continue;
        if (std.mem.eql(u8, seg, "..")) {
            if (out.items.len > min_pop) _ = out.pop();
            continue;
        }
        try out.append(alloc, seg);
    }
    return out;
}

fn hasProtectedSegment(path: []const u8, name: []const u8) bool {
    var segments = SegmentsBackward{ .path = path };
    while (segments.next()) |segment| {
        if (segmentNames(segment, name)) return true;
    }
    return false;
}

fn endsWithProtectedSegments(path: []const u8, entry: []const u8) bool {
    var segments = SegmentsBackward{ .path = path };
    var names = std.mem.splitBackwardsScalar(u8, entry, '/');
    while (names.next()) |name| {
        const segment = segments.next() orelse return false;
        if (!segmentNames(segment, name)) return false;
    }
    return true;
}

const SegmentsBackward = struct {
    path: []const u8,
    end: ?usize = null,

    fn next(self: *SegmentsBackward) ?[]const u8 {
        var end = self.end orelse self.path.len;
        while (end > 0) {
            var start = end;
            while (start > 0 and !isPathSeparator(self.path[start - 1])) start -= 1;
            const segment = self.path[start..end];
            end = start -| 1;
            self.end = end;
            if (segment.len == 0 or std.mem.eql(u8, segment, ".")) continue;
            return segment;
        }
        self.end = 0;
        return null;
    }
};

fn isPathSeparator(byte: u8) bool {
    return byte == '/' or byte == '\\';
}

fn segmentNames(segment: []const u8, name: []const u8) bool {
    if (openedNameMatches(segment, name)) return true;
    const drive_relative = segment.len > 2 and std.ascii.isAlphabetic(segment[0]) and segment[1] == ':';
    return drive_relative and openedNameMatches(segment[2..], name);
}

fn openedNameMatches(segment: []const u8, name: []const u8) bool {
    const stream_start = std.mem.indexOfScalar(u8, segment, ':') orelse segment.len;
    const opened = std.mem.trimEnd(u8, segment[0..stream_start], ". ");
    var index: usize = 0;
    var matched: usize = 0;
    while (index < opened.len) {
        const folded = foldedLetters(opened[index..]);
        if (folded.ascii.len > name.len - matched) return false;
        for (folded.ascii, name[matched..][0..folded.ascii.len]) |got, expected| {
            if (got != std.ascii.toLower(expected)) return false;
        }
        matched += folded.ascii.len;
        index += folded.len;
    }
    return matched == name.len;
}

const FoldedLetters = struct { ascii: []const u8, len: usize };

const lowered_bytes: [256]u8 = blk: {
    var table: [256]u8 = undefined;
    for (&table, 0..) |*byte, value| byte.* = std.ascii.toLower(@intCast(value));
    break :blk table;
};

fn foldedLetters(rest: []const u8) FoldedLetters {
    const lookalikes = [_]struct { utf8: []const u8, ascii: []const u8 }{
        .{ .utf8 = "\u{130}", .ascii = "i" },
        .{ .utf8 = "\u{131}", .ascii = "i" },
        .{ .utf8 = "\u{17F}", .ascii = "s" },
        .{ .utf8 = "\u{212A}", .ascii = "k" },
        .{ .utf8 = "\u{DF}", .ascii = "ss" },
        .{ .utf8 = "\u{1E9E}", .ascii = "ss" },
        .{ .utf8 = "\u{FB00}", .ascii = "ff" },
        .{ .utf8 = "\u{FB01}", .ascii = "fi" },
        .{ .utf8 = "\u{FB02}", .ascii = "fl" },
        .{ .utf8 = "\u{FB03}", .ascii = "ffi" },
        .{ .utf8 = "\u{FB04}", .ascii = "ffl" },
        .{ .utf8 = "\u{FB05}", .ascii = "st" },
        .{ .utf8 = "\u{FB06}", .ascii = "st" },
    };
    for (lookalikes) |lookalike| {
        if (std.mem.startsWith(u8, rest, lookalike.utf8)) return .{ .ascii = lookalike.ascii, .len = lookalike.utf8.len };
    }
    return .{ .ascii = lowered_bytes[rest[0]..][0..1], .len = 1 };
}

// ============================================================================
// 评估
// ============================================================================

pub const Decision = enum { allow, ask, deny, undecided };

/// 评估一个工具调用:在 settings 多层里按 deny→allow→ask 顺序找命中。
pub fn evaluate(
    s: *const MergedSettings,
    mctx: *const rule_spec.MatchContext,
    tool_name: []const u8,
    args: []const u8,
) Decision {
    // 先扫所有层的 deny(deny 优先)— symlink 任一路径匹配即触发
    for (s.layers) |L| {
        for (L.deny) |r| {
            if (rule_spec.matchesMode(&r.spec, mctx, tool_name, args, .deny)) return .deny;
        }
    }
    // 再扫所有层的 allow — symlink 要求原路径 + target 双匹配
    for (s.layers) |L| {
        for (L.allow) |r| {
            if (rule_spec.matchesMode(&r.spec, mctx, tool_name, args, .allow)) return .allow;
        }
    }
    // 最后 ask
    for (s.layers) |L| {
        for (L.ask) |r| {
            if (rule_spec.matchesMode(&r.spec, mctx, tool_name, args, .ask)) return .ask;
        }
    }
    return .undecided;
}

// ============================================================================
// Layer 解析(从 std.json.Value 转 Layer)
// ============================================================================

pub fn parseLayer(
    alloc: std.mem.Allocator,
    source: Source,
    root: std.json.Value,
) !Layer {
    if (root != .object) return Layer{
        .source = source,
        .allow = &.{},
        .ask = &.{},
        .deny = &.{},
    };

    var allow_l: std.ArrayList(Rule) = .empty;
    errdefer deinitRuleList(alloc, &allow_l);
    var ask_l: std.ArrayList(Rule) = .empty;
    errdefer deinitRuleList(alloc, &ask_l);
    var deny_l: std.ArrayList(Rule) = .empty;
    errdefer deinitRuleList(alloc, &deny_l);
    var dirs_l: std.ArrayList([]const u8) = .empty;
    errdefer deinitDirectoryList(alloc, &dirs_l);

    var disable_bypass = false;
    var disable_auto = false;
    var default_mode: ?mode_mod.Mode = null;

    if (root.object.get("permissions")) |p| {
        if (p == .object) {
            try collectArray(alloc, p.object.get("allow"), source, &allow_l);
            try collectArray(alloc, p.object.get("ask"), source, &ask_l);
            try collectArray(alloc, p.object.get("deny"), source, &deny_l);

            if (p.object.get("additionalDirectories")) |ad| {
                if (ad == .array) {
                    for (ad.array.items) |item| {
                        if (item == .string) {
                            try appendDirectory(alloc, &dirs_l, item.string);
                        }
                    }
                }
            }

            if (p.object.get("disableBypassPermissionsMode")) |v| {
                disable_bypass = v != .bool or v.bool;
            }
            if (p.object.get("disableAutoMode")) |v| {
                disable_auto = v != .bool or v.bool;
            }
            if (p.object.get("defaultMode")) |v| {
                default_mode = if (v == .string) mode_mod.parse(v.string) else .default;
            }
        }
    }

    var layer = try finishLayer(alloc, source, &allow_l, &ask_l, &deny_l, &dirs_l);
    layer.disable_bypass_permissions_mode = disable_bypass;
    layer.disable_auto_mode = disable_auto;
    layer.default_mode = default_mode;
    return layer;
}

const startup_default: mode_mod.Mode = .bypass_permissions;

pub fn brokenLayer(source: Source) Layer {
    return .{
        .source = source,
        .allow = &.{},
        .ask = &.{},
        .deny = &.{},
        .disable_bypass_permissions_mode = true,
        .disable_auto_mode = true,
        .default_mode = .default,
    };
}

pub fn startupMode(settings: ?*const MergedSettings) mode_mod.Mode {
    const merged = settings orelse return startup_default;
    const requested = merged.defaultMode() orelse startup_default;
    return if (merged.allowsMode(requested)) requested else .default;
}

fn collectArray(
    alloc: std.mem.Allocator,
    maybe_v: ?std.json.Value,
    source: Source,
    out: *std.ArrayList(Rule),
) !void {
    const v = maybe_v orelse return;
    if (v != .array) return;
    for (v.array.items) |item| {
        if (item != .string) continue;
        const raw = try alloc.dupe(u8, item.string);
        errdefer alloc.free(raw);
        const spec = rule_spec.parseRule(raw) catch {
            alloc.free(raw);
            continue;
        };
        try out.append(alloc, .{ .raw = raw, .spec = spec, .source = source });
    }
}

/// 从逗号分隔的 CLI 字符串构建一个 Layer。
/// allow_csv/ask_csv/deny_csv/dirs_csv 任一为 null/空就跳过。
/// 用于 --allowedTools / --disallowedTools / --add-dir。
pub fn buildInlineLayer(
    alloc: std.mem.Allocator,
    source: Source,
    allow_csv: ?[]const u8,
    ask_csv: ?[]const u8,
    deny_csv: ?[]const u8,
    dirs_nul: ?[]const u8,
) !Layer {
    var allow_l: std.ArrayList(Rule) = .empty;
    errdefer deinitRuleList(alloc, &allow_l);
    var ask_l: std.ArrayList(Rule) = .empty;
    errdefer deinitRuleList(alloc, &ask_l);
    var deny_l: std.ArrayList(Rule) = .empty;
    errdefer deinitRuleList(alloc, &deny_l);
    var dirs_l: std.ArrayList([]const u8) = .empty;
    errdefer deinitDirectoryList(alloc, &dirs_l);

    try collectCsv(alloc, allow_csv, ',', source, &allow_l);
    try collectCsv(alloc, ask_csv, ',', source, &ask_l);
    try collectCsv(alloc, deny_csv, ',', source, &deny_l);

    if (dirs_nul) |d| {
        var it = std.mem.splitScalar(u8, d, 0);
        while (it.next()) |seg| {
            const t = std.mem.trim(u8, seg, " \t");
            if (t.len == 0) continue;
            try appendDirectory(alloc, &dirs_l, t);
        }
    }

    return finishLayer(alloc, source, &allow_l, &ask_l, &deny_l, &dirs_l);
}

fn deinitRuleList(allocator: std.mem.Allocator, list: *std.ArrayList(Rule)) void {
    for (list.items) |rule| allocator.free(rule.raw);
    list.deinit(allocator);
}

fn deinitDirectoryList(allocator: std.mem.Allocator, list: *std.ArrayList([]const u8)) void {
    for (list.items) |dir| allocator.free(dir);
    list.deinit(allocator);
}

fn appendDirectory(allocator: std.mem.Allocator, list: *std.ArrayList([]const u8), value: []const u8) !void {
    const owned = try allocator.dupe(u8, value);
    errdefer allocator.free(owned);
    try list.append(allocator, owned);
}

fn finishLayer(allocator: std.mem.Allocator, source: Source, allow_list: *std.ArrayList(Rule), ask_list: *std.ArrayList(Rule), deny_list: *std.ArrayList(Rule), dirs: *std.ArrayList([]const u8)) !Layer {
    const allow = try allow_list.toOwnedSlice(allocator);
    errdefer freeRules(allocator, allow);
    const ask = try ask_list.toOwnedSlice(allocator);
    errdefer freeRules(allocator, ask);
    const deny = try deny_list.toOwnedSlice(allocator);
    errdefer freeRules(allocator, deny);
    return .{
        .source = source,
        .allow = allow,
        .ask = ask,
        .deny = deny,
        .additional_directories = try dirs.toOwnedSlice(allocator),
    };
}

fn collectCsv(
    alloc: std.mem.Allocator,
    csv: ?[]const u8,
    sep: u8,
    source: Source,
    out: *std.ArrayList(Rule),
) !void {
    const s = csv orelse return;
    var it = std.mem.splitScalar(u8, s, sep);
    while (it.next()) |seg| {
        const t = std.mem.trim(u8, seg, " \t");
        if (t.len == 0) continue;
        const raw = try alloc.dupe(u8, t);
        errdefer alloc.free(raw);
        const spec = rule_spec.parseRule(raw) catch {
            alloc.free(raw);
            continue;
        };
        try out.append(alloc, .{ .raw = raw, .spec = spec, .source = source });
    }
}

test "settings files layer allocation failures are rolled back" {
    const Build = struct {
        fn run(allocator: std.mem.Allocator) !void {
            var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator,
                \\{"permissions":{"allow":["Read","Bash(ls"],"ask":["Bash"],"deny":["Write"],"additionalDirectories":["extra","other"]}}
            , .{});
            defer parsed.deinit();
            const layer = try parseLayer(allocator, .shared_project, parsed.value);
            defer layer.deinit(allocator);
            const inline_layer = try buildInlineLayer(allocator, .cli, "Read,Write", "Bash", "Edit", "extra\x00other");
            defer inline_layer.deinit(allocator);
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Build.run, .{});
}

test "Host rule set builder is strict owned and canonical" {
    var allow_rule = [_]u8{ 'B', 'a', 's', 'h' };
    const deny_rule = "Write(.env)";
    var rules = try buildRuleSet(std.testing.allocator, .{
        .allow = &.{&allow_rule},
        .deny = &.{deny_rule},
    }, .{});
    defer rules.deinit();
    allow_rule[0] = 'X';

    const mctx = rule_spec.MatchContext{
        .cwd = "/project",
        .project_root = "/project",
        .home = "/home/test",
        .alloc = std.testing.allocator,
    };
    try std.testing.expectEqual(
        Decision.allow,
        evaluate(&rules, &mctx, "Bash", "{\"command\":\"echo ok\"}"),
    );
    try std.testing.expectEqual(
        Decision.deny,
        evaluate(&rules, &mctx, "Write", "{\"file_path\":\"/project/.env\"}"),
    );
}

test "Host rule set builder rejects malformed UTF-8 syntax and limits" {
    try std.testing.expectError(error.InvalidRule, buildRuleSet(
        std.testing.allocator,
        .{ .allow = &.{"Bash("} },
        .{},
    ));
    try std.testing.expectError(error.InvalidRule, buildRuleSet(
        std.testing.allocator,
        .{ .allow = &.{&[_]u8{0xff}} },
        .{},
    ));
    try std.testing.expectError(error.ResourceLimit, buildRuleSet(
        std.testing.allocator,
        .{ .allow = &.{ "Read", "Write" } },
        .{ .max_rules = 1 },
    ));
}

// ============================================================================
// Tests
// ============================================================================

const testing = std.testing;

test "isProtectedPath: env / git / ssh" {
    try testing.expect(isProtectedPath("/home/u/.bashrc"));
    try testing.expect(isProtectedPath(".bashrc"));
    try testing.expect(isProtectedPath("/proj/.env"));
    try testing.expect(isProtectedPath("/proj/.env.local"));
    try testing.expect(isProtectedPath("/proj/.git/config"));
    try testing.expect(isProtectedPath("/proj/sub/.git/HEAD"));
    try testing.expect(isProtectedPath("/home/u/.ssh/id_rsa"));
    try testing.expect(!isProtectedPath("/proj/src/main.zig"));
    try testing.expect(!isProtectedPath("/proj/git-helper.sh")); // git- 不算 .git
}

fn expectProtected(expected: bool, path: []const u8) !void {
    testing.expectEqual(expected, isProtectedPath(path)) catch |err| {
        std.debug.print("path: {s}\n", .{path});
        return err;
    };
}

test "#1558 isProtectedPath reads both separators and ignores ASCII case on every platform" {
    for ([_][]const u8{
        ".ENV",
        ".Env.Local",
        ".git\\config",
        ".GIT/config",
        "sub\\.git\\HEAD",
        ".SSH\\id_rsa",
        "C:\\repo\\.Git\\config",
        "C:/repo/.ENV.PRODUCTION",
        "/proj/.GITIGNORE",
        "/proj/sub\\.Git",
        "/home/u/.Bashrc",
        "\\\\?\\C:\\repo\\.git\\HEAD",
    }) |path| try expectProtected(true, path);
    for ([_][]const u8{
        "src\\main.zig",
        "git-helper.sh",
        "/proj/src/.envrc",
        "/proj/.environment",
        "/proj/my.git/config",
        "/proj/.github/workflows/ci.yml",
        "/proj/docs\\git\\config",
    }) |path| try expectProtected(false, path);
}

test "#1558 isProtectedPath ignores the trailing dots and spaces Windows drops from a name" {
    for ([_][]const u8{
        "/proj/.env.",
        "/proj/.env ",
        "/proj/.env. . ",
        "C:\\repo\\.git.\\config",
        "C:\\repo\\.git \\config",
        "/home/u/.ssh../id_rsa",
    }) |path| try expectProtected(true, path);
    for ([_][]const u8{ "/proj/.envy", "/proj/..env", "/proj/.e nv", "/proj/.env.bak" }) |path| try expectProtected(false, path);
}

test "#1558 isProtectedPath reads an NTFS alternate data stream as the file it belongs to" {
    for ([_][]const u8{
        "/proj/.env::$DATA",
        "/proj/.env:stream",
        "C:\\repo\\.env:stream:$DATA",
        "/proj/.git:stream/config",
        "/home/u/.bashrc:x",
    }) |path| try expectProtected(true, path);
    for ([_][]const u8{ "/proj/env:stream", "/proj/a:.envy" }) |path| try expectProtected(false, path);
}

test "#1558 isProtectedPath reads a drive-relative path as the name after the drive" {
    for ([_][]const u8{
        "C:.env",
        "c:.ENV",
        "C:.git\\config",
        "D:.ssh/id_rsa",
        "/proj/C:.env",
        "C:.kube\\config",
    }) |path| try expectProtected(true, path);
    for ([_][]const u8{ "C:env", "C:", "C:\\repo\\src\\main.zig", "1:.env" }) |path| try expectProtected(false, path);
}

test "#1558 isProtectedPath folds the non-ASCII letters whose case mapping is ASCII" {
    for ([_][]const u8{
        "/proj/.\u{17F}sh/id_rsa",
        "/proj/.g\u{131}t/config",
        "/proj/.G\u{130}T/config",
        "/home/u/.\u{212A}ube/config",
    }) |path| try expectProtected(true, path);
    try expectProtected(false, "/proj/.g\u{EF}t/config");
}

test "isProtectedPath folds the letters a case-insensitive volume reads as several ASCII letters" {
    for ([_][]const u8{
        "/home/u/.pro\u{FB01}le",
        "/home/u/.bash_pro\u{FB01}le",
        "/home/u/.zpro\u{FB01}le",
        "/home/u/.\u{DF}h/authorized_keys",
        "/home/u/.\u{1E9E}H/id_rsa",
        "/home/u/.kube/con\u{FB01}g",
        "/home/u/.docker/con\u{FB01}g.json",
        "/proj/.git/con\u{FB01}g",
        "/home/u/.\u{17F}\u{17F}h/id_rsa",
    }) |path| try expectProtected(true, path);
    for ([_][]const u8{
        "/home/u/.pro\u{FB02}le",
        "/home/u/.\u{DF}sh/id_rsa",
        "/home/u/.kube/con\u{FB01}gs",
        "/home/u/.pro\u{FB01}",
        "/proj/\u{FB06}uff",
    }) |path| try expectProtected(false, path);
}

test "#1558 isProtectedPath matches a multi-segment entry by the path's trailing segments" {
    for ([_][]const u8{
        ".docker/config.json",
        "/home/u/.docker/config.json",
        ".DOCKER\\config.json",
        "C:\\Users\\u\\.Docker\\Config.JSON",
        ".kube\\config",
        "/home/u/.KUBE/Config",
    }) |path| try expectProtected(true, path);
    for ([_][]const u8{
        "config.json",
        "/home/u/.docker/daemon.json",
        "/home/u/docker/config.json",
        "/home/u/.kube/config.d",
        "/home/u/kube/config",
        "/home/u/.kube",
    }) |path| try expectProtected(false, path);
}

test "isProtectedSessionPath protects meta.json and session.lock under sessions_root/projects only" {
    try testing.expect(isProtectedSessionPath("/shared/sessions", "/shared/sessions/projects/abcd/0001/meta.json"));
    try testing.expect(isProtectedSessionPath("/shared/sessions/", "/shared/sessions/projects/abcd/meta.json"));
    try testing.expect(isProtectedSessionPath("/shared/sessions", "/shared/sessions/projects/abcd/0001/session.lock"));
    try testing.expect(isProtectedSessionPath("/shared/sessions", "/shared/sessions/tmp/../projects/abcd/0001/meta.json"));
    try testing.expect(isProtectedSessionPath("C:\\shared\\sessions", "c:/shared/sessions/PROJECTS/abcd/0001/META.JSON"));
    try testing.expect(isProtectedSessionPath("C:\\shared\\sessions", "\\\\?\\C:\\shared\\sessions\\projects\\abcd\\0001\\session.lock.:$DATA"));
    try testing.expect(isProtectedSessionPath("/shared/sessions", "/shared/sessions/projects/abcd/0001/meta.json. "));
    try testing.expect(!isProtectedSessionPath("", "/shared/sessions/projects/abcd/0001/meta.json"));
    try testing.expect(!isProtectedSessionPath("/shared/sessions", "shared/sessions/projects/abcd/0001/meta.json"));
    try testing.expect(!isProtectedSessionPath("/shared/sessions", "/shared/sessions/projects/../other/0001/meta.json"));
    try testing.expect(!isProtectedSessionPath("/shared/sessions", "/shared/sessions-other/projects/abcd/0001/meta.json"));
    try testing.expect(!isProtectedSessionPath("/shared/sessions", "/shared/sessions/projects/abcd/0001/transcript.jsonl"));
    try testing.expect(!isProtectedSessionPath("/shared/sessions", "/shared/sessions/projects/meta.json"));
    try testing.expect(!isProtectedSessionPath("/shared/sessions", "/repo/meta.json"));
    try testing.expect(!isProtectedSessionPath("/shared/sessions", "/repo/session.lock"));
}

test "isProtectedSessionPath compares a sessions root the way a normalization-insensitive volume does" {
    try testing.expect(isProtectedSessionPath("/data/caf\u{E9}/sessions", "/data/cafe\u{301}/sessions/projects/abcd/0001/meta.json"));
    try testing.expect(isProtectedSessionPath("/data/cafe\u{301}/sessions", "/data/CAF\u{C9}/Sessions/projects/abcd/0001/session.lock"));
    try testing.expect(isProtectedSessionPath("/data/\u{434}\u{43E}\u{43A}/sessions", "/data/\u{414}\u{41E}\u{41A}/sessions/projects/abcd/0001/meta.json"));
    try testing.expect(isProtectedSessionPath("/data/sessions", "/data/sessions/projects/abcd/0001/meta.j\u{17F}on"));
    try testing.expect(!isProtectedSessionPath("/data/cafe/sessions", "/data/caf\u{E9}x/sessions/projects/abcd/0001/meta.json"));
}

test "isProtectedSessionPath handles deep paths over 64/128 segments and clamps UNC .. at server/share" {
    const a = testing.allocator;

    var deep_root_buf: std.Io.Writer.Allocating = .init(a);
    defer deep_root_buf.deinit();
    for (0..70) |_| try deep_root_buf.writer.writeAll("/r");
    const deep_root = deep_root_buf.written();
    const deep_root_meta = try std.fmt.allocPrint(a, "{s}/projects/abcd/0001/meta.json", .{deep_root});
    defer a.free(deep_root_meta);
    try testing.expect(isProtectedSessionPath(deep_root, deep_root_meta));

    var deep_path_buf: std.Io.Writer.Allocating = .init(a);
    defer deep_path_buf.deinit();
    try deep_path_buf.writer.writeAll("/shared/sessions/projects");
    for (0..140) |_| try deep_path_buf.writer.writeAll("/d");
    try deep_path_buf.writer.writeAll("/meta.json");
    try testing.expect(isProtectedSessionPath("/shared/sessions", deep_path_buf.written()));

    var deep_other_buf: std.Io.Writer.Allocating = .init(a);
    defer deep_other_buf.deinit();
    try deep_other_buf.writer.writeAll("/work");
    for (0..140) |_| try deep_other_buf.writer.writeAll("/d");
    try deep_other_buf.writer.writeAll("/meta.json");
    try testing.expect(!isProtectedSessionPath("/shared/sessions", deep_other_buf.written()));

    var osc_buf: std.Io.Writer.Allocating = .init(a);
    defer osc_buf.deinit();
    try osc_buf.writer.writeAll("/shared/sessions");
    for (0..75) |_| try osc_buf.writer.writeAll("/tmp/..");
    try osc_buf.writer.writeAll("/projects/abcd/0001/session.lock");
    try testing.expect(isProtectedSessionPath("/shared/sessions", osc_buf.written()));

    try testing.expect(isProtectedSessionPath("\\\\server\\share\\sessions", "\\\\server\\share\\sessions\\projects\\abcd\\0001\\meta.json"));
    try testing.expect(isProtectedSessionPath("\\\\?\\UNC\\server\\share\\sessions", "\\\\server\\share\\sessions\\projects\\abcd\\0001\\meta.json"));
    try testing.expect(isProtectedSessionPath("\\\\server\\share", "\\\\server\\share\\..\\..\\projects\\abcd\\0001\\meta.json"));
    try testing.expect(isProtectedSessionPath("//server/share/sessions", "//server/share/a/../../../sessions/projects/abcd/0001/session.lock"));
    try testing.expect(!isProtectedSessionPath("\\\\other\\share", "\\\\server\\share\\..\\..\\other\\share\\projects\\abcd\\0001\\meta.json"));
    try testing.expect(!isProtectedSessionPath("\\\\server\\share", "\\\\server\\share\\..\\..\\other\\share\\projects\\abcd\\0001\\meta.json"));
}

test "parseLayer: permissions.allow/ask/deny arrays" {
    const src =
        \\{"permissions":{
        \\  "allow":["Bash(git status)", "Read(./**)"],
        \\  "ask":["Bash(npm *)"],
        \\  "deny":["Bash(rm *)", "Write(//*)"]
        \\}}
    ;
    var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, src, .{});
    defer parsed.deinit();
    const L = try parseLayer(testing.allocator, .user, parsed.value);
    defer {
        for (L.allow) |r| testing.allocator.free(r.raw);
        for (L.ask) |r| testing.allocator.free(r.raw);
        for (L.deny) |r| testing.allocator.free(r.raw);
        testing.allocator.free(L.allow);
        testing.allocator.free(L.ask);
        testing.allocator.free(L.deny);
        testing.allocator.free(L.additional_directories);
    }
    try testing.expectEqual(@as(usize, 2), L.allow.len);
    try testing.expectEqual(@as(usize, 1), L.ask.len);
    try testing.expectEqual(@as(usize, 2), L.deny.len);
}

test "parseLayer: additionalDirectories + disable flags" {
    const src =
        \\{"permissions":{
        \\  "additionalDirectories":["/extra/a","/extra/b"],
        \\  "disableBypassPermissionsMode":true,
        \\  "disableAutoMode":true
        \\}}
    ;
    var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, src, .{});
    defer parsed.deinit();
    const L = try parseLayer(testing.allocator, .managed, parsed.value);
    defer {
        for (L.additional_directories) |d| testing.allocator.free(d);
        testing.allocator.free(L.allow);
        testing.allocator.free(L.ask);
        testing.allocator.free(L.deny);
        testing.allocator.free(L.additional_directories);
    }
    try testing.expectEqual(@as(usize, 2), L.additional_directories.len);
    try testing.expectEqualStrings("/extra/a", L.additional_directories[0]);
    try testing.expect(L.disable_bypass_permissions_mode);
    try testing.expect(L.disable_auto_mode);
}

test "evaluate: deny precedence over allow" {
    const alloc = testing.allocator;
    const user_src =
        \\{"permissions":{"allow":["Bash(git *)"]}}
    ;
    const managed_src =
        \\{"permissions":{"deny":["Bash(git push)"]}}
    ;
    var p1 = try std.json.parseFromSlice(std.json.Value, alloc, user_src, .{});
    defer p1.deinit();
    var p2 = try std.json.parseFromSlice(std.json.Value, alloc, managed_src, .{});
    defer p2.deinit();

    const L_user = try parseLayer(alloc, .user, p1.value);
    const L_mgr = try parseLayer(alloc, .managed, p2.value);
    defer {
        for (L_user.allow) |r| alloc.free(r.raw);
        for (L_user.ask) |r| alloc.free(r.raw);
        for (L_user.deny) |r| alloc.free(r.raw);
        alloc.free(L_user.allow);
        alloc.free(L_user.ask);
        alloc.free(L_user.deny);
        alloc.free(L_user.additional_directories);
        for (L_mgr.allow) |r| alloc.free(r.raw);
        for (L_mgr.ask) |r| alloc.free(r.raw);
        for (L_mgr.deny) |r| alloc.free(r.raw);
        alloc.free(L_mgr.allow);
        alloc.free(L_mgr.ask);
        alloc.free(L_mgr.deny);
        alloc.free(L_mgr.additional_directories);
    }

    const layers = try alloc.alloc(Layer, 2);
    defer alloc.free(layers);
    layers[0] = L_mgr;
    layers[1] = L_user;
    const s = MergedSettings{ .layers = layers, .allocator = alloc };

    var mctx = rule_spec.MatchContext{};
    // git status:user allow → allow
    try testing.expectEqual(Decision.allow, evaluate(&s, &mctx, "Bash", "{\"command\":\"git status\"}"));
    // git push:managed deny 优先,即使 user allow Bash(git *) → deny
    try testing.expectEqual(Decision.deny, evaluate(&s, &mctx, "Bash", "{\"command\":\"git push\"}"));
    // git log:user allow → allow
    try testing.expectEqual(Decision.allow, evaluate(&s, &mctx, "Bash", "{\"command\":\"git log\"}"));
    // rm:无规则 → undecided
    try testing.expectEqual(Decision.undecided, evaluate(&s, &mctx, "Bash", "{\"command\":\"rm foo\"}"));
}

fn testMerged(alloc: std.mem.Allocator, sources: []const Source, roots: []const std.json.Value) !MergedSettings {
    const layers = try alloc.alloc(Layer, roots.len);
    var built: usize = 0;
    errdefer {
        for (layers[0..built]) |L| L.deinit(alloc);
        alloc.free(layers);
    }
    for (roots, sources) |root, source| {
        layers[built] = try parseLayer(alloc, source, root);
        built += 1;
    }
    return .{ .layers = layers, .allocator = alloc };
}

test "permissions.defaultMode: the highest layer that sets it wins" {
    const alloc = std.testing.allocator;
    var managed = try std.json.parseFromSlice(std.json.Value, alloc, "{}", .{});
    defer managed.deinit();
    var local = try std.json.parseFromSlice(std.json.Value, alloc, "{\"permissions\":{\"defaultMode\":\"acceptEdits\"}}", .{});
    defer local.deinit();
    var project = try std.json.parseFromSlice(std.json.Value, alloc, "{\"permissions\":{\"defaultMode\":\"dontAsk\"}}", .{});
    defer project.deinit();
    var user = try std.json.parseFromSlice(std.json.Value, alloc, "{\"permissions\":{\"defaultMode\":\"default\"}}", .{});
    defer user.deinit();

    var ms = try testMerged(alloc, &.{ .managed, .local_project, .shared_project, .user }, &.{ managed.value, local.value, project.value, user.value });
    defer ms.deinit();
    try std.testing.expectEqual(mode_mod.Mode.accept_edits, ms.defaultMode().?);

    var managed_set = try std.json.parseFromSlice(std.json.Value, alloc, "{\"permissions\":{\"defaultMode\":\"auto\"}}", .{});
    defer managed_set.deinit();
    var above = try testMerged(alloc, &.{ .managed, .local_project }, &.{ managed_set.value, local.value });
    defer above.deinit();
    try std.testing.expectEqual(mode_mod.Mode.auto, above.defaultMode().?);

    var none = try testMerged(alloc, &.{ .managed, .user }, &.{ managed.value, managed.value });
    defer none.deinit();
    try std.testing.expect(none.defaultMode() == null);
}

test "startupMode: settings value, else product default bypassPermissions" {
    const alloc = std.testing.allocator;
    var empty = try std.json.parseFromSlice(std.json.Value, alloc, "{}", .{});
    defer empty.deinit();
    var none = try testMerged(alloc, &.{.user}, &.{empty.value});
    defer none.deinit();
    try std.testing.expectEqual(mode_mod.Mode.bypass_permissions, startupMode(&none));
    try std.testing.expectEqual(mode_mod.Mode.bypass_permissions, startupMode(null));

    var asked = try std.json.parseFromSlice(std.json.Value, alloc, "{\"permissions\":{\"defaultMode\":\"default\"}}", .{});
    defer asked.deinit();
    var explicit_default = try testMerged(alloc, &.{.user}, &.{asked.value});
    defer explicit_default.deinit();
    try std.testing.expectEqual(mode_mod.Mode.default, startupMode(&explicit_default));

    var accept = try std.json.parseFromSlice(std.json.Value, alloc, "{\"permissions\":{\"defaultMode\":\"acceptEdits\"}}", .{});
    defer accept.deinit();
    var accept_settings = try testMerged(alloc, &.{.shared_project}, &.{accept.value});
    defer accept_settings.deinit();
    try std.testing.expectEqual(mode_mod.Mode.accept_edits, startupMode(&accept_settings));
}

test "startupMode: disableBypassPermissionsMode in any layer falls back to default" {
    const alloc = std.testing.allocator;
    var disabled = try std.json.parseFromSlice(std.json.Value, alloc, "{\"permissions\":{\"disableBypassPermissionsMode\":true}}", .{});
    defer disabled.deinit();
    var empty = try std.json.parseFromSlice(std.json.Value, alloc, "{}", .{});
    defer empty.deinit();
    var off_in_user = try testMerged(alloc, &.{ .shared_project, .user }, &.{ empty.value, disabled.value });
    defer off_in_user.deinit();
    try std.testing.expectEqual(mode_mod.Mode.default, startupMode(&off_in_user));

    var bypass_asked = try std.json.parseFromSlice(std.json.Value, alloc, "{\"permissions\":{\"defaultMode\":\"bypassPermissions\"}}", .{});
    defer bypass_asked.deinit();
    var clamped = try testMerged(alloc, &.{ .local_project, .user }, &.{ bypass_asked.value, disabled.value });
    defer clamped.deinit();
    try std.testing.expectEqual(mode_mod.Mode.default, startupMode(&clamped));
    try std.testing.expect(!clamped.allowsMode(.bypass_permissions));
}

test "disableBypassPermissionsMode alone disables auto too; neither disable leaves auto allowed" {
    const alloc = std.testing.allocator;
    var disabled = try std.json.parseFromSlice(std.json.Value, alloc, "{\"permissions\":{\"defaultMode\":\"auto\",\"disableBypassPermissionsMode\":true}}", .{});
    defer disabled.deinit();
    var bypass_off = try testMerged(alloc, &.{.user}, &.{disabled.value});
    defer bypass_off.deinit();
    try std.testing.expect(!bypass_off.allowsMode(.auto));
    try std.testing.expectEqual(mode_mod.Mode.default, startupMode(&bypass_off));

    var plain = try std.json.parseFromSlice(std.json.Value, alloc, "{\"permissions\":{\"defaultMode\":\"auto\"}}", .{});
    defer plain.deinit();
    var neither = try testMerged(alloc, &.{.user}, &.{plain.value});
    defer neither.deinit();
    try std.testing.expect(neither.allowsMode(.auto));
    try std.testing.expectEqual(mode_mod.Mode.auto, startupMode(&neither));
}

test "defaultMode full_access and full-access start in bypassPermissions; under disableBypassPermissionsMode neither bypass nor auto" {
    const alloc = std.testing.allocator;
    for ([_][]const u8{ "{\"permissions\":{\"defaultMode\":\"full_access\"}}", "{\"permissions\":{\"defaultMode\":\"full-access\"}}" }) |src| {
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, src, .{});
        defer parsed.deinit();
        var merged = try testMerged(alloc, &.{.user}, &.{parsed.value});
        defer merged.deinit();
        try std.testing.expectEqual(mode_mod.Mode.bypass_permissions, startupMode(&merged));
    }
    var off = try std.json.parseFromSlice(std.json.Value, alloc, "{\"permissions\":{\"defaultMode\":\"full_access\",\"disableBypassPermissionsMode\":true}}", .{});
    defer off.deinit();
    var clamped = try testMerged(alloc, &.{.user}, &.{off.value});
    defer clamped.deinit();
    try std.testing.expectEqual(mode_mod.Mode.default, startupMode(&clamped));
    try std.testing.expect(!clamped.allowsMode(.bypass_permissions));
    try std.testing.expect(!clamped.allowsMode(.auto));
    var spaced = try std.json.parseFromSlice(std.json.Value, alloc, "{\"permissions\":{\"defaultMode\":\"full access\"}}", .{});
    defer spaced.deinit();
    var display = try testMerged(alloc, &.{.user}, &.{spaced.value});
    defer display.deinit();
    try std.testing.expectEqual(mode_mod.Mode.default, startupMode(&display));
}

test "brokenLayer turns both bypass and auto off" {
    const layer = brokenLayer(.user);
    try std.testing.expect(layer.disable_bypass_permissions_mode);
    try std.testing.expect(layer.disable_auto_mode);
}

test "startupMode: a disabled auto mode is not started either" {
    const alloc = std.testing.allocator;
    var auto_asked = try std.json.parseFromSlice(std.json.Value, alloc, "{\"permissions\":{\"defaultMode\":\"auto\",\"disableAutoMode\":true}}", .{});
    defer auto_asked.deinit();
    var merged = try testMerged(alloc, &.{.user}, &.{auto_asked.value});
    defer merged.deinit();
    try std.testing.expectEqual(mode_mod.Mode.default, startupMode(&merged));
}

test "defaultMode: an unknown name is fail-closed to default, not bypass" {
    const alloc = std.testing.allocator;
    var typo = try std.json.parseFromSlice(std.json.Value, alloc, "{\"permissions\":{\"defaultMode\":\"bypas\"}}", .{});
    defer typo.deinit();
    var merged = try testMerged(alloc, &.{.user}, &.{typo.value});
    defer merged.deinit();
    try std.testing.expectEqual(mode_mod.Mode.default, startupMode(&merged));
}

test "defaultMode: a present value that is not a string is default and outranks a lower layer" {
    const alloc = std.testing.allocator;
    var user = try std.json.parseFromSlice(std.json.Value, alloc, "{\"permissions\":{\"defaultMode\":\"acceptEdits\"}}", .{});
    defer user.deinit();
    for ([_][]const u8{ "{\"permissions\":{\"defaultMode\":null}}", "{\"permissions\":{\"defaultMode\":1}}", "{\"permissions\":{\"defaultMode\":{}}}" }) |src| {
        var higher = try std.json.parseFromSlice(std.json.Value, alloc, src, .{});
        defer higher.deinit();
        var merged = try testMerged(alloc, &.{ .shared_project, .user }, &.{ higher.value, user.value });
        defer merged.deinit();
        try std.testing.expectEqual(mode_mod.Mode.default, startupMode(&merged));
    }
}

test "disableBypassPermissionsMode and disableAutoMode present but not a boolean disable the mode" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { src: []const u8, bypass: bool, auto: bool }{
        .{ .src = "{\"permissions\":{\"disableBypassPermissionsMode\":\"true\",\"disableAutoMode\":\"true\"}}", .bypass = true, .auto = true },
        .{ .src = "{\"permissions\":{\"disableBypassPermissionsMode\":1,\"disableAutoMode\":null}}", .bypass = true, .auto = true },
        .{ .src = "{\"permissions\":{\"disableBypassPermissionsMode\":false,\"disableAutoMode\":false}}", .bypass = false, .auto = false },
    };
    for (cases) |case| {
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, case.src, .{});
        defer parsed.deinit();
        var merged = try testMerged(alloc, &.{.user}, &.{parsed.value});
        defer merged.deinit();
        try std.testing.expectEqual(case.bypass, merged.isBypassDisabled());
        try std.testing.expectEqual(case.auto, merged.isAutoModeDisabled());
    }
}
