//! Tool(specifier) 规则字符串解析 + 匹配。
//!
//! 完整对齐 Claude Code 规则语法;规则语义以本模块类型与
//! tests/component 权限测试为准(早期 PERMISSION_DESIGN 设计稿已移出仓库)。
//!
//! 入口 API:
//!   parseRule("Bash(npm run *)") → RuleSpec{ .tool="Bash", .spec=.{ .bash_pattern="npm run *" } }
//!   matches(spec, tool_name, args) → bool
//!
//! 支持的工具 specifier:
//!   - Bash(pattern)         glob 通配 + word boundary;`:*` 末尾等价 ` *`
//!   - PowerShell(pattern)   同 Bash(cc-zig 短期不实现,占位)
//!   - Read(path)            gitignore 风格,4 路径前缀(//, ~/, /, ./)
//!   - Edit(path)            同 Read
//!   - Write(path)           路径语法同 Edit;规则只匹配它点名的工具(Edit 规则不覆盖 Write)
//!   - WebFetch(domain:x)    域名匹配
//!   - Skill(name) / Skill(name *)
//!   - Agent(name)           subagent type 精确名
//!   - mcp__server           MCP 整 server
//!   - mcp__server__*        MCP server wildcard
//!   - mcp__server__tool     MCP 具体工具
//!
//! 不在本模块:compound 命令拆分、process wrapper 剥离、readonly 内置免询问
//! → 在 bash_parser.zig(下一步)

const std = @import("std");
const tt = @import("metacodes-base").tools.test_tmp; // 测试 fixture 唯一路径(并发隔离)
const pfs = @import("platform").fs;
const mcp_naming = @import("../mcp/naming.zig");
const path_mod = @import("metacodes-base").util.path;
const path_fold = @import("path_fold.zig");

const host_windows = @import("builtin").os.tag == .windows;

pub const Spec = union(enum) {
    /// 整工具(无 specifier 或 `*`)
    all,
    /// Bash glob pattern(含 `*` 任意位置 + word boundary 语义)
    bash_pattern: []const u8,
    /// PowerShell 同 Bash(占位)
    powershell_pattern: []const u8,
    /// Read/Edit/Write 路径 gitignore-style + 4 路径前缀
    path_pattern: PathPattern,
    /// WebFetch 域名
    web_domain: []const u8,
    /// Skill 精确名 + 可选 ` *` 表示前缀
    skill_match: SkillMatch,
    /// Agent subagent type 精确名
    agent_name: []const u8,
    /// MCP `mcp__server__tool` 整路径(`*` 通配 server 和 tool 部分)
    mcp_match: []const u8,
};

pub const PathAnchor = enum {
    /// `//path` 文件系统绝对
    absolute,
    /// `~/path` HOME 相对
    home,
    /// `/path` project root 相对
    project,
    /// `path` 或 `./path` cwd 相对
    cwd,
};

pub const PathPattern = struct {
    anchor: PathAnchor,
    /// 锚点之后的 pattern(已去掉前缀字符)
    glob: []const u8,
};

pub const SkillMatch = struct {
    name: []const u8,
    /// true = `Skill(deploy *)` 形式,name 是前缀;false = exact
    prefix: bool,
};

pub const RuleSpec = struct {
    /// 工具名(如 "Bash" / "Read" / "Edit" / "Skill" / "Agent" / "WebFetch")
    /// MCP 用特殊值 "mcp"(spec.mcp_match 含完整匹配串)
    tool: []const u8,
    spec: Spec,
};

pub const ParseError = error{
    EmptyRule,
    UnterminatedParen,
    InvalidWebFetchSpec,
};

/// 解析一条规则字符串。返回值 borrow 输入(slice 都指 raw),caller 保证 raw 寿命。
pub fn parseRule(raw: []const u8) ParseError!RuleSpec {
    const s = std.mem.trim(u8, raw, " \t");
    if (s.len == 0) return error.EmptyRule;

    // MCP 特殊形式:mcp__... 没括号
    if (std.mem.startsWith(u8, s, "mcp__")) {
        return .{ .tool = "mcp", .spec = .{ .mcp_match = s } };
    }

    // 找括号
    const paren_open = std.mem.indexOfScalar(u8, s, '(');
    if (paren_open == null) {
        // 裸工具名 = 整工具
        return .{ .tool = s, .spec = .all };
    }
    const open = paren_open.?;
    if (s[s.len - 1] != ')') return error.UnterminatedParen;
    const tool = std.mem.trim(u8, s[0..open], " \t");
    var inner = std.mem.trim(u8, s[open + 1 .. s.len - 1], " \t");

    // 空 specifier 或 "*" → 整工具
    if (inner.len == 0 or std.mem.eql(u8, inner, "*")) {
        return .{ .tool = tool, .spec = .all };
    }

    // 按工具名走相应解析
    if (std.mem.eql(u8, tool, "Bash")) {
        return .{ .tool = "Bash", .spec = .{ .bash_pattern = normalizeColonStarSuffix(inner) } };
    }
    if (std.mem.eql(u8, tool, "PowerShell")) {
        return .{ .tool = "PowerShell", .spec = .{ .powershell_pattern = normalizeColonStarSuffix(inner) } };
    }
    if (std.mem.eql(u8, tool, "Read") or std.mem.eql(u8, tool, "Edit") or std.mem.eql(u8, tool, "Write")) {
        const pp = parsePathPattern(inner);
        return .{ .tool = tool, .spec = .{ .path_pattern = pp } };
    }
    if (std.mem.eql(u8, tool, "WebFetch")) {
        if (!std.mem.startsWith(u8, inner, "domain:")) return error.InvalidWebFetchSpec;
        return .{ .tool = "WebFetch", .spec = .{ .web_domain = std.mem.trim(u8, inner[7..], " \t") } };
    }
    if (std.mem.eql(u8, tool, "Skill")) {
        const trimmed = std.mem.trim(u8, inner, " \t");
        if (std.mem.endsWith(u8, trimmed, " *")) {
            const name = std.mem.trim(u8, trimmed[0 .. trimmed.len - 2], " \t");
            return .{ .tool = "Skill", .spec = .{ .skill_match = .{ .name = name, .prefix = true } } };
        }
        return .{ .tool = "Skill", .spec = .{ .skill_match = .{ .name = trimmed, .prefix = false } } };
    }
    if (std.mem.eql(u8, tool, "Agent")) {
        return .{ .tool = "Agent", .spec = .{ .agent_name = inner } };
    }
    // 未知工具:不报错,当 bash-style pattern 处理(以后扩展用)
    return .{ .tool = tool, .spec = .{ .bash_pattern = normalizeColonStarSuffix(inner) } };
}

/// `:*` 末尾等价 ` *`(Claude Code 规范)。
fn normalizeColonStarSuffix(s: []const u8) []const u8 {
    if (std.mem.endsWith(u8, s, ":*")) {
        return s; // 保留原样,matchesBashPattern 处理时检测
    }
    return s;
}

/// 解析路径 pattern 的锚点 + glob 体。
fn parsePathPattern(raw: []const u8) PathPattern {
    if (std.mem.startsWith(u8, raw, "//")) {
        // **P1 修复(安全)**:glob 必须剥掉**两个**前导 `/`,与 matchesPathPattern 的
        // rel(base="/" 后 abs 剥前导 `/`,无前导斜杠)对齐。旧版 raw[1..] 留 `/etc/**`,
        // 而 rel 是 `etc/passwd` → matchGitignoreGlob 前导斜杠恒对不上 → 绝对锚规则**永不匹配**
        // = deny 规则静默 fail-open(硬边界失效,无条件,连 payload 都不用)。
        return .{ .anchor = .absolute, .glob = raw[2..] };
    }
    if (std.mem.startsWith(u8, raw, "~/")) {
        return .{ .anchor = .home, .glob = raw[2..] };
    }
    if (std.mem.startsWith(u8, raw, "/")) {
        return .{ .anchor = .project, .glob = raw[1..] };
    }
    if (std.mem.startsWith(u8, raw, "./")) {
        return .{ .anchor = .cwd, .glob = raw[2..] };
    }
    return .{ .anchor = .cwd, .glob = raw };
}

// ============================================================================
// 匹配:RuleSpec.matches(tool_name, args)
// ============================================================================

pub const MatchContext = struct {
    /// 当前 cwd 绝对路径
    cwd: []const u8 = "",
    /// project root 绝对路径(可同 cwd)
    project_root: []const u8 = "",
    /// HOME 目录
    home: []const u8 = "",
    /// 额外工作目录(--add-dir / settings additionalDirectories,已解析为绝对路径)。
    /// 与 cwd 共同构成"工作目录集":accept_edits 自动放行 scope + sandbox 可写白名单。
    additional_dirs: []const []const u8 = &.{},
    /// **安全关键(B1)**:路径规则匹配(allow/ask/deny 的 path_pattern)前把待匹配路径
    /// canonicalize——**unescape**(与工具层 write.zig 落盘等价)+ **词法折叠 `..`**——
    /// 否则 `allow: Write(/**)` 圈定 /proj 却自动放行 `/proj/../../etc/passwd`(明文 `..`
    /// 不折叠即绕过,转义 `..` a fortiori)。null → 降级为原始字节(仅单测/无 alloc:那里
    /// 路径是干净字面量,无绕过面)。shim/App 填 ctx.allocator。
    alloc: ?std.mem.Allocator = null,
};

pub fn matches(spec: *const RuleSpec, mctx: *const MatchContext, tool_name: []const u8, args: []const u8) bool {
    return matchesMode(spec, mctx, tool_name, args, .deny);
}

/// 规则种类决定"一次调用有多个候选时,几个匹中才算命中"——allow 要**全部**(放行须每个都被
/// 允许),deny/ask **任一**即触发(无害的那个稀释不了限制):
///   路径规则:候选 = [原路径] 与 [物理路径解析后](指向区外的链接也 prompt,指向 denied
///             文件的链接也 deny);
///   Bash 规则:候选 = 复合命令的每一段(`ls && rm x` 的 rm 段触发 deny `Bash(rm *)`)。
///             一段本身又按原文与 wrapper 包着的命令比对,看穿哪些 wrapper 同样由规则种类
///             决定(见 bashSegmentMatches)。
/// 其它规则只有一个候选,不受影响。
pub const RuleMode = enum { allow, deny, ask };

pub fn matchesMode(spec: *const RuleSpec, mctx: *const MatchContext, tool_name: []const u8, args: []const u8, mode: RuleMode) bool {
    // 工具名匹配(MCP 特例)
    if (std.mem.eql(u8, spec.tool, "mcp")) {
        return matchesMcp(spec.spec.mcp_match, tool_name);
    }
    // Agent 规则对 Task 工具和(历史)Agent 工具生效(两者都 spawn subagent)
    if (std.mem.eql(u8, spec.tool, "Agent")) {
        if (!std.mem.eql(u8, tool_name, "Task") and !std.mem.eql(u8, tool_name, "Agent")) return false;
    } else if (!std.mem.eql(u8, spec.tool, tool_name) and
        !mcp_naming.isLegacyAlias(spec.tool, tool_name))
    {
        return false;
    }

    return switch (spec.spec) {
        .all => true,
        .bash_pattern => |pat| matchesBashCompound(pat, mctx, args, mode),
        .powershell_pattern => |pat| matchesBashPattern(pat, extractCommand(args)),
        .path_pattern => |pp| matchesPathDual(pp, mctx, toolPathArg(tool_name, args), mode),
        .web_domain => |dom| matchesWebDomain(dom, args),
        .skill_match => |sm| matchesSkill(sm, args),
        .agent_name => |an| matchesAgent(an, args),
        .mcp_match => |m| matchesMcp(m, tool_name),
    };
}

fn matchesPathDual(pp: PathPattern, mctx: *const MatchContext, file_path_raw: []const u8, mode: RuleMode) bool {
    const fail_closed = mode != .allow;
    const gpa = mctx.alloc orelse std.heap.page_allocator;
    const target = (resolveToolPath(gpa, file_path_raw, mctx) catch return fail_closed) orelse return false;
    defer gpa.free(target);
    var canon_buf: [std.fs.max_path_bytes]u8 = undefined;
    var abs_buf: [std.fs.max_path_bytes]u8 = undefined;
    const file_path: []const u8 = blk: {
        const abs = resolveAbs(&abs_buf, target, mctx) orelse break :blk target;
        break :blk normalizeLexical(&canon_buf, abs) orelse abs;
    };

    const fold = mode != .allow or host_windows;
    const names = mode != .allow;
    const orig_match = matchesPathCandidate(gpa, pp, mctx, file_path, fold, names) catch return fail_closed;
    switch (mode) {
        .allow => if (!orig_match) return false,
        .deny, .ask => if (orig_match) return true,
    }

    const physical = physicalTarget(gpa, file_path) catch return fail_closed;
    const resolved_raw = switch (physical) {
        .resolved => |p| p,
        .unresolved, .dangling_link => return fail_closed,
    };
    defer gpa.free(resolved_raw);

    var phys_buf: [std.fs.max_path_bytes]u8 = undefined;
    const phys = normalizeLexical(&phys_buf, resolved_raw) orelse return fail_closed;

    const direct_match = if (std.mem.eql(u8, phys, file_path))
        orig_match
    else
        matchesPathCandidate(gpa, pp, mctx, phys, fold, names) catch return fail_closed;
    if (direct_match) return true;

    return matchesPhysicalAnchor(gpa, pp, mctx, file_path, phys, mode, fold) catch return fail_closed;
}

fn matchesPathCandidate(
    gpa: std.mem.Allocator,
    pp: PathPattern,
    mctx: *const MatchContext,
    file_path: []const u8,
    fold: bool,
    names: bool,
) error{OutOfMemory}!bool {
    if (try matchesPathSpellings(gpa, pp, mctx, file_path, fold)) return true;
    if (!names or !hasNonAscii(&.{ file_path, pp.glob, mctx.cwd, mctx.project_root, mctx.home })) return false;
    const path_key = try path_fold.keyAlloc(gpa, file_path);
    defer gpa.free(path_key);
    const glob_key = try path_fold.keyAlloc(gpa, pp.glob);
    defer gpa.free(glob_key);
    const cwd_key = try path_fold.keyAlloc(gpa, mctx.cwd);
    defer gpa.free(cwd_key);
    const project_key = try path_fold.keyAlloc(gpa, mctx.project_root);
    defer gpa.free(project_key);
    const home_key = try path_fold.keyAlloc(gpa, mctx.home);
    defer gpa.free(home_key);
    var keyed_mctx = mctx.*;
    keyed_mctx.cwd = cwd_key;
    keyed_mctx.project_root = project_key;
    keyed_mctx.home = home_key;
    const keyed_pp = PathPattern{ .anchor = pp.anchor, .glob = glob_key };
    return matchesPathSpellings(gpa, keyed_pp, &keyed_mctx, path_key, fold);
}

fn matchesPathSpellings(
    gpa: std.mem.Allocator,
    pp: PathPattern,
    mctx: *const MatchContext,
    file_path: []const u8,
    fold: bool,
) error{OutOfMemory}!bool {
    if (matchesPathPattern(pp, mctx, file_path, fold)) return true;
    if (!fold) return false;
    const opened = (try openedSpelling(gpa, file_path)) orelse return false;
    defer gpa.free(opened);
    return matchesPathPattern(pp, mctx, opened, fold);
}

fn hasNonAscii(parts: []const []const u8) bool {
    for (parts) |part| if (!path_fold.isAscii(part)) return true;
    return false;
}

