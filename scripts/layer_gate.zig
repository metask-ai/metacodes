const std = @import("std");

const Package = struct {
    name: []const u8,
    paths: []const []const u8,
    allowed_dependencies: []const []const u8,
    root: ?[]const u8 = null,
};

const KernelBudget = struct {
    package: []const u8,
    max_lines: usize,
    max_dependencies: []const []const u8,
    raise_reason: []const u8 = "",
};

const Manifest = struct {
    packages: []const Package,
    kernel_budget: KernelBudget,
};

const Baseline = struct {
    deep: []const [2][]const u8 = &.{},
    wiring: []const [2][]const u8 = &.{},
    wide_roots: []const []const u8 = &.{},
};

const Layers = struct {
    manifest: Manifest,
    allowed: []const []const bool,
    kernel: usize,

    fn count(layers: Layers) usize {
        return layers.manifest.packages.len;
    }

    fn name(layers: Layers, package: usize) []const u8 {
        return layers.manifest.packages[package].name;
    }

    fn index(layers: Layers, package_name: []const u8) ?usize {
        for (layers.manifest.packages, 0..) |package, position| {
            if (std.mem.eql(u8, package.name, package_name)) return position;
        }
        return null;
    }

    fn owner(layers: Layers, path: []const u8) ?usize {
        var best: ?usize = null;
        var best_len: usize = 0;
        for (layers.manifest.packages, 0..) |package, position| {
            for (package.paths) |entry| {
                if (!pathMatches(entry, path) or entry.len < best_len) continue;
                best = position;
                best_len = entry.len;
            }
        }
        return best;
    }

    fn mayDepend(layers: Layers, from: usize, to: usize) bool {
        return from == to or layers.allowed[from][to];
    }

    fn isRoot(layers: Layers, package: usize, path: []const u8) bool {
        const root = layers.manifest.packages[package].root orelse return false;
        return std.mem.eql(u8, root, path);
    }
};

fn pathMatches(entry: []const u8, path: []const u8) bool {
    if (std.mem.endsWith(u8, entry, "/")) return std.mem.startsWith(u8, path, entry);
    return std.mem.eql(u8, entry, path);
}

const SourceFile = struct {
    path: []const u8,
    source: [:0]const u8,
};

const Import = struct {
    root: []const u8,
    name: []const u8,
    target: []const u8,
};

const Wiring = struct {
    roots: []const []const u8,
    imports: []const Import,
};

const Violations = std.StringArrayHashMapUnmanaged([]const u8);

const Findings = struct {
    upward: Violations = .empty,
    deep: Violations = .empty,
    cycles: Violations = .empty,
    wiring: Violations = .empty,
    wide_roots: Violations = .empty,
    unowned: Violations = .empty,
    named: std.ArrayList([2][]const u8) = .empty,
    upward_counts: [][]usize,
    deep_counts: [][]usize,
    depends: [][]bool,
    kernel_lines: usize = 0,
    owned_roots: usize = 0,
};

const Category = enum {
    upward,
    deep,
    cycles,
    wiring,
    wide_roots,

    fn describe(category: Category) []const u8 {
        return switch (category) {
            .upward => "import against allowed_dependencies",
            .deep => "deep import into another package",
            .cycles => "package cycle",
            .wiring => "build.zig module import against allowed_dependencies",
            .wide_roots => "module root whose directory spans packages it may not depend on",
        };
    }
};

fn resolveLayers(arena: std.mem.Allocator, manifest: Manifest) !Layers {
    var problems: usize = 0;
    const total = manifest.packages.len;
    const allowed = try arena.alloc([]bool, total);
    for (manifest.packages, 0..) |package, position| {
        allowed[position] = try arena.alloc(bool, total);
        @memset(allowed[position], false);
        for (manifest.packages[0..position]) |earlier| {
            if (std.mem.eql(u8, earlier.name, package.name)) {
                problems += 1;
                std.debug.print("layers.zon: package `{s}` is declared twice\n", .{package.name});
            }
        }
        for (package.allowed_dependencies) |dependency| {
            const target = indexOf(manifest, dependency) orelse {
                problems += 1;
                std.debug.print("layers.zon: `{s}` allows unknown package `{s}`\n", .{ package.name, dependency });
                continue;
            };
            if (target >= position) {
                problems += 1;
                std.debug.print("layers.zon: `{s}` may only depend on packages declared before it, not `{s}`\n", .{ package.name, dependency });
                continue;
            }
            allowed[position][target] = true;
        }
        for (package.paths) |entry| {
            for (manifest.packages[0 .. position + 1], 0..) |other, other_position| {
                const listed = if (other_position == position) package.paths[0..indexOfPath(package.paths, entry)] else other.paths;
                if (indexOfPath(listed, entry) < listed.len) {
                    problems += 1;
                    std.debug.print("layers.zon: path `{s}` is assigned twice\n", .{entry});
                }
            }
        }
    }
    const kernel = indexOf(manifest, manifest.kernel_budget.package) orelse {
        std.debug.print("layers.zon: kernel_budget names unknown package `{s}`\n", .{manifest.kernel_budget.package});
        return error.InvalidManifest;
    };
    for (manifest.kernel_budget.max_dependencies) |dependency| {
        if (indexOf(manifest, dependency) == null) {
            problems += 1;
            std.debug.print("layers.zon: kernel_budget names unknown package `{s}`\n", .{dependency});
        }
    }
    const layers: Layers = .{ .manifest = manifest, .allowed = allowed, .kernel = kernel };
    for (manifest.packages, 0..) |package, position| {
        const root = package.root orelse continue;
        if (layers.owner(root) == position) continue;
        problems += 1;
        std.debug.print("layers.zon: root `{s}` of `{s}` is not one of its files\n", .{ root, package.name });
    }
    if (problems != 0) return error.InvalidManifest;
    return layers;
}

fn indexOf(manifest: Manifest, package_name: []const u8) ?usize {
    for (manifest.packages, 0..) |package, position| {
        if (std.mem.eql(u8, package.name, package_name)) return position;
    }
    return null;
}

fn indexOfPath(paths: []const []const u8, entry: []const u8) usize {
    for (paths, 0..) |path, position| {
        if (std.mem.eql(u8, path, entry)) return position;
    }
    return paths.len;
}

fn resolve(arena: std.mem.Allocator, from: []const u8, target: []const u8) !?[]const u8 {
    if (!std.mem.endsWith(u8, target, ".zig")) return null;
    var segments: std.ArrayList([]const u8) = .empty;
    var dir = std.mem.splitScalar(u8, std.fs.path.dirnamePosix(from) orelse "", '/');
    while (dir.next()) |segment| {
        if (segment.len != 0 and !std.mem.eql(u8, segment, ".")) try segments.append(arena, segment);
    }
    var parts = std.mem.splitScalar(u8, target, '/');
    while (parts.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".")) continue;
        if (std.mem.eql(u8, part, "..")) {
            if (segments.pop() == null) return null;
            continue;
        }
        try segments.append(arena, part);
    }
    return try std.mem.join(arena, "/", segments.items);
}

fn record(arena: std.mem.Allocator, violations: *Violations, key: []const u8, location: []const u8) !bool {
    const entry = try violations.getOrPut(arena, key);
    if (entry.found_existing) return false;
    entry.value_ptr.* = location;
    return true;
}

const FileImport = struct {
    literal: []const u8,
    line: usize,
};

fn importsOf(arena: std.mem.Allocator, source: [:0]const u8) ![]const FileImport {
    var imports: std.ArrayList(FileImport) = .empty;
    var tokenizer = std.zig.Tokenizer.init(source);
    var line: usize = 1;
    var scanned: usize = 0;
    var previous: [2]std.zig.Token.Tag = .{ .invalid, .invalid };
    var builtin_is_import = false;
    while (true) {
        const token = tokenizer.next();
        if (token.tag == .eof) break;
        defer {
            previous = .{ previous[1], token.tag };
            if (token.tag == .builtin) builtin_is_import = std.mem.eql(u8, source[token.loc.start..token.loc.end], "@import");
        }
        if (token.tag != .string_literal or previous[1] != .l_paren or previous[0] != .builtin) continue;
        if (!builtin_is_import) continue;
        line += std.mem.count(u8, source[scanned..token.loc.start], "\n");
        scanned = token.loc.start;
        try imports.append(arena, .{ .literal = source[token.loc.start + 1 .. token.loc.end - 1], .line = line });
    }
    return imports.items;
}

const EdgeKind = enum { relative, named };

fn addEdge(
    arena: std.mem.Allocator,
    layers: Layers,
    findings: *Findings,
    path: []const u8,
    line: usize,
    target: []const u8,
    kind: EdgeKind,
) !void {
    const from = layers.owner(path) orelse return;
    const to = layers.owner(target) orelse return;
    if (to == from) return;
    findings.depends[from][to] = true;
    const key = try std.fmt.allocPrint(arena, "{s} -> {s}", .{ path, target });
    const location = try std.fmt.allocPrint(arena, "{s}:{d}", .{ path, line });
    if (!layers.mayDepend(from, to)) {
        if (try record(arena, &findings.upward, key, location)) findings.upward_counts[from][to] += 1;
    } else if (kind == .relative and !layers.isRoot(to, target)) {
        if (try record(arena, &findings.deep, key, location)) findings.deep_counts[from][to] += 1;
    }
}

fn analyze(arena: std.mem.Allocator, layers: Layers, files: []const SourceFile, wiring: Wiring) !Findings {
    const total = layers.count();
    var findings: Findings = .{
        .upward_counts = try matrix(usize, arena, total, 0),
        .deep_counts = try matrix(usize, arena, total, 0),
        .depends = try matrix(bool, arena, total, false),
    };
    var imports_by_file: std.StringHashMapUnmanaged([]const FileImport) = .empty;
    for (files) |file| {
        const imports = try importsOf(arena, file.source);
        try imports_by_file.put(arena, file.path, imports);
        const from = layers.owner(file.path) orelse {
            _ = try record(arena, &findings.unowned, file.path, file.path);
            continue;
        };
        if (from == layers.kernel) findings.kernel_lines += std.mem.count(u8, file.source, "\n");
        for (imports) |import| {
            const target = try resolve(arena, file.path, import.literal) orelse continue;
            try addEdge(arena, layers, &findings, file.path, import.line, target, .relative);
        }
    }
    var seen_roots: std.StringHashMapUnmanaged(void) = .empty;
    for (wiring.roots) |root| {
        if ((try seen_roots.getOrPut(arena, root)).found_existing) continue;
        var reached: std.StringHashMapUnmanaged(void) = .empty;
        var pending: std.ArrayList([]const u8) = .empty;
        try reached.put(arena, root, {});
        try pending.append(arena, root);
        while (pending.pop()) |path| {
            const imports = imports_by_file.get(path) orelse continue;
            for (imports) |import| {
                if (try resolve(arena, path, import.literal)) |target| {
                    if (!(try reached.getOrPut(arena, target)).found_existing) try pending.append(arena, target);
                    continue;
                }
                for (wiring.imports) |wired| {
                    if (!std.mem.eql(u8, wired.root, root) or !std.mem.eql(u8, wired.name, import.literal)) continue;
                    try addEdge(arena, layers, &findings, path, import.line, wired.target, .named);
                    try findings.named.append(arena, .{ path, wired.target });
                }
            }
        }
    }
    for (wiring.imports) |import| {
        const from = layers.owner(import.root) orelse continue;
        const to = layers.owner(import.target) orelse continue;
        if (to == from) continue;
        findings.depends[from][to] = true;
        if (layers.mayDepend(from, to)) continue;
        const key = try std.fmt.allocPrint(arena, "{s} -> {s}", .{ import.root, import.name });
        const location = try std.fmt.allocPrint(arena, "build.zig: module {s} imports `{s}` ({s})", .{ import.root, import.name, import.target });
        _ = try record(arena, &findings.wiring, key, location);
    }
    for (wiring.roots) |root| {
        const package = layers.owner(root) orelse continue;
        findings.owned_roots += 1;
        const dir = std.fs.path.dirnamePosix(root) orelse "";
        for (files) |file| {
            if (dir.len != 0 and !(std.mem.startsWith(u8, file.path, dir) and file.path.len > dir.len and file.path[dir.len] == '/')) continue;
            const other = layers.owner(file.path) orelse continue;
            if (layers.mayDepend(package, other)) continue;
            const location = try std.fmt.allocPrint(arena, "build.zig: module {s} can reach {s} ({s})", .{ root, file.path, layers.name(other) });
            _ = try record(arena, &findings.wide_roots, root, location);
            break;
        }
    }
    try findCycles(arena, layers, &findings);
    return findings;
}

