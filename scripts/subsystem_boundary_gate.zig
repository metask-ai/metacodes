//! Enforce the subsystem import boundaries #16, #405 and #448 rely on.
//!
//! `zig build test:provider` and `test:picker` compile each subsystem from a
//! narrow root and their doc comments claim that a dependency on the transport,
//! the TUI, or `App` would stop them compiling. It would not: the test module's
//! root is `src/`, so *any* file under it is importable, and the only named
//! module either subsystem needs is `platform`. Both gates were decorative —
//! adding `packages/ai/src/client.zig` to the provider root compiles cleanly.
//!
//! The boundary is a source-level rule, so this checks it at the source level:
//! every `@import` in each subsystem must be on that subsystem's allowlist.
//! Widening a list is then a deliberate, reviewable act rather than something
//! that happens by accident because the module graph allowed it.
//!
//! The check follows the closure, not just the first hop. A file a subsystem
//! may reach is held to the same lists, test blocks included, because an
//! isolation root compiles every test in every file it reaches. Checking only
//! the subsystem's own files let both roots compile the whole application:
//! the approved `util/pricing.zig` began importing `api/model_name.zig`, whose
//! test imported the system prompt and, through it, the tool set. A file that
//! belongs to another subsystem listed here is entered but not followed; that
//! subsystem's own entry checks its closure.
//!
//! The fourth subsystem, metacodes-core (#448), is checked the other way
//! round. The library is most of `src/`, so an allowlist would only restate
//! it; what it must not reach is the application side: the REPL and TUI, the
//! web and daemon hosts, `app/`, and the application roots. `refAllDecls` in
//! `src/lib.zig` cannot prove that. Analysis is lazy, so an import in a
//! function body or a test block that the library never reaches is never
//! compiled. This follows every `@import` from `src/lib.zig`, wherever it
//! sits, and fails on each edge into the application side that `LIBRARY`'s
//! baseline does not name. The baseline may only shrink: an entry whose edge
//! is gone fails too, and no file under `packages/coding/src/core/` may have one at all.
//!
//! The last rule is a ratchet for #445: `serve` and `--web` are to become
//! transports over `packages/session/src/core/session_host.zig`, so no file under `apps/cli/src/daemon/`
//! or `apps/cli/src/web/` may drive the kernel by importing `packages/coding/src/core/agent_loop.zig`.
//! `HOST_KERNEL`'s baseline is empty: both run through `HostedSession` now.
//!
//! The application side reaches the lower packages through one named module,
//! `metacodes-internal`, rooted at `src/internal.zig`. Each use names the file
//! it means, `@import("metacodes-internal").core.agent_loop`, so the rules
//! above read it as an import of `packages/coding/src/core/agent_loop.zig`; a use that names no
//! file of the entry counts as an import nothing is allowed.
//!
//! Each lower package is a named module too, `metacodes-<package>`, rooted at
//! `packages/<package>/src/root.zig`, and read the same way: a use names the
//! file its namespace path re-exports, `@import("metacodes-base").util.log`,
//! and an entry of `src/internal.zig` that is such a use names that file. The
//! library's closure is followed from each package root it imports.

const std = @import("std");

const Subsystem = struct {
    /// What a violation calls it.
    name: []const u8,
    /// Directory that defines the subsystem, relative to the repository root.
    /// Its files (see `recursive` and `only`) are by definition part of it.
    dir: []const u8,
    /// Scan nested directories too.
    recursive: bool,
    /// Only these files, when non-empty.
    only: []const []const u8 = &.{},
    /// Named modules the subsystem, and every file it reaches, may depend on.
    modules: []const []const u8,
    /// Files *outside* the subsystem it may reach, directly or through another
    /// file on this list, as repository-relative paths. Resolved from the
    /// importing file, so `../types.zig` from `src/provider/ids.zig` and from
    /// `src/provider/profiles/metask.zig` are both checked as the one path
    /// they actually name.
    reaches: []const []const u8,
};

const SUBSYSTEMS = [_]Subsystem{
    .{
        .name = "permission mode values",
        .dir = "packages/base/src/util",
        .recursive = false,
        .only = &.{"permission_mode.zig"},
        .modules = &.{},
        .reaches = &.{},
    },
    .{
        .name = "model error values",
        .dir = "packages/base/src/api",
        .recursive = false,
        .only = &.{"model_error.zig"},
        .modules = &.{},
        .reaches = &.{},
    },
    .{
        // The provider kernel: `std`, `types.zig`, the approved leaf
        // utilities, and the portable platform layer. Not the transport, not
        // a UI.
        .name = "provider kernel",
        .dir = "packages/ai/src/provider",
        .recursive = true,
        .modules = &.{ "std", "builtin", "platform" },
        .reaches = &.{
            "packages/ai/src/types.zig",
            "packages/base/src/util/permission_mode.zig",
            "packages/base/src/util/reasoning_effort.zig",
            "packages/base/src/util/model.zig",
            "packages/base/src/util/pricing.zig",
            "packages/base/src/util/fs.zig",
            "packages/base/src/util/file_lock.zig",
            "packages/base/src/util/json_merge.zig",
            "packages/base/src/util/json.zig",
            "packages/base/src/util/url.zig",
            // Reached through the files above.
            "packages/base/src/api/model_name.zig",
            "packages/base/src/util/log.zig",
            "packages/base/src/util/time.zig",
        },
    },
    .{
        .name = "model picker",
        .dir = "apps/cli/src/repl",
        .recursive = false,
        .only = &.{ "model_picker.zig", "picker_catalog.zig" },
        .modules = &.{"std"},
        .reaches = &.{"packages/base/src/app/model_offers.zig"},
    },
    .{
        .name = "model listing",
        .dir = "packages/runner/src",
        .recursive = false,
        .only = &.{"model_listing.zig"},
        .modules = &.{ "std", "platform" },
        .reaches = &.{
            "packages/ai/src/provider/ids.zig",
            "packages/ai/src/provider/offer.zig",
            "packages/ai/src/provider/controls.zig",
            "packages/ai/src/provider/selection.zig",
            "packages/ai/src/provider/control_plane.zig",
        },
    },
    .{
        .name = "model picker view",
        .dir = "apps/cli/src/repl",
        .recursive = false,
        .only = &.{"model_picker_view.zig"},
        .modules = &.{ "std", "platform" },
        .reaches = &.{
            "apps/cli/src/repl/model_picker.zig",
            "apps/cli/src/repl/picker_catalog.zig",
            "packages/base/src/app/model_offers.zig",
            "apps/cli/src/repl/tui/ansi.zig",
            "apps/cli/src/repl/tui/theme.zig",
            "apps/cli/src/repl/tui/term.zig",
            "apps/cli/src/repl/tui/char_width.zig",
            "apps/cli/src/app/theme_variant.zig",
            "apps/cli/src/app/terminal_setup/env.zig",
        },
    },
    .{
        // The shared MCP client (#405): protocol, transports, catalog. Not the
        // CLI, not AgentCore, not the AgentLoop. `registry_bridge.zig` and
        // `tool_invocation.zig` are its integration with the tool system, and
        // sit outside; `config.zig` and `launch.zig` are the CLI's imports.
        .name = "MCP client",
        .dir = "packages/coding/src/mcp",
        .recursive = false,
        .only = &.{
            "canonical.zig",
            "json_admission.zig",
            "wire.zig",
            "era_modern.zig",
            "era_classic.zig",
            "negotiation.zig",
            "schema.zig",
            "result_stream.zig",
            "protocol.zig",
            "client.zig",
            "transport.zig",
            "transport_stdio.zig",
            "transport_http.zig",
            "transport_sse.zig",
            "host_transport.zig",
            "runtime.zig",
            "instance_pool.zig",
            "catalog.zig",
            "conformance.zig",
            "test_support.zig",
        },
        .modules = &.{ "std", "builtin", "platform" },
        .reaches = &.{
            "packages/ai/src/api/auth_header.zig",
            "packages/ai/src/api/capability_activation.zig",
            "packages/ai/src/api/dialect.zig",
            "packages/ai/src/api/dialects/bedrock.zig",
            "packages/ai/src/api/dialects/claude.zig",
            "packages/ai/src/api/dialects/deepseek.zig",
            "packages/ai/src/api/dialects/gemini.zig",
            "packages/ai/src/api/dialects/glm.zig",
            "packages/ai/src/api/dialects/kimi.zig",
            "packages/ai/src/api/dialects/metask.zig",
            "packages/ai/src/api/dialects/minimax.zig",
            "packages/ai/src/api/dialects/mistral.zig",
            "packages/ai/src/api/dialects/openai.zig",
            "packages/ai/src/api/dialects/openai_compat.zig",
            "packages/ai/src/api/dialects/openrouter.zig",
            "packages/ai/src/api/dialects/qwen.zig",
            "packages/ai/src/api/dialects/registry.zig",
            "packages/ai/src/api/error_class.zig",
            "packages/ai/src/api/http_connection.zig",
            "packages/ai/src/api/http_status.zig",
            "packages/ai/src/api/image_capability.zig",
            "packages/ai/src/api/last_error.zig",
            "packages/ai/src/api/model_adapter.zig",
            "packages/ai/src/api/model_error.zig",
            "packages/base/src/api/model_error.zig",
            "packages/base/src/api/model_name.zig",
            "packages/ai/src/api/provider.zig",
            "packages/ai/src/api/request.zig",
            "packages/ai/src/api/request_overrides.zig",
            "packages/ai/src/api/stream.zig",
            "packages/base/src/util/token_counts.zig",
            "packages/ai/src/core/auth.zig",
            "packages/guard/src/core/execution_effect.zig",
            "packages/ai/src/core/recorder.zig",
            "packages/kernel/src/result_budget.zig",
            "packages/coding/src/core/tool_error.zig",
            "packages/coding/src/core/tool_result.zig",
            "packages/guard/src/core/tool_result_artifact.zig",
            "packages/ai/src/json.zig",
            "packages/coding/src/mcp/config.zig",
            "packages/coding/src/mcp/oauth.zig",
            "packages/coding/src/mcp/url.zig",
            "packages/ai/src/provider/controls.zig",
            "packages/ai/src/provider/credential.zig",
            "packages/ai/src/provider/ids.zig",
            "packages/ai/src/provider/metask_reasoning.zig",
            "packages/ai/src/provider/oauth.zig",
            "packages/ai/src/provider/offer.zig",
            "packages/ai/src/provider/profile.zig",
            "packages/ai/src/provider/vendor.zig",
            "packages/guard/src/tools/observation.zig",
            "packages/base/src/tools/test_tmp.zig",
            "packages/ai/src/types.zig",
            "packages/base/src/util/permission_mode.zig",
            "packages/base/src/util/reasoning_effort.zig",
            "packages/base/src/util/abort.zig",
            "packages/base/src/util/fs.zig",
            "packages/base/src/util/json.zig",
            "packages/base/src/util/log.zig",
            "packages/base/src/util/time.zig",
            "packages/base/src/util/toml.zig",
            "packages/base/src/util/url.zig",
            "packages/base/src/version.zig",
        },
    },
};