fn matchesPhysicalAnchor(
    gpa: std.mem.Allocator,
    pp: PathPattern,
    mctx: *const MatchContext,
    file_path: []const u8,
    phys: []const u8,
    mode: RuleMode,
    fold: bool,
) error{OutOfMemory}!bool {
    if (pp.anchor == .absolute) return matchesPhysicalAbsoluteAnchor(gpa, pp.glob, mctx, file_path, phys, mode, fold);
    const anchor_raw = anchorBase(pp.anchor, mctx) orelse return false;
    if (anchor_raw.len == 0) return false;
    var abuf: [std.fs.max_path_bytes]u8 = undefined;
    const anchor = normalizeLexical(&abuf, anchor_raw) orelse anchor_raw;
    const anchor_phys = switch (try physicalTarget(gpa, anchor)) {
        .resolved => |p| p,
        .unresolved, .dangling_link => return false,
    };
    defer gpa.free(anchor_phys);
    var norm_buf: [std.fs.max_path_bytes]u8 = undefined;
    const anchor_norm = normalizeLexical(&norm_buf, anchor_phys) orelse return false;
    if (std.mem.eql(u8, anchor_norm, anchor)) return false;
    var phys_mctx = mctx.*;
    switch (pp.anchor) {
        .cwd => phys_mctx.cwd = anchor_norm,
        .project => phys_mctx.project_root = anchor_norm,
        .home => phys_mctx.home = anchor_norm,
        .absolute => unreachable,
    }
    return matchesPathCandidate(gpa, pp, &phys_mctx, phys, fold, mode != .allow);
}

const AbsolutePrefixSplit = struct {
    prefix: []const u8,
    rem_glob: []const u8,
};

fn splitAbsoluteLiteralPrefix(glob: []const u8, fold: bool) ?AbsolutePrefixSplit {
    const first_meta = std.mem.indexOfAny(u8, glob, "*?[") orelse glob.len;
    var sep_idx: ?usize = null;
    var i: usize = 0;
    while (i < first_meta) : (i += 1) {
        if (isPathSeparator(fold, glob[i])) sep_idx = i;
    }
    const sep = sep_idx orelse return null;
    const prefix_end = if (host_windows and sep == 2 and hasDriveGlob(glob)) 3 else sep;
    if (prefix_end == 0) return null;
    const rem = glob[sep + 1 ..];
    if (rem.len == 0) return null;
    return .{
        .prefix = glob[0..prefix_end],
        .rem_glob = rem,
    };
}

fn matchesPhysicalAbsoluteAnchor(
    gpa: std.mem.Allocator,
    glob: []const u8,
    mctx: *const MatchContext,
    file_path: []const u8,
    phys: []const u8,
    mode: RuleMode,
    fold: bool,
) error{OutOfMemory}!bool {
    const folding = fold or host_windows;
    const split = splitAbsoluteLiteralPrefix(glob, folding) orelse return false;

    var raw_buf: [std.fs.max_path_bytes]u8 = undefined;
    const literal_raw: []const u8 = blk: {
        if (host_windows and hasDriveGlob(glob)) break :blk split.prefix;
        if (host_windows and file_path.len >= 3 and file_path[1] == ':') {
            break :blk std.fmt.bufPrint(&raw_buf, "{s}{s}", .{ file_path[0..3], split.prefix }) catch return false;
        }
        break :blk std.fmt.bufPrint(&raw_buf, "/{s}", .{split.prefix}) catch return false;
    };
    var norm_buf: [std.fs.max_path_bytes]u8 = undefined;
    const literal_norm = normalizeLexical(&norm_buf, literal_raw) orelse return false;

    if (mode == .allow) {
        if (try matchesAbsoluteUnderTrustedRoot(gpa, mctx.cwd, literal_norm, split.rem_glob, phys, folding)) return true;
        if (try matchesAbsoluteUnderTrustedRoot(gpa, mctx.project_root, literal_norm, split.rem_glob, phys, folding)) return true;
        if (try matchesAbsoluteUnderTrustedRoot(gpa, mctx.home, literal_norm, split.rem_glob, phys, folding)) return true;
        for (mctx.additional_dirs) |dir| {
            if (try matchesAbsoluteUnderTrustedRoot(gpa, dir, literal_norm, split.rem_glob, phys, folding)) return true;
        }
        return false;
    }

    const prefix_phys = switch (try physicalTarget(gpa, literal_norm)) {
        .resolved => |p| p,
        .unresolved, .dangling_link => return false,
    };
    defer gpa.free(prefix_phys);
    var phys_norm_buf: [std.fs.max_path_bytes]u8 = undefined;
    const prefix_norm = normalizeLexical(&phys_norm_buf, prefix_phys) orelse return false;
    if (std.mem.eql(u8, prefix_norm, literal_norm)) return false;

    return matchesUnderPrefixCandidate(gpa, phys, prefix_norm, split.rem_glob, folding, mode != .allow);
}

fn matchesAbsoluteUnderTrustedRoot(
    gpa: std.mem.Allocator,
    root_raw: []const u8,
    literal_norm: []const u8,
    rem_glob: []const u8,
    phys: []const u8,
    folding: bool,
) error{OutOfMemory}!bool {
    if (root_raw.len == 0) return false;
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_norm = normalizeLexical(&root_buf, root_raw) orelse return false;
    if (!isUnder(literal_norm, root_norm, folding)) return false;

    const root_phys = switch (try physicalTarget(gpa, root_norm)) {
        .resolved => |p| p,
        .unresolved, .dangling_link => return false,
    };
    defer gpa.free(root_phys);
    var root_phys_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_phys_norm = normalizeLexical(&root_phys_buf, root_phys) orelse return false;
    if (std.mem.eql(u8, root_phys_norm, root_norm)) return false;

    var suffix = literal_norm[root_norm.len..];
    if (suffix.len > 0 and isPathSeparator(folding, suffix[0])) suffix = suffix[1..];
    var join_buf: [std.fs.max_path_bytes]u8 = undefined;
    const rewritten_raw: []const u8 = if (suffix.len == 0)
        root_phys_norm
    else
        joinPath(&join_buf, root_phys_norm, suffix) orelse return false;
    var rewritten_buf: [std.fs.max_path_bytes]u8 = undefined;
    const rewritten_norm = normalizeLexical(&rewritten_buf, rewritten_raw) orelse return false;

    return matchesUnderPrefixCandidate(gpa, phys, rewritten_norm, rem_glob, folding, false);
}

fn matchesUnderPrefixCandidate(
    gpa: std.mem.Allocator,
    phys: []const u8,
    base: []const u8,
    rem_glob: []const u8,
    folding: bool,
    names: bool,
) error{OutOfMemory}!bool {
    if (try matchesUnderPrefixSpellings(gpa, phys, base, rem_glob, folding)) return true;
    if (!names or !hasNonAscii(&.{ phys, base, rem_glob })) return false;
    const phys_key = try path_fold.keyAlloc(gpa, phys);
    defer gpa.free(phys_key);
    const base_key = try path_fold.keyAlloc(gpa, base);
    defer gpa.free(base_key);
    const glob_key = try path_fold.keyAlloc(gpa, rem_glob);
    defer gpa.free(glob_key);
    return matchesUnderPrefixSpellings(gpa, phys_key, base_key, glob_key, folding);
}

fn matchesUnderPrefixSpellings(
    gpa: std.mem.Allocator,
    phys: []const u8,
    base: []const u8,
    rem_glob: []const u8,
    folding: bool,
) error{OutOfMemory}!bool {
    if (matchesUnderPrefix(phys, base, rem_glob, folding)) return true;
    if (!folding) return false;
    const opened = (try openedSpelling(gpa, phys)) orelse return false;
    defer gpa.free(opened);
    return matchesUnderPrefix(opened, base, rem_glob, folding);
}

fn matchesUnderPrefix(path: []const u8, base: []const u8, rem_glob: []const u8, fold: bool) bool {
    if (!isUnder(path, base, fold)) return false;
    var rel: []const u8 = path[base.len..];
    if (rel.len > 0 and isPathSeparator(fold, rel[0])) rel = rel[1..];
    return matchGitignoreGlob(rem_glob, rel, fold);
}

pub fn toolPathArg(tool_name: []const u8, args: []const u8) []const u8 {
    if (std.mem.eql(u8, tool_name, "NotebookEdit")) return extractStringField(args, "notebook_path") orelse "";
    if (std.mem.eql(u8, tool_name, "Edit")) return extractStringField(args, "file_path") orelse "";
    if (std.mem.eql(u8, tool_name, "Write") or std.mem.eql(u8, tool_name, "Read")) {
        return extractStringField(args, "file_path") orelse extractStringField(args, "path") orelse "";
    }
    return extractPath(args);
}

pub fn resolveToolPath(gpa: std.mem.Allocator, escaped: []const u8, mctx: *const MatchContext) error{OutOfMemory}!?[]u8 {
    if (escaped.len == 0) return null;
    const unescaped = util_json_mod.unescapeString(escaped, gpa) catch return error.OutOfMemory;
    const normalized = path_mod.normalize(gpa, unescaped, .{
        .home = mctx.home,
        .base_dir = mctx.cwd,
        .resolve_relative = mctx.cwd.len > 0,
    }) catch |err| switch (err) {
        error.OutOfMemory => {
            gpa.free(unescaped);
            return error.OutOfMemory;
        },
        else => return unescaped,
    };
    gpa.free(unescaped);
    return normalized;
}

pub const PhysicalPath = union(enum) {
    resolved: []u8,
    unresolved,
    dangling_link,
};

pub fn physicalPath(gpa: std.mem.Allocator, path: []const u8) error{OutOfMemory}!?[]u8 {
    return switch (try physicalTarget(gpa, path)) {
        .resolved => |resolved| resolved,
        .unresolved, .dangling_link => null,
    };
}

pub const BoundPath = struct {
    path: []const u8,
    follow_final_link: bool,
    physical: ?[]const u8,
    dangling_link: bool = false,
};

pub threadlocal var bound_paths: []const BoundPath = &.{};

pub fn boundTarget(gpa: std.mem.Allocator, path: []const u8) error{OutOfMemory}!?PhysicalPath {
    var want_buf: [std.fs.max_path_bytes]u8 = undefined;
    const want = normalizeLexical(&want_buf, path) orelse return null;
    for (bound_paths) |bound| {
        if (!bound.follow_final_link) continue;
        var have_buf: [std.fs.max_path_bytes]u8 = undefined;
        const have = normalizeLexical(&have_buf, bound.path) orelse continue;
        if (!std.mem.eql(u8, have, want)) continue;
        const physical = bound.physical orelse return if (bound.dangling_link) .dangling_link else .unresolved;
        return .{ .resolved = try gpa.dupe(u8, physical) };
    }
    return null;
}

pub fn physicalTarget(gpa: std.mem.Allocator, path: []const u8) error{OutOfMemory}!PhysicalPath {
    if (path.len == 0 or path.len > std.fs.max_path_bytes) return .unresolved;
    if (bound_paths.len > 0) if (try boundTarget(gpa, path)) |bound| return bound;
    const scratch = try gpa.alloc(u8, 2 * (std.fs.max_path_bytes + 1));
    defer gpa.free(scratch);
    const query = scratch[0 .. std.fs.max_path_bytes + 1];
    const found = scratch[std.fs.max_path_bytes + 1 ..];
    var end = path.len;
    while (true) {
        const prefix: []const u8 = if (end == 0) "." else path[0..end];
        @memcpy(query[0..prefix.len], prefix);
        query[prefix.len] = 0;
        if (pfs.finalPathAnyVolume(@ptrCast(query.ptr), found)) |resolved| {
            const tail = path[end..];
            const joiner: []const u8 = if (joinNeedsSeparator(host_windows, resolved, tail)) std.fs.path.sep_str else "";
            const out = try gpa.alloc(u8, resolved.len + joiner.len + tail.len);
            @memcpy(out[0..resolved.len], resolved);
            @memcpy(out[resolved.len .. resolved.len + joiner.len], joiner);
            @memcpy(out[resolved.len + joiner.len ..], tail);
            return .{ .resolved = out };
        }
        if (end == 0) return .unresolved;
        switch (pfs.pathKindNoFollow(@ptrCast(query.ptr))) {
            .missing, .regular, .unavailable => {},
            .other => return .dangling_link,
        }
        end = parentPrefixEnd(path, end) orelse return .unresolved;
    }
}

fn joinNeedsSeparator(windows: bool, resolved: []const u8, tail: []const u8) bool {
    if (resolved.len == 0 or tail.len == 0) return false;
    return !isPathSeparator(windows, resolved[resolved.len - 1]) and !isPathSeparator(windows, tail[0]);
}

fn parentPrefixEnd(path: []const u8, end: usize) ?usize {
    var cut = end;
    while (cut > 0 and !isPathSeparator(host_windows, path[cut - 1])) cut -= 1;
    if (cut == 0) return 0;
    var parent = cut - 1;
    while (parent > 0 and isPathSeparator(host_windows, path[parent - 1])) parent -= 1;
    const parent_end: usize = if (parent == 0)
        1
    else if (host_windows and parent == 2 and path[1] == ':')
        3
    else
        parent;
    return if (parent_end < end) parent_end else null;
}

fn openedSpelling(gpa: std.mem.Allocator, path: []const u8) error{OutOfMemory}!?[]u8 {
    const out = try gpa.alloc(u8, path.len);
    defer gpa.free(out);
    var len: usize = 0;
    var start: usize = 0;
    var first = true;
    while (start <= path.len) {
        var end = start;
        while (end < path.len and !isPathSeparator(true, path[end])) end += 1;
        const segment = path[start..end];
        const is_drive = first and segment.len == 2 and segment[1] == ':' and std.ascii.isAlphabetic(segment[0]);
        const without_stream = if (is_drive) segment else segment[0 .. std.mem.indexOfScalar(u8, segment, ':') orelse segment.len];
        const trimmed = std.mem.trimEnd(u8, without_stream, ". ");
        const kept = if (trimmed.len == 0 or std.mem.eql(u8, segment, "..")) segment else trimmed;
        @memcpy(out[len .. len + kept.len], kept);
        len += kept.len;
        if (end < path.len) {
            out[len] = path[end];
            len += 1;
        }
        first = false;
        start = end + 1;
    }
    if (std.mem.eql(u8, out[0..len], path)) return null;
    return try gpa.dupe(u8, out[0..len]);
}

const util_json_mod = @import("metacodes-base").util.json;

/// Bash 规则只描述**单条**命令:复合命令(&& || ; | |& & 换行)拆段,每段按
/// bashSegmentMatches 与 pattern 比对,按规则种类聚合(见 RuleMode)——
///   allow:**每段**都匹中才命中(`git status && rm x` 不被 Bash(git *) 放行);
///   deny/ask:**任一段**匹中即命中(`ls && rm x` 的 rm 段触发 Bash(rm *);否则无害前缀
///   让 deny 失效,bypass_permissions 等兜底 allow 的模式照样执行被 deny 的命令)。
/// 拆的是 shell 真正收到的字节(commandFromArgs)。判不了(内存不足)时 allow 不命中、
/// deny/ask 命中:两个方向都 fail-closed。
fn matchesBashCompound(pattern: []const u8, mctx: *const MatchContext, args: []const u8, mode: RuleMode) bool {
    const bp = @import("bash_parser.zig");
    const fail_closed = mode != .allow;
    // 常见命令不上堆;超长命令(heredoc 等)落到 mctx.alloc(未填则 page_allocator)。
    var sfa = std.heap.stackFallback(2048, mctx.alloc orelse std.heap.page_allocator);
    const scratch = sfa.get();
    const command = commandFromArgs(scratch, args) catch return fail_closed;
    defer if (command) |c| scratch.free(c);
    const segs = bp.splitCompound(scratch, command orelse "") catch return fail_closed;
    defer scratch.free(segs);
    // 无段可比(没有 command 字段——未知工具名也按 bash-style pattern 解析,如 `Grep(**)`
    // ——或空命令):pattern 对空串判定,与拆段前一致,这类规则不因拆段失效。
    if (segs.len == 0) return matchesBashPattern(pattern, "");
    for (segs) |seg| {
        const hit = bashSegmentMatches(pattern, seg, mode);
        switch (mode) {
            .allow => if (!hit) return false,
            .deny, .ask => if (hit) return true,
        }
    }
    return mode == .allow; // allow:每段都匹中;deny/ask:没有一段匹中
}