fn matrix(comptime T: type, arena: std.mem.Allocator, size: usize, value: T) ![][]T {
    const rows = try arena.alloc([]T, size);
    for (rows) |*row| {
        row.* = try arena.alloc(T, size);
        @memset(row.*, value);
    }
    return rows;
}

fn findCycles(arena: std.mem.Allocator, layers: Layers, findings: *Findings) !void {
    const total = layers.count();
    const reach = try matrix(bool, arena, total, false);
    for (findings.depends, reach) |row, reach_row| @memcpy(reach_row, row);
    for (0..total) |via| {
        for (0..total) |from| {
            if (!reach[from][via]) continue;
            for (0..total) |to| {
                if (reach[via][to]) reach[from][to] = true;
            }
        }
    }
    const grouped = try arena.alloc(bool, total);
    @memset(grouped, false);
    for (0..total) |first| {
        if (grouped[first] or !reach[first][first]) continue;
        var members: std.ArrayList([]const u8) = .empty;
        for (first..total) |other| {
            if (other != first and !(reach[first][other] and reach[other][first])) continue;
            grouped[other] = true;
            try members.append(arena, layers.name(other));
        }
        const key = try std.mem.join(arena, ", ", members.items);
        _ = try record(arena, &findings.cycles, key, "layers");
    }
}

fn baselineKeys(arena: std.mem.Allocator, category: Category, baseline: Baseline) ![]const []const u8 {
    var keys: std.ArrayList([]const u8) = .empty;
    switch (category) {
        inline .deep, .wiring => |pair| for (@field(baseline, @tagName(pair))) |entry| {
            try keys.append(arena, try std.fmt.allocPrint(arena, "{s} -> {s}", .{ entry[0], entry[1] }));
        },
        .upward, .cycles => {},
        .wide_roots => try keys.appendSlice(arena, baseline.wide_roots),
    }
    return keys.items;
}

fn compare(arena: std.mem.Allocator, category: Category, current: Violations, listed: []const []const u8) !usize {
    var problems: usize = 0;
    var known: std.StringHashMapUnmanaged(void) = .empty;
    for (listed) |key| {
        if ((try known.getOrPut(arena, key)).found_existing) {
            problems += 1;
            std.debug.print("layer_baseline.zon: {s} entry `{s}` is listed twice\n", .{ @tagName(category), key });
        }
    }
    for (current.keys(), current.values()) |key, location| {
        if (known.contains(key)) continue;
        problems += 1;
        std.debug.print("{s}: new {s}: {s}\n", .{ location, category.describe(), key });
    }
    for (listed) |key| {
        if (current.contains(key)) continue;
        problems += 1;
        std.debug.print("layer_baseline.zon: stale {s} entry `{s}`; it is gone, so delete the entry\n", .{ @tagName(category), key });
    }
    return problems;
}

fn checkBudget(layers: Layers, findings: Findings) usize {
    const budget = layers.manifest.kernel_budget;
    var problems: usize = 0;
    if (findings.kernel_lines > budget.max_lines) {
        problems += 1;
        std.debug.print("layers.zon: package `{s}` has {d} lines, over its kernel_budget of {d}\n", .{ budget.package, findings.kernel_lines, budget.max_lines });
    }
    for (findings.depends[layers.kernel], 0..) |depends, target| {
        if (!depends) continue;
        if (indexOfPath(budget.max_dependencies, layers.name(target)) < budget.max_dependencies.len) continue;
        problems += 1;
        std.debug.print("layers.zon: package `{s}` now depends on `{s}`, outside its kernel_budget\n", .{ budget.package, layers.name(target) });
    }
    for (budget.max_dependencies) |dependency| {
        if (findings.depends[layers.kernel][layers.index(dependency).?]) continue;
        problems += 1;
        std.debug.print("layers.zon: package `{s}` no longer depends on `{s}`, so remove it from kernel_budget\n", .{ budget.package, dependency });
    }
    return problems;
}

fn checkRoots(layers: Layers, files: []const SourceFile) usize {
    var problems: usize = 0;
    for (layers.manifest.packages) |package| {
        const root = package.root orelse continue;
        for (files) |file| {
            if (std.mem.eql(u8, file.path, root)) break;
        } else {
            problems += 1;
            std.debug.print("layers.zon: root `{s}` of `{s}` does not exist\n", .{ root, package.name });
        }
    }
    return problems;
}

fn check(arena: std.mem.Allocator, layers: Layers, findings: Findings, baseline: Baseline) !usize {
    var problems: usize = 0;
    if (findings.owned_roots == 0) {
        problems += 1;
        std.debug.print("build.zig: the module wiring names no module rooted in a package\n", .{});
    }
    for (findings.unowned.keys()) |path| {
        problems += 1;
        std.debug.print("{s}: belongs to no package in layers.zon\n", .{path});
    }
    inline for (.{ Category.upward, Category.cycles }) |category| {
        problems += try compare(arena, category, @field(findings, @tagName(category)), &.{});
    }
    inline for (.{ Category.deep, Category.wiring, Category.wide_roots }) |category| {
        problems += try compare(arena, category, @field(findings, @tagName(category)), try baselineKeys(arena, category, baseline));
    }
    return problems + checkBudget(layers, findings);
}

fn report(writer: *std.Io.Writer, layers: Layers, findings: Findings) !void {
    try writer.print("layer:check progress (upward imports / deep imports)\n", .{});
    for (0..layers.count()) |from| {
        for (0..layers.count()) |to| {
            const upward = findings.upward_counts[from][to];
            const deep = findings.deep_counts[from][to];
            if (upward == 0 and deep == 0) continue;
            try writer.print("  {s} -> {s}: {d} / {d}\n", .{ layers.name(from), layers.name(to), upward, deep });
        }
    }
    try writer.print("  upward imports {d}, deep imports {d}, package cycles {d}, module wiring {d}, wide module roots {d}\n", .{
        findings.upward.count(),
        findings.deep.count(),
        findings.cycles.count(),
        findings.wiring.count(),
        findings.wide_roots.count(),
    });
    for (findings.cycles.keys()) |cycle| try writer.print("  cycle: {s}\n", .{cycle});
    try writer.print("  {s}: {d} of {d} lines\n", .{ layers.manifest.kernel_budget.package, findings.kernel_lines, layers.manifest.kernel_budget.max_lines });
}

fn writeBaseline(writer: *std.Io.Writer, findings: Findings) !void {
    try writer.writeAll(".{\n");
    inline for (.{ Category.deep, Category.wiring, Category.wide_roots }) |category| {
        const current: Violations = @field(findings, @tagName(category));
        const keys = current.keys();
        std.mem.sort([]const u8, keys, {}, lessThan);
        try writer.print("    .{s} = .{{\n", .{@tagName(category)});
        for (keys) |key| {
            if (category == .wide_roots) {
                try writer.print("        \"{s}\",\n", .{key});
                continue;
            }
            try writer.writeAll("        .{ ");
            var parts = std.mem.splitSequence(u8, key, " -> ");
            var first = true;
            while (parts.next()) |part| {
                if (!first) try writer.writeAll(", ");
                first = false;
                try writer.print("\"{s}\"", .{part});
            }
            try writer.writeAll(" },\n");
        }
        try writer.writeAll("    },\n");
    }
    try writer.writeAll("}\n");
}

fn lessThan(_: void, left: []const u8, right: []const u8) bool {
    return std.mem.lessThan(u8, left, right);
}

fn parseWiring(arena: std.mem.Allocator, text: []const u8) !Wiring {
    var roots: std.ArrayList([]const u8) = .empty;
    var imports: std.ArrayList(Import) = .empty;
    var lines = std.mem.tokenizeAny(u8, text, "\r\n");
    while (lines.next()) |line| {
        var fields = std.mem.splitScalar(u8, line, '\t');
        const kind = fields.next().?;
        if (std.mem.eql(u8, kind, "module")) {
            try roots.append(arena, fields.next() orelse return error.InvalidWiring);
        } else if (std.mem.eql(u8, kind, "import")) {
            try imports.append(arena, .{
                .root = fields.next() orelse return error.InvalidWiring,
                .name = fields.next() orelse return error.InvalidWiring,
                .target = fields.next() orelse return error.InvalidWiring,
            });
        } else return error.InvalidWiring;
    }
    return .{ .roots = roots.items, .imports = imports.items };
}

fn parseZon(comptime T: type, arena: std.mem.Allocator, path: []const u8, text: [:0]const u8) !T {
    var diagnostics: std.zon.parse.Diagnostics = .{};
    return std.zon.parse.fromSliceAlloc(T, arena, text, &diagnostics, .{}) catch |err| {
        if (err == error.ParseZon) std.debug.print("{s}: {f}\n", .{ path, diagnostics });
        return err;
    };
}