/// An import from a library file into the application side.
const Edge = struct {
    from: []const u8,
    to: []const u8,
};

/// A library whose import closure, followed from `root`, must not reach the
/// application side.
const Library = struct {
    name: []const u8,
    /// The library's root file, relative to the repository root.
    root: []const u8,
    /// The application side: directories (ending in `/`) and files.
    app_side: []const []const u8,
    /// Directories (ending in `/`) whose files may have no baseline entry.
    unbaselined: []const []const u8,
    /// The edges that exist today. Delete an entry when its edge goes (a
    /// stale entry fails the gate); never add one.
    baseline: []const Edge,
};

const LIBRARY = Library{
    .name = "metacodes-core",
    .root = "src/lib.zig",
    .app_side = &.{
        "apps/metacodes/",
        "apps/cli/src/repl/",
        "apps/cli/src/web/",
        "apps/cli/src/daemon/",
        "apps/cli/src/app/",
        "apps/cli/src/main.zig",
        "apps/cli/src/session_service.zig",
        "apps/cli/src/session_intent.zig",
        "packages/runner/",
    },
    .unbaselined = &.{ "packages/kernel/src/", "packages/coding/src/core/", "packages/guard/src/core/", "packages/ai/src/core/", "packages/session/src/core/" },
    .baseline = &.{},
};

comptime {
    if (baselineError(LIBRARY)) |message| @compileError(message);
    if (ratchetError(HOST_KERNEL)) |message| @compileError(message);
}

/// A file that no file under `dirs` may import, except the `baseline` files
/// that still do.
const Ratchet = struct {
    name: []const u8,
    /// Directories (ending in `/`) whose files, nested ones included, are held
    /// to the rule.
    dirs: []const []const u8,
    /// The forbidden import, relative to the repository root.
    target: []const u8,
    /// The files that import `target` today. Delete an entry when its import
    /// goes (a stale entry fails the gate); never add one.
    baseline: []const []const u8,
};

/// #445: the bundled hosts reach the kernel through the one SessionHost, not
/// by running the AgentLoop themselves.
const HOST_KERNEL = Ratchet{
    .name = "single session host (#445)",
    .dirs = &.{ "apps/cli/src/daemon/", "apps/cli/src/web/" },
    .target = "packages/coding/src/core/agent_loop.zig",
    .baseline = &.{},
};

/// Why `ratchet` is malformed, or null when it is not.
fn ratchetError(ratchet: Ratchet) ?[]const u8 {
    for (ratchet.dirs) |dir| {
        if (!std.mem.endsWith(u8, dir, "/")) return "a ratchet directory must end in `/`";
    }
    for (ratchet.baseline, 0..) |file, index| {
        if (!inRatchet(ratchet, file)) return "a ratchet baseline file must be under one of its directories";
        if (ratchetIndex(ratchet, file).? != index) return "a ratchet baseline file is listed twice";
    }
    return null;
}

fn inRatchet(ratchet: Ratchet, path: []const u8) bool {
    for (ratchet.dirs) |dir| {
        if (std.mem.startsWith(u8, path, dir)) return true;
    }
    return false;
}

fn ratchetIndex(ratchet: Ratchet, path: []const u8) ?usize {
    for (ratchet.baseline, 0..) |file, index| {
        if (std.mem.eql(u8, file, path)) return index;
    }
    return null;
}

/// Why `library`'s baseline is malformed, or null when it is not.
fn baselineError(library: Library) ?[]const u8 {
    for (library.baseline, 0..) |edge, index| {
        if (!isAppSide(library, edge.to)) return "a baseline edge must end on the application side";
        if (isAppSide(library, edge.from)) return "a baseline edge must start in the library";
        for (library.unbaselined) |dir| {
            if (std.mem.startsWith(u8, edge.from, dir)) return "a baseline edge starts in a directory that may have none";
        }
        if (baselineIndex(library, edge.from, edge.to).? != index) return "a baseline edge is listed twice";
    }
    return null;
}

fn isAppSide(library: Library, path: []const u8) bool {
    for (library.app_side) |entry| {
        if (std.mem.endsWith(u8, entry, "/")) {
            if (std.mem.startsWith(u8, path, entry)) return true;
        } else if (std.mem.eql(u8, path, entry)) return true;
    }
    return false;
}

fn baselineIndex(library: Library, from: []const u8, to: []const u8) ?usize {
    for (library.baseline, 0..) |edge, index| {
        if (std.mem.eql(u8, edge.from, from) and std.mem.eql(u8, edge.to, to)) return index;
    }
    return null;
}