/// 一段命令:先按原文比,再一层层比 wrapper 包着的命令(`timeout 5 nice -n 5 x` 依次比
/// `nice -n 5 x`、`x`)。看穿哪些 wrapper 由规则种类决定:
///   良性 wrapper(bash_parser.peelBenignWrapper:timeout、nice、nohup…,按真实选项语法
///   剥):所有规则都看穿,`Bash(npm test)` 放行 `timeout 30 npm test`;
///   其余(env、xargs、选项没认出来的):只有 deny/ask 看穿(bash_parser.stripWrapper 启发式,
///   多匹中是 fail-closed),`env X=1 rm x` 触发 `Bash(rm *)`;allow 只认原文——剥掉的
///   `env LD_PRELOAD=/tmp/x.so` 换了真正运行的代码,`Bash(git *)` 不能因为剩下 `git status`
///   就放行。wrapper 本身也是规则可以点名的命令:`Bash(xargs *)` 的 deny 拦 `xargs rm`。
/// deny/ask 另外照旧比 stripWrappers 一口气剥完的命令(修复前它们唯一的候选):按真实语法
/// 剥出的命令与它不同时两个都算,deny/ask 只会比以前匹中得多。
fn bashSegmentMatches(pattern: []const u8, segment: []const u8, mode: RuleMode) bool {
    const bp = @import("bash_parser.zig");
    var command = std.mem.trim(u8, segment, " \t");
    while (true) {
        if (matchesBashPattern(pattern, command)) return true;
        command = bp.peelBenignWrapper(command) orelse switch (mode) {
            .allow => return false,
            .deny, .ask => bp.stripWrapper(command) orelse break,
        };
    }
    return matchesBashPattern(pattern, bp.stripWrappers(segment));
}

/// Bash 工具真正交给 shell 的命令:与 tools/bash.zig executeInner(及 monitor.zig)同一取字段
/// (common.extractJsonArg)+ 同一 JSON unescape。拿转义原文拆段时 `\n`、`\u0026\u0026` 这类
/// 分隔符不可见(deny 被当单段漏判,allow 被 `echo hi\nrm -rf ~` 骗过),`\"` 又让引号内的
/// `;` 被误拆。与 bash_readonly.commandFromInput 取同一份字节,但内存不足要报出来(deny/ask
/// 据此 fail-closed,不能当成"没有命令"),空串与非字符串值也照工具原样交出。
/// 字段缺失 → null。caller 持有返回值。旧 config.json 规则(rule_matcher)同用。
pub fn commandFromArgs(gpa: std.mem.Allocator, args: []const u8) error{OutOfMemory}!?[]u8 {
    const escaped = tools_common.extractJsonArg(args, "command") orelse return null;
    return try util_json_mod.unescapeString(escaped, gpa);
}

const tools_common = @import("../tools/common.zig");

// ============================================================================
// Bash 通配:* 任意 + 末尾 word boundary + :* 后缀等价
// ============================================================================

/// Bash pattern 匹配规则:
///   `npm run build` exact
///   `npm *` prefix
///   `* install` suffix
///   `git * main` middle wildcard
///   `npm test *` prefix + 必须 word boundary(空格或字符串末)
///   `ls *` 同上
///   `ls*` (无空格)前缀无 boundary 约束
///   `ls:*` 末尾 :* 等价 ` *`
pub fn matchesBashPattern(pattern: []const u8, cmd: []const u8) bool {
    var pat = pattern;
    // :* 后缀等价 ` *`
    if (std.mem.endsWith(u8, pat, ":*")) {
        // 但只能在末尾;转写为 trailing ` *` 含义
        const prefix = pat[0 .. pat.len - 2];
        return matchPrefixWithBoundary(prefix, cmd);
    }
    // 末尾 ` *`(空格+星)— 前缀 + word boundary
    if (std.mem.endsWith(u8, pat, " *")) {
        const prefix = pat[0 .. pat.len - 2];
        return matchPrefixWithBoundary(prefix, cmd);
    }
    // 末尾 `*`(无空格)— glob 任意尾
    if (std.mem.endsWith(u8, pat, "*") and (pat.len < 2 or pat[pat.len - 2] != ' ')) {
        return matchGlob(pat, cmd);
    }
    return matchGlob(pat, cmd);
}

/// 前缀 + word boundary:cmd 必须等于 prefix,或以 `prefix ` 开头。
fn matchPrefixWithBoundary(prefix: []const u8, cmd: []const u8) bool {
    if (std.mem.eql(u8, prefix, cmd)) return true;
    if (cmd.len > prefix.len and std.mem.startsWith(u8, cmd, prefix) and cmd[prefix.len] == ' ') return true;
    return false;
}

/// 简化 glob:`*` 匹配任意字符序列(含空格);其它字符精确。
fn matchGlob(pattern: []const u8, s: []const u8) bool {
    return matchGlobImpl(pattern, 0, s, 0);
}

fn matchGlobImpl(p: []const u8, pi: usize, s: []const u8, si: usize) bool {
    var i = pi;
    var j = si;
    while (i < p.len) {
        if (p[i] == '*') {
            // 跳过连续 *
            while (i < p.len and p[i] == '*') i += 1;
            if (i >= p.len) return true; // 末尾 * 吞剩余
            // 试每个 j..len 位置
            while (j <= s.len) : (j += 1) {
                if (matchGlobImpl(p, i, s, j)) return true;
            }
            return false;
        }
        if (j >= s.len) return false;
        if (p[i] != s[j]) return false;
        i += 1;
        j += 1;
    }
    return j == s.len;
}

// ============================================================================
// 路径匹配(gitignore-style + 锚点)
// ============================================================================

fn matchesPathPattern(pp: PathPattern, mctx: *const MatchContext, file_path_in: []const u8, fold: bool) bool {
    const is_windows = host_windows;
    var abs_buf: [std.fs.max_path_bytes]u8 = undefined;
    const abs_raw = resolveAbs(&abs_buf, file_path_in, mctx) orelse return false;
    // Windows:词法规范化成 "X:/a/b"(正斜杠、盘符大写)再比对——否则 "D:\x" 对
    // "D:/x" 前缀永假,所有路径规则失效。POSIX 原样零变化。
    var wnorm_buf: [std.fs.max_path_bytes]u8 = undefined;
    const abs = if (is_windows) (normalizeLexical(&wnorm_buf, abs_raw) orelse return false) else abs_raw;

    var wbase_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base: []const u8 = blk: {
        if (is_windows and pp.anchor == .absolute and hasDriveGlob(pp.glob)) break :blk "";
        const raw = anchorBase(pp.anchor, mctx) orelse return false;
        if (!is_windows) break :blk raw;
        if (pp.anchor == .absolute) {
            // 绝对锚 = 文件系统根:盘符路径的根是 "X:/";POSIX 形("/x")保持 "/"。
            if (abs.len >= 3 and abs[1] == ':') break :blk abs[0..3];
            break :blk "/";
        }
        break :blk normalizeLexical(&wbase_buf, raw) orelse return false;
    };

    const folding = fold or is_windows;
    if (!isUnder(abs, base, folding)) return false;

    var rel: []const u8 = abs[base.len..];
    if (rel.len > 0 and isPathSeparator(folding, rel[0])) rel = rel[1..];

    // gitignore 语义:pattern 无 / → 匹配任意深度的 basename
    if (!containsPathSeparator(folding, pp.glob)) {
        return basenameMatchesAnyDepth(pp.glob, rel, folding);
    }
    return matchGitignoreGlob(pp.glob, rel, folding);
}

fn hasDriveGlob(glob: []const u8) bool {
    return glob.len >= 3 and std.ascii.isAlphabetic(glob[0]) and glob[1] == ':' and isPathSeparator(true, glob[2]);
}

/// gitignore 风格:无 / 的 pattern 匹配任意深度的 basename。
fn basenameMatchesAnyDepth(pattern: []const u8, rel: []const u8, fold: bool) bool {
    var cut = rel.len;
    while (cut > 0 and !isPathSeparator(fold, rel[cut - 1])) cut -= 1;
    return matchGitignoreGlob(pattern, rel[cut..], fold);
}

pub fn physicalWithin(path: []const u8, root: []const u8) bool {
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path_norm = normalizeLexical(&path_buf, path) orelse return false;
    const root_norm = normalizeLexical(&root_buf, root) orelse return false;
    return isUnder(path_norm, root_norm, false);
}

fn isUnder(path: []const u8, base: []const u8, fold: bool) bool {
    if (path.len < base.len) return false;
    if (fold) {
        for (path[0..base.len], base) |p, b| {
            if (pathByte(true, p) != pathByte(true, b)) return false;
        }
    } else if (!std.mem.startsWith(u8, path, base)) return false;
    if (base.len == 0 or path.len == base.len) return true;
    return isPathSeparator(fold, base[base.len - 1]) or isPathSeparator(fold, path[base.len]);
}

fn anchorBase(anchor: PathAnchor, mctx: *const MatchContext) ?[]const u8 {
    return switch (anchor) {
        .absolute => "/",
        .home => mctx.home,
        .project => mctx.project_root,
        .cwd => mctx.cwd,
    };
}

/// 路径前缀比较。Windows 文件系统大小写不敏感 → ASCII 折叠比较;POSIX 精确。
fn pathStartsWith(path: []const u8, prefix: []const u8) bool {
    return pathStartsWithForPlatform(path, prefix, host_windows);
}

fn pathStartsWithForPlatform(path: []const u8, prefix: []const u8, is_windows: bool) bool {
    if (!is_windows) return std.mem.startsWith(u8, path, prefix);
    if (path.len < prefix.len) return false;
    return std.ascii.eqlIgnoreCase(path[0..prefix.len], prefix);
}

fn resolveAbs(buf: []u8, path: []const u8, mctx: *const MatchContext) ?[]const u8 {
    if (path.len == 0) return null;
    if (path[0] == '/') return path; // 已是绝对
    if (@import("builtin").os.tag == .windows) {
        // 盘符绝对("C:\x"/"C:/x")与 UNC/根相对("\x")也算绝对——否则会被当
        // 相对路径拼到 cwd 后面,产出垃圾路径(review F7)。
        if (path.len >= 2 and path[1] == ':') return path;
        if (path[0] == '\\') return path;
    }
    if (std.mem.startsWith(u8, path, "~/")) {
        return joinPath(buf, mctx.home, path[2..]);
    }
    return joinPath(buf, mctx.cwd, path);
}

// ============================================================================
// 工作目录集(cwd + additional_dirs)成员判定
// ============================================================================

pub fn isInWorkingDirs(mctx: *const MatchContext, file_path: []const u8) bool {
    if (file_path.len == 0) return false;
    if (mctx.cwd.len == 0) return false;
    var abs_buf: [std.fs.max_path_bytes]u8 = undefined;
    const abs = resolveAbs(&abs_buf, file_path, mctx) orelse return false;
    var norm_buf: [std.fs.max_path_bytes]u8 = undefined;
    const norm = normalizeLexical(&norm_buf, abs) orelse return false;
    if (!normInWorkingDirs(mctx, norm)) return false;

    const gpa = mctx.alloc orelse std.heap.page_allocator;
    const physical = physicalTarget(gpa, norm) catch return false;
    const resolved_raw = switch (physical) {
        .resolved => |p| p,
        .unresolved, .dangling_link => return false,
    };
    defer gpa.free(resolved_raw);
    var phys_buf: [std.fs.max_path_bytes]u8 = undefined;
    const phys = normalizeLexical(&phys_buf, resolved_raw) orelse return false;
    if (normInWorkingDirs(mctx, phys)) return true;
    if (dirContainsPhysical(gpa, mctx.cwd, phys)) return true;
    for (mctx.additional_dirs) |d| {
        if (dirContainsPhysical(gpa, d, phys)) return true;
    }
    return false;
}

fn normInWorkingDirs(mctx: *const MatchContext, norm: []const u8) bool {
    if (dirContains(mctx.cwd, norm)) return true;
    for (mctx.additional_dirs) |d| {
        if (dirContains(d, norm)) return true;
    }
    return false;
}

fn dirContainsPhysical(gpa: std.mem.Allocator, dir_in: []const u8, path: []const u8) bool {
    if (dir_in.len == 0) return false;
    var dbuf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = normalizeLexical(&dbuf, dir_in) orelse return false;
    const physical = physicalTarget(gpa, dir) catch return false;
    const resolved = switch (physical) {
        .resolved => |p| p,
        .unresolved, .dangling_link => return false,
    };
    defer gpa.free(resolved);
    return dirContains(resolved, path);
}

/// path(已归一化)是否在 dir 子树内(含 dir 自身)。dir 亦先归一化
/// (配置可能带尾 `/` 或 `.` 段);前缀命中后要求段边界(防 /proj 匹配 /project)。
fn dirContains(dir_in: []const u8, path: []const u8) bool {
    return dirContainsForPlatform(dir_in, path, host_windows);
}

fn dirContainsForPlatform(dir_in: []const u8, path_in: []const u8, is_windows: bool) bool {
    if (dir_in.len == 0) return false;
    var dbuf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = normalizeLexicalForPlatform(&dbuf, dir_in, is_windows) orelse return false;
    var pbuf: [std.fs.max_path_bytes]u8 = undefined;
    const path = normalizeLexicalForPlatform(&pbuf, path_in, is_windows) orelse return false;
    if (!pathStartsWithForPlatform(path, dir, is_windows)) return false;
    if (path.len == dir.len) return true;
    if (dir[dir.len - 1] == '/') return true;
    return path[dir.len] == '/';
}

fn stripWin32VerbatimForLexical(buf: []u8, path: []const u8) ?[]const u8 {
    const prefix = "\\\\?\\";
    if (!std.mem.startsWith(u8, path, prefix)) return path;
    const rest = path[prefix.len..];
    if (rest.len >= 4 and std.ascii.eqlIgnoreCase(rest[0..4], "UNC\\")) {
        const tail = rest[4..];
        if (tail.len == 0) return null;
        if (2 + tail.len > buf.len) return null;
        buf[0] = '\\';
        buf[1] = '\\';
        @memcpy(buf[2 .. 2 + tail.len], tail);
        return buf[0 .. 2 + tail.len];
    }
    if (rest.len >= 3 and std.ascii.isAlphabetic(rest[0]) and rest[1] == ':' and (rest[2] == '\\' or rest[2] == '/')) {
        return rest;
    }
    return null;
}

/// 词法归一化绝对路径:消 `//`、`.` 段;`..` 弹出上一段(根处 clamp)。
/// 不触盘(纯词法);非绝对路径返 null。输出写进 buf。
///
/// Windows 扩展(POSIX 分支零变化):
///   - 盘符绝对("C:\x"/"c:/x")→ 规范形 "C:/x"(盘符大写、全正斜杠);
///   - 两种分隔符都认,`..` clamp 在盘符根("C:/")不再弹;
///   - 盘符相对("C:foo")语义依赖每盘独立 cwd → 拒绝(null);
///   - UNC("\\server\share")不支持:退化为 '/'-根处理,share 语义丢失——已知限制,
///     permission 规则不建议对 UNC 路径下断言(review F1)。
fn normalizeLexical(buf: []u8, path: []const u8) ?[]const u8 {
    return normalizeLexicalForPlatform(buf, path, host_windows);
}