fn collect(arena: std.mem.Allocator, io: std.Io, root: std.Io.Dir, prefix: []const u8, files: *std.ArrayList(SourceFile)) !void {
    var dir = root.openDir(io, prefix, .{ .iterate = true, .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer dir.close(io);
    var iterator = dir.iterate();
    while (try iterator.next(io)) |entry| {
        const path = try std.fmt.allocPrint(arena, "{s}/{s}", .{ prefix, entry.name });
        switch (entry.kind) {
            .directory => try collect(arena, io, root, path, files),
            .file => if (std.mem.endsWith(u8, entry.name, ".zig")) try files.append(arena, .{
                .path = path,
                .source = try root.readFileAllocOptions(io, path, arena, .limited(16 * 1024 * 1024), .of(u8), 0),
            }),
            else => {},
        }
    }
}

fn readTree(arena: std.mem.Allocator, io: std.Io, root: std.Io.Dir) ![]const SourceFile {
    var files: std.ArrayList(SourceFile) = .empty;
    try collect(arena, io, root, "src", &files);
    try collect(arena, io, root, "apps", &files);
    try collect(arena, io, root, "packages", &files);
    try collect(arena, io, root, "tests", &files);
    std.mem.sort(SourceFile, files.items, {}, struct {
        fn lessThan(_: void, left: SourceFile, right: SourceFile) bool {
            return std.mem.lessThan(u8, left.path, right.path);
        }
    }.lessThan);
    return files.items;
}

fn readZ(arena: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, path: []const u8) ![:0]const u8 {
    return dir.readFileAllocOptions(io, path, arena, .limited(16 * 1024 * 1024), .of(u8), 0);
}

const Base = struct {
    manifest: Manifest,
    baseline: Baseline,
    ref: ?[]const u8 = null,
    files: []const [2][]const u8 = &.{},
    moves: []const [2][]const u8 = &.{},

    fn source(base: Base, arena: std.mem.Allocator, io: std.Io, path: []const u8) !?[:0]const u8 {
        if (base.ref) |ref| {
            const contents = try git(arena, io, &.{ "git", "show", try std.fmt.allocPrint(arena, "{s}:{s}", .{ ref, path }) }) orelse return null;
            return try arena.dupeZ(u8, contents);
        }
        for (base.files) |file| {
            if (std.mem.eql(u8, file[0], path)) return try arena.dupeZ(u8, file[1]);
        }
        return null;
    }

    fn cliSources(base: Base, arena: std.mem.Allocator, io: std.Io) ![]const [2][]const u8 {
        var sources: std.ArrayList([2][]const u8) = .empty;
        if (base.ref) |ref| {
            const listing = try git(arena, io, &.{ "git", "ls-tree", "-r", "--name-only", ref, "--", cli_source_root }) orelse return error.InvalidBase;
            var paths = std.mem.tokenizeScalar(u8, listing, '\n');
            while (paths.next()) |path| {
                if (!isCliSource(path)) continue;
                try sources.append(arena, .{ path, try base.source(arena, io, path) orelse return error.InvalidBase });
            }
        } else {
            for (base.files) |file| {
                if (isCliSource(file[0])) try sources.append(arena, file);
            }
        }
        return sources.items;
    }
};

const cli_source_root = "apps/cli/src";
const cli_kernel_modules = [_][]const u8{ "metacodes-internal", "metacodes-runner" };
const cli_internal_growth_label = "cli-internal-growth";

const CliInternalGrowth = enum { refused, allowed };
const Widening = enum { refused, allowed };

const CliInternalComparison = struct {
    base_uses: [cli_kernel_modules.len]usize,
    problems: usize,
};

fn isCliSource(path: []const u8) bool {
    return std.mem.startsWith(u8, path, cli_source_root ++ "/") and std.mem.endsWith(u8, path, ".zig");
}

fn moduleUses(source: []const u8, module: []const u8) usize {
    return std.mem.count(u8, source, module);
}

fn cliModuleUses(files: []const SourceFile, module: []const u8) usize {
    var uses: usize = 0;
    for (files) |file| {
        if (isCliSource(file.path)) uses += moduleUses(file.source, module);
    }
    return uses;
}

fn compareCliInternal(
    arena: std.mem.Allocator,
    io: std.Io,
    base: Base,
    files: []const SourceFile,
    allowance: CliInternalGrowth,
) !CliInternalComparison {
    const base_sources = try base.cliSources(arena, io);
    var base_by_path: std.StringHashMapUnmanaged([]const u8) = .empty;
    for (base_sources) |file| try base_by_path.put(arena, file[0], file[1]);
    var comparison: CliInternalComparison = .{ .base_uses = @splat(0), .problems = 0 };
    for (cli_kernel_modules, &comparison.base_uses) |module, *base_uses| {
        for (base_sources) |file| base_uses.* += moduleUses(file[1], module);
        const uses = cliModuleUses(files, module);
        if (uses <= base_uses.*) continue;
        std.debug.print("{s}: uses of {s} grow from {d} to {d}; the added uses:\n", .{ cli_source_root, module, base_uses.*, uses });
        for (files) |file| {
            if (!isCliSource(file.path) or moduleUses(file.source, module) == 0) continue;
            try printAddedUses(arena, module, file.path, file.source, base_by_path.get(file.path) orelse "");
        }
        switch (allowance) {
            .allowed => std.debug.print("{s}: allowed by the PR's `{s}` label\n", .{ cli_source_root, cli_internal_growth_label }),
            .refused => {
                std.debug.print("{s}: uses of {s} only go down; an urgent fix that needs one more carries the `{s}` label (doc/CI_DESIGN.md)\n", .{ cli_source_root, module, cli_internal_growth_label });
                comparison.problems += 1;
            },
        }
    }
    return comparison;
}

fn printAddedUses(arena: std.mem.Allocator, module: []const u8, path: []const u8, source: []const u8, base_source: []const u8) !void {
    var base_lines: std.StringHashMapUnmanaged(usize) = .empty;
    var before = std.mem.splitScalar(u8, base_source, '\n');
    while (before.next()) |line| {
        if (moduleUses(line, module) == 0) continue;
        const entry = try base_lines.getOrPutValue(arena, std.mem.trim(u8, line, " \t\r"), 0);
        entry.value_ptr.* += 1;
    }
    var lines = std.mem.splitScalar(u8, source, '\n');
    var number: usize = 0;
    while (lines.next()) |line| {
        number += 1;
        if (moduleUses(line, module) == 0) continue;
        const text = std.mem.trim(u8, line, " \t\r");
        if (base_lines.getPtr(text)) |left| {
            if (left.* > 0) {
                left.* -= 1;
                continue;
            }
        }
        std.debug.print("  {s}:{d}: {s}\n", .{ path, number, text });
    }
}

fn cliUsesLine(arena: std.mem.Allocator, files: []const SourceFile, comparison: ?CliInternalComparison, base_ref: ?[]const u8) ![]const u8 {
    var parts: std.ArrayList(u8) = .empty;
    for (cli_kernel_modules, 0..) |module, index| {
        if (index > 0) try parts.appendSlice(arena, "; ");
        const uses = cliModuleUses(files, module);
        try parts.appendSlice(arena, if (comparison) |c|
            try std.fmt.allocPrint(arena, "{s} uses {s} {d} times, {d} at base `{s}`", .{ cli_source_root, module, uses, c.base_uses[index], base_ref.? })
        else
            try std.fmt.allocPrint(arena, "{s} uses {s} {d} times", .{ cli_source_root, module, uses }));
    }
    return parts.items;
}

fn appendSummary(io: std.Io, path: []const u8, text: []const u8) !void {
    const file = try std.Io.Dir.cwd().createFile(io, path, .{ .truncate = false });
    defer file.close(io);
    try file.writePositionalAll(io, text, try file.length(io));
}

fn growth(
    arena: std.mem.Allocator,
    io: std.Io,
    base: Base,
    layers: Layers,
    files: []const SourceFile,
    findings: Findings,
    baseline: Baseline,
    widening: Widening,
) !usize {
    var problems: usize = 0;
    const manifest = layers.manifest;
    const base_layers = try resolveLayers(arena, base.manifest);
    var base_deep: std.StringHashMapUnmanaged(void) = .empty;
    for (try baselineKeys(arena, .deep, base.baseline)) |key| try base_deep.put(arena, key, {});
    for (baseline.deep) |entry| {
        const key = try std.fmt.allocPrint(arena, "{s} -> {s}", .{ entry[0], entry[1] });
        if (base_deep.contains(key)) continue;
        if (try exposedBySplit(arena, io, base, base_layers, entry)) continue;
        if (try carriedByMove(arena, io, base, base_layers, base_deep, entry)) continue;
        if (try reroutedThroughEntry(arena, base, findings, base_deep, entry)) continue;
        problems += 1;
        std.debug.print("layer_baseline.zon: deep entry `{s}` is not in the base's baseline, which only shrinks\n", .{key});
    }
    inline for (.{ Category.wiring, Category.wide_roots }) |category| {
        var before: std.StringHashMapUnmanaged(void) = .empty;
        for (try baselineKeys(arena, category, base.baseline)) |key| try before.put(arena, key, {});
        for (try baselineKeys(arena, category, baseline)) |key| {
            if (before.contains(key)) continue;
            if (category == .wide_roots and sharesWideRoot(layers, base.baseline.wide_roots, key)) continue;
            problems += 1;
            std.debug.print("layer_baseline.zon: {s} entry `{s}` is not in the base's baseline, which only shrinks\n", .{ @tagName(category), key });
        }
    }
    const budget = manifest.kernel_budget;
    const base_budget = base.manifest.kernel_budget;
    if (budget.max_lines > base_budget.max_lines) problems += checkRaise(budget, base_budget, findings.kernel_lines);
    for (budget.max_dependencies) |dependency| {
        if (indexOfPath(base_budget.max_dependencies, dependency) < base_budget.max_dependencies.len) continue;
        problems += 1;
        std.debug.print("layers.zon: kernel_budget gains `{s}`; it only shrinks\n", .{dependency});
    }
    for (manifest.packages) |package| {
        const before = base_layers.index(package.name) orelse continue;
        for (package.allowed_dependencies) |dependency| {
            const allowed_before = base.manifest.packages[before].allowed_dependencies;
            if (indexOfPath(allowed_before, dependency) < allowed_before.len) continue;
            if (base_layers.index(dependency) == null and try reachesNoFurther(arena, io, base, layers, base_layers, files, dependency, before)) continue;
            switch (widening) {
                .allowed => std.debug.print("layers.zon: `{s}` newly allows `{s}`, allowed by the PR's `layer-widening` label\n", .{ package.name, dependency }),
                .refused => {
                    problems += 1;
                    std.debug.print("layers.zon: `{s}` newly allows `{s}`; allowed_dependencies do not widen, except in a layering PR of its own labelled `layer-widening` (doc/CI_DESIGN.md)\n", .{ package.name, dependency });
                },
            }
        }
    }
    return problems;
}

fn checkRaise(budget: KernelBudget, base_budget: KernelBudget, kernel_lines: usize) usize {
    if (budget.raise_reason.len == 0 or std.mem.eql(u8, budget.raise_reason, base_budget.raise_reason)) {
        std.debug.print("layers.zon: kernel_budget.max_lines rises from {d} to {d} without a new raise_reason; it only goes down\n", .{ base_budget.max_lines, budget.max_lines });
        return 1;
    }
    if (kernel_lines > base_budget.max_lines) {
        std.debug.print("layers.zon: kernel_budget.max_lines rises from {d} to {d} while the kernel grows to {d} lines; raise it in a change of its own first\n", .{ base_budget.max_lines, budget.max_lines, kernel_lines });
        return 1;
    }
    return 0;
}

fn carriedByMove(
    arena: std.mem.Allocator,
    io: std.Io,
    base: Base,
    base_layers: Layers,
    before: std.StringHashMapUnmanaged(void),
    entry: [2][]const u8,
) !bool {
    const was = [2][]const u8{ pathInBase(base, entry[0]), pathInBase(base, entry[1]) };
    if (std.mem.eql(u8, was[0], entry[0]) and std.mem.eql(u8, was[1], entry[1])) return false;
    if (before.contains(try std.fmt.allocPrint(arena, "{s} -> {s}", .{ was[0], was[1] }))) return true;
    return try exposedBySplit(arena, io, base, base_layers, was);
}

fn reroutedThroughEntry(
    arena: std.mem.Allocator,
    base: Base,
    findings: Findings,
    before: std.StringHashMapUnmanaged(void),
    entry: [2][]const u8,
) !bool {
    for (findings.named.items) |named| {
        if (!std.mem.eql(u8, named[1], entry[0])) continue;
        const direct = try std.fmt.allocPrint(arena, "{s} -> {s}", .{ named[0], entry[1] });
        if (findings.deep.contains(direct) or findings.upward.contains(direct)) continue;
        const key = try std.fmt.allocPrint(arena, "{s} -> {s}", .{ pathInBase(base, named[0]), pathInBase(base, entry[1]) });
        if (before.contains(key)) return true;
    }
    return false;
}

fn sharesWideRoot(layers: Layers, base_roots: []const []const u8, root: []const u8) bool {
    const package = layers.owner(root) orelse return false;
    const dir = std.fs.path.dirnamePosix(root) orelse "";
    for (base_roots) |other| {
        if (layers.owner(other) != package) continue;
        if (std.mem.eql(u8, std.fs.path.dirnamePosix(other) orelse "", dir)) return true;
    }
    return false;
}

fn pathInBase(base: Base, path: []const u8) []const u8 {
    for (base.moves) |move| {
        if (std.mem.eql(u8, move[1], path)) return move[0];
    }
    return path;
}

fn exposedBySplit(arena: std.mem.Allocator, io: std.Io, base: Base, base_layers: Layers, entry: [2][]const u8) !bool {
    const owner = base_layers.owner(entry[0]) orelse return false;
    if (base_layers.owner(entry[1]) != owner) return false;
    const source = try base.source(arena, io, entry[0]) orelse return false;
    for (try importsOf(arena, source)) |import| {
        const target = try resolve(arena, entry[0], import.literal) orelse continue;
        if (std.mem.eql(u8, target, entry[1])) return true;
    }
    return false;
}

fn reachesNoFurther(
    arena: std.mem.Allocator,
    io: std.Io,
    base: Base,
    layers: Layers,
    base_layers: Layers,
    files: []const SourceFile,
    new_package: []const u8,
    before: usize,
) !bool {
    const added = layers.index(new_package).?;
    for (layers.manifest.packages[added].allowed_dependencies) |dependency| {
        const target = base_layers.index(dependency) orelse return false;
        if (!base_layers.mayDepend(before, target)) return false;
    }
    for (files) |file| {
        if (layers.owner(file.path) != added) continue;
        if (layers.isRoot(added, file.path) and try base.source(arena, io, file.path) == null) {
            if (!try isPureInternalRoot(arena, layers, added, file)) return false;
            continue;
        }
        const was = pathInBase(base, file.path);
        const owner_before = base_layers.owner(was) orelse return false;
        if (!base_layers.mayDepend(before, owner_before)) return false;
        if (try base.source(arena, io, was) == null) return false;
    }
    return true;
}

fn isPureInternalRoot(arena: std.mem.Allocator, layers: Layers, package: usize, file: SourceFile) !bool {
    for (try importsOf(arena, file.source)) |import| {
        if (std.mem.eql(u8, import.literal, "std")) continue;
        const target = try resolve(arena, file.path, import.literal) orelse return false;
        if (layers.owner(target) != package) return false;
    }
    return true;
}

fn parseBase(arena: std.mem.Allocator, layers_text: [:0]const u8, baseline_text: [:0]const u8) !Base {
    const HistoricalBaseline = struct {
        upward: []const [2][]const u8 = &.{},
        cycles: []const []const []const u8 = &.{},
        deep: []const [2][]const u8 = &.{},
        wiring: []const [2][]const u8 = &.{},
        wide_roots: []const []const u8 = &.{},
    };
    const baseline = try parseZon(HistoricalBaseline, arena, "base layer_baseline.zon", baseline_text);
    return .{
        .manifest = try parseZon(Manifest, arena, "base layers.zon", layers_text),
        .baseline = .{ .deep = baseline.deep, .wiring = baseline.wiring, .wide_roots = baseline.wide_roots },
    };
}

fn git(arena: std.mem.Allocator, io: std.Io, argv: []const []const u8) !?[]const u8 {
    const result = try std.process.run(arena, io, .{
        .argv = argv,
        .stdout_limit = .limited(64 * 1024 * 1024),
        .stderr_limit = .limited(1024 * 1024),
    });
    return switch (result.term) {
        .exited => |code| if (code == 0) result.stdout else null,
        else => null,
    };
}

fn readBase(arena: std.mem.Allocator, io: std.Io, ref: []const u8) !?Base {
    const commit = try std.fmt.allocPrint(arena, "{s}^{{commit}}", .{ref});
    if (try git(arena, io, &.{ "git", "rev-parse", "--verify", "--quiet", commit }) == null) {
        std.debug.print("layer:check: base `{s}` is not a commit\n", .{ref});
        return error.InvalidBase;
    }
    var texts: [2][:0]const u8 = undefined;
    for ([_][]const u8{ "layers.zon", "layer_baseline.zon" }, &texts) |path, *text| {
        const object = try std.fmt.allocPrint(arena, "{s}:{s}", .{ ref, path });
        if (try git(arena, io, &.{ "git", "cat-file", "-e", object }) == null) {
            std.debug.print("layer:check: base `{s}` has no {s}, so there is nothing to compare against\n", .{ ref, path });
            return null;
        }
        const contents = try git(arena, io, &.{ "git", "show", object }) orelse return error.InvalidBase;
        text.* = try arena.dupeZ(u8, contents);
    }
    var base = try parseBase(arena, texts[0], texts[1]);
    base.ref = ref;
    base.moves = try movesSince(arena, io, ref);
    return base;
}

/// The commit where HEAD branched off `ref`, or null when there is no `ref`
/// to ask about (offline, a shallow clone, a fork without the upstream).
fn mergeBase(arena: std.mem.Allocator, io: std.Io, ref: []const u8) !?[]const u8 {
    const output = (git(arena, io, &.{ "git", "merge-base", "HEAD", ref }) catch null) orelse return null;
    const commit = std.mem.trim(u8, output, " \t\r\n");
    return if (commit.len == 0) null else commit;
}

fn movesSince(arena: std.mem.Allocator, io: std.Io, ref: []const u8) ![]const [2][]const u8 {
    const listing = try git(arena, io, &.{ "git", "diff", "--name-status", "-M", "--diff-filter=R", ref, "--", "src", "apps", "packages", "tests" }) orelse return error.InvalidBase;
    var moves: std.ArrayList([2][]const u8) = .empty;
    var lines = std.mem.tokenizeScalar(u8, listing, '\n');
    while (lines.next()) |line| {
        var fields = std.mem.splitScalar(u8, line, '\t');
        _ = fields.next();
        const from = fields.next() orelse return error.InvalidBase;
        const to = fields.next() orelse return error.InvalidBase;
        try moves.append(arena, .{ from, to });
    }
    return moves.items;
}

const Outcome = struct {
    layers: Layers,
    files: []const SourceFile,
    findings: Findings,
    problems: usize,
};

fn run(arena: std.mem.Allocator, io: std.Io, root: std.Io.Dir, wiring_text: []const u8, base: ?Base, widening: Widening) !Outcome {
    const manifest = try parseZon(Manifest, arena, "layers.zon", try readZ(arena, io, root, "layers.zon"));
    const baseline = try parseZon(Baseline, arena, "layer_baseline.zon", try readZ(arena, io, root, "layer_baseline.zon"));
    const layers = try resolveLayers(arena, manifest);
    const files = try readTree(arena, io, root);
    const findings = try analyze(arena, layers, files, try parseWiring(arena, wiring_text));
    var problems = try check(arena, layers, findings, baseline) + checkRoots(layers, files);
    if (base) |before| problems += try growth(arena, io, before, layers, files, findings, baseline, widening);
    return .{ .layers = layers, .files = files, .findings = findings, .problems = problems };
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    var args = std.process.Args.iterateAllocator(init.minimal.args, arena) catch
        return error.InvalidArguments;
    defer args.deinit();
    _ = args.next();
    const root_path = args.next() orelse return error.InvalidArguments;
    const wiring_path = args.next() orelse return error.InvalidArguments;
    var print_baseline = false;
    var base_ref: ?[]const u8 = null;
    var default_base: ?[]const u8 = null;
    var summary_path: ?[]const u8 = null;
    var allowance: CliInternalGrowth = .refused;
    var widening: Widening = .refused;
    while (args.next()) |flag| {
        if (std.mem.eql(u8, flag, "--print-baseline")) {
            print_baseline = true;
        } else if (std.mem.eql(u8, flag, "--base")) {
            base_ref = args.next() orelse return error.InvalidArguments;
        } else if (std.mem.eql(u8, flag, "--default-base")) {
            default_base = args.next() orelse return error.InvalidArguments;
        } else if (std.mem.eql(u8, flag, "--summary")) {
            summary_path = args.next() orelse return error.InvalidArguments;
        } else if (std.mem.eql(u8, flag, "--allow-cli-internal-growth")) {
            allowance = .allowed;
        } else if (std.mem.eql(u8, flag, "--allow-widening")) {
            widening = .allowed;
        } else return error.InvalidArguments;
    }

    // A local run with no -Dlayer-base compares against where the branch left
    // `ref`, as CI compares a PR against its base, so the shrinking checks
    // fail before the push rather than in CI.
    if (base_ref == null and default_base != null) {
        const ref = default_base.?;
        base_ref = try mergeBase(arena, init.io, ref);
        if (base_ref) |commit| {
            std.debug.print("layer:check: comparing against {s}, where HEAD left {s} (-Dlayer-base=<ref> picks another base)\n", .{ commit[0..@min(commit.len, 12)], ref });
        } else {
            std.debug.print("layer:check: no {s} to compare against, so the shrinking checks are skipped; fetch it or pass -Dlayer-base=<ref>\n", .{ref});
        }
    }

    var root = try std.Io.Dir.cwd().openDir(init.io, root_path, .{});
    defer root.close(init.io);
    const wiring_text = try std.Io.Dir.cwd().readFileAlloc(init.io, wiring_path, arena, .limited(16 * 1024 * 1024));
    const base = if (base_ref) |ref| try readBase(arena, init.io, ref) else null;
    const outcome = try run(arena, init.io, root, wiring_text, base, widening);
    const cli_comparison: ?CliInternalComparison = if (base) |before| try compareCliInternal(arena, init.io, before, outcome.files, allowance) else null;
    const cli_problems = if (cli_comparison) |comparison| comparison.problems else 0;
    const cli_line = try cliUsesLine(arena, outcome.files, cli_comparison, base_ref);
    if (summary_path) |path| try appendSummary(init.io, path, try std.fmt.allocPrint(arena, "### layer:check\n\n{s}\n\n", .{cli_line}));

    var buffer: [4096]u8 = undefined;
    var stdout_writer: std.Io.File.Writer = .init(.stdout(), init.io, &buffer);
    const stdout = &stdout_writer.interface;
    if (print_baseline) {
        try writeBaseline(stdout, outcome.findings);
    } else {
        try report(stdout, outcome.layers, outcome.findings);
        try stdout.print("  {s}\n", .{cli_line});
    }
    try stdout.flush();
    if (!print_baseline and outcome.problems + cli_problems != 0) return error.LayerViolation;
}

const test_layers =
    \\.{
    \\    .packages = .{
    \\        .{ .name = "base", .paths = .{ "src/util/", "src/types.zig", "src/util_root.zig" }, .allowed_dependencies = .{} },
    \\        .{ .name = "kernel", .paths = .{"src/core/agent_loop.zig"}, .allowed_dependencies = .{"base"} },
    \\        .{ .name = "coding", .paths = .{ "src/core/", "src/tools/" }, .allowed_dependencies = .{ "base", "kernel" } },
    \\        .{ .name = "cli", .paths = .{ "src/repl/", "src/main.zig" }, .allowed_dependencies = .{ "base", "kernel", "coding" } },
    \\        .{ .name = "tests", .paths = .{"tests/"}, .allowed_dependencies = .{ "base", "kernel", "coding", "cli" } },
    \\    },
    \\    .kernel_budget = .{ .package = "kernel", .max_lines = 3, .max_dependencies = .{"base"} },
    \\}
    \\
;

const test_baseline =
    \\.{
    \\    .deep = .{
    \\        .{ "src/core/agent_loop.zig", "src/util/fs.zig" },
    \\        .{ "src/core/compact.zig", "src/core/agent_loop.zig" },
    \\        .{ "src/main.zig", "src/core/agent_loop.zig" },
    \\        .{ "src/main.zig", "src/tools/bash.zig" },
    \\        .{ "src/tools/bash.zig", "src/core/agent_loop.zig" },
    \\        .{ "src/tools/bash.zig", "src/util/fs.zig" },
    \\    },
    \\    .wiring = .{},
    \\    .wide_roots = .{},
    \\}
    \\
;

const test_wiring = "module\tsrc/main.zig\nmodule\tsrc/util/platform.zig\nimport\tsrc/main.zig\tplatform\tsrc/util/platform.zig\n";

const clean_tree = [_][2][]const u8{
    .{ "src/util/fs.zig", "const std = @import(\"std\");\n" },
    .{ "src/util/platform.zig", "" },
    .{ "src/core/agent_loop.zig", "const fs = @import(\"../util/fs.zig\");\n\n" },
    .{ "src/tools/bash.zig", "const loop = @import(\"../core/agent_loop.zig\");\nconst fs = @import(\"../util/fs.zig\");\n" },
    .{ "src/core/compact.zig", "const loop = @import(\"agent_loop.zig\");\n" },
    .{ "src/main.zig", "const loop = @import(\"core/agent_loop.zig\");\nconst bash = @import(\"tools/bash.zig\");\n" },
    .{ "src/repl/view.zig", "const main = @import(\"../main.zig\");\n" },
};

const TestBase = struct {
    layers: [:0]const u8,
    baseline: [:0]const u8,
    files: []const [2][]const u8 = &clean_tree,
    moves: []const [2][]const u8 = &.{},
};

fn checkTree(files: []const [2][]const u8, layers_text: []const u8, baseline_text: []const u8, wiring: []const u8) !usize {
    return checkTreeAgainst(files, layers_text, baseline_text, wiring, null);
}

fn checkTreeAgainst(
    files: []const [2][]const u8,
    layers_text: []const u8,
    baseline_text: []const u8,
    wiring: []const u8,
    test_base: ?TestBase,
) !usize {
    return checkTreeWidening(files, layers_text, baseline_text, wiring, test_base, .refused);
}

fn checkTreeWidening(
    files: []const [2][]const u8,
    layers_text: []const u8,
    baseline_text: []const u8,
    wiring: []const u8,
    test_base: ?TestBase,
    widening: Widening,
) !usize {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "layers.zon", .data = layers_text });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "layer_baseline.zon", .data = baseline_text });
    for (files) |file| {
        if (std.fs.path.dirnamePosix(file[0])) |dir| try tmp.dir.createDirPath(std.testing.io, dir);
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = file[0], .data = file[1] });
    }
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var base: ?Base = null;
    if (test_base) |given| {
        base = try parseBase(arena.allocator(), given.layers, given.baseline);
        base.?.files = given.files;
        base.?.moves = given.moves;
    }
    const outcome = try run(arena.allocator(), std.testing.io, tmp.dir, wiring, base, widening);
    return outcome.problems;
}