/// Resolve `target` against the directory of `from`, collapsing `..`.
/// Returns null for a named module (no `.zig` suffix).
fn resolve(buffer: []u8, from: []const u8, target: []const u8) ?[]const u8 {
    if (!std.mem.endsWith(u8, target, ".zig")) return null;
    const dir = std.fs.path.dirnamePosix(from) orelse "";
    var len: usize = 0;
    var segments = std.mem.splitScalar(u8, dir, '/');
    var stack: [32][]const u8 = undefined;
    var depth: usize = 0;
    while (segments.next()) |segment| {
        if (segment.len == 0 or std.mem.eql(u8, segment, ".")) continue;
        if (depth == stack.len) return null;
        stack[depth] = segment;
        depth += 1;
    }
    var parts = std.mem.splitScalar(u8, target, '/');
    while (parts.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".")) continue;
        if (std.mem.eql(u8, part, "..")) {
            if (depth == 0) return null;
            depth -= 1;
            continue;
        }
        if (depth == stack.len) return null;
        stack[depth] = part;
        depth += 1;
    }
    for (stack[0..depth], 0..) |segment, index| {
        if (index > 0) {
            if (len == buffer.len) return null;
            buffer[len] = '/';
            len += 1;
        }
        if (len + segment.len > buffer.len) return null;
        @memcpy(buffer[len..][0..segment.len], segment);
        len += segment.len;
    }
    return buffer[0..len];
}

/// True when `path` is one of `subsystem`'s own files.
fn isMember(subsystem: Subsystem, path: []const u8) bool {
    if (!std.mem.startsWith(u8, path, subsystem.dir) or
        path.len <= subsystem.dir.len or
        path[subsystem.dir.len] != '/') return false;
    const rest = path[subsystem.dir.len + 1 ..];
    if (subsystem.only.len > 0) return isListed(subsystem.only, rest);
    return subsystem.recursive or std.mem.indexOfScalar(u8, rest, '/') == null;
}

fn isListed(list: []const []const u8, name: []const u8) bool {
    for (list) |entry| {
        if (std.mem.eql(u8, entry, name)) return true;
    }
    return false;
}

/// The lower-package files and named modules `src/internal.zig` re-exports to
/// the application side, by the namespace path a use spells after the module
/// name.
const Internal = struct {
    entries: []const Entry = &.{},
    packages: []const Package = &.{},

    const name = "metacodes-internal";
    const root = "src/internal.zig";
    const package_names = [_][]const u8{ "base", "lsp", "ai", "kernel", "guard", "jev", "telemetry", "coding", "session", "teamwork", "runner" };

    const Package = struct {
        module: []const u8,
        root: []const u8,
        entries: []const Entry,
    };

    const Entry = struct {
        chain: []const u8,
        /// A repository-relative file, or the name of a named module.
        target: []const u8,
        module: bool,
        /// The source after the closing quote of the entry's own `@import`:
        /// the namespace path it spells into a module that is itself an entry.
        forward: []const u8 = "",
    };

    fn load(allocator: std.mem.Allocator, io: std.Io, dir: std.Io.Dir) !Internal {
        var packages: std.ArrayList(Package) = .empty;
        for (package_names) |package| {
            const package_root = try std.fmt.allocPrint(allocator, "packages/{s}/src/root.zig", .{package});
            const source = dir.readFileAllocOptions(io, package_root, allocator, .limited(4 * 1024 * 1024), .of(u8), 0) catch |err| switch (err) {
                error.FileNotFound => continue,
                else => return err,
            };
            try packages.append(allocator, .{
                .module = try std.fmt.allocPrint(allocator, "metacodes-{s}", .{package}),
                .root = package_root,
                .entries = try parseRoot(allocator, package_root, source),
            });
        }
        const source = dir.readFileAllocOptions(io, root, allocator, .limited(4 * 1024 * 1024), .of(u8), 0) catch |err| switch (err) {
            error.FileNotFound => return .{ .packages = packages.items },
            else => return err,
        };
        return .{ .entries = try parseRoot(allocator, root, source), .packages = packages.items };
    }

    fn parse(allocator: std.mem.Allocator, source: [:0]const u8) !Internal {
        return .{ .entries = try parseRoot(allocator, root, source) };
    }

    fn parseRoot(allocator: std.mem.Allocator, root_path: []const u8, source: [:0]const u8) ![]const Entry {
        var entries: std.ArrayList(Entry) = .empty;
        var namespaces: std.ArrayList(struct { name: []const u8, depth: usize }) = .empty;
        var depth: usize = 0;
        var tokens: std.ArrayList(std.zig.Token) = .empty;
        var tokenizer = std.zig.Tokenizer.init(source);
        while (true) {
            const token = tokenizer.next();
            if (token.tag == .eof) break;
            try tokens.append(allocator, token);
        }
        const all = tokens.items;
        for (all, 0..) |token, index| {
            switch (token.tag) {
                .l_brace => depth += 1,
                .r_brace => {
                    depth -|= 1;
                    if (namespaces.items.len > 0 and namespaces.items[namespaces.items.len - 1].depth == depth) _ = namespaces.pop();
                },
                .keyword_pub => {
                    if (index + 5 >= all.len) continue;
                    if (all[index + 1].tag != .keyword_const or all[index + 2].tag != .identifier or all[index + 3].tag != .equal) continue;
                    const decl = source[all[index + 2].loc.start..all[index + 2].loc.end];
                    const value = all[index + 4];
                    if (value.tag == .keyword_struct and all[index + 5].tag == .l_brace) {
                        try namespaces.append(allocator, .{ .name = decl, .depth = depth });
                        continue;
                    }
                    if (value.tag != .builtin or !std.mem.eql(u8, source[value.loc.start..value.loc.end], "@import")) continue;
                    if (index + 6 >= all.len or all[index + 6].tag != .string_literal) continue;
                    const literal = source[all[index + 6].loc.start + 1 .. all[index + 6].loc.end - 1];
                    var buffer: [512]u8 = undefined;
                    const file = resolve(&buffer, root_path, literal);
                    var chain: std.ArrayList(u8) = .empty;
                    for (namespaces.items) |namespace| {
                        try chain.appendSlice(allocator, namespace.name);
                        try chain.append(allocator, '.');
                    }
                    try chain.appendSlice(allocator, decl);
                    try entries.append(allocator, .{
                        .chain = chain.items,
                        .target = try allocator.dupe(u8, file orelse literal),
                        .module = file == null,
                        .forward = source[all[index + 6].loc.end..],
                    });
                },
                else => {},
            }
        }
        return entries.items;
    }

    /// The entries of the entry module `module`, or null when it is none.
    fn entriesOf(internal: Internal, module: []const u8) ?[]const Entry {
        if (std.mem.eql(u8, module, name)) return internal.entries;
        for (internal.packages) |package| {
            if (std.mem.eql(u8, package.module, module)) return package.entries;
        }
        return null;
    }

    /// The root file of the package module `module`, or null when it is none.
    fn packageRoot(internal: Internal, module: []const u8) ?[]const u8 {
        for (internal.packages) |package| {
            if (std.mem.eql(u8, package.module, module)) return package.root;
        }
        return null;
    }

    /// The entry a use of the entry module `module` names, followed through
    /// the package module an entry forwards to.
    fn useOf(internal: Internal, module: []const u8, rest: []const u8) ?Entry {
        const entries = internal.entriesOf(module) orelse return null;
        const found = useIn(entries, rest) orelse return null;
        if (!found.module or internal.entriesOf(found.target) == null) return found;
        return internal.useOf(found.target, found.forward) orelse found;
    }

    /// The entry a use names: `rest` is the source after the closing quote
    /// of `@import("metacodes-internal"`.
    fn use(internal: Internal, rest: []const u8) ?Entry {
        return internal.useOf(name, rest);
    }

    fn useIn(entries: []const Entry, rest: []const u8) ?Entry {
        var cursor = std.mem.indexOfScalar(u8, rest, ')') orelse return null;
        cursor += 1;
        var chain_end: usize = 0;
        var chain_start: ?usize = null;
        var found: ?Entry = null;
        while (true) {
            while (cursor < rest.len and std.ascii.isWhitespace(rest[cursor])) cursor += 1;
            if (cursor >= rest.len or rest[cursor] != '.') break;
            cursor += 1;
            while (cursor < rest.len and std.ascii.isWhitespace(rest[cursor])) cursor += 1;
            const start = cursor;
            while (cursor < rest.len and (std.ascii.isAlphanumeric(rest[cursor]) or rest[cursor] == '_')) cursor += 1;
            if (cursor == start) break;
            if (chain_start == null) chain_start = start;
            chain_end = cursor;
            const spelled = rest[chain_start.?..chain_end];
            for (entries) |entry| {
                if (sameChain(entry.chain, spelled)) found = entry;
            }
        }
        return found;
    }

    fn fileOf(internal: Internal, rest: []const u8) ?[]const u8 {
        return internal.fileIn(name, rest);
    }

    fn fileIn(internal: Internal, module: []const u8, rest: []const u8) ?[]const u8 {
        const entry = internal.useOf(module, rest) orelse return null;
        return if (entry.module) null else entry.target;
    }
};