fn normalizeLexicalForPlatform(buf: []u8, input_path: []const u8, is_windows: bool) ?[]const u8 {
    if (input_path.len == 0) return null;
    var verbatim_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = if (is_windows)
        stripWin32VerbatimForLexical(&verbatim_buf, input_path) orelse return null
    else
        input_path;
    var prefix_len: usize = 0;
    var is_unc = false;
    var rest = path;
    if (is_windows and path.len >= 2 and path[1] == ':') {
        if (path.len < 3 or (path[2] != '/' and path[2] != '\\')) return null; // 盘符相对
        if (buf.len < 2) return null;
        buf[0] = std.ascii.toUpper(path[0]);
        buf[1] = ':';
        prefix_len = 2;
        rest = path[2..];
    } else if (is_windows and (std.mem.startsWith(u8, path, "\\\\") or std.mem.startsWith(u8, path, "//"))) {
        const unc_tail = path[2..];
        const server_end = std.mem.indexOfAny(u8, unc_tail, "/\\") orelse return null;
        const server = unc_tail[0..server_end];
        if (server.len == 0 or std.mem.indexOfAny(u8, server, ":?") != null) return null;
        const after_server = unc_tail[server_end + 1 ..];
        if (after_server.len == 0) return null;
        const share_end = std.mem.indexOfAny(u8, after_server, "/\\") orelse after_server.len;
        const share = after_server[0..share_end];
        if (share.len == 0 or std.mem.eql(u8, share, ".") or std.mem.eql(u8, share, "..")) return null;
        const root_len = 2 + server.len + 1 + share.len;
        if (root_len > buf.len) return null;
        buf[0] = '/';
        buf[1] = '/';
        @memcpy(buf[2 .. 2 + server.len], server);
        buf[2 + server.len] = '/';
        @memcpy(buf[2 + server.len + 1 .. root_len], share);
        prefix_len = root_len;
        is_unc = true;
        rest = if (share_end < after_server.len) after_server[share_end..] else "";
    } else if (path[0] != '/' and !(is_windows and path[0] == '\\')) {
        return null;
    }
    if (path.len > buf.len) return null;
    var len: usize = prefix_len; // buf 中已写入长度;不含尾 /(根除外)
    const seps = if (is_windows) "/\\" else "/";
    var it = std.mem.splitAny(u8, rest, seps);
    while (it.next()) |seg| {
        if (seg.len == 0 or std.mem.eql(u8, seg, ".")) continue;
        if (std.mem.eql(u8, seg, "..")) {
            // 弹出上一段(根处 clamp 不再弹)
            if (len > prefix_len) {
                const prev = std.mem.lastIndexOfScalar(u8, buf[prefix_len..len], '/') orelse 0;
                len = prefix_len + prev;
            }
            continue;
        }
        if (len + 1 + seg.len > buf.len) return null;
        buf[len] = '/';
        @memcpy(buf[len + 1 .. len + 1 + seg.len], seg);
        len += 1 + seg.len;
    }
    if (len == prefix_len) {
        if (is_unc) return buf[0..len];
        if (len + 1 > buf.len) return null;
        buf[len] = '/';
        return buf[0 .. len + 1]; // 全消光 → 根("/" 或 "C:/")
    }
    return buf[0..len];
}

/// 词法折叠 `.`/`..`/`//`,**支持绝对与相对路径**(相对时保留无法抵消的前导 `../`)。
/// 用途:旧 rule_matcher(config.json permission_rules)对**未锚定**的 path_glob 做匹配,
/// 路径可能是相对的(`src/foo`),无 cwd 可 resolveAbs——故用相对折叠:`src/../../etc/x`
/// → `../etc/x`(不再匹配 `src/**`),消除 B1 `..` 逃逸。绝对路径 `/proj/../etc` → `/etc`。
/// 输出写进 buf;path 超出 buf 或空 → null。语义对齐 Go filepath.Clean / Rust Path 词法。
pub fn foldLexicalRel(buf: []u8, path: []const u8) ?[]const u8 {
    return foldLexicalRelSeparators(buf, path, false);
}

pub fn foldLexicalRelAnySeparator(buf: []u8, path: []const u8) ?[]const u8 {
    return foldLexicalRelSeparators(buf, path, true);
}

fn foldLexicalRelSeparators(buf: []u8, path: []const u8, any_separator: bool) ?[]const u8 {
    if (path.len == 0) return null;
    if (path.len > buf.len) return null;
    var rest = path;
    var absolute = isPathSeparator(any_separator, path[0]);
    var len: usize = 0; // 已写入长度(不含前导 / 的隐式根)
    var root_len: usize = 0;
    if (any_separator and host_windows and path.len >= 2 and path[1] == ':' and std.ascii.isAlphabetic(path[0])) {
        buf[0] = std.ascii.toUpper(path[0]);
        buf[1] = ':';
        len = 2;
        root_len = 2;
        absolute = true;
        rest = path[2..];
    }
    // 段栈用 buf 本身;相对路径无法抵消的前导 `..` 段原样保留(has_poppable 判 last_seg==".."
    // 阻止后续段错误抵消它)。
    var it = std.mem.splitAny(u8, rest, if (any_separator) "/\\" else "/");
    while (it.next()) |seg| {
        if (seg.len == 0 or std.mem.eql(u8, seg, ".")) continue;
        if (std.mem.eql(u8, seg, "..")) {
            // 能否弹出上一段?能弹的条件:存在一个"非前导 .."的已写段。
            const has_poppable = blk: {
                if (len <= root_len) break :blk false;
                // 最后一段起点
                const last_start = std.mem.lastIndexOfScalar(u8, buf[0..len], '/');
                const seg_start = if (last_start) |i| i + 1 else 0;
                const last_seg = buf[seg_start..len];
                if (std.mem.eql(u8, last_seg, "..")) break :blk false; // 前导 ..,不可抵消
                break :blk true;
            };
            if (has_poppable) {
                const prev = std.mem.lastIndexOfScalar(u8, buf[0..len], '/') orelse 0;
                len = prev;
                continue;
            }
            // 不可抵消:绝对路径在根处 clamp(丢弃);相对路径保留前导 ..
            if (absolute) continue;
            const piece = if (len == 0) ".." else "/..";
            if (len + piece.len > buf.len) return null;
            @memcpy(buf[len .. len + piece.len], piece);
            len += piece.len;
            continue;
        }
        const piece_len = seg.len + 1; // "/seg" 或(相对首段)"seg"
        if (len == 0 and !absolute) {
            if (seg.len > buf.len) return null;
            @memcpy(buf[0..seg.len], seg);
            len = seg.len;
        } else {
            if (len + piece_len > buf.len) return null;
            buf[len] = '/';
            @memcpy(buf[len + 1 .. len + 1 + seg.len], seg);
            len += piece_len;
        }
    }
    if (len == 0) {
        if (absolute) {
            buf[0] = '/';
            return buf[0..1];
        }
        buf[0] = '.'; // 相对全消光 → "."(当前目录)
        return buf[0..1];
    }
    return buf[0..len];
}

fn joinPath(buf: []u8, a: []const u8, b: []const u8) ?[]const u8 {
    const total = a.len + 1 + b.len;
    if (total > buf.len) return null;
    @memcpy(buf[0..a.len], a);
    buf[a.len] = '/';
    @memcpy(buf[a.len + 1 .. a.len + 1 + b.len], b);
    return buf[0..total];
}

/// gitignore 风格 glob:`*` 单段、`**` 多段。
fn matchGitignoreGlob(pattern: []const u8, path: []const u8, fold: bool) bool {
    // 简化:** 当作 `*` 包含 / 处理;`*` 不跨 /
    return matchGitignoreImpl(pattern, 0, path, 0, fold);
}

pub fn isPathSeparator(fold: bool, c: u8) bool {
    return c == '/' or (fold and c == '\\');
}

pub fn pathByte(fold: bool, c: u8) u8 {
    if (!fold) return c;
    return if (c == '\\') '/' else std.ascii.toLower(c);
}

fn containsPathSeparator(fold: bool, s: []const u8) bool {
    for (s) |c| if (isPathSeparator(fold, c)) return true;
    return false;
}

fn matchGitignoreImpl(p: []const u8, pi: usize, s: []const u8, si: usize, fold: bool) bool {
    var i = pi;
    var j = si;
    while (i < p.len) {
        if (i + 1 < p.len and p[i] == '*' and p[i + 1] == '*') {
            // ** 吞任意(含 /)
            i += 2;
            // 跳一个 / 让 `**/` 匹配
            if (i < p.len and isPathSeparator(fold, p[i])) i += 1;
            if (i >= p.len) return true;
            while (j <= s.len) : (j += 1) {
                if (matchGitignoreImpl(p, i, s, j, fold)) return true;
            }
            return false;
        }
        if (p[i] == '*') {
            // * 不跨 /
            i += 1;
            if (i >= p.len) {
                // 末尾 *:吞到下个 / 或 EOL
                while (j < s.len and !isPathSeparator(fold, s[j])) j += 1;
                return j == s.len;
            }
            while (j <= s.len) : (j += 1) {
                if (matchGitignoreImpl(p, i, s, j, fold)) return true;
                if (j < s.len and isPathSeparator(fold, s[j])) break; // * 不跨 /
            }
            return false;
        }
        if (j >= s.len) return false;
        if (pathByte(fold, p[i]) != pathByte(fold, s[j])) return false;
        i += 1;
        j += 1;
    }
    return j == s.len;
}

// ============================================================================
// WebFetch domain
// ============================================================================

fn matchesWebDomain(allowed: []const u8, args: []const u8) bool {
    // 从 args 抽 url 字段 → 解析 host
    const url = extractStringField(args, "url") orelse return false;
    const host = hostFromUrl(url) orelse return false;
    // 严格相等 或 `*.example.com` 子域名
    if (std.mem.eql(u8, host, allowed)) return true;
    if (std.mem.startsWith(u8, allowed, "*.")) {
        const suffix = allowed[1..]; // ".example.com"
        return std.mem.endsWith(u8, host, suffix);
    }
    return false;
}

fn hostFromUrl(url: []const u8) ?[]const u8 {
    // 跳过 scheme://
    var s = url;
    if (std.mem.indexOf(u8, s, "://")) |i| s = s[i + 3 ..];
    // 取到第一个 / 或 ? 或 # 或 :(port)
    var end: usize = s.len;
    for (s, 0..) |c, i| {
        if (c == '/' or c == '?' or c == '#' or c == ':') {
            end = i;
            break;
        }
    }
    if (end == 0) return null;
    return s[0..end];
}

// ============================================================================
// Skill / Agent / MCP
// ============================================================================

fn matchesSkill(sm: SkillMatch, args: []const u8) bool {
    const name = extractStringField(args, "name") orelse return false;
    if (sm.prefix) return std.mem.startsWith(u8, name, sm.name);
    return std.mem.eql(u8, name, sm.name);
}

fn matchesAgent(allowed_name: []const u8, args: []const u8) bool {
    const subtype = extractStringField(args, "subagent_type") orelse return false;
    return std.mem.eql(u8, subtype, allowed_name);
}

/// `mcp__server` / `mcp__server__*` / `mcp__server__tool` / `mcp__server__prefix*`
/// (Claude Code 的 MCP 规则形式;允许规则的通配必须跟在字面量 `mcp__<server>__` 之后)。
/// 模型可见的 MCP 工具名是 `mcp__<server>__<tool>`(mcp/naming.zig);旧的
/// `<server>__<tool>` 命名按补上 `mcp__` 前缀后同样匹配。
fn matchesMcp(pattern: []const u8, tool_name: []const u8) bool {
    if (!std.mem.startsWith(u8, pattern, "mcp__")) return false;
    var name_buf: [512]u8 = undefined;
    const name = if (std.mem.startsWith(u8, tool_name, "mcp__"))
        tool_name
    else
        std.fmt.bufPrint(&name_buf, "mcp__{s}", .{tool_name}) catch return false;
    const after = pattern[5..];
    var buf: [512]u8 = undefined;
    const sep = std.mem.indexOf(u8, after, "__") orelse {
        // mcp__server — 该 server 的任意工具
        const need = std.fmt.bufPrint(&buf, "mcp__{s}__", .{after}) catch return false;
        return std.mem.startsWith(u8, name, need);
    };
    const server = after[0..sep];
    const tool_part = after[sep + 2 ..];
    if (std.mem.endsWith(u8, tool_part, "*")) {
        // mcp__server__* / mcp__server__get_* — 字面量前缀
        const need = std.fmt.bufPrint(&buf, "mcp__{s}__{s}", .{ server, tool_part[0 .. tool_part.len - 1] }) catch return false;
        return std.mem.startsWith(u8, name, need);
    }
    const need = std.fmt.bufPrint(&buf, "mcp__{s}__{s}", .{ server, tool_part }) catch return false;
    return std.mem.eql(u8, name, need);
}

// ============================================================================
// args 抽字段(共用 util/json 但简化)
// ============================================================================

/// command 字段的 JSON 转义原文(未 unescape)。Bash 规则匹配不用它,用 commandFromArgs。
pub fn extractCommand(args: []const u8) []const u8 {
    return extractStringField(args, "command") orelse "";
}

pub fn extractPath(args: []const u8) []const u8 {
    return extractStringField(args, "file_path") orelse
        extractStringField(args, "notebook_path") orelse
        extractStringField(args, "path") orelse "";
}

/// A top-level string argument, still JSON-escaped: the same structural
/// lookup the executors use (`tools/common.extractJsonArg`), so the rule
/// matcher and the tool read the same member (issue #494).
fn extractStringField(args: []const u8, field: []const u8) ?[]const u8 {
    const value = util_json_mod.topLevelField(args, field) orelse return null;
    if (value.len < 2 or value[0] != '"') return null;
    return value[1 .. value.len - 1];
}

// ============================================================================
// Tests
// ============================================================================

const testing = std.testing;

test "parseRule: bare tool name = all" {
    const r = try parseRule("Bash");
    try testing.expectEqualStrings("Bash", r.tool);
    try testing.expect(r.spec == .all);
}

test "parseRule: Bash(*) = all" {
    const r = try parseRule("Bash(*)");
    try testing.expect(r.spec == .all);
}

test "parseRule: Bash(npm run *) parses pattern" {
    const r = try parseRule("Bash(npm run *)");
    try testing.expectEqualStrings("npm run *", r.spec.bash_pattern);
}

test "parseRule: Read(./.env) path cwd" {
    const r = try parseRule("Read(./.env)");
    try testing.expect(r.spec.path_pattern.anchor == .cwd);
    try testing.expectEqualStrings(".env", r.spec.path_pattern.glob);
}

test "parseRule: Edit(/src/**) path project" {
    const r = try parseRule("Edit(/src/**)");
    try testing.expect(r.spec.path_pattern.anchor == .project);
    try testing.expectEqualStrings("src/**", r.spec.path_pattern.glob);
}

test "parseRule: Read(//Users/alice/secrets/**) absolute" {
    const r = try parseRule("Read(//Users/alice/secrets/**)");
    try testing.expect(r.spec.path_pattern.anchor == .absolute);
}