fn withFile(comptime path: []const u8, comptime source: []const u8) [clean_tree.len + 1][2][]const u8 {
    return clean_tree ++ [_][2][]const u8{.{ path, source }};
}

test "the baseline describes the clean tree exactly" {
    try std.testing.expectEqual(@as(usize, 0), try checkTree(&clean_tree, test_layers, test_baseline, test_wiring));
}

test "historical upward and cycles fields are accepted only in the base" {
    const historical = comptime replaced(test_baseline, ".{", ".{ .upward = .{ .{ \"src/util/log.zig\", \"src/main.zig\" } }, .cycles = .{ .{ \"base\", \"cli\" } },");
    const base = TestBase{ .layers = test_layers, .baseline = historical };
    try std.testing.expectEqual(@as(usize, 0), try checkTreeAgainst(&clean_tree, test_layers, test_baseline, test_wiring, base));
    const empty_historical = comptime replaced(test_baseline, ".{", ".{ .upward = .{}, .cycles = .{},");
    try std.testing.expectEqual(@as(usize, 0), try checkTreeAgainst(&clean_tree, test_layers, test_baseline, test_wiring, .{ .layers = test_layers, .baseline = empty_historical }));
    inline for (.{ ".upward", ".cycles" }) |field| {
        const forbidden = comptime replaced(test_baseline, ".{", ".{ " ++ field ++ " = .{},");
        try std.testing.expectError(error.ParseZon, checkTree(&clean_tree, test_layers, forbidden, test_wiring));
    }
}