/// True when `spelled`, source text that may carry blanks around its dots,
/// is the namespace path `chain`.
fn sameChain(chain: []const u8, spelled: []const u8) bool {
    var at: usize = 0;
    for (spelled) |byte| {
        if (std.ascii.isWhitespace(byte)) continue;
        if (at == chain.len or chain[at] != byte) return false;
        at += 1;
    }
    return at == chain.len;
}

/// The file `target`, imported at `rest` of `path`, names: a relative path
/// resolved against `path`, or a file the internal entry re-exports.
fn importedFile(buffer: []u8, internal: Internal, path: []const u8, target: []const u8, rest: []const u8) ?[]const u8 {
    if (resolve(buffer, path, target)) |resolved| return resolved;
    return internal.fileIn(target, rest);
}

/// The named module `target`, imported at `rest`, stands for: the module a
/// use of the internal entry names, or `target` itself.
fn namedModule(internal: Internal, target: []const u8, rest: []const u8) []const u8 {
    const entry = internal.useOf(target, rest) orelse return target;
    return if (entry.module) entry.target else target;
}

/// The files one subsystem reaches, each with the file it was reached from
/// (null for the subsystem's own files), and those still to be checked.
const Walk = struct {
    allocator: std.mem.Allocator,
    internal: Internal = .{},
    reached_from: std.StringHashMapUnmanaged(?[]const u8) = .empty,
    pending: std.ArrayList([]const u8) = .empty,

    fn visit(walk: *Walk, path: []const u8, from: ?[]const u8) !void {
        if (walk.reached_from.contains(path)) return;
        const owned = try walk.allocator.dupe(u8, path);
        try walk.reached_from.put(walk.allocator, owned, from);
        try walk.pending.append(walk.allocator, owned);
    }
};

pub fn main(init: std.process.Init) !void {
    const allocator = init.arena.allocator();
    var args = std.process.Args.iterateAllocator(init.minimal.args, allocator) catch
        return error.InvalidArguments;
    defer args.deinit();
    _ = args.next();
    const root_path = args.next() orelse ".";

    var root = try std.Io.Dir.cwd().openDir(init.io, root_path, .{});
    defer root.close(init.io);

    var violations: usize = 0;
    const internal = try Internal.load(allocator, init.io, root);
    for (SUBSYSTEMS, 0..) |subsystem, index| {
        var walk: Walk = .{ .allocator = allocator, .internal = internal };
        var dir = try root.openDir(init.io, subsystem.dir, .{ .iterate = true, .follow_symlinks = false });
        defer dir.close(init.io);
        try seed(allocator, init.io, dir, subsystem, subsystem.dir, &walk);
        while (walk.pending.pop()) |path| {
            const source = root.readFileAlloc(init.io, path, allocator, .limited(4 * 1024 * 1024)) catch |err| {
                violations += 1;
                std.debug.print("{s}: cannot be read ({s})\n", .{ path, @errorName(err) });
                continue;
            };
            try check(&walk, source, path, &SUBSYSTEMS, index, &violations);
        }
    }
    violations += try checkLibrary(allocator, init.io, root, LIBRARY);
    violations += try checkRatchet(allocator, init.io, root, HOST_KERNEL);
    if (violations != 0) return error.SubsystemBoundaryViolation;
}

/// Follow `library`'s import closure under `root` and count its violations:
/// every unlisted edge into the application side, every unreadable file, and
/// every baseline entry whose edge no longer exists.
fn checkLibrary(allocator: std.mem.Allocator, io: std.Io, root: std.Io.Dir, library: Library) !usize {
    var walk: Walk = .{ .allocator = allocator, .internal = try Internal.load(allocator, io, root) };
    const used = try allocator.alloc(bool, library.baseline.len);
    defer allocator.free(used);
    @memset(used, false);
    var violations: usize = 0;
    try walk.visit(library.root, null);
    while (walk.pending.pop()) |path| {
        const source = root.readFileAlloc(io, path, allocator, .limited(4 * 1024 * 1024)) catch |err| {
            violations += 1;
            std.debug.print("{s}: cannot be read ({s})\n", .{ path, @errorName(err) });
            continue;
        };
        try checkLibraryFile(&walk, source, path, library, used, &violations);
    }
    violations += staleBaseline(library, used);
    return violations;
}

/// Check every `@import` in `source`, the text of `path`, a file of
/// `library`'s closure: queue each library file it reaches, mark each
/// baseline edge it still has, and count every other edge into the
/// application side. An application-side file is never followed.
fn checkLibraryFile(
    walk: *Walk,
    source: []const u8,
    path: []const u8,
    library: Library,
    used: []bool,
    violations: *usize,
) !void {
    const needle = "@import(\"";
    var cursor: usize = 0;
    var line: usize = 1;
    var scanned: usize = 0;
    while (std.mem.indexOfPos(u8, source, cursor, needle)) |found| {
        while (scanned < found) : (scanned += 1) {
            if (source[scanned] == '\n') line += 1;
        }
        const start = found + needle.len;
        const end = std.mem.indexOfScalarPos(u8, source, start, '"') orelse break;
        cursor = end + 1;
        const target = source[start..end];
        // The library's files name the application side in prose, such as
        // the note on where a type used to live; only code is an edge.
        const line_start = if (std.mem.lastIndexOfScalar(u8, source[0..found], '\n')) |newline| newline + 1 else 0;
        if (isProse(source[line_start..found])) continue;
        var buffer: [512]u8 = undefined;
        // A package module is followed from its root; any other named module
        // is the build graph's business, not this check's.
        const resolved = resolve(&buffer, path, target) orelse walk.internal.packageRoot(target) orelse continue;
        if (!isAppSide(library, resolved)) {
            try walk.visit(resolved, path);
            continue;
        }
        if (baselineIndex(library, path, resolved)) |index| {
            used[index] = true;
            continue;
        }
        violations.* += 1;
        std.debug.print(
            "{s}:{d}: `{s}` takes {s} into the application side",
            .{ path, line, target, library.name },
        );
        if (walk.reached_from.get(path)) |from| {
            if (from) |parent| std.debug.print(" (reached from {s})", .{parent});
        }
        std.debug.print("\n", .{});
    }
}

/// True when text following `prefix`, the start of its line, is a comment or
/// a multiline string line rather than code.
fn isProse(prefix: []const u8) bool {
    const code = std.mem.trimStart(u8, prefix, " \t");
    if (std.mem.startsWith(u8, code, "\\\\")) return true;
    var in_string = false;
    var index: usize = 0;
    while (index < code.len) : (index += 1) {
        const byte = code[index];
        if (in_string) {
            if (byte == '\\') index += 1 else if (byte == '"') in_string = false;
        } else if (byte == '"') {
            in_string = true;
        } else if (byte == '/' and index + 1 < code.len and code[index + 1] == '/') {
            return true;
        }
    }
    return false;
}