test "parseRule: Read(~/.ssh/**) home" {
    const r = try parseRule("Read(~/.ssh/**)");
    try testing.expect(r.spec.path_pattern.anchor == .home);
    try testing.expectEqualStrings(".ssh/**", r.spec.path_pattern.glob);
}

test "parseRule: WebFetch(domain:example.com)" {
    const r = try parseRule("WebFetch(domain:example.com)");
    try testing.expectEqualStrings("example.com", r.spec.web_domain);
}

test "parseRule: WebFetch missing domain: errors" {
    try testing.expectError(error.InvalidWebFetchSpec, parseRule("WebFetch(example.com)"));
}

test "parseRule: Skill(deploy) exact + Skill(deploy *) prefix" {
    const r1 = try parseRule("Skill(deploy)");
    try testing.expect(r1.spec.skill_match.prefix == false);
    try testing.expectEqualStrings("deploy", r1.spec.skill_match.name);

    const r2 = try parseRule("Skill(deploy *)");
    try testing.expect(r2.spec.skill_match.prefix == true);
    try testing.expectEqualStrings("deploy", r2.spec.skill_match.name);
}

test "parseRule: Agent(Explore)" {
    const r = try parseRule("Agent(Explore)");
    try testing.expectEqualStrings("Explore", r.spec.agent_name);
}

test "parseRule: mcp__server" {
    const r = try parseRule("mcp__puppeteer");
    try testing.expectEqualStrings("mcp", r.tool);
    try testing.expectEqualStrings("mcp__puppeteer", r.spec.mcp_match);
}

test "parseRule: unterminated paren errors" {
    try testing.expectError(error.UnterminatedParen, parseRule("Bash(npm"));
}

test "matchesBashPattern: exact" {
    try testing.expect(matchesBashPattern("npm run build", "npm run build"));
    try testing.expect(!matchesBashPattern("npm run build", "npm run test"));
}

test "matchesBashPattern: prefix with boundary 'npm *'" {
    try testing.expect(matchesBashPattern("npm *", "npm install"));
    try testing.expect(matchesBashPattern("npm *", "npm"));
    try testing.expect(!matchesBashPattern("npm *", "npmext"));
}

test "matchesBashPattern: 'ls *' boundary vs 'ls*' no boundary" {
    try testing.expect(matchesBashPattern("ls *", "ls -la"));
    try testing.expect(!matchesBashPattern("ls *", "lsof"));
    try testing.expect(matchesBashPattern("ls*", "ls -la"));
    try testing.expect(matchesBashPattern("ls*", "lsof"));
}

test "matchesBashPattern: ':*' suffix equals ' *'" {
    try testing.expect(matchesBashPattern("ls:*", "ls -la"));
    try testing.expect(!matchesBashPattern("ls:*", "lsof"));
}

test "matchesBashPattern: middle wildcard 'git * main'" {
    try testing.expect(matchesBashPattern("git * main", "git checkout main"));
    try testing.expect(matchesBashPattern("git * main", "git log --oneline main"));
    try testing.expect(!matchesBashPattern("git * main", "git push origin master"));
}

test "matchesBashPattern: suffix '* install'" {
    try testing.expect(matchesBashPattern("* install", "npm install"));
    try testing.expect(matchesBashPattern("* install", "pip install"));
    try testing.expect(!matchesBashPattern("* install", "npm test"));
}

test "matchGitignoreGlob: ** recursive, * single segment" {
    try testing.expect(matchGitignoreGlob("**/*.ts", "src/foo.ts", false));
    try testing.expect(matchGitignoreGlob("**/*.ts", "deep/nested/foo.ts", false));
    try testing.expect(matchGitignoreGlob("src/**", "src/foo/bar.ts", false));
    try testing.expect(!matchGitignoreGlob("src/*", "src/foo/bar.ts", false)); // * 不跨 /
    try testing.expect(matchGitignoreGlob("src/*", "src/foo.ts", false));
}

test "hostFromUrl: extract hostname" {
    try testing.expectEqualStrings("github.com", hostFromUrl("https://github.com/foo/bar").?);
    try testing.expectEqualStrings("api.example.com", hostFromUrl("http://api.example.com:8080/path").?);
}

test "matchesWebDomain: exact + wildcard" {
    const r1 = RuleSpec{ .tool = "WebFetch", .spec = .{ .web_domain = "github.com" } };
    var mctx = MatchContext{};
    try testing.expect(matches(&r1, &mctx, "WebFetch", "{\"url\":\"https://github.com/foo\"}"));
    try testing.expect(!matches(&r1, &mctx, "WebFetch", "{\"url\":\"https://example.com/\"}"));

    const r2 = RuleSpec{ .tool = "WebFetch", .spec = .{ .web_domain = "*.googleapis.com" } };
    try testing.expect(matches(&r2, &mctx, "WebFetch", "{\"url\":\"https://maps.googleapis.com/api\"}"));
    try testing.expect(!matches(&r2, &mctx, "WebFetch", "{\"url\":\"https://google.com/\"}"));
}

test "matches: Bash rule via spec" {
    const r = try parseRule("Bash(git *)");
    var mctx = MatchContext{};
    try testing.expect(matches(&r, &mctx, "Bash", "{\"command\":\"git status\"}"));
    try testing.expect(!matches(&r, &mctx, "Bash", "{\"command\":\"rm -rf /\"}"));
}

test "matches: Read path glob (cwd anchor)" {
    const r = try parseRule("Read(*.env)");
    var mctx = MatchContext{ .cwd = "/proj" };
    try testing.expect(matches(&r, &mctx, "Read", "{\"file_path\":\"/proj/.env\"}"));
    // gitignore semantics:裸文件名匹配任意深度
    try testing.expect(matches(&r, &mctx, "Read", "{\"file_path\":\"/proj/sub/.env\"}"));
}

test "matches: Agent rule by subagent_type" {
    const r = try parseRule("Agent(Explore)");
    var mctx = MatchContext{};
    try testing.expect(matches(&r, &mctx, "Task", "{\"subagent_type\":\"Explore\"}"));
    try testing.expect(!matches(&r, &mctx, "Task", "{\"subagent_type\":\"Plan\"}"));
}

test "matches: mcp__server matches all tools from that server" {
    const r = try parseRule("mcp__puppeteer");
    var mctx = MatchContext{};
    try testing.expect(matches(&r, &mctx, "puppeteer__navigate", "{}"));
    try testing.expect(matches(&r, &mctx, "puppeteer__screenshot", "{}"));
    try testing.expect(!matches(&r, &mctx, "slack__send", "{}"));
}

test "matches: mcp__server__tool exact" {
    const r = try parseRule("mcp__puppeteer__navigate");
    var mctx = MatchContext{};
    try testing.expect(matches(&r, &mctx, "puppeteer__navigate", "{}"));
    try testing.expect(!matches(&r, &mctx, "puppeteer__screenshot", "{}"));
}

test "matches: Claude Code mcp__ names, server-wide and prefix wildcards" {
    var mctx = MatchContext{};
    const server = try parseRule("mcp__github");
    try testing.expect(matches(&server, &mctx, "mcp__github__create_issue", "{}"));
    try testing.expect(!matches(&server, &mctx, "mcp__githubx__create_issue", "{}"));
    const prefix = try parseRule("mcp__github__get_*");
    try testing.expect(matches(&prefix, &mctx, "mcp__github__get_issue", "{}"));
    try testing.expect(!matches(&prefix, &mctx, "mcp__github__create_issue", "{}"));
    const exact = try parseRule("mcp__github__create_issue");
    try testing.expect(matches(&exact, &mctx, "mcp__github__create_issue", "{}"));
    try testing.expect(!matches(&exact, &mctx, "mcp__github__create_issue_comment", "{}"));
}

test "matches: legacy server__tool rules keep selecting mcp__server__tool" {
    var mctx = MatchContext{};
    const legacy = try parseRule("github__create_issue");
    try testing.expect(matches(&legacy, &mctx, "mcp__github__create_issue", "{}"));
    try testing.expect(matches(&legacy, &mctx, "github__create_issue", "{}"));
    try testing.expect(!matches(&legacy, &mctx, "mcp__github__create_issue_comment", "{}"));
    const builtin = try parseRule("Read");
    try testing.expect(!matches(&builtin, &mctx, "mcp__Read", "{}"));
}

test "matchesMode: Bash compound — allow 要每段都匹中,deny/ask 任一段即命中" {
    const r = try parseRule("Bash(git *)");
    const mctx = MatchContext{};
    const mixed = "{\"command\":\"git status && rm -rf /\"}";
    // 单段:正常
    try testing.expect(matchesMode(&r, &mctx, "Bash", "{\"command\":\"git status\"}", .allow));
    // 复合且全是 git:OK
    try testing.expect(matchesMode(&r, &mctx, "Bash", "{\"command\":\"git status && git log\"}", .allow));
    // 复合且夹了 rm:allow 整体拒;deny/ask 的 git 段已匹中 → 命中
    try testing.expect(!matchesMode(&r, &mctx, "Bash", mixed, .allow));
    try testing.expect(matchesMode(&r, &mctx, "Bash", mixed, .deny));
    try testing.expect(matchesMode(&r, &mctx, "Bash", mixed, .ask));
    // 没有一段匹中 → 都不命中
    try testing.expect(!matchesMode(&r, &mctx, "Bash", "{\"command\":\"ls && rm x\"}", .deny));
    // 空命令按空串判定:`git *` 匹不中空串 → allow 不放行,deny 不命中
    try testing.expect(!matchesMode(&r, &mctx, "Bash", "{\"command\":\"\"}", .allow));
    try testing.expect(!matchesMode(&r, &mctx, "Bash", "{\"command\":\"\"}", .deny));
}

test "matchesMode: 无 command 字段的 bash-style 规则仍按空命令判定" {
    // 未知工具名按 bash-style pattern 解析;Grep 调用没有 command 字段,`**` 匹中空串 →
    // 等价整工具,deny 与 allow 都命中(拆段前即如此,不能因拆段静默失效)。
    const any = try parseRule("Grep(**)");
    const mctx = MatchContext{};
    try testing.expect(matchesMode(&any, &mctx, "Grep", "{\"pattern\":\"x\"}", .deny));
    try testing.expect(matchesMode(&any, &mctx, "Grep", "{\"pattern\":\"x\"}", .allow));
    // 匹不中空串的 pattern 照旧不命中
    const rm = try parseRule("Bash(rm *)");
    try testing.expect(!matchesMode(&rm, &mctx, "Bash", "{\"description\":\"x\"}", .deny));
}

test "commandFromArgs: 与 Bash 工具同一取字段 + unescape" {
    var buf: [256]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&buf);
    const a = fba.allocator();
    // JSON 转义的换行、`&&`、引号是 shell 收到的真字节
    try testing.expectEqualStrings("ls\nrm x", (try commandFromArgs(a, "{\"command\":\"ls\\nrm x\"}")).?);
    try testing.expectEqualStrings("a && b", (try commandFromArgs(a, "{\"command\":\"a \\u0026\\u0026 b\"}")).?);
    try testing.expectEqualStrings("echo \"x\"", (try commandFromArgs(a, "{\"command\": \"echo \\\"x\\\"\"}")).?);
    // 非字符串值:Bash 工具照样把裸 token 交给 shell,规则也按它判
    try testing.expectEqualStrings("true", (try commandFromArgs(a, "{\"command\":true}")).?);
    try testing.expect((try commandFromArgs(a, "{\"description\":\"x\"}")) == null);
}

test "matchesMode: Bash 判不了(内存不足)时 allow 不命中、deny/ask 命中" {
    // 超出栈缓冲的命令落到 mctx.alloc:失败分配器下 unescape 做不完。
    var args: [4096]u8 = undefined;
    const head = "{\"command\":\"echo ";
    @memcpy(args[0..head.len], head);
    @memset(args[head.len .. args.len - 2], 'a');
    @memcpy(args[args.len - 2 ..], "\"}");
    const deny_rm = try parseRule("Bash(rm *)");
    const allow_echo = try parseRule("Bash(echo *)");

    const oom = MatchContext{ .alloc = testing.failing_allocator };
    try testing.expect(matchesMode(&deny_rm, &oom, "Bash", &args, .deny));
    try testing.expect(matchesMode(&deny_rm, &oom, "Bash", &args, .ask));
    try testing.expect(!matchesMode(&allow_echo, &oom, "Bash", &args, .allow));
    // 对照:分配成功时按内容判定
    const ok = MatchContext{ .alloc = testing.allocator };
    try testing.expect(!matchesMode(&deny_rm, &ok, "Bash", &args, .deny));
    try testing.expect(matchesMode(&allow_echo, &ok, "Bash", &args, .allow));
}

test "matchesMode: 良性 wrapper(timeout/nice/nohup…)所有规则都看穿" {
    const r = try parseRule("Bash(npm test)");
    const mctx = MatchContext{};
    const wrapped = [_][]const u8{
        "{\"command\":\"timeout 30 npm test\"}",
        "{\"command\":\"nice -n 5 npm test\"}",
        "{\"command\":\"timeout -s KILL 30 nice -n 5 nohup npm test\"}",
        "{\"command\":\"timeout 30 npm test && stdbuf -oL npm test\"}",
    };
    for (wrapped) |args| {
        errdefer std.debug.print("args: {s}\n", .{args});
        try testing.expect(matchesMode(&r, &mctx, "Bash", args, .allow));
        try testing.expect(matchesMode(&r, &mctx, "Bash", args, .deny));
    }
}

test "matchesMode: env/xargs 包着的命令只有 deny/ask 看穿,allow 不替它放行" {
    const r = try parseRule("Bash(git *)");
    const mctx = MatchContext{};
    const wrapped = [_][]const u8{
        "{\"command\":\"env LD_PRELOAD=/tmp/x.so git status\"}",
        "{\"command\":\"env PATH=/tmp/evil:$PATH git status\"}",
        "{\"command\":\"timeout 5 env GIT_SSH_COMMAND=/tmp/evil.sh git fetch\"}",
        "{\"command\":\"xargs git add\"}",
        "{\"command\":\"git status && env LD_PRELOAD=/tmp/x.so git status\"}",
    };
    for (wrapped) |args| {
        errdefer std.debug.print("args: {s}\n", .{args});
        try testing.expect(!matchesMode(&r, &mctx, "Bash", args, .allow));
        try testing.expect(matchesMode(&r, &mctx, "Bash", args, .deny));
        try testing.expect(matchesMode(&r, &mctx, "Bash", args, .ask));
    }
    // 良性 wrapper 的参数有展开:剥不动,allow 也不替它放行
    try testing.expect(!matchesMode(&r, &mctx, "Bash", "{\"command\":\"timeout $T git status\"}", .allow));
    // deny 按真实语法剥得比启发式准:`-s KILL` 的值不再被当成命令
    const rm = try parseRule("Bash(rm *)");
    try testing.expect(matchesMode(&rm, &mctx, "Bash", "{\"command\":\"timeout -s KILL 5 rm x\"}", .deny));
    // 启发式一口气剥完的命令仍是 deny 的候选:真实语法剥出 `FOO=bar rm x`,启发式剥出 `rm x`
    try testing.expect(matchesMode(&rm, &mctx, "Bash", "{\"command\":\"timeout 5 FOO=bar rm x\"}", .deny));
}