test "reassigning a file in place cannot excuse an upward import" {
    const lowered = comptime replaced(test_layers, "\"src/util_root.zig\" },", "\"src/util_root.zig\", \"src/repl/view.zig\" },");
    const base = TestBase{ .layers = test_layers, .baseline = test_baseline };
    try std.testing.expectEqual(@as(usize, 2), try checkTree(&clean_tree, lowered, test_baseline, test_wiring));
    try std.testing.expectEqual(@as(usize, 2), try checkTreeAgainst(&clean_tree, lowered, test_baseline, test_wiring, base));
    const forbidden = comptime replaced(test_baseline, ".{", ".{ .upward = .{ .{ \"src/repl/view.zig\", \"src/main.zig\" } },");
    try std.testing.expectError(error.ParseZon, checkTree(&clean_tree, lowered, forbidden, test_wiring));
    try std.testing.expectError(error.ParseZon, checkTreeAgainst(&clean_tree, lowered, forbidden, test_wiring, base));
    const historical = comptime replaced(forbidden, ".{", ".{ .cycles = .{ .{ \"base\", \"kernel\", \"coding\", \"cli\" } },");
    try std.testing.expectEqual(@as(usize, 2), try checkTreeAgainst(&clean_tree, lowered, test_baseline, test_wiring, .{ .layers = test_layers, .baseline = historical }));
}

test "baseline output excludes upward imports and cycles" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const layers = try resolveLayers(allocator, try parseZon(Manifest, allocator, "layers.zon", test_layers));
    const tree = withFile("src/util/log.zig", "const view = @import(\"../repl/view.zig\");\n");
    var files: std.ArrayList(SourceFile) = .empty;
    for (tree) |file| try files.append(allocator, .{ .path = file[0], .source = try allocator.dupeZ(u8, file[1]) });
    const findings = try analyze(allocator, layers, files.items, try parseWiring(allocator, test_wiring));
    try std.testing.expectEqual(@as(usize, 1), findings.upward.count());
    try std.testing.expectEqual(@as(usize, 1), findings.cycles.count());
    var output: std.Io.Writer.Allocating = .init(allocator);
    try writeBaseline(&output.writer, findings);
    const baseline = try parseZon(Baseline, allocator, "layer_baseline.zon", try allocator.dupeZ(u8, output.written()));
    try std.testing.expectEqual(@as(usize, 6), baseline.deep.len);
    try std.testing.expect(std.mem.indexOf(u8, output.written(), ".upward") == null);
    try std.testing.expect(std.mem.indexOf(u8, output.written(), ".cycles") == null);
}

test "a new upward import fails" {
    const tree = withFile("src/util/log.zig", "const view = @import(\"../repl/view.zig\");\n");
    try std.testing.expectEqual(@as(usize, 2), try checkTree(&tree, test_layers, test_baseline, test_wiring));
}

test "imports in comments and strings are not edges, imports in tests are" {
    const prose = withFile("src/util/log.zig",
        \\// const view = @import("../repl/view.zig");
        \\const text = "@import(\"../repl/view.zig\")";
        \\const sample =
        \\    \\@import("../repl/view.zig")
        \\;
        \\
    );
    try std.testing.expectEqual(@as(usize, 0), try checkTree(&prose, test_layers, test_baseline, test_wiring));
    const split = withFile("src/util/log.zig",
        \\const view = @import // UI dependency
        \\    ("../repl/view.zig");
        \\const spaced = @import ( "../repl/view.zig" );
        \\const other = @importer("../repl/view.zig");
        \\
    );
    try std.testing.expectEqual(@as(usize, 2), try checkTree(&split, test_layers, test_baseline, test_wiring));
    const in_test = withFile("src/util/log.zig",
        \\test "view" {
        \\    _ = @import("../tools/bash.zig");
        \\}
        \\
    );
    try std.testing.expectEqual(@as(usize, 2), try checkTree(&in_test, test_layers, test_baseline, test_wiring));
}

test "a new package cycle fails" {
    const tree = withFile("src/util/log.zig", "const compact = @import(\"../core/compact.zig\");\n");
    try std.testing.expectEqual(@as(usize, 2), try checkTree(&tree, test_layers, test_baseline, test_wiring));
}

test "a file outside every package fails" {
    const tree = withFile("src/web/server.zig", "const std = @import(\"std\");\n");
    try std.testing.expectEqual(@as(usize, 1), try checkTree(&tree, test_layers, test_baseline, test_wiring));
}

test "a module import outside allowed_dependencies fails" {
    const wiring = test_wiring ++ "module\tsrc/util/fs.zig\nimport\tsrc/util/fs.zig\tapp\tsrc/main.zig\n";
    try std.testing.expectEqual(@as(usize, 2), try checkTree(&clean_tree, test_layers, test_baseline, wiring));
}

test "a module rooted above packages it may not reach fails" {
    const wiring = test_wiring ++ "module\tsrc/util_root.zig\n";
    const tree = withFile("src/util_root.zig", "");
    try std.testing.expectEqual(@as(usize, 1), try checkTree(&tree, test_layers, test_baseline, wiring));
}

test "wiring that names no module root in a package fails" {
    try std.testing.expectEqual(@as(usize, 1), try checkTree(&clean_tree, test_layers, test_baseline, "import\tsrc\\main.zig\tplatform\tsrc\\util\\platform.zig\n"));
}

test "a removed violation must be removed from the baseline" {
    var tree = clean_tree;
    tree[3][1] = "const loop = @import(\"../core/agent_loop.zig\");\n";
    try std.testing.expectEqual(@as(usize, 1), try checkTree(&tree, test_layers, test_baseline, test_wiring));
}

test "the kernel may not grow past its budget" {
    var tree = clean_tree;
    tree[2][1] = "const fs = @import(\"../util/fs.zig\");\n\n\n\n";
    try std.testing.expectEqual(@as(usize, 1), try checkTree(&tree, test_layers, test_baseline, test_wiring));
}

test "the manifest only allows dependencies on earlier packages" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const manifest: Manifest = .{
        .packages = &.{
            .{ .name = "base", .paths = &.{"src/util/"}, .allowed_dependencies = &.{"cli"} },
            .{ .name = "cli", .paths = &.{"src/util/"}, .allowed_dependencies = &.{"base"} },
        },
        .kernel_budget = .{ .package = "base", .max_lines = 0, .max_dependencies = &.{} },
    };
    try std.testing.expectError(error.InvalidManifest, resolveLayers(arena.allocator(), manifest));
}

test "paths resolve the way the compiler reads them" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualStrings("src/util/model.zig", (try resolve(arena.allocator(), "src/provider/profiles/metask.zig", "../../util/model.zig")).?);
    try std.testing.expectEqualStrings("src/core/agent_loop.zig", (try resolve(arena.allocator(), "src/core/compact.zig", "./agent_loop.zig")).?);
    try std.testing.expect((try resolve(arena.allocator(), "src/provider/ids.zig", "platform")) == null);
}

test "a named import counts from the file that writes it, not the module root" {
    var tree = withFile("src/util/log.zig", "const code = @import(\"code\");\n");
    tree[5][1] = "const loop = @import(\"core/agent_loop.zig\");\nconst bash = @import(\"tools/bash.zig\");\nconst log = @import(\"util/log.zig\");\n";
    const wiring = test_wiring ++ "import\tsrc/main.zig\tcode\tsrc/tools/bash.zig\n";
    try std.testing.expectEqual(@as(usize, 0), try checkTree(&clean_tree, test_layers, test_baseline, wiring));
    try std.testing.expectEqual(@as(usize, 3), try checkTree(&tree, test_layers, test_baseline, wiring));
}

test "a deep import is one file edge, so a second file reaching the same target is new" {
    const tree = withFile("src/tools/grep.zig", "const fs = @import(\"../util/fs.zig\");\n");
    try std.testing.expectEqual(@as(usize, 1), try checkTree(&tree, test_layers, test_baseline, test_wiring));
}

test "the baseline may not grow against the base, even when it matches the tree" {
    const base = TestBase{ .layers = test_layers, .baseline = test_baseline };
    try std.testing.expectEqual(@as(usize, 0), try checkTreeAgainst(&clean_tree, test_layers, test_baseline, test_wiring, base));
    const tree = withFile("src/tools/grep.zig", "const fs = @import(\"../util/fs.zig\");\n");
    const grown = comptime replaced(test_baseline, ".deep = .{", ".deep = .{ .{ \"src/tools/grep.zig\", \"src/util/fs.zig\" },");
    try std.testing.expectEqual(@as(usize, 0), try checkTree(&tree, test_layers, grown, test_wiring));
    try std.testing.expectEqual(@as(usize, 1), try checkTreeAgainst(&tree, test_layers, grown, test_wiring, base));
}

test "the kernel budget and allowed_dependencies may not widen against the base" {
    const base = TestBase{ .layers = test_layers, .baseline = test_baseline };
    const raised = comptime blk: {
        const needle = ".max_lines = 3";
        const at = std.mem.indexOf(u8, test_layers, needle).?;
        break :blk test_layers[0..at] ++ ".max_lines = 9" ++ test_layers[at + needle.len ..];
    };
    try std.testing.expectEqual(@as(usize, 1), try checkTreeAgainst(&clean_tree, raised, test_baseline, test_wiring, base));
    const narrower = comptime blk: {
        const needle = "\"src/tools/\" }, .allowed_dependencies = .{ \"base\", \"kernel\" } },";
        const at = std.mem.indexOf(u8, test_layers, needle).?;
        break :blk test_layers[0..at] ++ "\"src/tools/\" }, .allowed_dependencies = .{\"base\"} }," ++ test_layers[at + needle.len ..];
    };
    const narrower_base = TestBase{ .layers = narrower, .baseline = test_baseline };
    try std.testing.expectEqual(@as(usize, 1), try checkTreeAgainst(&clean_tree, test_layers, test_baseline, test_wiring, narrower_base));
}

test "the layer-widening label lets allowed_dependencies widen and nothing else" {
    const narrower = comptime replaced(test_layers, "\"src/tools/\" }, .allowed_dependencies = .{ \"base\", \"kernel\" } },", "\"src/tools/\" }, .allowed_dependencies = .{\"base\"} },");
    const narrower_base = TestBase{ .layers = narrower, .baseline = test_baseline };
    try std.testing.expectEqual(@as(usize, 0), try checkTreeWidening(&clean_tree, test_layers, test_baseline, test_wiring, narrower_base, .allowed));
    const raised = comptime replaced(test_layers, ".max_lines = 3", ".max_lines = 9");
    try std.testing.expectEqual(@as(usize, 1), try checkTreeWidening(&clean_tree, raised, test_baseline, test_wiring, narrower_base, .allowed));
    try std.testing.expectEqual(@as(usize, 2), try checkTreeWidening(&clean_tree, raised, test_baseline, test_wiring, narrower_base, .refused));
}