/// Count, and name, every baseline entry whose edge no file still has.
fn staleBaseline(library: Library, used: []const bool) usize {
    var stale: usize = 0;
    for (library.baseline, used) |edge, still| {
        if (still) continue;
        stale += 1;
        std.debug.print(
            "{s} -> {s}: stale {s} baseline entry; the edge is gone, so delete the entry\n",
            .{ edge.from, edge.to, library.name },
        );
    }
    return stale;
}

/// Count `ratchet`'s violations under `root`: every import of its target from
/// a file the baseline does not name, and every baseline entry whose import is
/// gone.
fn checkRatchet(allocator: std.mem.Allocator, io: std.Io, root: std.Io.Dir, ratchet: Ratchet) !usize {
    const internal = try Internal.load(allocator, io, root);
    const used = try allocator.alloc(bool, ratchet.baseline.len);
    defer allocator.free(used);
    @memset(used, false);
    var violations: usize = 0;
    for (ratchet.dirs) |dir_path| {
        const prefix = dir_path[0 .. dir_path.len - 1];
        var dir = root.openDir(io, prefix, .{ .iterate = true, .follow_symlinks = false }) catch |err| switch (err) {
            // A directory that is gone holds no import.
            error.FileNotFound => continue,
            else => return err,
        };
        defer dir.close(io);
        try checkRatchetDir(allocator, io, root, dir, prefix, ratchet, internal, used, &violations);
    }
    for (ratchet.baseline, used) |file, still| {
        if (still) continue;
        violations += 1;
        std.debug.print(
            "{s}: stale {s} baseline entry; it no longer imports {s}, so delete the entry\n",
            .{ file, ratchet.name, ratchet.target },
        );
    }
    return violations;
}

fn checkRatchetDir(
    allocator: std.mem.Allocator,
    io: std.Io,
    root: std.Io.Dir,
    dir: std.Io.Dir,
    prefix: []const u8,
    ratchet: Ratchet,
    internal: Internal,
    used: []bool,
    violations: *usize,
) !void {
    var iterator = dir.iterate();
    while (try iterator.next(io)) |entry| {
        const path = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ prefix, entry.name });
        defer allocator.free(path);
        switch (entry.kind) {
            .directory => {
                var child = try dir.openDir(io, entry.name, .{ .iterate = true, .follow_symlinks = false });
                defer child.close(io);
                try checkRatchetDir(allocator, io, root, child, path, ratchet, internal, used, violations);
            },
            .file => {
                if (!std.mem.endsWith(u8, entry.name, ".zig")) continue;
                const source = root.readFileAlloc(io, path, allocator, .limited(4 * 1024 * 1024)) catch |err| {
                    violations.* += 1;
                    std.debug.print("{s}: cannot be read ({s})\n", .{ path, @errorName(err) });
                    continue;
                };
                defer allocator.free(source);
                checkRatchetFile(source, path, ratchet, internal, used, violations);
            },
            else => {},
        }
    }
}

/// Check every `@import` in `source`, the text of `path`: mark the baseline
/// entry of a listed file that still imports the target, and count every
/// other import of it.
fn checkRatchetFile(source: []const u8, path: []const u8, ratchet: Ratchet, internal: Internal, used: []bool, violations: *usize) void {
    const needle = "@import(\"";
    var cursor: usize = 0;
    var line: usize = 1;
    var scanned: usize = 0;
    while (std.mem.indexOfPos(u8, source, cursor, needle)) |found| {
        while (scanned < found) : (scanned += 1) {
            if (source[scanned] == '\n') line += 1;
        }
        const start = found + needle.len;
        const end = std.mem.indexOfScalarPos(u8, source, start, '"') orelse break;
        cursor = end + 1;
        const line_start = if (std.mem.lastIndexOfScalar(u8, source[0..found], '\n')) |newline| newline + 1 else 0;
        if (isProse(source[line_start..found])) continue;
        var buffer: [512]u8 = undefined;
        const target = source[start..end];
        const resolved = importedFile(&buffer, internal, path, target, source[end + 1 ..]) orelse {
            if (internal.entriesOf(target) == null or internal.useOf(target, source[end + 1 ..]) != null) continue;
            violations.* += 1;
            std.debug.print(
                "{s}:{d}: uses {s} without naming a file it re-exports, so the {s} rule cannot see what it reaches\n",
                .{ path, line, target, ratchet.name },
            );
            continue;
        };
        if (!std.mem.eql(u8, resolved, ratchet.target)) continue;
        if (ratchetIndex(ratchet, path)) |index| {
            used[index] = true;
            continue;
        }
        violations.* += 1;
        std.debug.print(
            "{s}:{d}: imports {s}, which the {s} rule forbids; drive the kernel through packages/session/src/core/session_host.zig\n",
            .{ path, line, ratchet.target, ratchet.name },
        );
    }
}

/// Queue every file of the subsystem.
fn seed(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    subsystem: Subsystem,
    prefix: []const u8,
    walk: *Walk,
) !void {
    var iterator = dir.iterate();
    while (try iterator.next(io)) |entry| {
        switch (entry.kind) {
            .directory => {
                if (!subsystem.recursive) continue;
                var child = try dir.openDir(io, entry.name, .{ .iterate = true, .follow_symlinks = false });
                defer child.close(io);
                const nested = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ prefix, entry.name });
                try seed(allocator, io, child, subsystem, nested, walk);
            },
            .file => {
                if (!std.mem.endsWith(u8, entry.name, ".zig")) continue;
                const path = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ prefix, entry.name });
                if (isMember(subsystem, path)) try walk.visit(path, null);
            },
            else => {},
        }
    }
}

/// Check every `@import` in `source`, the text of `path`, against the lists of
/// `subsystems[index]`, and queue each file it may reach that is not another
/// subsystem's.
fn check(
    walk: *Walk,
    source: []const u8,
    path: []const u8,
    subsystems: []const Subsystem,
    index: usize,
    violations: *usize,
) !void {
    const subsystem = subsystems[index];
    const needle = "@import(\"";
    var cursor: usize = 0;
    var line: usize = 1;
    var scanned: usize = 0;
    while (std.mem.indexOfPos(u8, source, cursor, needle)) |found| {
        while (scanned < found) : (scanned += 1) {
            if (source[scanned] == '\n') line += 1;
        }
        const start = found + needle.len;
        const end = std.mem.indexOfScalarPos(u8, source, start, '"') orelse break;
        cursor = end + 1;
        const target = source[start..end];
        var buffer: [512]u8 = undefined;
        if (importedFile(&buffer, walk.internal, path, target, source[end + 1 ..])) |resolved| {
            if (isMember(subsystem, resolved)) {
                try walk.visit(resolved, path);
                continue;
            }
            if (isListed(subsystem.reaches, resolved)) {
                if (!ownedElsewhere(subsystems, index, resolved)) try walk.visit(resolved, path);
                continue;
            }
        } else if (isListed(subsystem.modules, namedModule(walk.internal, target, source[end + 1 ..]))) continue;

        violations.* += 1;
        std.debug.print(
            "{s}:{d}: `{s}` is outside the {s} import boundary",
            .{ path, line, target, subsystem.name },
        );
        if (walk.reached_from.get(path)) |from| {
            if (from) |parent| std.debug.print(" (reached from {s})", .{parent});
        }
        std.debug.print("\n", .{});
    }
}

fn ownedElsewhere(subsystems: []const Subsystem, index: usize, path: []const u8) bool {
    for (subsystems, 0..) |other, other_index| {
        if (other_index != index and isMember(other, path)) return true;
    }
    return false;
}