test "matchesMode: Bash 规则也按原文比,wrapper 本身可以被点名" {
    const mctx = MatchContext{};
    // 只比剥完的命令时,点名 wrapper 的规则永远匹不中
    const xargs = try parseRule("Bash(xargs *)");
    try testing.expect(matchesMode(&xargs, &mctx, "Bash", "{\"command\":\"find . | xargs rm\"}", .deny));
    const env = try parseRule("Bash(env *)");
    try testing.expect(matchesMode(&env, &mctx, "Bash", "{\"command\":\"env X=1 rm x\"}", .ask));
    // 中间一层也是候选
    const nice = try parseRule("Bash(nice *)");
    try testing.expect(matchesMode(&nice, &mctx, "Bash", "{\"command\":\"timeout 5 nice rm x\"}", .deny));
    // allow 点名 wrapper:放行的就是写出来的这条命令
    const server = try parseRule("Bash(nohup ./server *)");
    try testing.expect(matchesMode(&server, &mctx, "Bash", "{\"command\":\"nohup ./server --port 1\"}", .allow));
}

test "matchesMode: symlink deny triggers if target matches (任一)" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest; // 用 POSIX symlink() 造真符号链接测拒绝,windows 无此 syscall
    // 建一个真 symlink: <per-pid dir>/link.txt → <per-pid dir>/secret.env
    var secret_buf: [512]u8 = undefined;
    const secret = tt.path(&secret_buf, "secret.env");
    var link_buf: [512]u8 = undefined;
    const link = tt.path(&link_buf, "link.txt");
    const link_path: []const u8 = link;

    // 创建 secret 文件
    const fd = pfs.open(secret.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, @as(std.c.mode_t, 0o644));
    if (fd < 0) return error.SkipZigTest;
    _ = pfs.close(fd);
    defer pfs.unlinkPath(secret.ptr) catch {};
    // 创建 symlink link → secret
    pfs.unlinkPath(link.ptr) catch {};
    if (std.c.symlink(secret.ptr, link.ptr) != 0) return error.SkipZigTest;
    defer pfs.unlinkPath(link.ptr) catch {};

    // deny 规则:Read(secret 的 basename) — 裸文件名 gitignore 语义,匹配任意深度
    // 用户访问 link(basename=link.txt 不匹配),但 realpath 解析到 secret
    // (basename=secret.env 匹配)→ deny 任一即触发;两者都在 cwd(/tmp)之下的 per-pid 目录里
    const secret_name = "secret.env";
    var pat_buf: [96]u8 = undefined;
    const pat = try std.fmt.bufPrint(&pat_buf, "Read({s})", .{secret_name}); // cwd anchor 裸文件名
    const r = try parseRule(pat);
    // cwd 必须是 /tmp 的**解析后**路径:macOS 上 /tmp 是 /private/tmp 的符号链接,
    // Linux 上就是 /tmp。硬编码任一侧都会让另一侧的 realpath 落在 cwd 之外。
    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd_z = pfs.realpath("/tmp", &cwd_buf) orelse return error.SkipZigTest;
    var mctx = MatchContext{ .cwd = std.mem.span(cwd_z) };

    var args_buf: [256]u8 = undefined;
    const args = try std.fmt.bufPrint(&args_buf, "{{\"file_path\":\"{s}\"}}", .{link_path});

    // deny 模式:link basename 不匹配,但 realpath(secret) basename 匹配 → 任一即触发
    try testing.expect(matchesMode(&r, &mctx, "Read", args, .deny));
}

test "normalizeLexical: 消 . .. // 与根 clamp" {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    try testing.expectEqualStrings("/a/b", normalizeLexical(&buf, "/a/b").?);
    try testing.expectEqualStrings("/a/b", normalizeLexical(&buf, "/a//b/").?);
    try testing.expectEqualStrings("/a/b", normalizeLexical(&buf, "/a/./b").?);
    try testing.expectEqualStrings("/etc/passwd", normalizeLexical(&buf, "/proj/../etc/passwd").?);
    try testing.expectEqualStrings("/", normalizeLexical(&buf, "/..").?);
    try testing.expectEqualStrings("/", normalizeLexical(&buf, "/a/..").?);
    // 非绝对路径 → null
    try testing.expect(normalizeLexical(&buf, "a/b") == null);
    try testing.expect(normalizeLexical(&buf, "") == null);
}

test "isInWorkingDirs: cwd 内/外 + additional_dirs + .. 逃逸 + 边界" {
    const extra = [_][]const u8{ "/extra/lib", "/opt/data/" };
    const mctx = MatchContext{ .cwd = "/proj", .additional_dirs = &extra };

    // cwd 子树内(不存在的路径:realpath 失败 → 只词法判定)
    try testing.expect(isInWorkingDirs(&mctx, "/proj/src/cczig_wd_nonexistent.zig"));
    try testing.expect(isInWorkingDirs(&mctx, "/proj"));
    // additional dir 内(含尾 / 配置的归一化)
    try testing.expect(isInWorkingDirs(&mctx, "/extra/lib/cczig_wd_x.txt"));
    try testing.expect(isInWorkingDirs(&mctx, "/opt/data/cczig_wd_y.bin"));
    // 集外
    try testing.expect(!isInWorkingDirs(&mctx, "/etc/passwd"));
    try testing.expect(!isInWorkingDirs(&mctx, "/extra/other/z"));
    // `..` 逃逸:词法归一化后指向集外 → 拒
    try testing.expect(!isInWorkingDirs(&mctx, "/proj/../etc/passwd"));
    try testing.expect(!isInWorkingDirs(&mctx, "/extra/lib/../../etc/x"));
    // 前缀非段边界:/proj 不匹配 /project
    try testing.expect(!isInWorkingDirs(&mctx, "/project/file"));
    // 相对路径按 cwd 解析
    try testing.expect(isInWorkingDirs(&mctx, "src/cczig_wd_rel.zig"));
    try testing.expect(!isInWorkingDirs(&mctx, "../outside.txt"));
    // cwd 空 → 恒 false(无 scope 信息)
    const mctx_nocwd = MatchContext{ .additional_dirs = &extra };
    try testing.expect(!isInWorkingDirs(&mctx_nocwd, "/extra/lib/f"));
    // 空路径
    try testing.expect(!isInWorkingDirs(&mctx, ""));
}

test "dirContainsForPlatform: Windows verbatim paths match plain directories without weakening checks" {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    try testing.expectEqualStrings("C:/work/extra/first.txt", normalizeLexicalForPlatform(&buf, "\\\\?\\C:\\work\\extra\\first.txt", true).?);
    try testing.expectEqualStrings("//srv/share/extra/first.txt", normalizeLexicalForPlatform(&buf, "\\\\?\\UNC\\srv\\share\\extra\\first.txt", true).?);
    try testing.expectEqualStrings("//srv/share", normalizeLexicalForPlatform(&buf, "\\\\?\\UNC\\srv\\share", true).?);
    try testing.expectEqualStrings("//srv/share", normalizeLexicalForPlatform(&buf, "\\\\?\\UNC\\srv\\share\\..", true).?);
    try testing.expectEqualStrings("//srv/share/share2/file.txt", normalizeLexicalForPlatform(&buf, "\\\\?\\UNC\\srv\\share\\..\\share2\\file.txt", true).?);
    try testing.expect(normalizeLexicalForPlatform(&buf, "\\\\?\\UNC\\srv", true) == null);
    try testing.expect(normalizeLexicalForPlatform(&buf, "\\\\\\share", true) == null);
    try testing.expect(normalizeLexicalForPlatform(&buf, "\\\\srv\\..", true) == null);
    try testing.expect(normalizeLexicalForPlatform(&buf, "\\\\?\\Volume{0a1b2c3d}\\work\\extra\\first.txt", true) == null);

    try testing.expect(dirContainsForPlatform("C:\\work\\extra", "\\\\?\\C:\\work\\extra\\first.txt", true));
    try testing.expect(dirContainsForPlatform("\\\\?\\C:\\work\\extra", "C:\\work\\extra\\first.txt", true));
    try testing.expect(dirContainsForPlatform("\\\\srv\\share\\extra", "\\\\?\\UNC\\srv\\share\\extra\\first.txt", true));
    try testing.expect(dirContainsForPlatform("\\\\?\\UNC\\srv\\share\\extra", "\\\\srv\\share\\extra\\first.txt", true));
    try testing.expect(!dirContainsForPlatform("\\\\srv\\share2", "\\\\?\\UNC\\srv\\share\\..\\share2\\file.txt", true));
    try testing.expect(!dirContainsForPlatform("\\\\?\\UNC\\srv\\share2", "\\\\srv\\share\\..\\share2\\file.txt", true));
    try testing.expect(!dirContainsForPlatform("\\\\srv\\share\\extra", "\\\\?\\UNC\\srv\\share\\extra\\..\\outside.txt", true));
    try testing.expect(!dirContainsForPlatform("\\\\srv\\share", "\\\\?\\UNC\\srv", true));
    try testing.expect(!dirContainsForPlatform("C:\\work\\extra", "\\\\?\\C:\\work\\extra_other\\first.txt", true));
    try testing.expect(!dirContainsForPlatform("C:\\work\\extra", "\\\\?\\C:\\work\\extra\\..\\outside.txt", true));
    try testing.expect(!dirContainsForPlatform("C:\\work\\extra", "\\\\?\\Volume{0a1b2c3d}\\work\\extra\\first.txt", true));
}

test "isInWorkingDirs: 指向区外的 symlink 不放行(allow 双匹配语义)" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    // 每进程唯一目录里造 dir + 指向 /etc/hosts 的 symlink
    var dir_buf: [512]u8 = undefined;
    const dir = @import("metacodes-base").util.fs.testing.perPidDir(&dir_buf, "cc-zig-wd");
    _ = pfs.mkdir(dir.ptr, 0o755);
    defer _ = pfs.rmdir(dir.ptr);
    var link_buf: [600]u8 = undefined;
    const linkz = try std.fmt.bufPrint(&link_buf, "{s}/esc.txt\x00", .{dir});
    const link = linkz[0 .. linkz.len - 1];
    pfs.unlinkPath(@ptrCast(linkz.ptr)) catch {};
    if (std.c.symlink("/etc/hosts", @ptrCast(linkz.ptr)) != 0) return error.SkipZigTest;
    defer pfs.unlinkPath(@ptrCast(linkz.ptr)) catch {};

    // dir 为唯一工作目录:link 词法在内,但 realpath 指向 /etc/hosts(集外)→ 拒
    const mctx = MatchContext{ .cwd = dir };
    try testing.expect(!isInWorkingDirs(&mctx, link));
    // 对照:dir 内真实文件放行(不存在的普通路径,realpath 失败走词法)
    var f_buf: [160]u8 = undefined;
    const f = try std.fmt.bufPrint(&f_buf, "{s}/normal.txt", .{dir});
    try testing.expect(isInWorkingDirs(&mctx, f));
}

test "extractPath: notebook_path 也可提取(NotebookEdit protected/scope 门用)" {
    try testing.expectEqualStrings(
        "/x/n.ipynb",
        extractPath("{\"notebook_path\":\"/x/n.ipynb\",\"new_source\":\"y\"}"),
    );
}

test "foldLexicalRel: 绝对 + 相对 + 前导 .. 保留 + 全消光" {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    // 绝对
    try testing.expectEqualStrings("/a/b", foldLexicalRel(&buf, "/a/b").?);
    try testing.expectEqualStrings("/etc/passwd", foldLexicalRel(&buf, "/proj/../etc/passwd").?);
    try testing.expectEqualStrings("/etc", foldLexicalRel(&buf, "/proj/../../etc").?); // 根 clamp
    try testing.expectEqualStrings("/", foldLexicalRel(&buf, "/..").?);
    // 相对:.. 抵消 + 无法抵消的前导 .. 保留
    try testing.expectEqualStrings("etc/passwd", foldLexicalRel(&buf, "src/../etc/passwd").?);
    try testing.expectEqualStrings("../etc/passwd", foldLexicalRel(&buf, "src/../../etc/passwd").?);
    try testing.expectEqualStrings("../../x", foldLexicalRel(&buf, "../../x").?);
    try testing.expectEqualStrings("a/b", foldLexicalRel(&buf, "a/./b").?);
    try testing.expectEqualStrings("a/b", foldLexicalRel(&buf, "a//b/").?);
    // 全消光
    try testing.expectEqualStrings(".", foldLexicalRel(&buf, "a/..").?);
    try testing.expectEqualStrings(".", foldLexicalRel(&buf, ".").?);
    // 空 → null
    try testing.expect(foldLexicalRel(&buf, "") == null);
}

test "P1 修复: 绝对锚 //etc/** deny 规则不再 fail-open(实际匹配 /etc/passwd)" {
    // 修复前:glob=/etc/**(留前导 /)vs rel=etc/passwd → 恒不匹配 → deny 静默失效。
    const r = try parseRule("Edit(//etc/**)");
    try testing.expect(r.spec.path_pattern.anchor == .absolute);
    try testing.expectEqualStrings("etc/**", r.spec.path_pattern.glob); // 剥两个前导 /

    const mctx = MatchContext{ .cwd = "/proj", .project_root = "/proj" };
    var abuf: [256]u8 = undefined;
    // /etc/passwd 命中 → deny 模式真触发(修复前 false=fail-open)
    const args = try std.fmt.bufPrint(&abuf, "{{\"file_path\":\"/etc/passwd\"}}", .{});
    try testing.expect(matchesMode(&r, &mctx, "Edit", args, .deny));
    // 非 /etc 路径不误伤
    const args2 = try std.fmt.bufPrint(&abuf, "{{\"file_path\":\"/proj/src/a.zig\"}}", .{});
    try testing.expect(!matchesMode(&r, &mctx, "Edit", args2, .deny));
}

test "Windows: normalizeLexical 盘符/反斜杠/大小写规范化" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    var buf: [256]u8 = undefined;
    try testing.expectEqualStrings("D:/a/b", normalizeLexical(&buf, "d:\\a\\.\\c\\..\\b").?);
    try testing.expectEqualStrings("C:/", normalizeLexical(&buf, "C:\\").?);
    try testing.expectEqualStrings("C:/", normalizeLexical(&buf, "C:/x/../..").?); // 盘符根 clamp
    try testing.expect(normalizeLexical(&buf, "C:foo") == null); // 盘符相对拒绝
    try testing.expectEqualStrings("/tmp/x", normalizeLexical(&buf, "/tmp//x/.").?); // POSIX 形原语义
}

test "Windows: 盘符绝对路径规则命中(cwd 锚 + 绝对锚 + 大小写不敏感)" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    {
        const r = try parseRule("Write(./src/**)");
        const mctx = MatchContext{ .cwd = "C:\\proj", .project_root = "C:\\proj" };
        var abuf: [256]u8 = undefined;
        const args = try std.fmt.bufPrint(&abuf, "{{\"file_path\":\"C:/proj/src/a.zig\"}}", .{});
        try testing.expect(matchesMode(&r, &mctx, "Write", args, .allow));
        const args_case = try std.fmt.bufPrint(&abuf, "{{\"file_path\":\"c:/PROJ/src/b.zig\"}}", .{});
        try testing.expect(matchesMode(&r, &mctx, "Write", args_case, .allow));
        const args_out = try std.fmt.bufPrint(&abuf, "{{\"file_path\":\"C:/other/src/c.zig\"}}", .{});
        try testing.expect(!matchesMode(&r, &mctx, "Write", args_out, .allow));
    }
    {
        const r = try parseRule("Write(//Users/x/**)");
        const mctx = MatchContext{ .cwd = "C:\\proj", .project_root = "C:\\proj" };
        var abuf: [256]u8 = undefined;
        const args = try std.fmt.bufPrint(&abuf, "{{\"file_path\":\"C:/Users/x/key.pem\"}}", .{});
        try testing.expect(matchesMode(&r, &mctx, "Write", args, .deny));
    }
}