test "a shrinking baseline and budget pass against the base" {
    const base = TestBase{ .layers = test_layers, .baseline = test_baseline };
    var tree = clean_tree;
    tree[2][1] = "";
    const shrunk_layers = comptime replaced(test_layers, ".max_lines = 3, .max_dependencies = .{\"base\"}", ".max_lines = 0, .max_dependencies = .{}");
    const shrunk_baseline = comptime replaced(test_baseline, "        .{ \"src/core/agent_loop.zig\", \"src/util/fs.zig\" },\n", "");
    try std.testing.expectEqual(@as(usize, 0), try checkTreeAgainst(&tree, shrunk_layers, shrunk_baseline, test_wiring, base));
}

fn replaced(comptime text: [:0]const u8, comptime needle: []const u8, comptime with: []const u8) [:0]const u8 {
    @setEvalBranchQuota(100_000);
    const at = std.mem.indexOf(u8, text, needle).?;
    return text[0..at] ++ with ++ text[at + needle.len ..];
}

test "an import of a package's root is not deep, and the root must be one of its existing files" {
    const rooted = comptime replaced(test_layers, ".allowed_dependencies = .{} }", ".allowed_dependencies = .{}, .root = \"src/util/root.zig\" }");
    const tree = clean_tree ++ [_][2][]const u8{
        .{ "src/util/root.zig", "const fs = @import(\"fs.zig\");\n" },
        .{ "src/tools/grep.zig", "const util = @import(\"../util/root.zig\");\n" },
    };
    try std.testing.expectEqual(@as(usize, 0), try checkTree(&tree, rooted, test_baseline, test_wiring));
    try std.testing.expectEqual(@as(usize, 1), try checkTree(&tree, test_layers, test_baseline, test_wiring));
    try std.testing.expectEqual(@as(usize, 1), try checkTree(&clean_tree, rooted, test_baseline, test_wiring));
    const foreign = comptime replaced(test_layers, ".allowed_dependencies = .{} }", ".allowed_dependencies = .{}, .root = \"src/main.zig\" }");
    try std.testing.expectError(error.InvalidManifest, checkTree(&clean_tree, foreign, test_baseline, test_wiring));
}

test "the kernel budget rises only with a new raise_reason, in a change that does not grow the kernel" {
    const base = TestBase{ .layers = test_layers, .baseline = test_baseline };
    const unexplained = comptime replaced(test_layers, ".max_lines = 3,", ".max_lines = 9,");
    const explained = comptime replaced(test_layers, ".max_lines = 3,", ".max_lines = 9, .raise_reason = \"the loop\",");
    try std.testing.expectEqual(@as(usize, 1), try checkTreeAgainst(&clean_tree, unexplained, test_baseline, test_wiring, base));
    try std.testing.expectEqual(@as(usize, 0), try checkTreeAgainst(&clean_tree, explained, test_baseline, test_wiring, base));
    const explained_base = TestBase{ .layers = comptime replaced(test_layers, ".max_lines = 3,", ".max_lines = 3, .raise_reason = \"the loop\","), .baseline = test_baseline };
    try std.testing.expectEqual(@as(usize, 1), try checkTreeAgainst(&clean_tree, explained, test_baseline, test_wiring, explained_base));
    var grown = clean_tree;
    grown[2][1] = "const fs = @import(\"../util/fs.zig\");\n\n\n\n";
    try std.testing.expectEqual(@as(usize, 1), try checkTreeAgainst(&grown, explained, test_baseline, test_wiring, base));
}

const split_layers =
    \\.{
    \\    .packages = .{
    \\        .{ .name = "base", .paths = .{ "src/util/", "src/types.zig", "src/util_root.zig" }, .allowed_dependencies = .{} },
    \\        .{ .name = "kernel", .paths = .{"src/core/agent_loop.zig"}, .allowed_dependencies = .{"base"} },
    \\        .{ .name = "coding", .paths = .{ "src/core/", "src/tools/" }, .allowed_dependencies = .{ "base", "kernel" } },
    \\        .{ .name = "facade", .paths = .{"src/main.zig"}, .allowed_dependencies = .{ "base", "kernel", "coding" } },
    \\        .{ .name = "cli", .paths = .{"src/repl/"}, .allowed_dependencies = .{ "base", "kernel", "coding", "facade" } },
    \\        .{ .name = "tests", .paths = .{"tests/"}, .allowed_dependencies = .{ "base", "kernel", "coding", "facade", "cli" } },
    \\    },
    \\    .kernel_budget = .{ .package = "kernel", .max_lines = 3, .max_dependencies = .{"base"} },
    \\}
    \\
;

const split_baseline =
    \\.{
    \\    .deep = .{
    \\        .{ "src/core/agent_loop.zig", "src/util/fs.zig" },
    \\        .{ "src/core/compact.zig", "src/core/agent_loop.zig" },
    \\        .{ "src/main.zig", "src/core/agent_loop.zig" },
    \\        .{ "src/main.zig", "src/tools/bash.zig" },
    \\        .{ "src/repl/view.zig", "src/main.zig" },
    \\        .{ "src/tools/bash.zig", "src/core/agent_loop.zig" },
    \\        .{ "src/tools/bash.zig", "src/util/fs.zig" },
    \\    },
    \\}
    \\
;

test "splitting a package records its inner edges without growing against the base" {
    const base = TestBase{ .layers = test_layers, .baseline = test_baseline };
    const split_wiring = "module\tsrc/util/platform.zig\n";
    try std.testing.expectEqual(@as(usize, 0), try checkTreeAgainst(&clean_tree, split_layers, split_baseline, split_wiring, base));
    const tree = withFile("src/tools/grep.zig", "const fs = @import(\"../util/fs.zig\");\n");
    const grown = comptime blk: {
        const needle = "    .deep = .{\n";
        const at = std.mem.indexOf(u8, split_baseline, needle).?;
        break :blk split_baseline[0 .. at + needle.len] ++ "        .{ \"src/tools/grep.zig\", \"src/util/fs.zig\" },\n" ++ split_baseline[at + needle.len ..];
    };
    try std.testing.expectEqual(@as(usize, 1), try checkTreeAgainst(&tree, split_layers, grown, split_wiring, base));
}

test "a new package is allowed only when it reaches no package the dependent could not" {
    const shim_layers = comptime blk: {
        const needle = "        .{ .name = \"coding\", .paths = .{ \"src/core/\", \"src/tools/\" }, .allowed_dependencies = .{ \"base\", \"kernel\" } },";
        const at = std.mem.indexOf(u8, test_layers, needle).?;
        break :blk test_layers[0..at] ++
            "        .{ .name = \"shim\", .paths = .{\"src/shim/\"}, .allowed_dependencies = .{ \"base\", \"kernel\" } },\n" ++
            "        .{ .name = \"coding\", .paths = .{ \"src/core/\", \"src/tools/\" }, .allowed_dependencies = .{ \"base\", \"kernel\", \"shim\" } }," ++
            test_layers[at + needle.len ..];
    };
    const base = TestBase{ .layers = test_layers, .baseline = test_baseline };
    try std.testing.expectEqual(@as(usize, 0), try checkTreeAgainst(&clean_tree, shim_layers, test_baseline, test_wiring, base));
    const narrower = comptime blk: {
        const needle = "\"src/tools/\" }, .allowed_dependencies = .{ \"base\", \"kernel\" } },";
        const at = std.mem.indexOf(u8, test_layers, needle).?;
        break :blk test_layers[0..at] ++ "\"src/tools/\" }, .allowed_dependencies = .{\"base\"} }," ++ test_layers[at + needle.len ..];
    };
    const narrower_base = TestBase{ .layers = narrower, .baseline = test_baseline };
    try std.testing.expectEqual(@as(usize, 2), try checkTreeAgainst(&clean_tree, shim_layers, test_baseline, test_wiring, narrower_base));
}

test "a split only excuses edges the base tree already had" {
    const split_wiring = "module\tsrc/util/platform.zig\n";
    const tree = withFile("src/repl/extra.zig", "const main = @import(\"../main.zig\");\n");
    const grown = comptime blk: {
        const needle = "        .{ \"src/repl/view.zig\", \"src/main.zig\" },\n";
        const at = std.mem.indexOf(u8, split_baseline, needle).?;
        break :blk split_baseline[0..at] ++ "        .{ \"src/repl/extra.zig\", \"src/main.zig\" },\n" ++ split_baseline[at..];
    };
    const base = TestBase{ .layers = test_layers, .baseline = test_baseline };
    try std.testing.expectEqual(@as(usize, 1), try checkTreeAgainst(&tree, split_layers, grown, split_wiring, base));
    const base_with_extra = TestBase{ .layers = test_layers, .baseline = test_baseline, .files = &tree };
    try std.testing.expectEqual(@as(usize, 0), try checkTreeAgainst(&tree, split_layers, grown, split_wiring, base_with_extra));
}

test "a new package may not carry files the dependent could not reach before" {
    const tree = withFile("src/repl/leaf.zig", "");
    const leaf_layers = comptime blk: {
        const needle = "        .{ .name = \"coding\", .paths = .{ \"src/core/\", \"src/tools/\" }, .allowed_dependencies = .{ \"base\", \"kernel\" } },";
        const at = std.mem.indexOf(u8, test_layers, needle).?;
        break :blk test_layers[0..at] ++
            "        .{ .name = \"leaf\", .paths = .{\"src/repl/leaf.zig\"}, .allowed_dependencies = .{} },\n" ++
            "        .{ .name = \"coding\", .paths = .{ \"src/core/\", \"src/tools/\" }, .allowed_dependencies = .{ \"base\", \"kernel\", \"leaf\" } }," ++
            test_layers[at + needle.len ..];
    };
    const base = TestBase{ .layers = test_layers, .baseline = test_baseline, .files = &tree };
    try std.testing.expectEqual(@as(usize, 1), try checkTreeAgainst(&tree, leaf_layers, test_baseline, "module\tsrc/util/platform.zig\n", base));
}

test "a deep entry may not turn into an upward one" {
    const narrower = comptime blk: {
        const needle = "\"src/tools/\" }, .allowed_dependencies = .{ \"base\", \"kernel\" } },";
        const at = std.mem.indexOf(u8, test_layers, needle).?;
        break :blk test_layers[0..at] ++ "\"src/tools/\" }, .allowed_dependencies = .{\"base\"} }," ++ test_layers[at + needle.len ..];
    };
    const upgraded =
        \\.{
        \\    .deep = .{
        \\        .{ "src/core/agent_loop.zig", "src/util/fs.zig" },
        \\        .{ "src/main.zig", "src/core/agent_loop.zig" },
        \\        .{ "src/main.zig", "src/tools/bash.zig" },
        \\        .{ "src/tools/bash.zig", "src/util/fs.zig" },
        \\    },
        \\}
        \\
    ;
    try std.testing.expectEqual(@as(usize, 2), try checkTree(&clean_tree, narrower, upgraded, test_wiring));
    const base = TestBase{ .layers = test_layers, .baseline = test_baseline };
    try std.testing.expectEqual(@as(usize, 2), try checkTreeAgainst(&clean_tree, narrower, upgraded, test_wiring, base));
}

test "a new package may not take files from paths the base did not own" {
    const tree = withFile("src/leaf/view.zig", "");
    const leaf_layers = comptime blk: {
        const needle = "        .{ .name = \"coding\", .paths = .{ \"src/core/\", \"src/tools/\" }, .allowed_dependencies = .{ \"base\", \"kernel\" } },";
        const at = std.mem.indexOf(u8, test_layers, needle).?;
        break :blk test_layers[0..at] ++
            "        .{ .name = \"leaf\", .paths = .{\"src/leaf/\"}, .allowed_dependencies = .{} },\n" ++
            "        .{ .name = \"coding\", .paths = .{ \"src/core/\", \"src/tools/\" }, .allowed_dependencies = .{ \"base\", \"kernel\", \"leaf\" } }," ++
            test_layers[at + needle.len ..];
    };
    const base = TestBase{ .layers = test_layers, .baseline = test_baseline, .files = &withFile("src/repl/leaf.zig", "") };
    try std.testing.expectEqual(@as(usize, 1), try checkTreeAgainst(&tree, leaf_layers, test_baseline, "module\tsrc/util/platform.zig\n", base));
}

