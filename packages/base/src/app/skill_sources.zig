const std = @import("std");
const builtin = @import("builtin");

pub const SourceScope = enum {
    enterprise,
    personal,
    project,
    plugin,
};

pub const DEFAULT_PROVIDER_ID = "agents.directory";

/// How a source is discovered and what a Skill from it references.
pub const Profile = enum {
    /// AgentCore Revision 22 contract (doc/AGENTCORE_BINARY_ABI.md, "Skill
    /// catalog and typed input"): Skills sit one directory below the root,
    /// symlinks are `unsupported_entry`, any failure to open a present root
    /// fails the whole query, and the complete Skill tree is snapshotted and
    /// later materialized into a private working tree.
    canonical,
    /// Claude Code / Codex compatible discovery for the CLI's own sources:
    /// - a symlinked root or Skill directory is resolved, and a Skill reached
    ///   through several links is loaded once (by canonical path);
    /// - SKILL.md is found up to `COMPAT_MAX_DISCOVERY_DEPTH` directories below
    ///   the root (Codex), skipping hidden directories and Claude Code's
    ///   reserved `synced` folder;
    /// - a root that exists but cannot be read, or exceeds its scan budget, is
    ///   reported in `Snapshot.skipped_sources` instead of failing every other
    ///   source;
    /// - only SKILL.md and `agents/openai.yaml` are read. Activation references
    ///   the live Skill directory, as `${CLAUDE_SKILL_DIR}` does in Claude Code
    ///   and the SKILL.md path does in Codex, so Skills that carry a venv,
    ///   node_modules or large assets work as they do there;
    /// - invocation names may contain non-ASCII letters (e.g. `地址库`);
    /// - a missing `description` falls back to the first body line (Claude
    ///   Code), and `agents/openai.yaml` `policy.allow_implicit_invocation:
    ///   false` hides the Skill from the model (Codex).
    compat,
};

/// Higher numeric priority wins. Equal-priority candidates for the same
/// invocation name are a conflict, independent of source enumeration order.
/// `scope` does not rank candidates: a caller that orders scopes encodes that
/// order in `priority` (the CLI's bands below, AgentCore's scope bands).
pub const Source = struct {
    root: []const u8,
    scope: SourceScope,
    priority: u64,
    namespace: []const u8 = "",
    /// Logical parser/provider identity. This is metadata only; the shared
    /// catalog keeps owning canonical parsing and resolution.
    provider_id: []const u8 = DEFAULT_PROVIDER_ID,
    /// Stable opaque identity for this configured source. Empty keeps legacy
    /// in-process callers working and derives an identity from the root.
    source_instance_id: []const u8 = "",
    profile: Profile = .canonical,
};

/// Inputs of the CLI's built-in source list.
pub const DefaultSourceInputs = struct {
    /// Current working directory (absolute).
    cwd: []const u8,
    /// Repository root containing `cwd`, or `cwd` itself outside a repository.
    workspace_root: []const u8,
    /// User home. "" skips every personal source.
    home: []const u8,
    /// Host state root: `<state_root>/skills` is the metacodes personal tier.
    /// "" skips it.
    state_root: []const u8,
    /// `$CODEX_HOME`; "" means `<home>/.codex`.
    codex_home: []const u8 = "",
    /// `--add-dir` directories; each contributes its own skills directories.
    additional_dirs: []const []const u8 = &.{},
};

/// Priority bands. Claude Code resolves a name clash enterprise > personal >
/// project, so a cloned repository cannot shadow a Skill the user installed.
const ENTERPRISE_PRIORITY: u32 = 3000;
const PERSONAL_PRIORITY: u32 = 2000;
const PROJECT_PRIORITY: u32 = 1000;
const ADDITIONAL_DIR_PRIORITY: u32 = 500;
/// Directories between the repository root and cwd that contribute project
/// sources. Each level takes 10 priority slots, so this bound keeps the
/// project band below the personal band.
const MAX_PROJECT_CHAIN: usize = 64;

/// Within one directory, metacodes' own folder wins, then the cross-agent
/// `.agents` convention, then Claude Code, then Codex.
const ProjectDirKind = struct { parts: []const []const u8, rank: u32 };
const PROJECT_DIR_KINDS = [_]ProjectDirKind{
    .{ .parts = &.{ ".metacodes", "skills" }, .rank = 4 },
    .{ .parts = &.{ ".agents", "skills" }, .rank = 3 },
    .{ .parts = &.{ ".claude", "skills" }, .rank = 2 },
    .{ .parts = &.{ ".codex", "skills" }, .rank = 1 },
};