test "P1 修复: 绝对锚 allow //Users/x/secrets/** 命中" {
    const r = try parseRule("Write(//Users/x/secrets/**)");
    try testing.expectEqualStrings("Users/x/secrets/**", r.spec.path_pattern.glob);
    const mctx = MatchContext{ .cwd = "/proj", .project_root = "/proj" };
    var abuf: [256]u8 = undefined;
    const args = try std.fmt.bufPrint(&abuf, "{{\"file_path\":\"/Users/x/secrets/key.pem\"}}", .{});
    try testing.expect(matchesMode(&r, &mctx, "Write", args, .allow));
    // project 内不误命中绝对锚 /Users 规则
    const args2 = try std.fmt.bufPrint(&abuf, "{{\"file_path\":\"/proj/Users/x/secrets/k\"}}", .{});
    try testing.expect(!matchesMode(&r, &mctx, "Write", args2, .allow));
}

fn expectRule1558(expected: bool, rule: []const u8, mctx: *const MatchContext, tool: []const u8, args: []const u8, mode: RuleMode) !void {
    const r = try parseRule(rule);
    testing.expectEqual(expected, matchesMode(&r, mctx, tool, args, mode)) catch |err| {
        std.debug.print("rule={s} mode={s} tool={s} args={s}\n", .{ rule, @tagName(mode), tool, args });
        return err;
    };
}

test "a bound path stands in for its own physical target and for no other path" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];
    const target = try std.fs.path.join(testing.allocator, &.{ root, "a.txt" });
    defer testing.allocator.free(target);
    const other = try std.fs.path.join(testing.allocator, &.{ root, "b.txt" });
    defer testing.allocator.free(other);
    const bound = [_]BoundPath{
        .{ .path = target, .follow_final_link = true, .physical = "/bound/elsewhere/a.txt" },
        .{ .path = other, .follow_final_link = false, .physical = "/bound/elsewhere/b.txt" },
    };
    bound_paths = &bound;
    defer bound_paths = &.{};
    const hit = try physicalTarget(testing.allocator, target);
    defer if (hit == .resolved) testing.allocator.free(hit.resolved);
    try testing.expectEqualStrings("/bound/elsewhere/a.txt", hit.resolved);
    const miss = try physicalTarget(testing.allocator, other);
    defer if (miss == .resolved) testing.allocator.free(miss.resolved);
    try testing.expect(std.mem.indexOf(u8, miss.resolved, "bound") == null);
}

test "a resolved prefix and the rest of the path join with one separator, whatever root the prefix resolves to" {
    try testing.expect(joinNeedsSeparator(true, "C:\\some\\dir", "new.txt"));
    try testing.expect(!joinNeedsSeparator(true, "C:\\", "new.txt"));
    try testing.expect(!joinNeedsSeparator(true, "\\\\srv\\share\\", "new.txt"));
    try testing.expect(joinNeedsSeparator(true, "\\\\srv\\share", "new.txt"));
    try testing.expect(!joinNeedsSeparator(true, "C:\\some\\dir", "\\new.txt"));
    try testing.expect(!joinNeedsSeparator(false, "/", "etc/passwd"));
    try testing.expect(!joinNeedsSeparator(false, "/proj", "/src/a.zig"));
    try testing.expect(joinNeedsSeparator(false, "/proj", "a.zig"));
    try testing.expect(joinNeedsSeparator(false, "/proj\\", "a.zig"));
    try testing.expect(!joinNeedsSeparator(false, "/proj", ""));
}

test "#1558 deny and ask path rules read both separators and ignore ASCII case on every platform" {
    const mctx = MatchContext{ .cwd = "/proj", .project_root = "/proj", .home = "/home/u", .alloc = testing.allocator };
    for ([_]RuleMode{ .deny, .ask }) |mode| {
        try expectRule1558(true, "Write(secrets/**)", &mctx, "Write", "{\"file_path\":\"secrets\\\\api.key\"}", mode);
        try expectRule1558(true, "Write(secrets/**)", &mctx, "Write", "{\"file_path\":\"SECRETS/api.key\"}", mode);
        try expectRule1558(true, "Write(secrets/**)", &mctx, "Write", "{\"file_path\":\"/PROJ/Secrets/api.key\"}", mode);
        try expectRule1558(true, "Write(secrets\\**)", &mctx, "Write", "{\"file_path\":\"secrets/api.key\"}", mode);
        try expectRule1558(true, "Edit(.env)", &mctx, "Edit", "{\"file_path\":\"sub\\\\.ENV\"}", mode);
        try expectRule1558(true, "Edit(/config/*.json)", &mctx, "Edit", "{\"file_path\":\"Config\\\\App.JSON\"}", mode);
        try expectRule1558(true, "Read(~/.aws/**)", &mctx, "Read", "{\"file_path\":\"~/.AWS/credentials\"}", mode);
        try expectRule1558(false, "Write(secrets/**)", &mctx, "Write", "{\"file_path\":\"public\\\\api.key\"}", mode);
        try expectRule1558(false, "Write(src/*)", &mctx, "Write", "{\"file_path\":\"src\\\\a\\\\b.zig\"}", mode);
    }
}

test "#1558 deny rules judge the path the tool opens: trimmed, its own argument, Windows segment decorations" {
    const mctx = MatchContext{ .cwd = "/proj", .project_root = "/proj", .home = "/home/u", .alloc = testing.allocator };
    try expectRule1558(true, "Write(secrets/**)", &mctx, "Write", "{\"file_path\":\" secrets/api.key\"}", .deny);
    try expectRule1558(true, "Write(//etc/**)", &mctx, "Write", "{\"file_path\":\"\\t/etc/passwd\"}", .deny);
    try expectRule1558(true, "Read(.env)", &mctx, "Read", "{\"notebook_path\":\"src/a.txt\",\"path\":\".env\"}", .deny);
    try expectRule1558(true, "Write(secrets/**)", &mctx, "Write", "{\"file_path\":\"secrets./api.key\"}", .deny);
    try expectRule1558(true, "Write(.env)", &mctx, "Write", "{\"file_path\":\".env::$DATA\"}", .deny);
}

test "#1558 allow path rules keep the host's own reading" {
    const mctx = MatchContext{ .cwd = "/proj", .project_root = "/proj", .home = "/home/u", .alloc = testing.allocator };
    const windows = @import("builtin").os.tag == .windows;
    try expectRule1558(windows, "Write(src/**)", &mctx, "Write", "{\"file_path\":\"SRC/a.zig\"}", .allow);
    try expectRule1558(windows, "Write(src/**)", &mctx, "Write", "{\"file_path\":\"src\\\\a.zig\"}", .allow);
    try expectRule1558(true, "Write(src/**)", &mctx, "Write", "{\"file_path\":\" src/a.zig\"}", .allow);
    try expectRule1558(false, "Write(src/**)", &mctx, "Write", "{\"file_path\":\"src/../.env\"}", .allow);
}

test "#1558 Windows: a drive-anchored rule matches the full drive path, case and separators folded" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    const mctx = MatchContext{ .cwd = "C:/proj", .project_root = "C:/proj", .home = "C:/profiles/u", .alloc = testing.allocator };
    try expectRule1558(true, "Write(//C:/Windows/**)", &mctx, "Write", "{\"file_path\":\"c:\\\\windows\\\\System32\\\\x.dll\"}", .deny);
    try expectRule1558(false, "Write(//D:/Windows/**)", &mctx, "Write", "{\"file_path\":\"C:\\\\Windows\\\\x.dll\"}", .deny);
    try expectRule1558(true, "Write(secrets/**)", &mctx, "Write", "{\"file_path\":\"C:\\\\proj\\\\Secrets\\\\api.key\"}", .deny);
    try expectRule1558(false, "Write(src/**)", &mctx, "Write", "{\"file_path\":\"C:\\\\proj\\\\src\\\\..\\\\..\\\\Windows\\\\evil.txt\"}", .allow);
    try expectRule1558(true, "Write(src/**)", &mctx, "Write", "{\"file_path\":\"c:\\\\PROJ\\\\Src\\\\a.zig\"}", .allow);
}

test "deny and ask path rules compare names the way a case-insensitive, normalization-insensitive volume does" {
    const mctx = MatchContext{ .cwd = "/proj", .project_root = "/proj", .home = "/home/u", .alloc = testing.allocator };
    for ([_]RuleMode{ .deny, .ask }) |mode| {
        try expectRule1558(true, "Write(.profile)", &mctx, "Write", "{\"file_path\":\".pro\u{FB01}le\"}", mode);
        try expectRule1558(true, "Write(.profile)", &mctx, "Write", "{\"file_path\":\"sub/.PRO\u{FB01}LE\"}", mode);
        try expectRule1558(true, "Write(.config/kit/**)", &mctx, "Write", "{\"file_path\":\".config/\u{212A}it/a.toml\"}", mode);
        try expectRule1558(true, "Write(stra\u{DF}e/**)", &mctx, "Write", "{\"file_path\":\"STRASSE/a.txt\"}", mode);
        try expectRule1558(true, "Write(caf\u{E9}.txt)", &mctx, "Write", "{\"file_path\":\"cafe\u{301}.txt\"}", mode);
        try expectRule1558(true, "Write(cafe\u{301}.txt)", &mctx, "Write", "{\"file_path\":\"CAF\u{C9}.txt\"}", mode);
        try expectRule1558(true, "Write(\u{414}\u{43E}\u{43A}/**)", &mctx, "Write", "{\"file_path\":\"\u{434}\u{43E}\u{43A}/a.txt\"}", mode);
        try expectRule1558(true, "Read(~/.ssh/**)", &mctx, "Read", "{\"file_path\":\"~/.\u{17F}sh/id_rsa\"}", mode);
        try expectRule1558(true, "Write(.env)", &mctx, "Write", "{\"file_path\":\".e\u{200C}nv\"}", mode);
        try expectRule1558(true, "Write(\u{304C}\u{3063}\u{3053}\u{3046}/**)", &mctx, "Write", "{\"file_path\":\"\u{304B}\u{3099}\u{3063}\u{3053}\u{3046}/a.txt\"}", mode);
        try expectRule1558(true, "Write(\u{8C48}/**)", &mctx, "Write", "{\"file_path\":\"\u{F900}/a.txt\"}", mode);
        try expectRule1558(true, "Write(\u{41F}\u{430}\u{43F}\u{43A}\u{430}/**)", &mctx, "Write", "{\"file_path\":\"\u{43F}\u{410}\u{41F}\u{41A}\u{410}/a.txt\"}", mode);
        try expectRule1558(false, "Write(.env)", &mctx, "Write", "{\"file_path\":\".env\u{301}\"}", mode);
        try expectRule1558(false, "Write(secret.txt)", &mctx, "Write", "{\"file_path\":\"s\u{E9}cret.txt\"}", mode);
        try expectRule1558(false, "Write(\u{673A}\u{5BC6}/**)", &mctx, "Write", "{\"file_path\":\"\u{516C}\u{5F00}/a.txt\"}", mode);
        try expectRule1558(false, "Write(\u{673A}\u{5BC6}/**)", &mctx, "Write", "{\"file_path\":\"\u{6587}\u{6863}/a.txt\"}", mode);
        try expectRule1558(false, "Write(\u{516C}\u{5F00}/**)", &mctx, "Write", "{\"file_path\":\"\u{6587}\u{6863}/a.txt\"}", mode);
        try expectRule1558(false, "Write(\u{41F}\u{430}\u{43F}\u{43A}\u{430}/**)", &mctx, "Write", "{\"file_path\":\"\u{444}\u{430}\u{439}\u{43B}/a.txt\"}", mode);
        try expectRule1558(true, "Write(\u{673A}\u{5BC6}/**)", &mctx, "Write", "{\"file_path\":\"\u{673A}\u{5BC6}/a.txt\"}", mode);
    }
}

test "allow path rules never widen through Unicode case or normalization folding" {
    const mctx = MatchContext{ .cwd = "/proj", .project_root = "/proj", .home = "/home/u", .alloc = testing.allocator };
    try expectRule1558(false, "Write(kit/**)", &mctx, "Write", "{\"file_path\":\"\u{212A}it/a.txt\"}", .allow);
    try expectRule1558(false, "Write(cafe.txt)", &mctx, "Write", "{\"file_path\":\"caf\u{E9}.txt\"}", .allow);
    try expectRule1558(false, "Write(caf\u{E9}.txt)", &mctx, "Write", "{\"file_path\":\"cafe\u{301}.txt\"}", .allow);
    try expectRule1558(false, "Write(fi/**)", &mctx, "Write", "{\"file_path\":\"\u{FB01}/a.txt\"}", .allow);
    try expectRule1558(false, "Write(\u{434}\u{43E}\u{43A}/**)", &mctx, "Write", "{\"file_path\":\"\u{444}\u{430}\u{439}/a.txt\"}", .allow);
    try expectRule1558(true, "Write(caf\u{E9}.txt)", &mctx, "Write", "{\"file_path\":\"caf\u{E9}.txt\"}", .allow);
}

test "#1558 a path rule's anchor is a whole directory, not a name prefix" {
    const mctx = MatchContext{ .cwd = "/proj", .project_root = "/proj", .home = "/home/u", .alloc = testing.allocator };
    for ([_]RuleMode{ .allow, .deny }) |mode| {
        try expectRule1558(false, "Write(src/**)", &mctx, "Write", "{\"file_path\":\"/projsrc/a.zig\"}", mode);
        try expectRule1558(false, "Write(/src/**)", &mctx, "Write", "{\"file_path\":\"/projsrc/a.zig\"}", mode);
        try expectRule1558(true, "Write(src/**)", &mctx, "Write", "{\"file_path\":\"/proj/src/a.zig\"}", mode);
    }
}

test "#1567 dangling symlink fails closed for allow, deny, ask and isInWorkingDirs" {
    if (host_windows) return error.SkipZigTest;
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "work/allowed");
    try tmp.dir.createDirPath(testing.io, "home");
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];
    const work = try std.fs.path.join(a, &.{ root, "work" });
    defer a.free(work);
    const home = try std.fs.path.join(a, &.{ root, "home" });
    defer a.free(home);
    const kube_target = try std.fs.path.join(a, &.{ home, ".kube", "config" });
    defer a.free(kube_target);
    const outside_env = try std.fs.path.join(a, &.{ root, "outside.env" });
    defer a.free(outside_env);
    try tmp.dir.symLink(testing.io, kube_target, "work/x", .{});
    try tmp.dir.symLink(testing.io, outside_env, "work/allowed/ghost", .{});

    const mctx = MatchContext{ .cwd = work, .project_root = work, .home = home, .alloc = a };
    try testing.expect(!isInWorkingDirs(&mctx, "x"));
    try testing.expect(!isInWorkingDirs(&mctx, "allowed/ghost"));
    try testing.expect(isInWorkingDirs(&mctx, "allowed/new.txt"));

    try expectRule1558(false, "Write(allowed/**)", &mctx, "Write", "{\"file_path\":\"allowed/ghost\"}", .allow);
    try expectRule1558(true, "Write(allowed/**)", &mctx, "Write", "{\"file_path\":\"allowed/new.txt\"}", .allow);
    try expectRule1558(true, "Write(secrets/**)", &mctx, "Write", "{\"file_path\":\"allowed/ghost\"}", .deny);
    try expectRule1558(true, "Write(secrets/**)", &mctx, "Write", "{\"file_path\":\"allowed/ghost\"}", .ask);
    try expectRule1558(false, "Write(secrets/**)", &mctx, "Write", "{\"file_path\":\"allowed/new.txt\"}", .deny);
    try expectRule1558(false, "Write(secrets/**)", &mctx, "Write", "{\"file_path\":\"allowed/new.txt\"}", .ask);
}