test "a new package may not take files the base tree did not have, even under a path it assigned" {
    const tree = withFile("src/core/leaf/view.zig", "");
    const leaf_layers = comptime blk: {
        const needle = "        .{ .name = \"coding\", .paths = .{ \"src/core/\", \"src/tools/\" }, .allowed_dependencies = .{ \"base\", \"kernel\" } },";
        const at = std.mem.indexOf(u8, test_layers, needle).?;
        break :blk test_layers[0..at] ++
            "        .{ .name = \"leaf\", .paths = .{\"src/core/leaf/\"}, .allowed_dependencies = .{} },\n" ++
            "        .{ .name = \"coding\", .paths = .{ \"src/core/\", \"src/tools/\" }, .allowed_dependencies = .{ \"base\", \"kernel\", \"leaf\" } }," ++
            test_layers[at + needle.len ..];
    };
    const wiring = "module\tsrc/util/platform.zig\n";
    const moved = TestBase{ .layers = test_layers, .baseline = test_baseline, .files = &withFile("src/repl/leaf.zig", "") };
    try std.testing.expectEqual(@as(usize, 1), try checkTreeAgainst(&tree, leaf_layers, test_baseline, wiring, moved));
    const kept = TestBase{ .layers = test_layers, .baseline = test_baseline, .files = &tree };
    try std.testing.expectEqual(@as(usize, 0), try checkTreeAgainst(&tree, leaf_layers, test_baseline, wiring, kept));
}

const moved_tree = [_][2][]const u8{
    .{ "src/util/fs.zig", "const std = @import(\"std\");\n" },
    .{ "src/util/platform.zig", "" },
    .{ "src/core/agent_loop.zig", "const fs = @import(\"../util/fs.zig\");\n\n" },
    .{ "src/tools/shell.zig", "const loop = @import(\"../core/agent_loop.zig\");\nconst fs = @import(\"../util/fs.zig\");\n" },
    .{ "src/core/compact.zig", "const loop = @import(\"agent_loop.zig\");\n" },
    .{ "src/main.zig", "const loop = @import(\"core/agent_loop.zig\");\nconst bash = @import(\"tools/shell.zig\");\n" },
    .{ "src/repl/view.zig", "const main = @import(\"../main.zig\");\n" },
};

const moved_baseline =
    \\.{
    \\    .deep = .{
    \\        .{ "src/core/agent_loop.zig", "src/util/fs.zig" },
    \\        .{ "src/core/compact.zig", "src/core/agent_loop.zig" },
    \\        .{ "src/main.zig", "src/core/agent_loop.zig" },
    \\        .{ "src/main.zig", "src/tools/shell.zig" },
    \\        .{ "src/tools/shell.zig", "src/core/agent_loop.zig" },
    \\        .{ "src/tools/shell.zig", "src/util/fs.zig" },
    \\    },
    \\    .wiring = .{},
    \\    .wide_roots = .{},
    \\}
    \\
;

test "a file moved since the base keeps the entries it had there" {
    try std.testing.expectEqual(@as(usize, 0), try checkTree(&moved_tree, test_layers, moved_baseline, test_wiring));
    const unmoved = TestBase{ .layers = test_layers, .baseline = test_baseline };
    try std.testing.expectEqual(@as(usize, 3), try checkTreeAgainst(&moved_tree, test_layers, moved_baseline, test_wiring, unmoved));
    const moved = TestBase{ .layers = test_layers, .baseline = test_baseline, .moves = &.{.{ "src/tools/bash.zig", "src/tools/shell.zig" }} };
    try std.testing.expectEqual(@as(usize, 0), try checkTreeAgainst(&moved_tree, test_layers, moved_baseline, test_wiring, moved));
}

test "a file moved into a lower package may not carry an import that is now upward" {
    const tree = clean_tree[0..6].* ++ [_][2][]const u8{
        .{ "src/util/view.zig", "const main = @import(\"../main.zig\");\n" },
    };
    const lowered =
        \\.{
        \\    .deep = .{
        \\        .{ "src/core/agent_loop.zig", "src/util/fs.zig" },
        \\        .{ "src/core/compact.zig", "src/core/agent_loop.zig" },
        \\        .{ "src/main.zig", "src/core/agent_loop.zig" },
        \\        .{ "src/main.zig", "src/tools/bash.zig" },
        \\        .{ "src/tools/bash.zig", "src/core/agent_loop.zig" },
        \\        .{ "src/tools/bash.zig", "src/util/fs.zig" },
        \\    },
        \\    .wiring = .{},
        \\    .wide_roots = .{},
        \\}
        \\
    ;
    try std.testing.expectEqual(@as(usize, 2), try checkTree(&tree, test_layers, lowered, test_wiring));
    const moved = TestBase{ .layers = test_layers, .baseline = test_baseline, .moves = &.{.{ "src/repl/view.zig", "src/util/view.zig" }} };
    try std.testing.expectEqual(@as(usize, 2), try checkTreeAgainst(&tree, test_layers, lowered, test_wiring, moved));
}

test "a file moved into a lower package keeps the imports that reach it from its old package" {
    const tree = clean_tree[0..5].* ++ [_][2][]const u8{
        .{ "src/main.zig", "const loop = @import(\"core/agent_loop.zig\");\nconst bash = @import(\"tools/bash.zig\");\nconst view = @import(\"core/view.zig\");\n" },
        .{ "src/core/view.zig", "const fs = @import(\"../util/fs.zig\");\n" },
    };
    const base_tree = clean_tree[0..5].* ++ [_][2][]const u8{
        .{ "src/main.zig", "const loop = @import(\"core/agent_loop.zig\");\nconst bash = @import(\"tools/bash.zig\");\nconst view = @import(\"repl/view.zig\");\n" },
        .{ "src/repl/view.zig", "const fs = @import(\"../util/fs.zig\");\n" },
    };
    const base_baseline =
        \\.{
        \\    .deep = .{
        \\        .{ "src/core/agent_loop.zig", "src/util/fs.zig" },
        \\        .{ "src/core/compact.zig", "src/core/agent_loop.zig" },
        \\        .{ "src/main.zig", "src/core/agent_loop.zig" },
        \\        .{ "src/main.zig", "src/tools/bash.zig" },
        \\        .{ "src/repl/view.zig", "src/util/fs.zig" },
        \\        .{ "src/tools/bash.zig", "src/core/agent_loop.zig" },
        \\        .{ "src/tools/bash.zig", "src/util/fs.zig" },
        \\    },
        \\    .wiring = .{},
        \\    .wide_roots = .{},
        \\}
        \\
    ;
    const lowered =
        \\.{
        \\    .deep = .{
        \\        .{ "src/core/agent_loop.zig", "src/util/fs.zig" },
        \\        .{ "src/core/compact.zig", "src/core/agent_loop.zig" },
        \\        .{ "src/core/view.zig", "src/util/fs.zig" },
        \\        .{ "src/main.zig", "src/core/agent_loop.zig" },
        \\        .{ "src/main.zig", "src/core/view.zig" },
        \\        .{ "src/main.zig", "src/tools/bash.zig" },
        \\        .{ "src/tools/bash.zig", "src/core/agent_loop.zig" },
        \\        .{ "src/tools/bash.zig", "src/util/fs.zig" },
        \\    },
        \\    .wiring = .{},
        \\    .wide_roots = .{},
        \\}
        \\
    ;
    try std.testing.expectEqual(@as(usize, 0), try checkTree(&tree, test_layers, lowered, test_wiring));
    const unmoved = TestBase{ .layers = test_layers, .baseline = base_baseline, .files = &base_tree };
    try std.testing.expectEqual(@as(usize, 2), try checkTreeAgainst(&tree, test_layers, lowered, test_wiring, unmoved));
    const moved = TestBase{ .layers = test_layers, .baseline = base_baseline, .files = &base_tree, .moves = &.{.{ "src/repl/view.zig", "src/core/view.zig" }} };
    try std.testing.expectEqual(@as(usize, 0), try checkTreeAgainst(&tree, test_layers, lowered, test_wiring, moved));
}

const entry_baseline =
    \\.{
    \\    .deep = .{
    \\        .{ "src/core/agent_loop.zig", "src/util/fs.zig" },
    \\        .{ "src/core/compact.zig", "src/core/agent_loop.zig" },
    \\        .{ "src/tools/bash.zig", "src/core/agent_loop.zig" },
    \\        .{ "src/tools/bash.zig", "src/util/fs.zig" },
    \\        .{ "src/tools/entry.zig", "src/core/agent_loop.zig" },
    \\    },
    \\    .wiring = .{},
    \\    .wide_roots = .{},
    \\}
    \\
;

const entry_kept_baseline =
    \\.{
    \\    .deep = .{
    \\        .{ "src/core/agent_loop.zig", "src/util/fs.zig" },
    \\        .{ "src/core/compact.zig", "src/core/agent_loop.zig" },
    \\        .{ "src/main.zig", "src/core/agent_loop.zig" },
    \\        .{ "src/tools/bash.zig", "src/core/agent_loop.zig" },
    \\        .{ "src/tools/bash.zig", "src/util/fs.zig" },
    \\        .{ "src/tools/entry.zig", "src/core/agent_loop.zig" },
    \\    },
    \\    .wiring = .{},
    \\    .wide_roots = .{},
    \\}
    \\
;

const entry_wider_baseline =
    \\.{
    \\    .deep = .{
    \\        .{ "src/core/agent_loop.zig", "src/util/fs.zig" },
    \\        .{ "src/core/compact.zig", "src/core/agent_loop.zig" },
    \\        .{ "src/tools/bash.zig", "src/core/agent_loop.zig" },
    \\        .{ "src/tools/bash.zig", "src/util/fs.zig" },
    \\        .{ "src/tools/entry.zig", "src/core/agent_loop.zig" },
    \\        .{ "src/tools/entry.zig", "src/util/fs.zig" },
    \\    },
    \\    .wiring = .{},
    \\    .wide_roots = .{},
    \\}
    \\
;

test "a deep import moved behind an entry module keeps the base's entry, only for its importers' targets and only once the direct import is gone" {
    const base = TestBase{ .layers = test_layers, .baseline = test_baseline };
    var tree = withFile("src/tools/entry.zig", "pub const loop = @import(\"../core/agent_loop.zig\");\npub const bash = @import(\"bash.zig\");\n");
    tree[5][1] = "const internal = @import(\"internal\");\n";
    const wiring = test_wiring ++ "module\tsrc/tools/entry.zig\nimport\tsrc/main.zig\tinternal\tsrc/tools/entry.zig\n";
    try std.testing.expectEqual(@as(usize, 0), try checkTree(&tree, test_layers, entry_baseline, wiring));
    try std.testing.expectEqual(@as(usize, 0), try checkTreeAgainst(&tree, test_layers, entry_baseline, wiring, base));

    var wider = tree;
    wider[wider.len - 1][1] = "pub const loop = @import(\"../core/agent_loop.zig\");\npub const fs = @import(\"../util/fs.zig\");\n";
    try std.testing.expectEqual(@as(usize, 0), try checkTree(&wider, test_layers, entry_wider_baseline, wiring));
    try std.testing.expectEqual(@as(usize, 1), try checkTreeAgainst(&wider, test_layers, entry_wider_baseline, wiring, base));

    var kept = tree;
    kept[5][1] = "const internal = @import(\"internal\");\nconst loop = @import(\"core/agent_loop.zig\");\n";
    try std.testing.expectEqual(@as(usize, 0), try checkTree(&kept, test_layers, entry_kept_baseline, wiring));
    try std.testing.expectEqual(@as(usize, 1), try checkTreeAgainst(&kept, test_layers, entry_kept_baseline, wiring, base));

    var unimported = tree;
    unimported[5][1] = "";
    const unwired = test_wiring ++ "module\tsrc/tools/entry.zig\n";
    try std.testing.expectEqual(@as(usize, 0), try checkTree(&unimported, test_layers, entry_baseline, unwired));
    try std.testing.expectEqual(@as(usize, 1), try checkTreeAgainst(&unimported, test_layers, entry_baseline, unwired, base));
}