/// Built-in CLI source order: metacodes' own directories plus the directories
/// Claude Code and Codex read, all with the `compat` profile. AgentCore
/// deliberately supplies its own neutral-only `.agents/skills` policy to the
/// shared engine.
pub fn defaultSources(
    arena: std.mem.Allocator,
    inputs: DefaultSourceInputs,
) error{OutOfMemory}![]const Source {
    var sources: std.ArrayList(Source) = .empty;

    // Enterprise / admin. metacodes defines its managed directory on POSIX only.
    if (builtin.os.tag == .windows) {
        try appendSource(arena, &sources, "C:\\Program Files\\ClaudeCode", &.{ ".claude", "skills" }, .enterprise, ENTERPRISE_PRIORITY + 2);
        try appendSource(arena, &sources, "C:\\ProgramData\\OpenAI\\Codex", &.{"skills"}, .enterprise, ENTERPRISE_PRIORITY + 1);
    } else {
        try appendSource(arena, &sources, "/etc/metacodes", &.{"skills"}, .enterprise, ENTERPRISE_PRIORITY + 3);
        const claude_managed = if (builtin.os.tag == .macos)
            "/Library/Application Support/ClaudeCode"
        else
            "/etc/claude-code";
        try appendSource(arena, &sources, claude_managed, &.{ ".claude", "skills" }, .enterprise, ENTERPRISE_PRIORITY + 2);
        try appendSource(arena, &sources, "/etc/codex", &.{"skills"}, .enterprise, ENTERPRISE_PRIORITY + 1);
    }

    // Personal: pinned sealed Skills (doc/SEALED_SKILL_PROTOCOL.md §9) sit
    // above every other personal source: a pin is explicit consent, and no
    // local file may shadow the name the user subscribed to. Then metacodes'
    // own state root.
    try appendSource(arena, &sources, inputs.state_root, &.{"sealed-skills"}, .personal, PERSONAL_PRIORITY + 5);
    try appendSource(arena, &sources, inputs.state_root, &.{"skills"}, .personal, PERSONAL_PRIORITY + 4);
    try appendSource(arena, &sources, inputs.home, &.{ ".agents", "skills" }, .personal, PERSONAL_PRIORITY + 3);
    try appendSource(arena, &sources, inputs.home, &.{ ".claude", "skills" }, .personal, PERSONAL_PRIORITY + 2);
    if (inputs.codex_home.len != 0) {
        try appendSource(arena, &sources, inputs.codex_home, &.{"skills"}, .personal, PERSONAL_PRIORITY + 1);
    } else {
        try appendSource(arena, &sources, inputs.home, &.{ ".codex", "skills" }, .personal, PERSONAL_PRIORITY + 1);
    }

    // Project: every directory from the repository root down to cwd. A level
    // closer to cwd wins (Claude Code searches from the start directory up).
    const chain = try projectChain(arena, inputs.workspace_root, inputs.cwd);
    for (chain, 0..) |directory, level| {
        const level_base = PROJECT_PRIORITY + @as(u32, @intCast(level)) * 10;
        for (PROJECT_DIR_KINDS) |kind| {
            try appendSource(arena, &sources, directory, kind.parts, .project, level_base + kind.rank);
        }
    }

    // `--add-dir` directories (Claude Code loads `.claude/skills` from them).
    for (inputs.additional_dirs, 0..) |directory, index| {
        if (index >= MAX_PROJECT_CHAIN) break;
        const base = ADDITIONAL_DIR_PRIORITY - @as(u32, @intCast(index)) * 5;
        for (PROJECT_DIR_KINDS[0..3]) |kind| {
            try appendSource(arena, &sources, directory, kind.parts, .project, base - (4 - kind.rank));
        }
    }
    return sources.toOwnedSlice(arena);
}

/// Directories from `workspace_root` down to `cwd`, root first. A `cwd` that
/// is not below `workspace_root` contributes only itself.
pub fn projectChain(
    arena: std.mem.Allocator,
    workspace_root: []const u8,
    cwd: []const u8,
) error{OutOfMemory}![]const []const u8 {
    var chain: std.ArrayList([]const u8) = .empty;
    const root = std.mem.trimEnd(u8, workspace_root, "/\\");
    const start = std.mem.trimEnd(u8, cwd, "/\\");
    const below_root = root.len != 0 and std.mem.startsWith(u8, start, root) and
        (start.len == root.len or start[root.len] == '/' or start[root.len] == '\\');
    if (!below_root) {
        if (start.len != 0) try chain.append(arena, start);
        return chain.toOwnedSlice(arena);
    }
    try chain.append(arena, root);
    var cursor = root.len;
    while (cursor < start.len and chain.items.len < MAX_PROJECT_CHAIN) {
        const next = std.mem.indexOfAnyPos(u8, start, cursor + 1, "/\\") orelse start.len;
        try chain.append(arena, start[0..next]);
        cursor = next;
    }
    return chain.toOwnedSlice(arena);
}

fn appendSource(
    arena: std.mem.Allocator,
    sources: *std.ArrayList(Source),
    base: []const u8,
    suffix: []const []const u8,
    scope: SourceScope,
    priority: u32,
) error{OutOfMemory}!void {
    if (base.len == 0 or !std.fs.path.isAbsolute(base)) return;
    const parts = try arena.alloc([]const u8, suffix.len + 1);
    parts[0] = base;
    @memcpy(parts[1..], suffix);
    try sources.append(arena, .{
        .root = try std.fs.path.join(arena, parts),
        .scope = scope,
        .priority = priority,
        .profile = .compat,
    });
}