test "#1567 unresolvable path and OOM fail closed for path rules and isInWorkingDirs" {
    const too_long_path = "/proj/" ++ "a" ** (std.fs.max_path_bytes + 16);
    const too_long_args = "{\"file_path\":\"" ++ too_long_path ++ "\"}";
    const mctx = MatchContext{ .cwd = "/proj", .project_root = "/proj", .home = "/home/u", .alloc = testing.allocator };

    try testing.expect(!isInWorkingDirs(&mctx, too_long_path));
    try expectRule1558(false, "Write(**)", &mctx, "Write", too_long_args, .allow);
    try expectRule1558(true, "Write(secrets/**)", &mctx, "Write", too_long_args, .deny);
    try expectRule1558(true, "Write(secrets/**)", &mctx, "Write", too_long_args, .ask);

    const oom_immediate = MatchContext{ .cwd = "/proj", .project_root = "/proj", .home = "/home/u", .alloc = testing.failing_allocator };
    try testing.expect(!isInWorkingDirs(&oom_immediate, "/proj/src/a.txt"));
    try expectRule1558(false, "Write(src/**)", &oom_immediate, "Write", "{\"file_path\":\"/proj/src/a.txt\"}", .allow);
    try expectRule1558(true, "Write(secrets/**)", &oom_immediate, "Write", "{\"file_path\":\"/proj/src/a.txt\"}", .deny);
    try expectRule1558(true, "Write(secrets/**)", &oom_immediate, "Write", "{\"file_path\":\"/proj/src/a.txt\"}", .ask);

    var fail_index: usize = 0;
    while (fail_index < 6) : (fail_index += 1) {
        for ([_]struct { rule: []const u8, mode: RuleMode, expected_on_oom: bool }{
            .{ .rule = "Write(src/**)", .mode = .allow, .expected_on_oom = false },
            .{ .rule = "Write(secrets/**)", .mode = .deny, .expected_on_oom = true },
            .{ .rule = "Write(secrets/**)", .mode = .ask, .expected_on_oom = true },
        }) |case| {
            var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = fail_index });
            const oom_step = MatchContext{ .cwd = "/proj", .project_root = "/proj", .home = "/home/u", .alloc = failing.allocator() };
            const hit = matchesMode(&(try parseRule(case.rule)), &oom_step, "Write", "{\"file_path\":\"/proj/src/a.txt\"}", case.mode);
            if (failing.has_induced_failure) try testing.expectEqual(case.expected_on_oom, hit);
        }
    }
}

test "#1567 symlinked workspace root allows workspace files while blocking escapes" {
    if (host_windows) return error.SkipZigTest;
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "real_work/src");
    try tmp.dir.createDirPath(testing.io, "real_work/secrets");
    try tmp.dir.createDirPath(testing.io, "real_extra/lib");
    try tmp.dir.createDirPath(testing.io, "real_home/.notes");
    try tmp.dir.createDirPath(testing.io, "outside");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "real_work/src/existing.txt", .data = "ok\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "real_work/secrets/key.txt", .data = "secret\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "outside/host.txt", .data = "outside\n" });
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];
    const real_work = try std.fs.path.join(a, &.{ root, "real_work" });
    defer a.free(real_work);
    const real_extra = try std.fs.path.join(a, &.{ root, "real_extra" });
    defer a.free(real_extra);
    const real_home = try std.fs.path.join(a, &.{ root, "real_home" });
    defer a.free(real_home);
    const outside = try std.fs.path.join(a, &.{ root, "outside" });
    defer a.free(outside);
    const outside_file = try std.fs.path.join(a, &.{ outside, "host.txt" });
    defer a.free(outside_file);
    const secret_file = try std.fs.path.join(a, &.{ real_work, "secrets", "key.txt" });
    defer a.free(secret_file);

    try tmp.dir.symLink(testing.io, real_work, "work_link", .{ .is_directory = true });
    try tmp.dir.symLink(testing.io, real_extra, "extra_link", .{ .is_directory = true });
    try tmp.dir.symLink(testing.io, real_home, "home_link", .{ .is_directory = true });
    try tmp.dir.symLink(testing.io, outside, "untrusted_link", .{ .is_directory = true });
    try tmp.dir.symLink(testing.io, outside, "real_work/src/esc_dir", .{ .is_directory = true });
    try tmp.dir.symLink(testing.io, outside_file, "real_work/src/esc_file", .{});
    try tmp.dir.symLink(testing.io, secret_file, "real_work/src/secret_link", .{});

    const work_link = try std.fs.path.join(a, &.{ root, "work_link" });
    defer a.free(work_link);
    const extra_link = try std.fs.path.join(a, &.{ root, "extra_link" });
    defer a.free(extra_link);
    const home_link = try std.fs.path.join(a, &.{ root, "home_link" });
    defer a.free(home_link);
    const extras = [_][]const u8{extra_link};
    const mctx = MatchContext{
        .cwd = work_link,
        .project_root = work_link,
        .home = home_link,
        .additional_dirs = &extras,
        .alloc = a,
    };

    try testing.expect(isInWorkingDirs(&mctx, "src/existing.txt"));
    try testing.expect(isInWorkingDirs(&mctx, "src/new_sub/new.txt"));
    const extra_new = try std.fs.path.join(a, &.{ extra_link, "lib", "new.txt" });
    defer a.free(extra_new);
    try testing.expect(isInWorkingDirs(&mctx, extra_new));
    try testing.expect(!isInWorkingDirs(&mctx, "src/esc_file"));
    try testing.expect(!isInWorkingDirs(&mctx, "src/esc_dir/new_sub/new.txt"));

    try expectRule1558(true, "Write(src/**)", &mctx, "Write", "{\"file_path\":\"src/existing.txt\"}", .allow);
    try expectRule1558(true, "Write(src/**)", &mctx, "Write", "{\"file_path\":\"src/new_sub/new.txt\"}", .allow);
    try expectRule1558(true, "Write(/src/**)", &mctx, "Write", "{\"file_path\":\"src/new.txt\"}", .allow);
    try expectRule1558(true, "Read(~/.notes/**)", &mctx, "Read", "{\"file_path\":\"~/.notes/a.md\"}", .allow);
    try expectRule1558(false, "Write(src/**)", &mctx, "Write", "{\"file_path\":\"src/esc_file\"}", .allow);
    try expectRule1558(false, "Write(src/**)", &mctx, "Write", "{\"file_path\":\"src/esc_dir/new_sub/new.txt\"}", .allow);
    try expectRule1558(false, "Write(src/**)", &mctx, "Write", "{\"file_path\":\"src/secret_link\"}", .allow);

    try expectRule1558(true, "Write(secrets/**)", &mctx, "Write", "{\"file_path\":\"src/secret_link\"}", .deny);
    const direct_secret_args = try std.fmt.allocPrint(a, "{f}", .{std.json.fmt(.{ .file_path = secret_file }, .{})});
    defer a.free(direct_secret_args);
    try expectRule1558(true, "Write(secrets/**)", &mctx, "Write", direct_secret_args, .deny);

    const deny_outside = try std.fmt.allocPrint(a, "Write(/{s}/**)", .{outside});
    defer a.free(deny_outside);
    try expectRule1558(true, deny_outside, &mctx, "Write", "{\"file_path\":\"src/esc_dir/new_sub/new.txt\"}", .deny);
    try expectRule1558(true, deny_outside, &mctx, "Write", "{\"file_path\":\"src/esc_dir/new_sub/new.txt\"}", .ask);

    const allow_abs_src = try std.fmt.allocPrint(a, "Write(/{s}/src/**)", .{work_link});
    defer a.free(allow_abs_src);
    const allow_abs_flat = try std.fmt.allocPrint(a, "Write(/{s}/src/*.txt)", .{work_link});
    defer a.free(allow_abs_flat);
    const deny_abs_secrets = try std.fmt.allocPrint(a, "Write(/{s}/secrets/**)", .{work_link});
    defer a.free(deny_abs_secrets);
    try expectRule1558(true, allow_abs_src, &mctx, "Write", "{\"file_path\":\"src/existing.txt\"}", .allow);
    try expectRule1558(true, allow_abs_src, &mctx, "Write", "{\"file_path\":\"src/new_sub/new.txt\"}", .allow);
    try expectRule1558(false, allow_abs_src, &mctx, "Write", "{\"file_path\":\"src/esc_file\"}", .allow);
    try expectRule1558(false, allow_abs_src, &mctx, "Write", "{\"file_path\":\"src/esc_dir/new_sub/new.txt\"}", .allow);
    try expectRule1558(true, allow_abs_flat, &mctx, "Write", "{\"file_path\":\"src/existing.txt\"}", .allow);
    try expectRule1558(false, allow_abs_flat, &mctx, "Write", "{\"file_path\":\"src/new_sub/new.txt\"}", .allow);
    try expectRule1558(true, deny_abs_secrets, &mctx, "Write", "{\"file_path\":\"src/secret_link\"}", .deny);
    try expectRule1558(true, deny_abs_secrets, &mctx, "Write", direct_secret_args, .deny);

    const allow_abs_extra = try std.fmt.allocPrint(a, "Write(/{s}/lib/**)", .{extra_link});
    defer a.free(allow_abs_extra);
    const extra_new_args = try std.fmt.allocPrint(a, "{f}", .{std.json.fmt(.{ .file_path = extra_new }, .{})});
    defer a.free(extra_new_args);
    try expectRule1558(true, allow_abs_extra, &mctx, "Write", extra_new_args, .allow);

    const abs_esc_dir_rule = try std.fmt.allocPrint(a, "Write(/{s}/src/esc_dir/**)", .{work_link});
    defer a.free(abs_esc_dir_rule);
    const direct_outside_args = try std.fmt.allocPrint(a, "{f}", .{std.json.fmt(.{ .file_path = outside_file }, .{})});
    defer a.free(direct_outside_args);
    try expectRule1558(false, abs_esc_dir_rule, &mctx, "Write", "{\"file_path\":\"src/esc_dir/x.txt\"}", .allow);
    try expectRule1558(true, abs_esc_dir_rule, &mctx, "Write", "{\"file_path\":\"src/esc_dir/x.txt\"}", .deny);
    try expectRule1558(true, abs_esc_dir_rule, &mctx, "Write", direct_outside_args, .deny);

    const untrusted_link = try std.fs.path.join(a, &.{ root, "untrusted_link" });
    defer a.free(untrusted_link);
    const allow_abs_untrusted = try std.fmt.allocPrint(a, "Write(/{s}/**)", .{untrusted_link});
    defer a.free(allow_abs_untrusted);
    const untrusted_target = try std.fs.path.join(a, &.{ untrusted_link, "host.txt" });
    defer a.free(untrusted_target);
    const untrusted_args = try std.fmt.allocPrint(a, "{f}", .{std.json.fmt(.{ .file_path = untrusted_target }, .{})});
    defer a.free(untrusted_args);
    try expectRule1558(false, allow_abs_untrusted, &mctx, "Write", untrusted_args, .allow);
}

test "#1567 Windows: junctions are followed by path rules and isInWorkingDirs, and dangling junctions fail closed" {
    if (!host_windows) return error.SkipZigTest;
    const test_support = @import("platform").test_support;
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "real_work/src");
    try tmp.dir.createDirPath(testing.io, "outside");
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];
    const real_work = try std.fs.path.join(a, &.{ root, "real_work" });
    defer a.free(real_work);
    const work_junc = try std.fs.path.join(a, &.{ root, "work_junc" });
    defer a.free(work_junc);
    const outside = try std.fs.path.join(a, &.{ root, "outside" });
    defer a.free(outside);
    const missing = try std.fs.path.join(a, &.{ root, "missing_target" });
    defer a.free(missing);
    const esc_junc = try std.fs.path.join(a, &.{ real_work, "src", "esc" });
    defer a.free(esc_junc);
    const ghost_junc = try std.fs.path.join(a, &.{ real_work, "src", "ghost" });
    defer a.free(ghost_junc);

    try test_support.junction(a, work_junc, real_work);
    defer {
        if (a.dupeZ(u8, work_junc)) |z| {
            defer a.free(z);
            _ = pfs.rmdir(z.ptr);
        } else |_| {}
    }
    try test_support.junction(a, esc_junc, outside);
    defer {
        if (a.dupeZ(u8, esc_junc)) |z| {
            defer a.free(z);
            _ = pfs.rmdir(z.ptr);
        } else |_| {}
    }
    try test_support.junction(a, ghost_junc, missing);
    defer {
        if (a.dupeZ(u8, ghost_junc)) |z| {
            defer a.free(z);
            _ = pfs.rmdir(z.ptr);
        } else |_| {}
    }

    const mctx = MatchContext{ .cwd = work_junc, .project_root = work_junc, .home = root, .alloc = a };
    try testing.expect(isInWorkingDirs(&mctx, "src\\new.txt"));
    try testing.expect(!isInWorkingDirs(&mctx, "src\\esc\\new.txt"));
    try testing.expect(!isInWorkingDirs(&mctx, "src\\ghost\\new.txt"));

    try expectRule1558(true, "Write(src/**)", &mctx, "Write", "{\"file_path\":\"src\\\\new.txt\"}", .allow);
    try expectRule1558(false, "Write(src/**)", &mctx, "Write", "{\"file_path\":\"src\\\\esc\\\\new.txt\"}", .allow);
    try expectRule1558(false, "Write(src/**)", &mctx, "Write", "{\"file_path\":\"src\\\\ghost\\\\new.txt\"}", .allow);

    const outside_slashes = try a.dupe(u8, outside);
    defer a.free(outside_slashes);
    for (outside_slashes) |*c| if (c.* == '\\') {
        c.* = '/';
    };
    const deny_outside = try std.fmt.allocPrint(a, "Write(//{s}/**)", .{outside_slashes});
    defer a.free(deny_outside);
    try expectRule1558(true, deny_outside, &mctx, "Write", "{\"file_path\":\"src\\\\esc\\\\new.txt\"}", .deny);
    try expectRule1558(true, deny_outside, &mctx, "Write", "{\"file_path\":\"src\\\\esc\\\\new.txt\"}", .ask);
    try expectRule1558(true, deny_outside, &mctx, "Write", "{\"file_path\":\"src\\\\ghost\\\\new.txt\"}", .deny);
    try expectRule1558(true, deny_outside, &mctx, "Write", "{\"file_path\":\"src\\\\ghost\\\\new.txt\"}", .ask);
}

test "Windows non-repo drive and UNC fallback roots stay scoped to cwd and never match parent or drive root" {
    try std.testing.expect(dirContainsForPlatform("C:\\work\\sub", "C:\\work\\sub\\a.txt", true));
    try std.testing.expect(!dirContainsForPlatform("C:\\work\\sub", "C:\\work\\outside.txt", true));
    try std.testing.expect(!dirContainsForPlatform("C:\\work\\sub", "C:\\outside.txt", true));
    try std.testing.expect(!dirContainsForPlatform("C", "C:\\work\\sub\\a.txt", true));

    try std.testing.expect(dirContainsForPlatform("\\\\server\\share\\sub", "\\\\server\\share\\sub\\a.txt", true));
    try std.testing.expect(!dirContainsForPlatform("\\\\server\\share\\sub", "\\\\server\\share\\outside.txt", true));
    try std.testing.expect(!dirContainsForPlatform("\\\\server\\share\\sub", "\\\\server\\other\\a.txt", true));
    try std.testing.expect(!dirContainsForPlatform("\\\\server\\share\\sub", "C:\\outside.txt", true));
}