const entry_layers =
    \\.{
    \\    .packages = .{
    \\        .{ .name = "base", .paths = .{ "src/util/", "src/types.zig", "src/util_root.zig", "src/util_entry.zig" }, .allowed_dependencies = .{} },
    \\        .{ .name = "kernel", .paths = .{"src/core/agent_loop.zig"}, .allowed_dependencies = .{"base"} },
    \\        .{ .name = "coding", .paths = .{ "src/core/", "src/tools/" }, .allowed_dependencies = .{ "base", "kernel" } },
    \\        .{ .name = "cli", .paths = .{ "src/repl/", "src/main.zig" }, .allowed_dependencies = .{ "base", "kernel", "coding" } },
    \\        .{ .name = "tests", .paths = .{"tests/"}, .allowed_dependencies = .{ "base", "kernel", "coding", "cli" } },
    \\    },
    \\    .kernel_budget = .{ .package = "kernel", .max_lines = 3, .max_dependencies = .{"base"} },
    \\}
    \\
;

const wide_baseline =
    \\.{
    \\    .deep = .{
    \\        .{ "src/core/agent_loop.zig", "src/util/fs.zig" },
    \\        .{ "src/core/compact.zig", "src/core/agent_loop.zig" },
    \\        .{ "src/main.zig", "src/core/agent_loop.zig" },
    \\        .{ "src/main.zig", "src/tools/bash.zig" },
    \\        .{ "src/tools/bash.zig", "src/core/agent_loop.zig" },
    \\        .{ "src/tools/bash.zig", "src/util/fs.zig" },
    \\    },
    \\    .wiring = .{},
    \\    .wide_roots = .{ "src/util_entry.zig", "src/util_root.zig" },
    \\}
    \\
;

const wide_base_baseline =
    \\.{
    \\    .deep = .{
    \\        .{ "src/core/agent_loop.zig", "src/util/fs.zig" },
    \\        .{ "src/core/compact.zig", "src/core/agent_loop.zig" },
    \\        .{ "src/main.zig", "src/core/agent_loop.zig" },
    \\        .{ "src/main.zig", "src/tools/bash.zig" },
    \\        .{ "src/tools/bash.zig", "src/core/agent_loop.zig" },
    \\        .{ "src/tools/bash.zig", "src/util/fs.zig" },
    \\    },
    \\    .wiring = .{},
    \\    .wide_roots = .{"src/util_root.zig"},
    \\}
    \\
;

test "a new wide module root passes against the base only beside a wide root of its package" {
    const tree = clean_tree ++ [_][2][]const u8{ .{ "src/util_root.zig", "" }, .{ "src/util_entry.zig", "" } };
    const wiring = test_wiring ++ "module\tsrc/util_root.zig\nmodule\tsrc/util_entry.zig\n";
    try std.testing.expectEqual(@as(usize, 0), try checkTree(&tree, entry_layers, wide_baseline, wiring));
    const beside = TestBase{ .layers = test_layers, .baseline = wide_base_baseline };
    try std.testing.expectEqual(@as(usize, 0), try checkTreeAgainst(&tree, entry_layers, wide_baseline, wiring, beside));
    const alone = TestBase{ .layers = test_layers, .baseline = test_baseline };
    try std.testing.expectEqual(@as(usize, 2), try checkTreeAgainst(&tree, entry_layers, wide_baseline, wiring, alone));
}

test "a package split may move files from a reachable base package and add a pure internal root" {
    const base_tree = clean_tree;
    const moved_split_layers =
        \\.{
        \\    .packages = .{
        \\        .{ .name = "base", .paths = .{ "src/util/", "src/types.zig", "src/util_root.zig" }, .allowed_dependencies = .{} },
        \\        .{ .name = "leaf", .paths = .{"packages/leaf/"}, .allowed_dependencies = .{"base"}, .root = "packages/leaf/root.zig" },
        \\        .{ .name = "kernel", .paths = .{"src/core/agent_loop.zig"}, .allowed_dependencies = .{"base"} },
        \\        .{ .name = "coding", .paths = .{ "src/core/", "src/tools/" }, .allowed_dependencies = .{ "base", "leaf", "kernel" } },
        \\        .{ .name = "cli", .paths = .{ "src/repl/", "src/main.zig" }, .allowed_dependencies = .{ "base", "leaf", "kernel", "coding" } },
        \\        .{ .name = "tests", .paths = .{"tests/"}, .allowed_dependencies = .{ "base", "leaf", "kernel", "coding", "cli" } },
        \\    },
        \\    .kernel_budget = .{ .package = "kernel", .max_lines = 3, .max_dependencies = .{"base"} },
        \\}
        \\
    ;
    const moved_split_baseline =
        \\.{
        \\    .deep = .{
        \\        .{ "src/core/agent_loop.zig", "src/util/fs.zig" },
        \\        .{ "src/core/compact.zig", "src/core/agent_loop.zig" },
        \\        .{ "src/main.zig", "src/core/agent_loop.zig" },
        \\        .{ "src/main.zig", "src/tools/bash.zig" },
        \\        .{ "src/tools/bash.zig", "src/core/agent_loop.zig" },
        \\        .{ "src/tools/bash.zig", "src/util/fs.zig" },
        \\    },
        \\    .wiring = .{},
        \\    .wide_roots = .{},
        \\}
        \\
    ;
    const leaf_moved_tree = [_][2][]const u8{
        clean_tree[0],
        clean_tree[1],
        clean_tree[2],
        clean_tree[3],
        clean_tree[5],
        clean_tree[6],
        .{ "packages/leaf/compact.zig", "" },
        .{ "packages/leaf/root.zig", "const std = @import(\"std\");\npub const compact = @import(\"compact.zig\");\n" },
    };
    const split_base = TestBase{
        .layers = test_layers,
        .baseline = test_baseline,
        .files = &base_tree,
        .moves = &.{.{ "src/core/compact.zig", "packages/leaf/compact.zig" }},
    };
    const no_compact_baseline =
        \\.{
        \\    .deep = .{
        \\        .{ "src/core/agent_loop.zig", "src/util/fs.zig" },
        \\        .{ "src/main.zig", "src/core/agent_loop.zig" },
        \\        .{ "src/main.zig", "src/tools/bash.zig" },
        \\        .{ "src/tools/bash.zig", "src/core/agent_loop.zig" },
        \\        .{ "src/tools/bash.zig", "src/util/fs.zig" },
        \\    },
        \\    .wiring = .{},
        \\    .wide_roots = .{},
        \\}
        \\
    ;
    try std.testing.expectEqual(@as(usize, 0), try checkTreeAgainst(&leaf_moved_tree, moved_split_layers, no_compact_baseline, test_wiring, split_base));

    const impure_root = [_][2][]const u8{
        clean_tree[0],
        clean_tree[1],
        clean_tree[2],
        clean_tree[3],
        clean_tree[5],
        clean_tree[6],
        .{ "packages/leaf/compact.zig", "" },
        .{ "packages/leaf/root.zig", "pub const fs = @import(\"../../src/util/fs.zig\");\n" },
    };
    try std.testing.expect(try checkTreeAgainst(&impure_root, moved_split_layers, moved_split_baseline, test_wiring, split_base) > 0);

    const moved_from_cli = TestBase{
        .layers = test_layers,
        .baseline = test_baseline,
        .files = &base_tree,
        .moves = &.{.{ "src/repl/view.zig", "packages/leaf/compact.zig" }},
    };
    try std.testing.expect(try checkTreeAgainst(&leaf_moved_tree, moved_split_layers, no_compact_baseline, test_wiring, moved_from_cli) > 0);
}

fn compareCliTrees(head: []const [2][]const u8, base_files: []const [2][]const u8, allowance: CliInternalGrowth) !CliInternalComparison {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var base = try parseBase(arena.allocator(), test_layers, test_baseline);
    base.files = base_files;
    var files: std.ArrayList(SourceFile) = .empty;
    for (head) |file| try files.append(arena.allocator(), .{ .path = file[0], .source = try arena.allocator().dupeZ(u8, file[1]) });
    return compareCliInternal(arena.allocator(), std.testing.io, base, files.items, allowance);
}

const cli_base_tree = [_][2][]const u8{
    .{ "apps/cli/src/main.zig", "const loop = @import(\"metacodes-internal\").core.agent_loop;\nconst bash = @import(\"metacodes-internal\").tools.bash;\n" },
    .{ "apps/cli/src/repl/view.zig", "const log = @import(\"metacodes-internal\").util.log;\n" },
    .{ "apps/cli/src/repl/picker.zig", "const picker = @import(\"metacodes-runner\").model_picker;\n" },
    .{ "apps/cli/src/app/README.md", "metacodes-internal metacodes-runner\n" },
    .{ "packages/coding/src/root.zig", "const internal = \"metacodes-internal\";\n" },
};

test "apps/cli uses of metacodes-internal may stay or shrink against the base" {
    const same = try compareCliTrees(&cli_base_tree, &cli_base_tree, .refused);
    try std.testing.expectEqual(CliInternalComparison{ .base_uses = .{ 3, 1 }, .problems = 0 }, same);
    const shrunk = [_][2][]const u8{ cli_base_tree[0], .{ "apps/cli/src/repl/view.zig", "const log = @import(\"metacodes-base\").util.log;\n" }, cli_base_tree[2] };
    try std.testing.expectEqual(@as(usize, 0), (try compareCliTrees(&shrunk, &cli_base_tree, .refused)).problems);
    const moved = [_][2][]const u8{ cli_base_tree[0], .{ "apps/cli/src/repl/render.zig", cli_base_tree[1][1] }, cli_base_tree[2] };
    try std.testing.expectEqual(@as(usize, 0), (try compareCliTrees(&moved, &cli_base_tree, .refused)).problems);
}

test "apps/cli uses of metacodes-internal grow only with the label" {
    const grown = [_][2][]const u8{
        cli_base_tree[0],
        .{ "apps/cli/src/repl/view.zig", "const log = @import(\"metacodes-internal\").util.log;\nconst fs = @import(\"metacodes-internal\").util.fs;\n" },
        cli_base_tree[2],
    };
    try std.testing.expectEqual(CliInternalComparison{ .base_uses = .{ 3, 1 }, .problems = 1 }, try compareCliTrees(&grown, &cli_base_tree, .refused));
    try std.testing.expectEqual(CliInternalComparison{ .base_uses = .{ 3, 1 }, .problems = 0 }, try compareCliTrees(&grown, &cli_base_tree, .allowed));
    const outside_cli = cli_base_tree ++ [_][2][]const u8{.{ "packages/coding/src/extra.zig", "const internal = \"metacodes-internal\";\n" }};
    try std.testing.expectEqual(@as(usize, 0), (try compareCliTrees(&outside_cli, &cli_base_tree, .refused)).problems);
}

test "a new apps/cli file that uses metacodes-internal counts as growth" {
    const added = cli_base_tree ++ [_][2][]const u8{.{ "apps/cli/src/repl/new.zig", "const fs = @import(\"metacodes-internal\").util.fs;\n" }};
    try std.testing.expectEqual(@as(usize, 1), (try compareCliTrees(&added, &cli_base_tree, .refused)).problems);
}

test "apps/cli uses of metacodes-runner only shrink, counted apart from metacodes-internal" {
    const traded = [_][2][]const u8{
        .{ "apps/cli/src/main.zig", "const loop = @import(\"metacodes-internal\").core.agent_loop;\n" },
        cli_base_tree[1],
        .{ "apps/cli/src/repl/picker.zig", "const picker = @import(\"metacodes-runner\").model_picker;\nconst app = @import(\"metacodes-runner\").app_root;\n" },
    };
    try std.testing.expectEqual(CliInternalComparison{ .base_uses = .{ 3, 1 }, .problems = 1 }, try compareCliTrees(&traded, &cli_base_tree, .refused));
    const dropped = [_][2][]const u8{ cli_base_tree[0], cli_base_tree[1] };
    try std.testing.expectEqual(@as(usize, 0), (try compareCliTrees(&dropped, &cli_base_tree, .refused)).problems);
}