test "a reach outside the subsystem must be listed by name" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const subsystems = [_]Subsystem{.{
        .name = "provider",
        .dir = "src/provider",
        .recursive = true,
        .modules = &.{ "std", "platform" },
        .reaches = &.{"src/types.zig"},
    }};
    var walk: Walk = .{ .allocator = arena.allocator() };
    var violations: usize = 0;

    // Inside the subsystem, from its root and from a nested directory.
    try check(&walk, "@import(\"ids.zig\")", "src/provider/registry.zig", &subsystems, 0, &violations);
    try check(&walk, "@import(\"../ids.zig\")", "src/provider/profiles/metask.zig", &subsystems, 0, &violations);
    try check(&walk, "@import(\"profiles/metask.zig\")", "src/provider/registry.zig", &subsystems, 0, &violations);
    try check(&walk, "@import(\"std\")", "src/provider/registry.zig", &subsystems, 0, &violations);
    try check(&walk, "@import(\"../types.zig\")", "src/provider/ids.zig", &subsystems, 0, &violations);
    try std.testing.expectEqual(@as(usize, 0), violations);

    // The reach this boundary exists to prevent, from both depths — a textual
    // `../` rule admitted the first of these, which is how the transport could
    // have entered the provider kernel unnoticed.
    try check(&walk, "@import(\"../client.zig\")", "src/provider/registry.zig", &subsystems, 0, &violations);
    try std.testing.expectEqual(@as(usize, 1), violations);
    try check(&walk, "@import(\"../../client.zig\")", "src/provider/profiles/metask.zig", &subsystems, 0, &violations);
    try std.testing.expectEqual(@as(usize, 2), violations);
    // An undeclared named module is a dependency too.
    try check(&walk, "@import(\"hl\")", "src/provider/registry.zig", &subsystems, 0, &violations);
    try std.testing.expectEqual(@as(usize, 3), violations);
}

test "a reached file is held to the same lists, its tests included" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const subsystems = [_]Subsystem{.{
        .name = "provider",
        .dir = "src/provider",
        .recursive = true,
        .modules = &.{"std"},
        .reaches = &.{ "src/util/pricing.zig", "src/api/model_name.zig" },
    }};
    var walk: Walk = .{ .allocator = arena.allocator() };
    var violations: usize = 0;

    // A listed file is followed, and so is a listed file it reaches.
    try check(&walk, "@import(\"../../util/pricing.zig\")", "src/provider/profiles/metask.zig", &subsystems, 0, &violations);
    try std.testing.expectEqualStrings("src/util/pricing.zig", walk.pending.pop().?);
    try check(&walk, "const model_name = @import(\"../api/model_name.zig\");", "src/util/pricing.zig", &subsystems, 0, &violations);
    try std.testing.expectEqualStrings("src/api/model_name.zig", walk.pending.pop().?);
    try std.testing.expectEqual(@as(usize, 0), violations);

    // The leak that broke both isolation roots: a test in a reached leaf that
    // imports the system prompt.
    try check(&walk,
        \\test "routing" {
        \\    const prompt = @import("../core/system_prompt.zig");
        \\}
    , "src/api/model_name.zig", &subsystems, 0, &violations);
    try std.testing.expectEqual(@as(usize, 1), violations);
    // A reached file's named modules are held to the subsystem's list too.
    try check(&walk, "@import(\"platform\")", "src/util/pricing.zig", &subsystems, 0, &violations);
    try std.testing.expectEqual(@as(usize, 2), violations);
    try std.testing.expectEqual(@as(usize, 0), walk.pending.items.len);
}

test "a file another subsystem owns is entered, not followed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const subsystems = [_]Subsystem{
        .{
            .name = "picker",
            .dir = "src/repl",
            .recursive = false,
            .only = &.{"model_picker.zig"},
            .modules = &.{"std"},
            .reaches = &.{"src/provider/control_plane.zig"},
        },
        .{ .name = "provider", .dir = "src/provider", .recursive = true, .modules = &.{"std"}, .reaches = &.{} },
    };
    var walk: Walk = .{ .allocator = arena.allocator() };
    var violations: usize = 0;

    try check(&walk, "@import(\"../provider/control_plane.zig\")", "src/repl/model_picker.zig", &subsystems, 0, &violations);
    try std.testing.expectEqual(@as(usize, 0), violations);
    try std.testing.expectEqual(@as(usize, 0), walk.pending.items.len);
    // Its entry point is still the only way in.
    try check(&walk, "@import(\"../provider/registry.zig\")", "src/repl/model_picker.zig", &subsystems, 0, &violations);
    try std.testing.expectEqual(@as(usize, 1), violations);
}

test "membership follows `only` and `recursive`, not the directory prefix" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const picker = Subsystem{
        .name = "picker",
        .dir = "src/repl",
        .recursive = false,
        .only = &.{ "model_picker.zig", "model_picker_view.zig" },
        .modules = &.{"std"},
        .reaches = &.{},
    };
    const subsystems = [_]Subsystem{picker};
    var walk: Walk = .{ .allocator = arena.allocator() };
    var violations: usize = 0;

    try check(&walk, "@import(\"model_picker.zig\")", "src/repl/model_picker_view.zig", &subsystems, 0, &violations);
    try std.testing.expectEqual(@as(usize, 0), violations);
    // A sibling in the same directory is not part of the picker; a prefix
    // rule admitted it, and with it the whole REPL.
    try check(&walk, "@import(\"loop.zig\")", "src/repl/model_picker.zig", &subsystems, 0, &violations);
    try std.testing.expectEqual(@as(usize, 1), violations);

    try std.testing.expect(isMember(picker, "src/repl/model_picker.zig"));
    try std.testing.expect(!isMember(picker, "src/repl/loop.zig"));
    try std.testing.expect(!isMember(picker, "src/repl_extra/model_picker.zig"));
    const flat = Subsystem{ .name = "flat", .dir = "src/repl", .recursive = false, .modules = &.{}, .reaches = &.{} };
    try std.testing.expect(isMember(flat, "src/repl/loop.zig"));
    try std.testing.expect(!isMember(flat, "src/repl/tui/theme.zig"));
    const deep = Subsystem{ .name = "deep", .dir = "src/repl", .recursive = true, .modules = &.{}, .reaches = &.{} };
    try std.testing.expect(isMember(deep, "src/repl/tui/theme.zig"));
}

test "paths resolve the way the compiler would read them" {
    var buffer: [512]u8 = undefined;
    try std.testing.expectEqualStrings(
        "src/provider/ids.zig",
        resolve(&buffer, "src/provider/profiles/metask.zig", "../ids.zig").?,
    );
    try std.testing.expectEqualStrings(
        "src/util/model.zig",
        resolve(&buffer, "src/provider/profiles/metask.zig", "../../util/model.zig").?,
    );
    try std.testing.expectEqualStrings(
        "src/app.zig",
        resolve(&buffer, "src/repl/model_picker.zig", "../app.zig").?,
    );
    // A named module has no path to resolve.
    try std.testing.expect(resolve(&buffer, "src/provider/ids.zig", "platform") == null);
}

/// A miniature of `LIBRARY`, with one baseline edge.
const TEST_LIBRARY = Library{
    .name = "core",
    .root = "src/lib.zig",
    .app_side = &.{ "src/repl/", "src/app/", "src/app.zig" },
    .unbaselined = &.{"src/core/"},
    .baseline = &.{.{ .from = "src/version_info.zig", .to = "src/app/config.zig" }},
};

/// Lay out `files`, path then source, under a fresh directory, and run the
/// library check there as `main` runs it on the repository.
fn checkTree(library: Library, files: []const [2][]const u8) !usize {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for (files) |file| {
        if (std.fs.path.dirnamePosix(file[0])) |dir| try tmp.dir.createDirPath(std.testing.io, dir);
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = file[0], .data = file[1] });
    }
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    return checkLibrary(arena.allocator(), std.testing.io, tmp.dir, library);
}

test "the library closure may not gain an edge into the application side" {
    const clean = [_][2][]const u8{
        .{ "src/lib.zig", "pub const conversation = @import(\"core/conversation.zig\");\npub const version_info = @import(\"version_info.zig\");\n" },
        .{ "src/core/conversation.zig", "const std = @import(\"std\");\nconst platform = @import(\"platform\");\n" },
        .{ "src/version_info.zig", "const config = @import(\"app/config.zig\");\n" },
    };
    try std.testing.expectEqual(@as(usize, 0), try checkTree(TEST_LIBRARY, &clean));

    // The import #448 plants, in a test block that lazy analysis of the
    // library never compiles.
    var planted = clean;
    planted[1][1] =
        \\const std = @import("std");
        \\test "theme" {
        \\    const theme = @import("../repl/tui/theme.zig");
        \\    _ = theme;
        \\}
    ;
    try std.testing.expectEqual(@as(usize, 1), try checkTree(TEST_LIBRARY, &planted));

    // Two hops away, inside a function body, still counts.
    const deep = [_][2][]const u8{
        clean[0],
        .{ "src/core/conversation.zig", "fn later() void {\n    _ = @import(\"../swarm/teammate.zig\");\n}\n" },
        .{ "src/swarm/teammate.zig", "const App = @import(\"../app.zig\").App;\n" },
        clean[2],
    };
    try std.testing.expectEqual(@as(usize, 1), try checkTree(TEST_LIBRARY, &deep));
}

test "a baseline entry whose edge is gone fails the library check" {
    const pruned = [_][2][]const u8{
        .{ "src/lib.zig", "pub const version_info = @import(\"version_info.zig\");\n" },
        .{ "src/version_info.zig", "const config = @import(\"config.zig\");\n" },
        .{ "src/config.zig", "" },
    };
    try std.testing.expectEqual(@as(usize, 1), try checkTree(TEST_LIBRARY, &pruned));
    // An entry names its edge, not its target: the same target reached from
    // another file is a new edge, and the entry is stale besides.
    const moved = [_][2][]const u8{
        .{ "src/lib.zig", "pub const config = @import(\"app/config.zig\");\n" },
    };
    try std.testing.expectEqual(@as(usize, 2), try checkTree(TEST_LIBRARY, &moved));
}

test "the library check reads imports, not prose about them" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var walk: Walk = .{ .allocator = arena.allocator() };
    var used = [_]bool{false};
    var violations: usize = 0;

    try checkLibraryFile(&walk,
        \\//! Moved out of app.zig, which reached it as `@import("../app.zig")`.
        \\const text = "see"; // @import("../app.zig")
        \\const sample =
        \\    \\const app = @import("../app.zig");
        \\;
    , "src/core/mcp_session.zig", TEST_LIBRARY, &used, &violations);
    try std.testing.expectEqual(@as(usize, 0), violations);
    // Code after a string holding `//` is still code.
    try checkLibraryFile(&walk, "const url = \"http://x\"; const app = @import(\"../app.zig\");", "src/core/mcp_session.zig", TEST_LIBRARY, &used, &violations);
    try std.testing.expectEqual(@as(usize, 1), violations);
    try std.testing.expectEqual(@as(usize, 0), walk.pending.items.len);
}

test "the library baseline admits no core file, no duplicate, and only app-side targets" {
    try std.testing.expectEqual(@as(?[]const u8, null), baselineError(LIBRARY));
    try std.testing.expectEqual(@as(?[]const u8, null), baselineError(TEST_LIBRARY));
    var library = TEST_LIBRARY;
    library.baseline = &.{.{ .from = "src/core/conversation.zig", .to = "src/repl/tui/theme.zig" }};
    try std.testing.expect(baselineError(library) != null);
    library.baseline = &.{.{ .from = "src/version_info.zig", .to = "src/util/fs.zig" }};
    try std.testing.expect(baselineError(library) != null);
    library.baseline = &.{.{ .from = "src/app.zig", .to = "src/app/config.zig" }};
    try std.testing.expect(baselineError(library) != null);
    library.baseline = &.{ TEST_LIBRARY.baseline[0], TEST_LIBRARY.baseline[0] };
    try std.testing.expect(baselineError(library) != null);
}

test "the real library's application side is the one #448 names" {
    for ([_][]const u8{
        "apps/metacodes/main.zig",
        "apps/cli/src/repl/tui/theme.zig",
        "apps/cli/src/web/server.zig",
        "apps/cli/src/daemon/main.zig",
        "apps/cli/src/app/config.zig",
        "apps/cli/src/main.zig",
        "packages/runner/src/app.zig",
        "apps/cli/src/session_service.zig",
        "apps/cli/src/session_intent.zig",
    }) |path| try std.testing.expect(isAppSide(LIBRARY, path));
    try std.testing.expect(!isAppSide(LIBRARY, "src/api/model_context.zig"));
    try std.testing.expect(!isAppSide(LIBRARY, "apps/cli/src/application.zig"));
    try std.testing.expect(!isAppSide(LIBRARY, "apps/cli/src/app_extra.zig"));
}

/// A miniature of `HOST_KERNEL`, with one baseline file.
const TEST_RATCHET = Ratchet{
    .name = "host",
    .dirs = &.{ "src/daemon/", "src/web/" },
    .target = "src/core/agent_loop.zig",
    .baseline = &.{"src/daemon/app_driver.zig"},
};

/// Lay out `files` as `checkTree` does and run the ratchet check there.
fn checkRatchetTree(ratchet: Ratchet, files: []const [2][]const u8) !usize {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for (files) |file| {
        if (std.fs.path.dirnamePosix(file[0])) |dir| try tmp.dir.createDirPath(std.testing.io, dir);
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = file[0], .data = file[1] });
    }
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    return checkRatchet(arena.allocator(), std.testing.io, tmp.dir, ratchet);
}

test "a host file may not start importing the AgentLoop (#445)" {
    const driver = [2][]const u8{ "src/daemon/app_driver.zig", "const agent_loop = @import(\"../core/agent_loop.zig\");\n" };
    const clean = [_][2][]const u8{
        driver,
        .{ "src/web/server.zig", "const host = @import(\"../core/session_host.zig\");\n" },
        .{ "src/core/agent_loop.zig", "" },
    };
    try std.testing.expectEqual(@as(usize, 0), try checkRatchetTree(TEST_RATCHET, &clean));

    // A new edge, from the other directory and from a nested one.
    var web = clean;
    web[1][1] = "const agent_loop = @import(\"../core/agent_loop.zig\");\n";
    try std.testing.expectEqual(@as(usize, 1), try checkRatchetTree(TEST_RATCHET, &web));
    const nested = [_][2][]const u8{
        driver,
        .{ "src/web/static/run.zig", "fn later() void {\n    _ = @import(\"../../core/agent_loop.zig\");\n}\n" },
    };
    try std.testing.expectEqual(@as(usize, 1), try checkRatchetTree(TEST_RATCHET, &nested));

    // Outside the hosts, and in prose, it is not this rule's business.
    const elsewhere = [_][2][]const u8{
        driver,
        .{ "src/session_service.zig", "const agent_loop = @import(\"core/agent_loop.zig\");\n" },
        .{ "src/web/session.zig", "//! Used to call `@import(\"../core/agent_loop.zig\")` directly.\n" },
    };
    try std.testing.expectEqual(@as(usize, 0), try checkRatchetTree(TEST_RATCHET, &elsewhere));
}

test "a host baseline entry whose import is gone fails the ratchet" {
    const migrated = [_][2][]const u8{
        .{ "src/daemon/app_driver.zig", "const host = @import(\"../core/session_host.zig\");\n" },
    };
    try std.testing.expectEqual(@as(usize, 1), try checkRatchetTree(TEST_RATCHET, &migrated));
    // The file itself gone counts the same way.
    const deleted = [_][2][]const u8{.{ "src/web/server.zig", "" }};
    try std.testing.expectEqual(@as(usize, 1), try checkRatchetTree(TEST_RATCHET, &deleted));
}

test "the host ratchet's baseline is under its directories and has no duplicate" {
    try std.testing.expectEqual(@as(?[]const u8, null), ratchetError(HOST_KERNEL));
    try std.testing.expectEqual(@as(usize, 0), HOST_KERNEL.baseline.len);
    var ratchet = TEST_RATCHET;
    ratchet.baseline = &.{"src/session_service.zig"};
    try std.testing.expect(ratchetError(ratchet) != null);
    ratchet.baseline = &.{ "src/web/session.zig", "src/web/session.zig" };
    try std.testing.expect(ratchetError(ratchet) != null);
    ratchet = TEST_RATCHET;
    ratchet.dirs = &.{"src/web"};
    try std.testing.expect(ratchetError(ratchet) != null);
}

const test_internal =
    \\const std = @import("std");
    \\
    \\pub const platform = @import("platform");
    \\pub const tools_root = @import("tools.zig");
    \\pub const core = struct {
    \\    pub const agent_loop = @import("core/agent_loop.zig");
    \\};
    \\pub const kg = struct {
    \\    pub const kgd = struct {
    \\        pub const server = @import("kg/kgd/server.zig");
    \\    };
    \\    pub const store = @import("kg/store.zig");
    \\};
    \\pub const provider = struct {
    \\    pub const ids = @import("provider/ids.zig");
    \\};
    \\
    \\test {
    \\    std.testing.refAllDecls(core);
    \\}
    \\
;

test "a use of the internal entry names the file its namespace path re-exports" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const internal = try Internal.parse(arena.allocator(), test_internal);
    try std.testing.expectEqual(@as(usize, 6), internal.entries.len);
    try std.testing.expectEqualStrings("src/tools.zig", internal.fileOf(").tools_root.ToolContext").?);
    try std.testing.expectEqualStrings("src/core/agent_loop.zig", internal.fileOf(").core.agent_loop.AgentLoop").?);
    try std.testing.expectEqualStrings("src/kg/kgd/server.zig", internal.fileOf(")\n    . kg .kgd. server;").?);
    try std.testing.expectEqualStrings("src/kg/store.zig", internal.fileOf(").kg.store").?);
    try std.testing.expect(internal.fileOf(");") == null);
    try std.testing.expect(internal.fileOf(").kg;") == null);
    try std.testing.expect(internal.fileOf(").kg.missing") == null);
    try std.testing.expect(internal.fileOf(").platform.fs") == null);
    try std.testing.expectEqualStrings("platform", namedModule(internal, "metacodes-internal", ").platform.fs"));
    try std.testing.expectEqualStrings("metacodes-internal", namedModule(internal, "metacodes-internal", ").core.agent_loop"));
    try std.testing.expectEqualStrings("hl", namedModule(internal, "hl", ")"));
}

test "a use of a package module, direct or through the internal entry, names the file the package root re-exports" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const base_root =
        \\pub const util = struct {
        \\    pub const log = @import("util/log.zig");
        \\};
        \\pub const tools_root = @import("tools.zig");
        \\pub const platform = @import("platform");
        \\pub const RequestId = util.log.RequestId;
    ;
    const entry =
        \\pub const platform = @import("metacodes-base").platform;
        \\pub const util = struct {
        \\    pub const log = @import("metacodes-base").util.log;
        \\};
        \\pub const base = @import("metacodes-base");
    ;
    const internal: Internal = .{
        .entries = try Internal.parseRoot(allocator, Internal.root, entry),
        .packages = &.{.{
            .module = "metacodes-base",
            .root = "packages/base/src/root.zig",
            .entries = try Internal.parseRoot(allocator, "packages/base/src/root.zig", base_root),
        }},
    };
    var buffer: [512]u8 = undefined;
    try std.testing.expectEqualStrings("packages/base/src/util/log.zig", importedFile(&buffer, internal, "packages/ai/src/client.zig", "metacodes-base", ").util.log.RequestId;").?);
    try std.testing.expectEqualStrings("packages/base/src/tools.zig", importedFile(&buffer, internal, "packages/ai/src/client.zig", "metacodes-base", ").tools_root;").?);
    try std.testing.expectEqualStrings("packages/base/src/util/log.zig", internal.fileOf(").util.log.RequestId;").?);
    try std.testing.expect(importedFile(&buffer, internal, "packages/ai/src/client.zig", "metacodes-base", ").RequestId;") == null);
    try std.testing.expect(importedFile(&buffer, internal, "packages/ai/src/client.zig", "metacodes-base", ");") == null);
    try std.testing.expect(internal.fileOf(").base;") == null);
    try std.testing.expectEqualStrings("platform", namedModule(internal, "metacodes-internal", ").platform.fs"));
    try std.testing.expectEqualStrings("platform", namedModule(internal, "metacodes-base", ").platform.fs"));
    try std.testing.expectEqualStrings("metacodes-base", namedModule(internal, "metacodes-base", ").RequestId"));
    try std.testing.expectEqualStrings("packages/base/src/root.zig", internal.packageRoot("metacodes-base").?);
    try std.testing.expect(internal.packageRoot("metacodes-internal") == null);
}

test "the picker's reach through the internal entry is held to its lists" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const subsystems = [_]Subsystem{.{
        .name = "picker",
        .dir = "src/repl",
        .recursive = false,
        .only = &.{"model_picker.zig"},
        .modules = &.{"std"},
        .reaches = &.{"src/provider/ids.zig"},
    }};
    var walk: Walk = .{ .allocator = arena.allocator(), .internal = try Internal.parse(arena.allocator(), test_internal) };
    var violations: usize = 0;
    var with_platform = subsystems;
    with_platform[0].modules = &.{ "std", "platform" };
    try check(&walk, "const fs = @import(\"metacodes-internal\").platform.fs;", "src/repl/model_picker.zig", &with_platform, 0, &violations);
    try std.testing.expectEqual(@as(usize, 0), violations);
    try check(&walk, "const fs = @import(\"metacodes-internal\").platform.fs;", "src/repl/model_picker.zig", &subsystems, 0, &violations);
    try std.testing.expectEqual(@as(usize, 1), violations);
    violations = 0;
    try check(&walk, "const ids = @import(\"metacodes-internal\").provider.ids;", "src/repl/model_picker.zig", &subsystems, 0, &violations);
    try std.testing.expectEqual(@as(usize, 0), violations);
    try std.testing.expect(walk.reached_from.contains("src/provider/ids.zig"));
    try check(&walk, "const loop = @import(\"metacodes-internal\").core.agent_loop;", "src/repl/model_picker.zig", &subsystems, 0, &violations);
    try std.testing.expectEqual(@as(usize, 1), violations);
    try check(&walk, "const internal = @import(\"metacodes-internal\");", "src/repl/model_picker.zig", &subsystems, 0, &violations);
    try std.testing.expectEqual(@as(usize, 2), violations);
}

test "a host file may not reach the AgentLoop through the internal entry either" {
    const driver = [2][]const u8{ "src/daemon/app_driver.zig", "const agent_loop = @import(\"metacodes-internal\").core.agent_loop;\n" };
    const entry = [2][]const u8{ "src/internal.zig", test_internal };
    const clean = [_][2][]const u8{
        entry,
        driver,
        .{ "src/web/server.zig", "const ids = @import(\"metacodes-internal\").provider.ids;\nconst fs = @import(\"metacodes-internal\").platform.fs;\n" },
    };
    try std.testing.expectEqual(@as(usize, 0), try checkRatchetTree(TEST_RATCHET, &clean));
    var named = clean;
    named[2][1] = "const Loop = @import(\"metacodes-internal\").core.agent_loop.AgentLoop;\n";
    try std.testing.expectEqual(@as(usize, 1), try checkRatchetTree(TEST_RATCHET, &named));
    var aliased = clean;
    aliased[2][1] = "const internal = @import(\"metacodes-internal\");\nconst Loop = internal.core.agent_loop.AgentLoop;\n";
    try std.testing.expectEqual(@as(usize, 1), try checkRatchetTree(TEST_RATCHET, &aliased));
}
