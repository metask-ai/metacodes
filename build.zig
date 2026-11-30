const std = @import("std");

// 包清单是版本声明的仓库层权威;代码侧唯一拷贝在 packages/base/src/version.zig。两者一致性由
// runtime_arm_smoke 的 --expected-version 在 `zig build test` 中用真实二进制强制。
const manifest = @import("build.zig.zon");

// highlight-zig 轻量高亮库(Y2:已取代 tree-sitter 做 diff 高亮)。纯 Zig + 嵌入 rules_blob.zlib,
// 零 C 依赖,200+ 语言。作为 git submodule 位于 lib/highlight-zig(独立 repo
// github.com/shuzuan-org/highlight-zig),纯 Zig 模块方式消费其源(每个 root 各按自身
// optimize 编译;未用的 import 零成本)。tree-sitter 已于 2026-07-13 整体移除。
var g_hl_mod: ?*std.Build.Module = null;
var g_code_mod: ?*std.Build.Module = null;
var g_formal_kernel_sha256: ?[]const u8 = null;
var g_project_kernel_sha256: ?[]const u8 = null;
var g_sandbox_helper_install: ?*std.Build.Step = null;
var g_sandbox_helper_path: ?[]const u8 = null;
fn addHl(b: *std.Build, mod: *std.Build.Module) void {
    addHlWithProjectHarnessActuation(b, mod, false);
}

fn hlModule(b: *std.Build) *std.Build.Module {
    if (g_hl_mod == null) {
        g_hl_mod = b.createModule(.{ .root_source_file = b.path("lib/highlight-zig/src/lib.zig") });
    }
    return g_hl_mod.?;
}

fn codeModule(b: *std.Build) *std.Build.Module {
    if (g_code_mod == null) {
        const code = b.createModule(.{ .root_source_file = b.path("packages/base/src/code/runtime.zig"), .link_libc = true });
        // vendor/quickjs holds upstream bytes plus patches/*.patch; the engine
        // is compiled from the verified, patched tree the stage script writes.
        const quickjs = stageQuickJsSources(b);
        code.addIncludePath(quickjs);
        code.addIncludePath(b.path("packages/base/src/code"));
        // Searched after the libc headers: only fills <sys/time.h> where the
        // C runtime lacks it (Windows MSVC).
        code.addAfterIncludePath(b.path("packages/base/src/code/compat"));
        // The embedded engine and bridge are private implementation details;
        // AgentCore shared libraries export only their declared public ABI.
        const code_flags: []const []const u8 = &.{ "-std=gnu11", "-D_GNU_SOURCE", "-DCONFIG_VERSION=\"2025-09-13\"", "-DMETACODES_NO_ATOMICS", "-fwrapv", "-fvisibility=hidden", "-include", b.pathFromRoot("packages/base/src/code/quickjs_port.h") };
        code.addCSourceFiles(.{
            .root = quickjs,
            .files = &.{ "quickjs.c", "cutils.c", "dtoa.c", "libregexp.c", "libunicode.c" },
            .flags = code_flags,
        });
        code.addCSourceFile(.{ .file = b.path("packages/base/src/code/bridge.c"), .flags = code_flags });
        g_code_mod = code;
    }
    return g_code_mod.?;
}

var g_project_harness_mods: [2]?*std.Build.Module = .{ null, null };
fn addProjectHarnessOptions(b: *std.Build, mod: *std.Build.Module, evaluation_shadow: bool) void {
    const slot = &g_project_harness_mods[@intFromBool(evaluation_shadow)];
    if (slot.* == null) {
        const project_harness_options = b.addOptions();
        project_harness_options.addOption(bool, "evaluation_shadow", evaluation_shadow);
        project_harness_options.addOption(?[]const u8, "formal_kernel_expected_sha256", g_formal_kernel_sha256);
        project_harness_options.addOption(?[]const u8, "project_kernel_expected_sha256", g_project_kernel_sha256);
        slot.* = project_harness_options.createModule();
    }
    mod.addImport("project_harness_build_options", slot.*.?);
}

/// Project-Harness actuation is an artifact property, never a runtime switch.
/// Every ordinary product/test/library root is compiled enforced.  The sole
/// shadow artifact is wired explicitly below and is not part of `install`.
fn addHlWithProjectHarnessActuation(
    b: *std.Build,
    mod: *std.Build.Module,
    evaluation_shadow: bool,
) void {
    mod.addImport("hl", hlModule(b));
    mod.addImport("code_runtime", codeModule(b));
    mod.addImport("bench_assets", b.createModule(.{ .root_source_file = b.path("scripts/bench_assets.zig") }));
    addPlatform(b, mod); // platform 底座与 hl 同套模块（凡编译 app 代码者都需要）
    addProjectHarnessOptions(b, mod, evaluation_shadow);
}

// platform —— 可移植系统抽象层(sync/process/fs/signal/rng/paths)。作为命名模块暴露,
// 让 test:lsp 隔离模块(根在 packages/coding/src/lsp/,无法相对 import 上层 ../platform/)也能用。
var g_platform_mod: ?*std.Build.Module = null;
fn addPlatform(b: *std.Build, mod: *std.Build.Module) void {
    if (g_platform_mod == null) {
        g_platform_mod = b.createModule(.{ .root_source_file = b.path("packages/base/src/platform/platform.zig") });
    }
    mod.addImport("platform", g_platform_mod.?);
}

const lower_packages = [_][]const u8{ "base", "lsp", "ai", "kernel", "guard", "jev", "telemetry", "coding", "session", "teamwork" };
const lower_package_deps = [lower_packages.len][]const []const u8{
    &.{},
    &.{"base"},
    &.{"base"},
    &.{ "base", "ai" },
    &.{ "base", "ai", "kernel" },
    &.{ "base", "ai", "guard" },
    &.{ "base", "ai", "kernel", "guard" },
    &.{ "base", "lsp", "ai", "kernel", "guard", "jev", "telemetry" },
    &.{ "base", "ai", "kernel", "guard", "coding" },
    &.{ "base", "ai", "kernel", "guard", "coding" },
};
const PackageModules = [lower_packages.len]*std.Build.Module;
var g_package_modules: [2]?PackageModules = .{ null, null };

fn packageIndex(name: []const u8) usize {
    for (lower_packages, 0..) |package, index| {
        if (std.mem.eql(u8, package, name)) return index;
    }
    @panic("unknown package");
}

fn packageRoot(b: *std.Build, index: usize) std.Build.LazyPath {
    return b.path(b.fmt("packages/{s}/src/root.zig", .{lower_packages[index]}));
}

fn packageModules(b: *std.Build, evaluation_shadow: bool) PackageModules {
    const slot = &g_package_modules[@intFromBool(evaluation_shadow)];
    if (slot.*) |modules| return modules;
    var modules: PackageModules = undefined;
    for (&modules, 0..) |*module, index| {
        module.* = b.createModule(.{ .root_source_file = packageRoot(b, index) });
        wirePackageFile(b, module.*, index, modules[0..index], evaluation_shadow);
    }
    slot.* = modules;
    return modules;
}

fn wirePackageFile(
    b: *std.Build,
    mod: *std.Build.Module,
    index: usize,
    lower: []const *std.Build.Module,
    evaluation_shadow: bool,
) void {
    for (lower_package_deps[index]) |dep_name| {
        const dep_index = packageIndex(dep_name);
        std.debug.assert(dep_index < lower.len);
        mod.addImport(b.fmt("metacodes-{s}", .{dep_name}), lower[dep_index]);
    }
    addPlatform(b, mod);
    const name = lower_packages[index];
    const coding = std.mem.eql(u8, name, "coding");
    if (coding or std.mem.eql(u8, name, "base")) mod.addImport("hl", hlModule(b));
    if (coding or std.mem.eql(u8, name, "kernel")) mod.addImport("code_runtime", codeModule(b));
    if (coding or std.mem.eql(u8, name, "guard")) addProjectHarnessOptions(b, mod, evaluation_shadow);
}

fn addPackageFileImports(b: *std.Build, mod: *std.Build.Module, package: []const u8) void {
    const index = packageIndex(package);
    const modules = packageModules(b, false);
    wirePackageFile(b, mod, index, modules[0..index], false);
}

fn addPackages(b: *std.Build, mod: *std.Build.Module, evaluation_shadow: bool) void {
    const modules = packageModules(b, evaluation_shadow);
    for (modules, lower_packages) |dependency, name| {
        mod.addImport(b.fmt("metacodes-{s}", .{name}), dependency);
    }
}

fn addAgentCorePackages(b: *std.Build, mod: *std.Build.Module) void {
    const modules = packageModules(b, false);
    for (modules, lower_packages) |dependency, name| {
        if (std.mem.eql(u8, name, "teamwork") or
            std.mem.eql(u8, name, "lsp") or
            std.mem.eql(u8, name, "jev") or
            std.mem.eql(u8, name, "telemetry")) continue;
        mod.addImport(b.fmt("metacodes-{s}", .{name}), dependency);
    }
}

/// Every Zig test executable that can run on Windows shares the same legacy
/// `/tmp` compatibility prerequisite. Keep that policy at test-run creation so
/// new isolated suites cannot silently forget it.
fn addInternal(b: *std.Build, mod: *std.Build.Module, evaluation_shadow: bool) *std.Build.Module {
    const internal = b.createModule(.{
        .root_source_file = b.path("src/internal.zig"),
        .target = mod.resolved_target,
        .optimize = mod.optimize,
        .link_libc = mod.link_libc,
    });
    addPackages(b, internal, evaluation_shadow);
    mod.addImport("metacodes-internal", internal);
    return internal;
}

fn addAppInternal(b: *std.Build, mod: *std.Build.Module, evaluation_shadow: bool) void {
    const internal = addInternal(b, mod, evaluation_shadow);
    addHlWithProjectHarnessActuation(b, internal, evaluation_shadow);
    mod.addImport("bench_assets", internal.import_table.get("bench_assets").?);
}

fn addTestRunArtifact(
    b: *std.Build,
    artifact: *std.Build.Step.Compile,
) *std.Build.Step.Run {
    const run = b.addRunArtifact(artifact);
    // A test gate must execute on every invocation; a warm build cache may
    // skip recompilation but never test execution. Zig 0.16 re-runs .zig_test
    // steps regardless, but state the doctrine here so a future caching change
    // cannot silently turn cached test binaries into stale green evidence.
    run.has_side_effects = true;
    if (sourcePath(b, artifact.root_module)) |root| {
        run.setEnvironmentVariable("METACODES_TEST_ROOT", std.fs.path.dirnamePosix(root) orelse "");
    }
    if (g_sandbox_helper_install) |install| {
        run.step.dependOn(install);
        run.setEnvironmentVariable("METACODES_SANDBOX_HELPER", g_sandbox_helper_path.?);
    }
    return run;
}

fn selectInlineTests(b: *std.Build, run: *std.Build.Step.Run, package: []const u8) void {
    const selection = b.graph.environ_map.get("METACODES_TEST_SELECTION") orelse return;
    var groups = std.mem.tokenizeScalar(u8, selection, ' ');
    while (groups.next()) |group| {
        const separator = std.mem.indexOfScalar(u8, group, '=') orelse continue;
        if (std.mem.eql(u8, group[0..separator], package)) {
            run.setEnvironmentVariable("METACODES_TEST_NAMESPACES", group[separator + 1 ..]);
            return;
        }
    }
}

fn addRecordedTest(b: *std.Build, options: std.Build.TestOptions) *std.Build.Step.Compile {
    var recorded = options;
    recorded.test_runner = .{ .path = b.path("scripts/recording_test_runner.zig"), .mode = .server };
    return b.addTest(recorded);
}

/// A nested `zig build` is part of the caller's build graph, so it must honor
/// the caller-selected local and global caches instead of creating an implicit
/// second cache under the consumer fixture.
fn addNestedBuildCacheArgs(b: *std.Build, run: *std.Build.Step.Run) void {
    run.addArgs(&.{
        "--cache-dir",
        b.cache_root.path orelse ".",
        "--global-cache-dir",
        b.graph.global_cache_root.path orelse ".",
    });
}

const TinyKgBinaryInput = union(enum) {
    disabled,
    unavailable,
    bundled: BundledTinyKg,
    explicit: struct {
        path: []const u8,
        sha256: []const u8,
    },
};

const BundledTinyKg = struct {
    key: []const u8,
    path: []const u8,
    sha256: []const u8,
    target_family: []const u8,
};

const BundleTableEntry = struct {
    key: []const u8,
    role: []const u8,
    path: []const u8,
    sha256: []const u8,
    targets: []const []const u8,
};

/// The second, independently committed copy of the bundle digests.
/// `tinykg:stage` hands the digest below to `scripts/stage_tinykg_binary.py`,
/// which compares it with `vendor/tinykg/manifest.json` before staging a byte,
/// so editing the manifest alone cannot change what a build installs. Reading
/// the digest out of that same manifest would make the comparison attest to
/// itself. `scripts/build_tinykg_bundle.py` regenerates everything between the
/// markers, which must stay on their own lines.
// tinykg-bundle-table:begin
const tinykg_bundle_table = [_]BundleTableEntry{
    .{ .key = "macos-universal", .role = "cli", .path = "vendor/tinykg/bin/tinykg-macos-universal", .sha256 = "dd53db2aa5219e899daac3caac2332648ac392550fa6f431b5900a1d495688e1", .targets = &.{ "aarch64-macos", "x86_64-macos" } },
    .{ .key = "macos-universal-daemon", .role = "daemon", .path = "vendor/tinykg/bin/tinykgd-macos-universal", .sha256 = "f1dd9f9a472bb58fa7dcd749a2a4df1a03d63c6dc7093054096beeb3b205722f", .targets = &.{ "aarch64-macos", "x86_64-macos" } },
    .{ .key = "linux-x86_64", .role = "cli", .path = "vendor/tinykg/bin/tinykg-linux-x86_64", .sha256 = "6ff8346aa0c5e9a9cf10cfa3357bfa2767699bf4735c8fd2e12d39cc12ee1521", .targets = &.{"x86_64-linux"} },
    .{ .key = "linux-x86_64-daemon", .role = "daemon", .path = "vendor/tinykg/bin/tinykgd-linux-x86_64", .sha256 = "5d8f11e3bfe96a3845aa6d1166ac9341a59b622f355dc5de1c27675f0c5e5614", .targets = &.{"x86_64-linux"} },
    .{ .key = "linux-aarch64", .role = "cli", .path = "vendor/tinykg/bin/tinykg-linux-aarch64", .sha256 = "2f601a8d27eba6956f61e87da84f83ad3a247db111233de0d74031bbff87fca0", .targets = &.{"aarch64-linux"} },
    .{ .key = "linux-aarch64-daemon", .role = "daemon", .path = "vendor/tinykg/bin/tinykgd-linux-aarch64", .sha256 = "a5132e77776c607328b5dd7b59b7af643fd406b0ae031dff062d144ac774a3eb", .targets = &.{"aarch64-linux"} },
    .{ .key = "windows-x86_64", .role = "cli", .path = "vendor/tinykg/bin/tinykg-windows-x86_64.exe", .sha256 = "61b9281880dda0eaadadf051e16191ee46b8c454771e4639171dd90aed5e8044", .targets = &.{"x86_64-windows"} },
    .{ .key = "windows-x86_64-daemon", .role = "daemon", .path = "vendor/tinykg/bin/tinykgd-windows-x86_64.exe", .sha256 = "aca73b00590df898c65d0a2741dafd6e7805a78ff3fd4ec6ce7a7495a6481281", .targets = &.{"x86_64-windows"} },
};
// tinykg-bundle-table:end

fn bundledTinyKgForTarget(b: *std.Build, target: std.Target, role: []const u8) ?BundledTinyKg {
    const family = b.fmt("{s}-{s}", .{ @tagName(target.cpu.arch), @tagName(target.os.tag) });
    var selected: ?BundledTinyKg = null;
    for (tinykg_bundle_table) |entry| {
        if (!std.mem.eql(u8, entry.role, role)) continue;
        for (entry.targets) |candidate| {
            if (!std.mem.eql(u8, candidate, family)) continue;
            if (selected != null) @panic("duplicate TinyKG target/role ownership");
            if (!isLowerSha256(entry.sha256)) @panic("invalid TinyKG bundle table SHA-256");
            selected = .{
                .key = entry.key,
                .path = entry.path,
                .sha256 = entry.sha256,
                .target_family = candidate,
            };
        }
    }
    return selected;
}

fn isLowerSha256(value: []const u8) bool {
    return isLowerHex(value, 64);
}

fn isLowerHex(value: []const u8, len: usize) bool {
    if (value.len != len) return false;
    for (value) |byte| {
        if (!std.ascii.isDigit(byte) and !(byte >= 'a' and byte <= 'f')) return false;
    }
    return true;
}

/// The build identity `metacodes --version` reports (#78): the `build_info`
/// module of the two app modules (not of the library module). Every value is
/// fixed here at configure time from its own source — git, the compiler,
/// `sdk/zig/types.zig`, the vendored manifests, the selected TinyKG input — so
/// the executable never reads the repository at run time to describe itself.
fn buildInfoOptions(
    b: *std.Build,
    target: std.Target,
    /// The optimize mode of the module that receives these options — the
    /// executable's own, not the -Doptimize default (the release app is always
    /// ReleaseSmall, the debug app always Debug).
    optimize: std.builtin.OptimizeMode,
    release_layout: bool,
    tinykg_input: TinyKgBinaryInput,
    identity: GitIdentity,
) *std.Build.Step.Options {
    const sdk_types = @import("sdk/zig/types.zig");
    const ripgrep = ripgrepBundleInfo(b, target);
    const tinykg = tinyKgContractInfo(b);
    const options = b.addOptions();
    options.addOption([]const u8, "commit", identity.commit);
    options.addOption(bool, "dirty", identity.dirty);
    options.addOption([]const u8, "zig_version", @import("builtin").zig_version_string);
    options.addOption([]const u8, "target_triple", b.fmt("{s}-{s}-{s}", .{
        @tagName(target.cpu.arch),
        @tagName(target.os.tag),
        @tagName(target.abi),
    }));
    options.addOption([]const u8, "optimize", @tagName(optimize));
    options.addOption(bool, "release_layout", release_layout);
    options.addOption(u32, "abi_version", sdk_types.ABI_VERSION_V1);
    options.addOption(u32, "abi_revision", sdk_types.ABI_REVISION);
    options.addOption([]const u8, "ripgrep_version", ripgrep.version);
    options.addOption([]const u8, "ripgrep_revision", ripgrep.revision);
    options.addOption(?[]const u8, "ripgrep_expected_sha256", ripgrep.sha256);
    options.addOption([]const u8, "tinykg_version", tinykg.version);
    options.addOption([]const u8, "tinykg_source_commit", tinykg.source_commit);
    options.addOption(?[]const u8, "tinykg_expected_sha256", switch (tinykg_input) {
        .bundled => |input| input.sha256,
        .explicit => |input| input.sha256,
        .disabled, .unavailable => null,
    });
    // The daemon digest is pinned exactly where the daemon is part of the
    // install: the release layout ships it (manifest v2), so doctor holds the
    // shipped copy to the bundle table. A development install carries no
    // daemon, and doctor calls a pinned-but-unresolvable binary unhealthy.
    const daemon_pin: ?[]const u8 = if (release_layout and tinykg_input == .bundled)
        if (bundledTinyKgForTarget(b, target, "daemon")) |daemon| daemon.sha256 else null
    else
        null;
    options.addOption(?[]const u8, "tinykgd_expected_sha256", daemon_pin);
    options.addOption(?[]const u8, "formal_kernel_expected_sha256", g_formal_kernel_sha256);
    options.addOption(?[]const u8, "project_kernel_expected_sha256", g_project_kernel_sha256);
    return options;
}

const GitIdentity = struct { commit: []const u8, dirty: bool };

/// `-Dbuild-commit` names the commit when no repository is available (an
/// exported tree); otherwise git answers for the build root, and a tree
/// without git reports "unknown" rather than failing the build.
fn gitIdentity(b: *std.Build) GitIdentity {
    if (b.option([]const u8, "build-commit", "Commit hash recorded in --version when the tree has no git repository")) |commit| {
        if (!isLowerHex(commit, 40)) @panic("-Dbuild-commit must be 40 lowercase hex characters");
        return .{ .commit = commit, .dirty = false };
    }
    const root = b.pathFromRoot(".");
    const commit = gitStdout(b, &.{ "git", "-C", root, "rev-parse", "HEAD" }) orelse
        return .{ .commit = "unknown", .dirty = false };
    if (!isLowerHex(commit, 40)) return .{ .commit = "unknown", .dirty = false };
    // The same question scripts/manifest_common.zig asks for the release
    // manifest (untracked files count; ignored ones do not): `--version` and
    // the manifest must agree, or release:verify rejects the unit.
    const status = gitStdout(b, &.{ "git", "-C", root, "status", "--porcelain", "--untracked-files=normal" }) orelse
        return .{ .commit = commit, .dirty = false };
    return .{ .commit = commit, .dirty = status.len != 0 };
}

fn gitStdout(b: *std.Build, argv: []const []const u8) ?[]const u8 {
    var code: u8 = undefined;
    const raw = b.runAllowFail(argv, &code, .ignore) catch return null;
    return std.mem.trim(u8, raw, " \t\r\n");
}

const RipgrepBundleInfo = struct {
    version: []const u8,
    revision: []const u8,
    sha256: ?[]const u8,
    /// Repository-relative path of the vendored binary for this target.
    path: ?[]const u8,
};

/// Hands the repository-pinned ripgrep to a test process: the tests that must
/// run against exactly the manifest-pinned binary (Grep's argv contract, #460)
/// read it from here instead of whatever `rg` is on PATH, and check the digest
/// before using it. A target without a vendored binary says so explicitly
/// (`unavailable`, not an empty value Windows may drop), so a test can tell a
/// missing pin from missing wiring.
fn wirePinnedRipgrepTestInput(b: *std.Build, run: *std.Build.Step.Run, ripgrep: RipgrepBundleInfo) void {
    const path = ripgrep.path orelse {
        run.setEnvironmentVariable("METACODES_TEST_PINNED_RG", "unavailable");
        return;
    };
    run.setEnvironmentVariable("METACODES_TEST_PINNED_RG", b.pathFromRoot(b.fmt("vendor/ripgrep/{s}", .{path})));
    run.setEnvironmentVariable("METACODES_TEST_PINNED_RG_SHA256", ripgrep.sha256.?);
}

/// `vendor/ripgrep/manifest.json` names the upstream release and, per target,
/// the vendored binary's digest; a target without one resolves rg from the
/// environment and carries no expectation.
fn ripgrepBundleInfo(b: *std.Build, target: std.Target) RipgrepBundleInfo {
    const Manifest = struct {
        artifacts: []const struct { sha256: []const u8, path: []const u8, targets: []const []const u8 },
        upstream_release: []const u8,
        upstream_revision: []const u8,
    };
    const parsed = parseJsonFile(b, Manifest, "vendor/ripgrep/manifest.json");
    const family = b.fmt("{s}-{s}", .{ @tagName(target.cpu.arch), @tagName(target.os.tag) });
    var sha256: ?[]const u8 = null;
    var path: ?[]const u8 = null;
    for (parsed.artifacts) |artifact| {
        for (artifact.targets) |candidate| {
            if (std.mem.eql(u8, candidate, family)) {
                sha256 = artifact.sha256;
                path = artifact.path;
            }
        }
    }
    return .{ .version = parsed.upstream_release, .revision = parsed.upstream_revision, .sha256 = sha256, .path = path };
}

const TinyKgContractInfo = struct { version: []const u8, source_commit: []const u8 };

fn tinyKgContractInfo(b: *std.Build) TinyKgContractInfo {
    const contract = parseJsonFile(b, struct { tinykg_version: []const u8 }, "deps/tinykg.json");
    const bundle = parseJsonFile(b, struct { source_commit: []const u8 }, "vendor/tinykg/manifest.json");
    return .{ .version = contract.tinykg_version, .source_commit = bundle.source_commit };
}

/// Configure-time read of a repository JSON document into `T`; the strings
/// stay alive in the build allocator. Unknown fields are ignored so a manifest
/// can grow without touching the build identity.
/// Verifies `vendor/quickjs` against its manifest and writes the patched engine
/// tree (`scripts/stage_quickjs_sources.py`). Every manifest-pinned file is an
/// input, so editing a source or a patch re-runs the stage.
fn stageQuickJsSources(b: *std.Build) std.Build.LazyPath {
    const Pinned = struct { path: []const u8 };
    const pinned = parseJsonFile(b, struct { files: []const Pinned, patches: []const Pinned }, "vendor/quickjs/manifest.json");
    const stage = b.addSystemCommand(&.{ if (@import("builtin").os.tag == .windows) "python" else "python3", "scripts/stage_quickjs_sources.py", "--out" });
    stage.setCwd(b.path("."));
    const out = stage.addOutputDirectoryArg("quickjs");
    stage.addFileInput(b.path("scripts/stage_quickjs_sources.py"));
    stage.addFileInput(b.path("vendor/quickjs/manifest.json"));
    for (pinned.files) |item| stage.addFileInput(b.path(b.fmt("vendor/quickjs/{s}", .{item.path})));
    for (pinned.patches) |item| stage.addFileInput(b.path(b.fmt("vendor/quickjs/{s}", .{item.path})));
    return out;
}

fn parseJsonFile(b: *std.Build, comptime T: type, path: []const u8) T {
    const bytes = b.build_root.handle.readFileAlloc(b.graph.io, path, b.allocator, .limited(1024 * 1024)) catch |err|
        std.debug.panic("cannot read {s}: {t}", .{ path, err });
    return std.json.parseFromSliceLeaky(T, b.allocator, bytes, .{ .ignore_unknown_fields = true }) catch |err|
        std.debug.panic("invalid {s}: {t}", .{ path, err });
}

/// TinyKG is an external, manually maintained native artifact. Normal builds
/// select one manifest-pinned repository asset; an explicit override still
/// requires path and operator-observed digest together. Ambient binaries and
/// stale checkouts remain unrepresentable in the build graph.
fn tinyKgBinaryInput(b: *std.Build, target: std.Target) TinyKgBinaryInput {
    const legacy = b.option(bool, "tinykg", "Deprecated compatibility flag; only false is accepted");
    if (legacy == true) @panic("-Dtinykg=true was removed; use -Dtinykg-bin=<absolute path> and -Dtinykg-sha256=<digest>");

    const bundled_option = b.option(bool, "tinykg-bundled", "Install the checked-in target-specific TinyKG binary (default true)");
    if (legacy != null and bundled_option != null) @panic("-Dtinykg and -Dtinykg-bundled cannot be combined");

    const path = b.option([]const u8, "tinykg-bin", "Absolute path to a maintainer-supplied TinyKG CLI override (CLI-only)");
    const sha256 = b.option([]const u8, "tinykg-sha256", "Observed SHA-256 of the TinyKG CLI override (CLI-only)");
    if (path == null and sha256 == null) {
        const enabled = bundled_option orelse if (legacy) |value| value else true;
        if (!enabled) return .disabled;
        return if (bundledTinyKgForTarget(b, target, "cli")) |bundle| .{ .bundled = bundle } else .unavailable;
    }
    const resolved_path = path orelse @panic("-Dtinykg-bin and -Dtinykg-sha256 must be supplied together");
    const resolved_sha256 = sha256 orelse @panic("-Dtinykg-bin and -Dtinykg-sha256 must be supplied together");
    if (!std.fs.path.isAbsolute(resolved_path)) @panic("-Dtinykg-bin must be an absolute path");
    if (!isLowerSha256(resolved_sha256)) @panic("-Dtinykg-sha256 must be 64 lowercase hex characters");
    return .{ .explicit = .{ .path = resolved_path, .sha256 = resolved_sha256 } };
}

const StagedTinyKg = struct {
    install_step: *std.Build.Step,
    artifact: std.Build.LazyPath,
    installed_path: []const u8,
    source_sha256: []const u8,
};

const StagedTinyKgd = struct {
    install_step: *std.Build.Step,
    /// `vendor/tinykg/tinykgd.provenance.json`, which the release unit ships.
    receipt_install_step: *std.Build.Step,
    artifact: std.Build.LazyPath,
    installed_path: []const u8,
    source_sha256: []const u8,
};

fn wireTinyKgTestInput(run: *std.Build.Step.Run, staged: ?StagedTinyKg) void {
    const tinykg = staged orelse return;
    run.step.dependOn(tinykg.install_step);
    run.setEnvironmentVariable("METACODES_TEST_TINYKG_BIN", tinykg.installed_path);
}

fn wireTinyKgdTestInput(run: *std.Build.Step.Run, staged: ?StagedTinyKgd) void {
    const daemon = staged orelse return;
    run.step.dependOn(daemon.install_step);
    run.setEnvironmentVariable("METACODES_TEST_TINYKGD_BIN", daemon.installed_path);
}

/// `-Dlean-kernels`: whether this build compiles the two Lean governance
/// kernels from this checkout and installs them into `<prefix>/libexec/metacodes`.
/// `auto` does so whenever a native Lean toolchain (`lake`) is found, so a
/// machine with elan runs every kernel-gated test with no configuration; `on`
/// fails the build instead of skipping when it is not; `off` never builds them.
const LeanKernelsMode = enum { auto, on, off };

const StagedLeanKernel = struct {
    install_step: *std.Build.Step,
    installed_path: []const u8,
    /// The test-only variable that hands the kernel to the test process; the
    /// digest comes from the provenance sidecar installed beside it
    /// (packages/guard/src/formal/test_kernel.zig).
    path_variable: []const u8,
};

const StagedLeanKernels = struct {
    formal: ?StagedLeanKernel = null,
    project: ?StagedLeanKernel = null,
};

fn wireLeanKernelTestInputs(run: *std.Build.Step.Run, staged: StagedLeanKernels) void {
    for ([_]?StagedLeanKernel{ staged.formal, staged.project }) |maybe| {
        const kernel = maybe orelse continue;
        run.step.dependOn(kernel.install_step);
        run.setEnvironmentVariable(kernel.path_variable, kernel.installed_path);
    }
}

/// The `lake` the kernel scripts run: `$LAKE`, else PATH, else elan's default
/// `~/.elan/bin` (`%USERPROFILE%\.elan\bin` on Windows, where cmd and
/// PowerShell set no HOME). The toolchain is the only shared input; every
/// kernel it builds lands in this build's own prefix.
fn findLake(b: *std.Build) ?[]const u8 {
    const env = &b.graph.environ_map;
    if (env.get("LAKE")) |lake| if (lake.len != 0) return lake;
    const home = env.get("HOME") orelse
        (if (b.graph.host.result.os.tag == .windows) env.get("USERPROFILE") else null) orelse
        return b.findProgram(&.{"lake"}, &.{}) catch null;
    return b.findProgram(&.{"lake"}, &.{b.pathJoin(&.{ home, ".elan", "bin" })}) catch null;
}

/// The pinned toolchain's own `lake` behind elan's proxy: `elan which lake`
/// inside control-plane/lean resolves its lean-toolchain pin. The native
/// project-Harness suites pin every artifact they run by digest and refuse a
/// multi-link file, which the proxy is. Null when `lake` is not elan's (a
/// `$LAKE` or PATH lake is used as found) or elan cannot answer.
fn toolchainLake(b: *std.Build, lake: []const u8) ?[]const u8 {
    const dir = std.fs.path.dirname(lake) orelse return null;
    const elan_name = if (b.graph.host.result.os.tag == .windows) "elan.exe" else "elan";
    const elan = b.pathJoin(&.{ dir, elan_name });
    const result = std.process.run(b.allocator, b.graph.io, .{
        .argv = &.{ elan, "which", "lake" },
        .cwd = .{ .path = b.pathFromRoot("control-plane/lean") },
    }) catch return null;
    switch (result.term) {
        .exited => |code| if (code != 0) return null,
        else => return null,
    }
    const path = std.mem.trim(u8, result.stdout, " \t\r\n");
    return if (path.len == 0) null else path;
}

/// The bash the kernel scripts run under. On Windows it must be Git Bash
/// (MSYS2): the scripts take Windows paths and build a Windows kernel, but the
/// `bash` cmd finds first is often WSL's launcher (System32\bash.exe or the
/// WindowsApps alias), whose Linux shell can do neither. The first other
/// bash.exe on PATH wins, else the one Git for Windows ships beside `git`.
fn findBash(b: *std.Build) ?[]const u8 {
    if (b.graph.host.result.os.tag != .windows) return "bash";
    const io = b.graph.io;
    if (b.graph.environ_map.get("PATH")) |path| {
        var dirs = std.mem.tokenizeScalar(u8, path, ';');
        while (dirs.next()) |raw_dir| {
            const dir = std.mem.trimEnd(u8, raw_dir, "\\/");
            const base = std.fs.path.basenameWindows(dir);
            if (std.ascii.eqlIgnoreCase(base, "System32") or std.ascii.eqlIgnoreCase(base, "WindowsApps")) continue;
            const candidate = b.pathJoin(&.{ dir, "bash.exe" });
            std.Io.Dir.accessAbsolute(io, candidate, .{}) catch continue;
            return candidate;
        }
    }
    // Git for Windows: <root>\cmd\git.exe or <root>\mingw64\bin\git.exe, with
    // the bash launcher at <root>\bin\bash.exe.
    const git = b.findProgram(&.{"git"}, &.{}) catch return null;
    var root = std.fs.path.dirnameWindows(git);
    for (0..3) |_| {
        const dir = root orelse return null;
        const candidate = b.pathJoin(&.{ dir, "bin", "bash.exe" });
        if (std.Io.Dir.accessAbsolute(io, candidate, .{})) |_| return candidate else |_| {}
        root = std.fs.path.dirnameWindows(dir);
    }
    return null;
}

/// `<bash> <script> --lake <lake>`, with an empty pipe for stdin. A Run step
/// with output-file arguments gets stdin and stdout "ignored", which Zig 0.16
/// realises on Windows as one shared \Device\Null handle in both slots; the
/// MSYS runtime behind Git Bash makes stderr distinct from stdout but not
/// stdin. The first `$(...)` then closes the shared handle, and every native
/// program started in a later command substitution inherits a dead or reused
/// stdin: the elan `lake` proxy failed with "The handle is invalid (os error
/// 6)" or "The request is not supported (os error 50)", and MSYS tools with
/// EBADF (#180).
fn addKernelScript(b: *std.Build, bash: []const u8, name: []const u8, script: []const u8, lake: []const u8) *std.Build.Step.Run {
    const run = b.addSystemCommand(&.{bash});
    run.setName(name);
    run.setStdIn(.{ .bytes = "" });
    run.addFileArg(b.path(script));
    // An argument, not setEnvironmentVariable: setting one variable copies the
    // whole environment into the cache key, and the kernels (with their
    // timestamped receipt) would rebuild whenever any variable changed.
    run.addArgs(&.{ "--lake", lake });
    return run;
}

/// Every source the kernels are built from, so the cached build reruns exactly
/// when one of them changes. `.lake` holds Lake's own products and is skipped.
fn addLeanSourceInputs(b: *std.Build, run: *std.Build.Step.Run) void {
    run.addFileInput(b.path("scripts/check_kernel_self_contained.py"));
    const root = "control-plane/lean";
    var dir = b.build_root.handle.openDir(b.graph.io, root, .{
        .iterate = true,
        .follow_symlinks = false,
    }) catch |err| std.debug.panic("cannot scan {s}: {t}", .{ root, err });
    defer dir.close(b.graph.io);
    var walker = dir.walkSelectively(b.allocator) catch @panic("OOM");
    defer walker.deinit();
    while (walker.next(b.graph.io) catch |err|
        std.debug.panic("cannot enumerate {s}: {t}", .{ root, err })) |entry|
    {
        switch (entry.kind) {
            .directory => if (!std.mem.eql(u8, entry.basename, ".lake"))
                walker.enter(b.graph.io, entry) catch |err|
                    std.debug.panic("cannot enter {s}/{s}: {t}", .{ root, entry.path, err }),
            .file => run.addFileInput(b.path(b.fmt("{s}/{s}", .{ root, entry.path }))),
            else => {},
        }
    }
}

/// Builds both kernels with their own scripts (axiom audit + native smoke +
/// provenance sidecar) into cached outputs and installs them, sidecars
/// included, at `<prefix>/libexec/metacodes` — the layout the executable
/// resolves adjacent kernels from. A kernel the operator already supplies via
/// `METACODES_TEST_<KIND>_KERNEL_PATH` is left to that variable.
fn stageLeanKernels(
    b: *std.Build,
    mode: LeanKernelsMode,
    target: std.Build.ResolvedTarget,
    stage_step: *std.Build.Step,
) StagedLeanKernels {
    if (mode == .off) {
        stage_step.dependOn(&b.addFail("kernels:stage is disabled by -Dlean-kernels=off").step);
        return .{};
    }
    const host = b.graph.host.result;
    const unavailable: ?[]const u8 = if (target.result.os.tag != host.os.tag or target.result.cpu.arch != host.cpu.arch)
        "Lean kernels are native host executables; this build targets another platform"
    else if (findLake(b) == null)
        "no Lean toolchain: set LAKE, put lake on PATH, or install elan (~/.elan/bin/lake)"
    else if (findBash(b) == null)
        "no Git Bash: the kernel scripts need Git for Windows' bash.exe on PATH or beside git (WSL's bash cannot build a Windows kernel)"
    else
        null;
    if (unavailable) |reason| {
        const fail = &b.addFail(b.fmt("kernels:stage: {s}", .{reason})).step;
        stage_step.dependOn(fail);
        if (mode == .auto) return .{};
        // -Dlean-kernels=on: every wired test run that would have needed a
        // staged kernel inherits the failure instead of skipping.
        const env = &b.graph.environ_map;
        return .{
            .formal = if (env.get("METACODES_TEST_FORMAL_KERNEL_PATH") != null) null else .{
                .install_step = fail,
                .installed_path = "",
                .path_variable = "METACODES_TEST_FORMAL_KERNEL_PATH",
            },
            .project = if (env.get("METACODES_TEST_PROJECT_KERNEL_PATH") != null) null else .{
                .install_step = fail,
                .installed_path = "",
                .path_variable = "METACODES_TEST_PROJECT_KERNEL_PATH",
            },
        };
    }
    const lake = findLake(b).?;
    const bash = findBash(b).?;
    const dir: std.Build.InstallDir = .{ .custom = "libexec/metacodes" };
    // The executable resolves `<prefix>/libexec/metacodes/<kernel>[.exe]`
    // (packages/base/src/util/toolchain.zig); the scripts run under Git Bash on Windows.
    const exe_suffix = if (target.result.os.tag == .windows) ".exe" else "";
    const formal_name = b.fmt("metacodes-formal-kernel{s}", .{exe_suffix});
    const project_name = b.fmt("metacodes-project-kernel{s}", .{exe_suffix});

    const formal = addKernelScript(b, bash, "build formal kernel", "scripts/build-formal-kernel.sh", lake);
    const formal_bin = formal.addOutputFileArg(formal_name);
    const formal_provenance = formal.addOutputFileArg(b.fmt("{s}.provenance.json", .{formal_name}));
    const formal_receipt = formal.addOutputFileArg(b.fmt("{s}.build-receipt.json", .{formal_name}));
    addLeanSourceInputs(b, formal);

    const project = addKernelScript(b, bash, "build project kernel", "scripts/build-project-harness-kernel.sh", lake);
    const project_bin = project.addOutputFileArg(project_name);
    const project_provenance = project.addOutputFileArg(b.fmt("{s}.provenance.json", .{project_name}));
    addLeanSourceInputs(b, project);
    // Both scripts drive Lake in the same control-plane/lean/.lake.
    project.step.dependOn(&formal.step);

    const install_formal = b.addInstallFileWithDir(formal_bin, dir, formal_name);
    const install_formal_provenance = b.addInstallFileWithDir(formal_provenance, dir, b.fmt("{s}.provenance.json", .{formal_name}));
    const install_formal_receipt = b.addInstallFileWithDir(formal_receipt, dir, b.fmt("{s}.build-receipt.json", .{formal_name}));
    install_formal.step.dependOn(&install_formal_provenance.step);
    install_formal.step.dependOn(&install_formal_receipt.step);
    const install_project = b.addInstallFileWithDir(project_bin, dir, project_name);
    const install_project_provenance = b.addInstallFileWithDir(project_provenance, dir, b.fmt("{s}.provenance.json", .{project_name}));
    install_project.step.dependOn(&install_project_provenance.step);
    stage_step.dependOn(&install_formal.step);
    stage_step.dependOn(&install_project.step);

    const env = &b.graph.environ_map;
    return .{
        .formal = if (env.get("METACODES_TEST_FORMAL_KERNEL_PATH") != null) null else .{
            .install_step = &install_formal.step,
            .installed_path = b.getInstallPath(dir, formal_name),
            .path_variable = "METACODES_TEST_FORMAL_KERNEL_PATH",
        },
        .project = if (env.get("METACODES_TEST_PROJECT_KERNEL_PATH") != null) null else .{
            .install_step = &install_project.step,
            .installed_path = b.getInstallPath(dir, project_name),
            .path_variable = "METACODES_TEST_PROJECT_KERNEL_PATH",
        },
    };
}

const aggregate_test_exclusions = [_][]const u8{
    // Has a dedicated ABI artifact/consumer gate with a different module graph.
    "component/agentcore_abi_test.zig",
    // Consumes AgentCore wrapper modules (session_budget/mcp_session/
    // model_skill_tool) through metacodes-core (lib.zig root). The aggregate
    // suite imports cc (main.zig root); one compilation cannot own the same
    // src files under both roots, so this file gets its own module graph.
    "component/tool_dispatcher_metadata_test.zig",
};

fn isListed(list: []const []const u8, path: []const u8) bool {
    for (list) |item| {
        if (std.mem.eql(u8, path, item)) return true;
    }
    return false;
}

fn countAggregateImport(source: []const u8, expected_line: []const u8) usize {
    var count: usize = 0;
    var lines = std.mem.splitScalar(u8, source, '\n');
    while (lines.next()) |line| {
        if (std.mem.eql(u8, std.mem.trim(u8, line, " \t\r"), expected_line)) {
            count = std.math.add(usize, count, 1) catch @panic("integration inventory count overflow");
        }
    }
    return count;
}

const AggregateRoot = struct { dir: []const u8, prefix: []const u8 };

/// Fail during build-graph construction if a new component/integration test
/// is not wired into its aggregate suite. The old one-artifact-per-file graph
/// discovered new files implicitly; aggregation is much faster, but needs this
/// explicit guard so the speedup can never silently reduce coverage.
fn validateAggregateTestInventory(b: *std.Build) void {
    validateSuiteInventory(b, "tests/integration_suite.zig", &.{
        .{ .dir = "tests/component", .prefix = "component" },
        .{ .dir = "tests/integration", .prefix = "integration" },
    }, &aggregate_test_exclusions);
    validateSuiteInventory(b, "apps/cli/tests/suite.zig", &.{
        .{ .dir = "apps/cli/tests/component", .prefix = "component" },
    }, &.{});
    for (aggregate_test_exclusions) |excluded| {
        const path = b.fmt("tests/{s}", .{excluded});
        const stat = b.build_root.handle.statFile(b.graph.io, path, .{
            .follow_symlinks = false,
        }) catch |err| std.debug.panic("dedicated test exclusion is missing: {s}: {t}", .{ path, err });
        if (stat.kind != .file) std.debug.panic("dedicated test exclusion is not a regular file: {s}", .{path});
    }
}

fn validateSuiteInventory(
    b: *std.Build,
    inventory: []const u8,
    roots: []const AggregateRoot,
    exclusions: []const []const u8,
) void {
    const suite = b.build_root.handle.readFileAlloc(
        b.graph.io,
        inventory,
        b.allocator,
        .limited(1024 * 1024),
    ) catch |err| std.debug.panic("cannot read aggregate test inventory {s}: {t}", .{ inventory, err });

    for (roots) |root| {
        var dir = b.build_root.handle.openDir(b.graph.io, root.dir, .{
            .iterate = true,
            .follow_symlinks = false,
        }) catch |err| std.debug.panic("cannot scan {s}: {t}", .{ root.dir, err });
        defer dir.close(b.graph.io);
        var walker = dir.walk(b.allocator) catch |err|
            std.debug.panic("cannot walk {s}: {t}", .{ root.dir, err });
        defer walker.deinit();

        while (walker.next(b.graph.io) catch |err|
            std.debug.panic("cannot enumerate {s}: {t}", .{ root.dir, err })) |entry|
        {
            const kind = if (entry.kind == .unknown)
                (entry.dir.statFile(b.graph.io, entry.basename, .{ .follow_symlinks = false }) catch |err|
                    std.debug.panic("cannot stat {s}/{s}: {t}", .{ root.dir, entry.path, err })).kind
            else
                entry.kind;
            if (kind != .file or !std.mem.endsWith(u8, entry.basename, "_test.zig")) continue;
            const path = b.fmt("{s}/{s}", .{ root.prefix, entry.path });
            std.mem.replaceScalar(u8, path, '\\', '/');
            const expected_line = b.fmt("_ = @import(\"{s}\");", .{path});
            const occurrences = countAggregateImport(suite, expected_line);
            if (isListed(exclusions, path)) {
                if (occurrences != 0) std.debug.panic(
                    "dedicated test {s} must not also appear in {s}",
                    .{ path, inventory },
                );
            } else if (occurrences != 1) {
                std.debug.panic(
                    "{s} requires exactly one @import for {s}; found {}",
                    .{ inventory, path, occurrences },
                );
            }
        }
    }
}

fn agentcoreRustTarget(target: std.Target) ?[]const u8 {
    if (target.os.tag == .windows) {
        if (target.cpu.arch == .x86_64) return switch (target.abi) {
            .msvc => "x86_64-pc-windows-msvc",
            .gnu => "x86_64-pc-windows-gnu",
            else => null,
        };
        if (target.cpu.arch == .aarch64) return switch (target.abi) {
            .msvc => "aarch64-pc-windows-msvc",
            .gnu => "aarch64-pc-windows-gnullvm",
            else => null,
        };
    }
    if (target.cpu.arch == .x86_64 and target.os.tag == .linux and target.abi == .gnu)
        return "x86_64-unknown-linux-gnu";
    if (target.cpu.arch == .aarch64 and target.os.tag == .linux and target.abi == .gnu)
        return "aarch64-unknown-linux-gnu";
    if (target.cpu.arch == .x86_64 and target.os.tag == .macos) return "x86_64-apple-darwin";
    if (target.cpu.arch == .aarch64 and target.os.tag == .macos) return "aarch64-apple-darwin";
    return null;
}

const AgentCoreAbiModuleOptions = struct {
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    strip: bool,
    types_mod: *std.Build.Module,
    protocol_mod: *std.Build.Module,
};

/// Create a fresh AgentCore ABI module for one artifact policy. Tests and the
/// distributable library deliberately use distinct module instances: strip is
/// a delivery concern and must never leak into in-tree test executables.
fn createAgentCoreAbiModule(b: *std.Build, options: AgentCoreAbiModuleOptions) *std.Build.Module {
    const mod = b.createModule(.{
        .root_source_file = b.path("packages/agentcore/abi_v1.zig"),
        .target = options.target,
        .optimize = options.optimize,
        .strip = options.strip,
        .link_libc = true,
    });
    addHl(b, mod);
    addAgentCorePackages(b, mod);
    mod.addImport("metask_agentcore_types", options.types_mod);
    mod.addImport("metask_agentcore_protocol", options.protocol_mod);
    if (options.target.result.os.tag == .windows)
        mod.linkSystemLibrary("advapi32", .{ .use_pkg_config = .no });
    if (options.target.result.os.tag == .windows and options.target.result.abi == .msvc)
        mod.addCSourceFile(.{ .file = b.path("packages/agentcore/windows_msvc_crt_shims.c"), .flags = &.{"-std=c11"} });
    if (options.target.result.os.tag == .windows and options.target.result.abi == .gnu)
        mod.addCSourceFile(.{ .file = b.path("packages/agentcore/windows_gnu_crt_shims.c"), .flags = &.{"-std=c11"} });
    return mod;
}

/// src/lib.zig, the whole metacodes-core graph. Its suite compiles every
/// declaration (`refAllDecls`), so a green build also proves that the library
/// never reaches the UI layer.
fn createCoreModule(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
) *std.Build.Module {
    const mod = b.createModule(.{
        .root_source_file = b.path("src/lib.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    addHl(b, mod);
    addPackages(b, mod, false);
    return mod;
}

/// The complete metacodes-core suite as one test executable whose tests
/// scripts/sharded_test_runner.zig partitions deterministically. `test:lib`
/// builds it at the invocation's -Doptimize and `gate:pr` at ReleaseSafe; both
/// come from here, so at equal optimize they are one compilation.
fn addCoreSuite(
    b: *std.Build,
    name: []const u8,
    root_module: *std.Build.Module,
    tfilter: ?[]const u8,
) *std.Build.Step.Compile {
    return b.addTest(.{
        .name = name,
        .root_module = root_module,
        .filters = if (tfilter) |filter_text| &.{filter_text} else &.{},
        .test_runner = .{
            .path = b.path("scripts/sharded_test_runner.zig"),
            .mode = .simple,
        },
    });
}

fn packageTestModule(
    b: *std.Build,
    index: usize,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
) *std.Build.Module {
    const mod = b.createModule(.{
        .root_source_file = packageRoot(b, index),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    const modules = packageModules(b, false);
    wirePackageFile(b, mod, index, modules[0..index], false);
    return mod;
}

const CoreSuite = struct {
    compile: *std.Build.Step.Compile,
    shards: u8,
};

/// The core suite is one test executable per lower package, rooted at the
/// package's own module, plus `src/lib.zig`: a test only runs in the module
/// that owns its file. `coding` holds most of the tests and takes the shards.
fn addCoreSuites(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    facade: *std.Build.Module,
    tfilter: ?[]const u8,
    shards: u8,
) [lower_packages.len + 1]CoreSuite {
    var suites: [lower_packages.len + 1]CoreSuite = undefined;
    for (lower_packages, 0..) |name, index| {
        suites[index] = .{
            .compile = addCoreSuite(b, b.fmt("metacodes-{s}-test", .{name}), packageTestModule(b, index, target, optimize), tfilter),
            .shards = if (std.mem.eql(u8, name, "coding")) shards else 1,
        };
    }
    suites[lower_packages.len] = .{ .compile = addCoreSuite(b, "metacodes-core-test", facade, tfilter), .shards = 1 };
    return suites;
}

fn addCoreSuitesRun(
    b: *std.Build,
    name: []const u8,
    suites: []const CoreSuite,
    reporter: *std.Build.Step.Compile,
    lean_kernels: StagedLeanKernels,
) *std.Build.Step {
    const step = b.allocator.create(std.Build.Step) catch @panic("OOM");
    step.* = .init(.{ .id = .custom, .name = name, .owner = b });
    for (suites) |suite| step.dependOn(addCoreSuiteRun(b, suite.compile, suite.shards, reporter, lean_kernels));
    return step;
}

/// Runs `suite` as `shards` processes that each execute only their own
/// partition. The returned step is the reporter, which accepts the captured
/// reports only when together they cover exactly the compiled test inventory.
fn addCoreSuiteRun(
    b: *std.Build,
    suite: *std.Build.Step.Compile,
    shards: u8,
    reporter: *std.Build.Step.Compile,
    lean_kernels: StagedLeanKernels,
) *std.Build.Step {
    const reports = b.allocator.alloc(std.Build.LazyPath, shards) catch @panic("OOM");
    for (reports, 0..) |*report, shard_index| {
        const run_shard = addTestRunArtifact(b, suite);
        // captureStdOut would otherwise make the Run step cacheable. A test
        // gate must execute on every invocation; cached reports are evidence
        // from an earlier repository/environment state, not current feedback.
        run_shard.has_side_effects = true;
        run_shard.setEnvironmentVariable("METACODES_TEST_SHARD_COUNT", b.fmt("{}", .{shards}));
        run_shard.setEnvironmentVariable("METACODES_TEST_SHARD_INDEX", b.fmt("{}", .{shard_index}));
        run_shard.expectExitCode(0);
        wireLeanKernelTestInputs(run_shard, lean_kernels);
        report.* = run_shard.captureStdOut(.{
            .basename = b.fmt("{s}-shard-{}.txt", .{ suite.name, shard_index }),
        });
    }
    const run_reporter = b.addRunArtifact(reporter);
    for (reports) |report| run_reporter.addFileArg(report);
    return &run_reporter.step;
}

/// One compilation of a component/integration inventory (tests/integration_suite.zig,
/// apps/cli/tests/suite.zig) whose tests scripts/sharded_test_runner.zig partitions.
fn addAggregateSuite(
    b: *std.Build,
    name: []const u8,
    root_module: *std.Build.Module,
    tfilter: ?[]const u8,
) *std.Build.Step.Compile {
    return b.addTest(.{
        .name = name,
        .root_module = root_module,
        .filters = if (tfilter) |filter_text| &.{filter_text} else &.{},
        .test_runner = .{
            .path = b.path("scripts/sharded_test_runner.zig"),
            .mode = .simple,
        },
    });
}

/// What every process of an aggregate suite runs against: the installed CLI,
/// the test probes, and the staged TinyKG, Lean kernels and ripgrep.
const AggregateSuiteInputs = struct {
    cli_bin: []const u8,
    installs: []const *std.Build.Step,
    tinykg: ?StagedTinyKg,
    tinykgd: ?StagedTinyKgd,
    lean_kernels: StagedLeanKernels,
    ripgrep: RipgrepBundleInfo,
};

fn wireAggregateSuiteInputs(b: *std.Build, run: *std.Build.Step.Run, inputs: AggregateSuiteInputs) void {
    run.setEnvironmentVariable("METACODES_TEST_CLI_BIN", inputs.cli_bin);
    for (inputs.installs) |install| run.step.dependOn(install);
    wireTinyKgTestInput(run, inputs.tinykg);
    wireTinyKgdTestInput(run, inputs.tinykgd);
    wireLeanKernelTestInputs(run, inputs.lean_kernels);
    wirePinnedRipgrepTestInput(b, run, inputs.ripgrep);
}

/// Runs an aggregate suite as `shards` processes; the returned step is the
/// reporter, which accepts the reports only when together they cover exactly
/// the compiled test inventory.
fn addAggregateSuiteRun(
    b: *std.Build,
    suite: *std.Build.Step.Compile,
    source_root: []const u8,
    shards: u8,
    reporter: *std.Build.Step.Compile,
    inputs: AggregateSuiteInputs,
) *std.Build.Step {
    const reports = b.allocator.alloc(std.Build.LazyPath, shards) catch @panic("OOM");
    for (reports, 0..) |*report, shard_index| {
        const run_shard = addTestRunArtifact(b, suite);
        run_shard.has_side_effects = true;
        run_shard.setEnvironmentVariable("METACODES_TEST_SHARD_COUNT", b.fmt("{}", .{shards}));
        run_shard.setEnvironmentVariable("METACODES_TEST_SHARD_INDEX", b.fmt("{}", .{shard_index}));
        run_shard.setEnvironmentVariable("METACODES_TEST_SOURCE_ROOT", source_root);
        run_shard.expectExitCode(0);
        wireAggregateSuiteInputs(b, run_shard, inputs);
        report.* = run_shard.captureStdOut(.{
            .basename = b.fmt("{s}-shard-{}.txt", .{ suite.name, shard_index }),
        });
    }
    const run_reporter = b.addRunArtifact(reporter);
    for (reports) |report| run_reporter.addFileArg(report);
    return &run_reporter.step;
}

pub fn build(b: *std.Build) void {
    validateAggregateTestInventory(b);
    // The System-One advisor is on only where a service is named (#474: the CLI
    // no longer takes a built-in one), and a developer's shell may name one.
    // Every step this build runs — test binaries, the product they spawn, the
    // Python suites — must not consult it: its answers would steer recall from
    // a machine outside the test, and the test's state would leave it. Run
    // steps without their own environment use this map, and
    // setEnvironmentVariable starts from a copy of it, so one entry covers
    // all; set before any step copies it.
    // `off`, not an empty value: Windows cannot be relied on to pass one.
    b.graph.environ_map.put("METACODES_JEV_URL", "off") catch @panic("OOM");
    // Tests isolate the product with a temporary HOME, but `CODEX_HOME` names
    // an absolute directory that a temporary HOME does not move: left in place,
    // every App a test builds would load the developer's Codex Skills and start
    // the MCP servers in its config.toml (doc/SKILLS_AND_MCP.md).
    _ = b.graph.environ_map.orderedRemove("CODEX_HOME");
    const target = b.standardTargetOptions(.{});
    const target_was_explicit = b.user_input_options.contains("target");
    const optimize = b.standardOptimizeOption(.{});
    g_formal_kernel_sha256 = b.option([]const u8, "formal-kernel-sha256", "SHA-256 of the adjacent formal governance kernel");
    if (g_formal_kernel_sha256) |value| if (!isLowerSha256(value))
        @panic("-Dformal-kernel-sha256 must be 64 lowercase hex characters");
    g_project_kernel_sha256 = b.option([]const u8, "project-kernel-sha256", "SHA-256 of the adjacent project governance kernel");
    if (g_project_kernel_sha256) |value| if (!isLowerSha256(value))
        @panic("-Dproject-kernel-sha256 must be 64 lowercase hex characters");
    // TinyKG source remains outside the Metacodes graph. Normal builds select a
    // checked-in, manifest-pinned target binary. A maintainer may override it
    // with an absolute path plus digest. Native staging validates version and a
    // fresh store; cross staging validates digest, format, arch, and version bytes.
    const tinykg_input = tinyKgBinaryInput(b, target.result);
    const release_layout = b.option(
        bool,
        "release-layout",
        "Record the release runtime layout in the build identity (#47; the layout's asset resolution lands in a later stage)",
    ) orelse false;
    // A Linux release unit ships a stripped executable and, as a separate
    // asset, its debug symbols (doc/RELEASE_RUNNER.md, "Debug symbols"): the
    // executable is linked once with DWARF and a build ID, then split with
    // binutils' objcopy, so the stripped file and `metacodes.debug` come from
    // the same link and name each other (.gnu_debuglink and the build ID).
    // `zig objcopy --extract-to` reports "unimplemented" for this executable
    // in Zig 0.16, hence the external tool.
    const release_symbols = b.option(
        bool,
        "release-symbols",
        "Split the release executable's debug symbols into metacodes.debug with objcopy (Linux, -Drelease-layout=true)",
    ) orelse false;
    const objcopy_tool = b.option([]const u8, "objcopy", "objcopy used by -Drelease-symbols (default: objcopy on PATH)") orelse "objcopy";
    // One options module per app module, because each reports its own
    // optimize mode; git is asked once.
    const build_identity = gitIdentity(b);
    const build_info = buildInfoOptions(b, target.result, .ReleaseSmall, release_layout, tinykg_input, build_identity);
    const debug_build_info = buildInfoOptions(b, target.result, .Debug, release_layout, tinykg_input, build_identity);
    const tfilter = b.option([]const u8, "tfilter", "test filter");
    const lib_test_shards = b.option(u8, "lib-test-shards", "Parallel metacodes-core test shards (1-64)") orelse 4;
    if (lib_test_shards == 0 or lib_test_shards > 64) @panic("-Dlib-test-shards must be between 1 and 64");
    const integration_test_shards = b.option(u8, "integration-test-shards", "Parallel component/integration test shards (1-64)") orelse 8;
    if (integration_test_shards == 0 or integration_test_shards > 64) @panic("-Dintegration-test-shards must be between 1 and 64");
    const agentcore_strip = b.option(bool, "agentcore-strip", "Strip AgentCore library debug information") orelse (optimize != .Debug);

    // 固定产出两个二进制：metacodes (ReleaseSmall) 和 metacodes-debug (Debug)。
    // 不受 -Doptimize 影响，一次 build 同时得到发布版和调试版。
    const release_mod = b.createModule(.{
        .root_source_file = b.path("apps/cli/src/main.zig"),
        .target = target,
        .optimize = .ReleaseSmall,
        .link_libc = true,
        // No .eh_frame on Linux: 300 KB the stripped executable never reads.
        // std prints no panic stack trace without debug info, and nothing
        // imports an unwinder. Frame pointers stay, so `perf --call-graph=fp`
        // still walks the stack. gdb unwinds a core with metacodes.debug from
        // -Drelease-symbols, whose DWARF keeps .debug_frame
        // (doc/PERF_MEMORY_PRINCIPLES.md §3f). Windows x64 needs its unwind
        // data for SEH; macOS is left as is.
        .unwind_tables = if (target.result.os.tag == .linux) std.builtin.UnwindTables.none else null,
        // With symbols the link keeps DWARF for the split below. apps/cli/src/main.zig
        // turns stack tracing off for every ReleaseSmall build, which DWARF
        // would otherwise switch on (~100 KB), so the code stays within a few
        // bytes of a stripped link's.
        .strip = if (release_symbols) false else null,
    });
    release_mod.addOptions("build_info", build_info);
    addAppInternal(b, release_mod, false);
    const exe = b.addExecutable(.{
        .name = "metacodes",
        .root_module = release_mod,
    });
    // What installs bin/metacodes: the linked executable, or with
    // -Drelease-symbols its stripped half; `debug_file` is the other half,
    // for the symbols archive (release:archive).
    const cli_install: struct { step: *std.Build.Step, debug_file: ?std.Build.LazyPath } = if (release_symbols) blk: {
        if (target.result.os.tag != .linux)
            break :blk .{ .step = &b.addFail("-Drelease-symbols splits ELF symbols with objcopy: Linux targets only").step, .debug_file = null };
        exe.build_id = .sha1;
        const keep_debug = b.addSystemCommand(&.{ objcopy_tool, "--only-keep-debug" });
        keep_debug.addArtifactArg(exe);
        const debug_file = keep_debug.addOutputFileArg("metacodes.debug");
        // --add-gnu-debuglink records the symbol file's basename and CRC-32.
        const strip_cmd = b.addSystemCommand(&.{ objcopy_tool, "--strip-all" });
        strip_cmd.addPrefixedFileArg("--add-gnu-debuglink=", debug_file);
        strip_cmd.addArtifactArg(exe);
        const stripped = strip_cmd.addOutputFileArg("metacodes");
        break :blk .{ .step = &b.addInstallBinFile(stripped, exe.out_filename).step, .debug_file = debug_file };
    } else .{ .step = &b.addInstallArtifact(exe, .{}).step, .debug_file = null };
    const install_cli = cli_install.step;
    b.getInstallStep().dependOn(install_cli);

    // A small trusted executor opens native tool files inside the platform
    // sandbox and passes the resulting fd back. Library hosts receive the
    // same helper in their bundle; neither path depends on Python or PATH.
    const sandbox_helper_mod = b.createModule(.{
        .root_source_file = b.path("packages/guard/src/sandbox_helper_root.zig"),
        .target = target,
        .optimize = .ReleaseSafe,
        .link_libc = true,
    });
    addPackageFileImports(b, sandbox_helper_mod, "guard");
    const sandbox_helper_exe = b.addExecutable(.{
        .name = "metacodes-fs-helper",
        .root_module = sandbox_helper_mod,
    });
    const install_sandbox_helper = b.addInstallArtifact(sandbox_helper_exe, .{ .pdb_dir = .disabled });
    g_sandbox_helper_install = &install_sandbox_helper.step;
    g_sandbox_helper_path = b.getInstallPath(.bin, sandbox_helper_exe.out_filename);
    b.getInstallStep().dependOn(&install_sandbox_helper.step);
    const sandbox_helper_step = b.step("sandbox:helper", "Build and install the native filesystem sandbox helper");
    sandbox_helper_step.dependOn(&install_sandbox_helper.step);

    // E3 causal evaluation only: same product root/provider/agent/tool path,
    // but formal blocks are observed rather than actuated.  There is no env or
    // CLI switch and this artifact is deliberately absent from default install.
    const project_harness_shadow_mod = b.createModule(.{
        .root_source_file = b.path("apps/cli/src/main.zig"),
        .target = target,
        .optimize = .ReleaseSmall,
        .link_libc = true,
    });
    addAppInternal(b, project_harness_shadow_mod, true);
    const project_harness_shadow_exe = b.addExecutable(.{
        .name = "metacodes-project-harness-shadow",
        .root_module = project_harness_shadow_mod,
    });
    const install_project_harness_shadow = b.addInstallArtifact(
        project_harness_shadow_exe,
        .{ .dest_dir = .{ .override = .{ .custom = "eval/bin" } } },
    );
    const project_harness_shadow_step = b.step(
        "eval:project-harness-shadow",
        "Build the compile-time-bound E3 shadow app (not a production install artifact)",
    );
    project_harness_shadow_step.dependOn(&install_project_harness_shadow.step);

    var staged_tinykg: ?StagedTinyKg = null;
    var staged_tinykgd: ?StagedTinyKgd = null;
    const tinykg_stage_step = b.step("tinykg:stage", "Validate and install the selected TinyKG binary");
    switch (tinykg_input) {
        .disabled => tinykg_stage_step.dependOn(&b.addFail(
            "tinykg:stage is disabled by -Dtinykg-bundled=false or legacy -Dtinykg=false",
        ).step),
        .unavailable => tinykg_stage_step.dependOn(&b.addFail(
            "the checked-in TinyKG bundle does not support this target; use a native explicit -Dtinykg-bin/-Dtinykg-sha256 override",
        ).step),
        .bundled => |input| {
            const python = if (@import("builtin").os.tag == .windows) "python" else "python3";
            const stage = b.addSystemCommand(&.{ python, "scripts/stage_tinykg_binary.py", "bundled", "--binary" });
            stage.addFileArg(b.path(input.path));
            stage.addArgs(&.{"--manifest"});
            stage.addFileArg(b.path("vendor/tinykg/manifest.json"));
            stage.addArgs(&.{
                "--bundle-key",
                input.key,
                "--expected-sha256",
                input.sha256,
                "--target-family",
                input.target_family,
            });
            const host_bundle = bundledTinyKgForTarget(b, b.graph.host.result, "cli");
            if (host_bundle != null and std.mem.eql(u8, host_bundle.?.key, input.key)) {
                stage.addArg("--runtime-probe");
            }
            stage.addArgs(&.{"--contract"});
            stage.addFileArg(b.path("deps/tinykg.json"));
            stage.addArgs(&.{
                "--target",
                target.result.zigTriple(b.allocator) catch @panic("OOM"),
                "--output",
            });
            const bin_name = if (target.result.os.tag == .windows) "tinykg.exe" else "tinykg";
            const staged_binary = stage.addOutputFileArg(bin_name);
            stage.addArg("--receipt");
            const staged_receipt = stage.addOutputFileArg("tinykg.provenance.json");
            const install_binary = b.addInstallFileWithDir(
                staged_binary,
                .{ .custom = "vendor/tinykg" },
                bin_name,
            );
            const install_receipt = b.addInstallFileWithDir(
                staged_receipt,
                .{ .custom = "vendor/tinykg" },
                "tinykg.provenance.json",
            );
            b.getInstallStep().dependOn(&install_binary.step);
            b.getInstallStep().dependOn(&install_receipt.step);
            tinykg_stage_step.dependOn(&install_binary.step);
            tinykg_stage_step.dependOn(&install_receipt.step);
            staged_tinykg = .{
                .install_step = &install_binary.step,
                .artifact = staged_binary,
                .installed_path = b.getInstallPath(.{ .custom = "vendor/tinykg" }, bin_name),
                .source_sha256 = input.sha256,
            };
            if (bundledTinyKgForTarget(b, target.result, "daemon")) |daemon| {
                const daemon_stage = b.addSystemCommand(&.{ python, "scripts/stage_tinykg_binary.py", "bundled", "--binary" });
                const daemon_path = b.path(daemon.path);
                daemon_stage.addFileArg(daemon_path);
                daemon_stage.addArgs(&.{"--manifest"});
                daemon_stage.addFileArg(b.path("vendor/tinykg/manifest.json"));
                daemon_stage.addArgs(&.{ "--bundle-key", daemon.key, "--expected-sha256", daemon.sha256, "--target-family", daemon.target_family, "--role", "daemon" });
                if (bundledTinyKgForTarget(b, b.graph.host.result, "daemon")) |host_daemon| if (std.mem.eql(u8, host_daemon.key, daemon.key)) daemon_stage.addArg("--runtime-probe");
                daemon_stage.addArg("--contract");
                daemon_stage.addFileArg(b.path("deps/tinykg.json"));
                daemon_stage.addArgs(&.{ "--target", target.result.zigTriple(b.allocator) catch @panic("OOM"), "--output" });
                const daemon_name = if (target.result.os.tag == .windows) "tinykgd.exe" else "tinykgd";
                const staged_daemon = daemon_stage.addOutputFileArg(daemon_name);
                daemon_stage.addArg("--receipt");
                const staged_daemon_receipt = daemon_stage.addOutputFileArg("tinykgd.provenance.json");
                const install_daemon = b.addInstallFileWithDir(staged_daemon, .{ .custom = "vendor/tinykg" }, daemon_name);
                const install_daemon_receipt = b.addInstallFileWithDir(staged_daemon_receipt, .{ .custom = "vendor/tinykg" }, "tinykgd.provenance.json");
                // Not part of the default (development) install step; the
                // release layout ships it (`release:stage`, manifest v2), and
                // `tinykg:stage` plus the test wiring stage it everywhere else.
                tinykg_stage_step.dependOn(&install_daemon.step);
                tinykg_stage_step.dependOn(&install_daemon_receipt.step);
                staged_tinykgd = .{ .install_step = &install_daemon.step, .receipt_install_step = &install_daemon_receipt.step, .artifact = staged_daemon, .installed_path = b.getInstallPath(.{ .custom = "vendor/tinykg" }, daemon_name), .source_sha256 = daemon.sha256 };
            }
        },
        .explicit => |input| {
            if (target.result.os.tag != b.graph.host.result.os.tag or
                target.result.cpu.arch != b.graph.host.result.cpu.arch or
                target.result.abi != b.graph.host.result.abi)
            {
                @panic("a TinyKG binary can only be staged on its native target runner");
            }
            const python = if (@import("builtin").os.tag == .windows) "python" else "python3";
            const stage = b.addSystemCommand(&.{ python, "scripts/stage_tinykg_binary.py", "explicit", "--binary" });
            stage.addFileArg(.{ .cwd_relative = input.path });
            stage.addArgs(&.{ "--expected-sha256", input.sha256, "--contract" });
            stage.addFileArg(b.path("deps/tinykg.json"));
            stage.addArgs(&.{
                "--target",
                target.result.zigTriple(b.allocator) catch @panic("OOM"),
                "--output",
            });
            const bin_name = if (target.result.os.tag == .windows) "tinykg.exe" else "tinykg";
            const staged_binary = stage.addOutputFileArg(bin_name);
            stage.addArg("--receipt");
            const staged_receipt = stage.addOutputFileArg("tinykg.provenance.json");
            const install_binary = b.addInstallFileWithDir(
                staged_binary,
                .{ .custom = "vendor/tinykg" },
                bin_name,
            );
            const install_receipt = b.addInstallFileWithDir(
                staged_receipt,
                .{ .custom = "vendor/tinykg" },
                "tinykg.provenance.json",
            );
            b.getInstallStep().dependOn(&install_binary.step);
            b.getInstallStep().dependOn(&install_receipt.step);
            tinykg_stage_step.dependOn(&install_binary.step);
            tinykg_stage_step.dependOn(&install_receipt.step);
            staged_tinykg = .{
                .install_step = &install_binary.step,
                .artifact = staged_binary,
                .installed_path = b.getInstallPath(.{ .custom = "vendor/tinykg" }, bin_name),
                .source_sha256 = input.sha256,
            };
        },
    }

    // ── Lean governance kernels (scripts/install.sh, kernel-gated tests) ───
    // Built from this checkout's own control-plane/lean, so an install and the
    // kernels it runs are always the same version. The release layout still
    // ships none (release/LAYOUT.md); `kernels:stage` is what scripts/install.sh
    // and the test steps below use.
    const lean_kernels_mode = b.option(
        LeanKernelsMode,
        "lean-kernels",
        "Build and install the Lean governance kernels for tests and scripts/install.sh: auto (when lake is found, default), on (fail without lake), off",
    ) orelse .auto;
    const kernels_stage_step = b.step(
        "kernels:stage",
        "Build both Lean kernels from this checkout and install them into <prefix>/libexec/metacodes",
    );
    const staged_lean_kernels = stageLeanKernels(b, lean_kernels_mode, target, kernels_stage_step);

    // ── ripgrep for the product install (#79, #47 stage 4) ─────────────────
    // Glob/Grep need rg at run time. The default install and the release
    // layout stage the vendored, manifest-pinned binary beside the executable
    // as bin/rg[.exe] (the script the AgentCore bundle already uses) and ship
    // its MIT notice under share/licenses. A target without a vendored rg
    // (none of the release targets since #86; a new target until its binary
    // is vendored) still builds for development — rg then comes
    // from PATH — but cannot be released: `release:stage` fails closed rather
    // than shipping an executable whose Grep cannot run.
    const ripgrep_bundle = ripgrepBundleInfo(b, target.result);
    const release_stage_step = b.step(
        "release:stage",
        "Install the release layout (bin/metacodes, bin/rg, libexec/metacodes kernels, vendor/tinykg CLI + daemon, share/licenses); requires -Drelease-layout=true, a Lean toolchain and pinned kernel digests, and fails closed for a target without vendored runtime assets",
    );
    // Shared file-copy steps: the docs gate exercises exactly the release's
    // documents, without depending on install, executables or Lean kernels.
    const release_documents = parseJsonFile(b, struct {
        schema: []const u8,
        files: []const struct { source: []const u8, destination: []const u8 },
    }, "release/documents.json");
    if (!std.mem.eql(u8, release_documents.schema, "metacodes.release-documents/v1"))
        @panic("unsupported release documents manifest");
    const release_docs_step = b.step("release:docs", "Stage only release documents and licences, without compiling the product");
    for (release_documents.files) |document| {
        const destination = std.mem.replaceOwned(u8, b.allocator, document.destination, "{version}", manifest.version) catch @panic("OOM");
        const install_document = b.addInstallFileWithDir(b.path(document.source), .prefix, destination);
        release_docs_step.dependOn(&install_document.step);
    }
    release_stage_step.dependOn(release_docs_step);
    release_stage_step.dependOn(b.getInstallStep());
    if (!release_layout) {
        release_stage_step.dependOn(&b.addFail(
            "release:stage requires -Drelease-layout=true so the executable resolves rg beside itself",
        ).step);
    }
    if (staged_tinykg == null) {
        release_stage_step.dependOn(&b.addFail(
            "release:stage needs the vendored TinyKG binary for this target (it is disabled or unavailable)",
        ).step);
    }
    // A v2 release unit is complete on every platform (doc/INSTALL_DESIGN.md):
    // the TinyKG daemon and both Lean kernels ship, the executable pins the
    // kernels it ships, and the kernels' runtime licences come along.
    if (staged_tinykgd) |daemon| {
        release_stage_step.dependOn(daemon.install_step);
        release_stage_step.dependOn(daemon.receipt_install_step);
    } else {
        release_stage_step.dependOn(&b.addFail(
            "release:stage needs the vendored TinyKG daemon for this target (it is disabled or unavailable)",
        ).step);
    }
    release_stage_step.dependOn(kernels_stage_step);
    if (release_layout and (g_formal_kernel_sha256 == null or g_project_kernel_sha256 == null)) {
        release_stage_step.dependOn(&b.addFail(
            "release:stage pins the kernels it ships: build them first (`zig build kernels:stage --prefix <dir>`) and pass their digests, e.g. `$(python3 scripts/kernel_pins.py <dir>)`",
        ).step);
    }
    const target_family = b.fmt("{s}-{s}", .{ @tagName(target.result.cpu.arch), @tagName(target.result.os.tag) });
    if (ripgrep_bundle.sha256 != null) {
        const stage_python = if (@import("builtin").os.tag == .windows) "python" else "python3";
        const stage_ripgrep = b.addSystemCommand(&.{
            stage_python,
            "scripts/stage_ripgrep_binary.py",
            @tagName(target.result.cpu.arch),
            @tagName(target.result.os.tag),
            b.getInstallPath(.bin, ""),
        });
        stage_ripgrep.setCwd(b.path("."));
        const install_ripgrep_license = b.addInstallFileWithDir(
            b.path("vendor/ripgrep/LICENSE-MIT"),
            .{ .custom = "share/licenses" },
            "ripgrep-LICENSE-MIT",
        );
        b.getInstallStep().dependOn(&stage_ripgrep.step);
        b.getInstallStep().dependOn(&install_ripgrep_license.step);
    } else {
        std.log.warn(
            "no vendored ripgrep for {s}: the install carries no bin/rg and Grep/Glob resolve it from PATH (#86)",
            .{target_family},
        );
        release_stage_step.dependOn(&b.addFail(b.fmt(
            "no vendored ripgrep for {s}; this target is outside the release matrix until #86",
            .{target_family},
        )).step);
    }

    const debug_mod = b.createModule(.{
        .root_source_file = b.path("apps/cli/src/main.zig"),
        .target = target,
        .optimize = .Debug,
        .link_libc = true,
    });
    debug_mod.addOptions("build_info", debug_build_info);
    addAppInternal(b, debug_mod, false);
    const debug_exe = b.addExecutable(.{
        .name = "metacodes-debug",
        .root_module = debug_mod,
    });
    const install_debug = b.addInstallArtifact(debug_exe, .{});
    const dev_step = b.step("dev", "Install only the runnable Debug app (fast edit loop)");
    dev_step.dependOn(&install_debug.step);
    const dev_full_step = b.step("dev:full", "Install the Debug app and selected TinyKG binary");
    dev_full_step.dependOn(&install_debug.step);
    dev_full_step.dependOn(tinykg_stage_step);

    // ── 共享测试模块────────────────────────────────────────────────────────
    // cc(全 src 树)与 harness(mock SSE server)被单测/spike/integ/new/mem/agentcore/
    // replay 多处消费,收敛为单例(platform/hl 全局单例是既有同款)。诚实注解(review-2
    // F10):共享的是模块**描述**而非编译产物——每个测试二进制仍各自分析/编译整棵依赖树,
    // 收益是砍掉模块图重复节点与配置漂移面;并发内存压力靠 -j 上限控制(满核 28 路 LLVM
    // 链接在 32GB 上实测 OOM,win_verify.sh 用 -j12,全量 ≈200s)。optimize==Debug 时 cc
    // 复用 debug_mod(少一个模块实例,非少一次编译)。
    const test_cc_mod = if (optimize == .Debug) debug_mod else blk: {
        const m2 = b.createModule(.{
            .root_source_file = b.path("apps/cli/src/main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        });
        m2.addOptions("build_info", buildInfoOptions(b, target.result, optimize, release_layout, tinykg_input, build_identity));
        addAppInternal(b, m2, false);
        break :blk m2;
    };
    const test_harness_mod = b.createModule(.{
        .root_source_file = b.path("tests/_harness/mock_sse_server.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    addPlatform(b, test_harness_mod); // harness socket 层走 platform/net(POSIX+Winsock 双后端)
    // The staged TinyKG resolver, shared by tests/component and apps/cli/tests.
    const test_tinykg_binary_mod = b.createModule(.{
        .root_source_file = b.path("tests/component/tinykg_binary.zig"),
        .target = target,
        .optimize = optimize,
    });

    // mock MCP server 二进制：测试专用，只装这个 artifact 即可运行 aggregate
    // integration；测试不应依赖全局 install step，否则会顺带冷编译 release/debug/replay。
    const mock_mcp_mod = b.createModule(.{
        .root_source_file = b.path("tests/_harness/mock_mcp_server.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    addPlatform(b, mock_mcp_mod); // stdin/stdout 走可移植 pfs
    const mock_mcp_exe = b.addExecutable(.{
        .name = "mock_mcp_server",
        .root_module = mock_mcp_mod,
    });
    const install_mock_mcp = b.addInstallArtifact(mock_mcp_exe, .{});

    // selfexe_probe 二进制:相邻产物解析的进程级探针(adjacent_symlink_test 把它复制成
    // <prefix>/bin/metacodes 后经 symlink 启动)。只链 platform + toolchain,不拖整个 app 图。
    const toolchain_probe_mod = b.createModule(.{
        .root_source_file = b.path("packages/base/src/util/toolchain.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    addPlatform(b, toolchain_probe_mod);
    const selfexe_probe_mod = b.createModule(.{
        .root_source_file = b.path("tests/_harness/selfexe_probe.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    addPlatform(b, selfexe_probe_mod);
    selfexe_probe_mod.addImport("toolchain", toolchain_probe_mod);
    const selfexe_probe_exe = b.addExecutable(.{
        .name = "selfexe_probe",
        .root_module = selfexe_probe_mod,
    });
    const install_selfexe_probe = b.addInstallArtifact(selfexe_probe_exe, .{});

    // update_unit_probe 二进制:`metacodes update` 组件测试里 fixture release unit 的
    // `bin/metacodes`。`install …` 跑真安装器(apps/cli/src/app/install.zig,不做 doctor 自检),
    // 其余调用只记 argv;只链 platform + 安装器那一小块,不拖整个 app 图。
    const install_probe_root_mod = b.createModule(.{
        .root_source_file = b.path("apps/cli/src/install_root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    addPlatform(b, addInternal(b, install_probe_root_mod, false));
    const update_unit_probe_mod = b.createModule(.{
        .root_source_file = b.path("tests/_harness/update_unit_probe.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    addPlatform(b, update_unit_probe_mod);
    update_unit_probe_mod.addImport("install_root", install_probe_root_mod);
    const update_unit_probe_exe = b.addExecutable(.{
        .name = "update_unit_probe",
        .root_module = update_unit_probe_mod,
    });
    const install_update_unit_probe = b.addInstallArtifact(update_unit_probe_exe, .{});

    // replay_server 二进制(Stage 7):从 cassette 起 mock,供 e2e replay。测试专用。
    // 三端可编:曾经的三个 Windows blocker 已清(socket server→platform/net、
    // args→iterateAllocator、cassette 文件 IO→pfs)。TTY ui_tools 用例依赖它。
    const replay_mod = b.createModule(.{
        .root_source_file = b.path("tests/_harness/replay_server.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    replay_mod.addImport("harness", test_harness_mod); // 共享模块(perf,见上)
    const replay_cassette_mod = b.createModule(.{
        .root_source_file = b.path("tests/_harness/cassette.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    addPlatform(b, replay_cassette_mod); // 文件 IO 走 pfs
    replay_mod.addImport("cassette", replay_cassette_mod);
    addPlatform(b, replay_mod); // stdout/stderr 走可移植 pfs
    const replay_exe = b.addExecutable(.{
        .name = "replay_server",
        .root_module = replay_mod,
    });
    const install_replay = b.addInstallArtifact(replay_exe, .{});
    const test_harness_step = b.step("test:harness", "Install the test harness binaries: mock_mcp_server, replay_server, selfexe_probe and update_unit_probe");
    test_harness_step.dependOn(&install_mock_mcp.step);
    test_harness_step.dependOn(&install_replay.step);
    test_harness_step.dependOn(&install_selfexe_probe.step);
    test_harness_step.dependOn(&install_update_unit_probe.step);

    // ── metacodes-core 可复用库 module(root=src/lib.zig,UI 图不可达)──────────
    // 供其他 Zig 项目经 build.zig.zon 依赖 `@import("metacodes-core")`。
    // 经 tools/* 用 highlight-zig 高亮 module → 必须 addHl。
    const core_mod = b.addModule("metacodes-core", .{
        .root_source_file = b.path("src/lib.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    addHl(b, core_mod);
    addPackages(b, core_mod, false);

    // HTTP status is an open wire value. This host-native syntax gate keeps the
    // std.http.Status interpretation authority in packages/ai/src/api/http_status.zig.
    const http_status_gate_mod = b.createModule(.{
        .root_source_file = b.path("scripts/http_status_boundary_gate.zig"),
        .target = b.graph.host,
        .optimize = .ReleaseSafe,
    });
    const http_status_gate_exe = b.addExecutable(.{
        .name = "http-status-boundary-gate",
        .root_module = http_status_gate_mod,
    });
    const http_status_gate_run = b.addRunArtifact(http_status_gate_exe);
    http_status_gate_run.setCwd(b.path("."));
    http_status_gate_run.addArg(".");
    const http_status_gate_unit = addRecordedTest(b, .{
        .name = "http-status-boundary-gate-unit",
        .root_module = http_status_gate_mod,
    });
    const http_status_gate_step = b.step(
        "http-status:gate",
        "Enforce the unique HTTP response status boundary",
    );
    http_status_gate_step.dependOn(&http_status_gate_run.step);
    http_status_gate_step.dependOn(&addTestRunArtifact(b, http_status_gate_unit).step);

    // One-shot paid feasibility probe for the isolated rule-author adapter.
    // It is intentionally absent from the default install graph; the Python
    // budget runner builds it before acquiring durable request authorization.
    const rule_author_trial_mod = b.createModule(.{
        .root_source_file = b.path("scripts/eval/rule_author_feasibility.zig"),
        .target = target,
        .optimize = .ReleaseSafe,
        .link_libc = true,
    });
    rule_author_trial_mod.addImport("metacodes-core", core_mod);
    addPlatform(b, rule_author_trial_mod);
    const rule_author_trial_exe = b.addExecutable(.{
        .name = "rule-author-feasibility",
        .root_module = rule_author_trial_mod,
    });
    const install_rule_author_trial = b.addInstallArtifact(rule_author_trial_exe, .{});
    const rule_author_trial_step = b.step(
        "eval:rule-author-build",
        "Build the isolated rule-author feasibility probe (no provider call)",
    );
    rule_author_trial_step.dependOn(&install_rule_author_trial.step);

    // Host-native, zero-paid vertical slice. The Python parent supplies only
    // loopback services; the Zig child starts at the production KgClient
    // daemon-config boundary and completes ontology snapshot -> rule author ->
    // source re-observation -> candidate binding verification.
    const project_rule_mac_pilot_mod = b.createModule(.{
        .root_source_file = b.path("scripts/eval/project_rule_evolution_mac_pilot.zig"),
        .target = b.graph.host,
        .optimize = .ReleaseSafe,
        .link_libc = true,
    });
    project_rule_mac_pilot_mod.addImport("metacodes-core", core_mod);
    addPlatform(b, project_rule_mac_pilot_mod);
    const project_rule_mac_pilot_exe = b.addExecutable(.{
        .name = "metacodes-project-rule-evolution-mac-pilot",
        .root_module = project_rule_mac_pilot_mod,
    });
    const project_rule_mac_pilot_run = b.addSystemCommand(&.{
        if (@import("builtin").os.tag == .windows) "python" else "python3",
        "scripts/eval/run_project_rule_evolution_mac_pilot.py",
        "--probe",
    });
    project_rule_mac_pilot_run.addArtifactArg(project_rule_mac_pilot_exe);
    const project_rule_mac_pilot_step = b.step(
        "eval:project-rule-mac-pilot",
        "Run the zero-paid Mac TinyKG-daemon to governed-rule host chain",
    );
    project_rule_mac_pilot_step.dependOn(&project_rule_mac_pilot_run.step);

    const agentcore_types_mod = b.createModule(.{
        .root_source_file = b.path("sdk/zig/types.zig"),
        .target = target,
        .optimize = optimize,
    });
    const agentcore_protocol_mod = b.createModule(.{
        .root_source_file = b.path("sdk/zig/protocol.zig"),
        .target = target,
        .optimize = optimize,
    });
    const agentcore_sdk_mod = b.createModule(.{
        .root_source_file = b.path("sdk/zig/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    agentcore_sdk_mod.addImport("metask_agentcore_types", agentcore_types_mod);
    agentcore_sdk_mod.addImport("metask_agentcore_protocol", agentcore_protocol_mod);
    const agentcore_abi_test_mod = createAgentCoreAbiModule(b, .{
        .target = target,
        .optimize = optimize,
        .strip = false,
        .types_mod = agentcore_types_mod,
        .protocol_mod = agentcore_protocol_mod,
    });
    const agentcore_abi_bundle_mod = createAgentCoreAbiModule(b, .{
        .target = target,
        .optimize = optimize,
        .strip = agentcore_strip,
        .types_mod = agentcore_types_mod,
        .protocol_mod = agentcore_protocol_mod,
    });

    const agentcore_package_test_step = b.step("test:agentcore", "Run the agentcore package's unit, header and symbol tests");
    const agentcore_test_step = b.step("agentcore:test", "Run AgentCore binary ABI v1 tests");
    agentcore_test_step.dependOn(agentcore_package_test_step);
    agentcore_package_test_step.dependOn(http_status_gate_step);
    const agentcore_abi_test = addRecordedTest(b, .{
        .name = "agentcore-abi-unit",
        .root_module = agentcore_abi_test_mod,
        .filters = if (tfilter) |filter_text| &.{filter_text} else &.{},
    });
    agentcore_package_test_step.dependOn(&addTestRunArtifact(b, agentcore_abi_test).step);
    const agentcore_types_test = addRecordedTest(b, .{
        .name = "agentcore-types-unit",
        .root_module = agentcore_types_mod,
        .filters = if (tfilter) |filter_text| &.{filter_text} else &.{},
    });
    agentcore_package_test_step.dependOn(&addTestRunArtifact(b, agentcore_types_test).step);
    const agentcore_protocol_test = addRecordedTest(b, .{
        .name = "agentcore-protocol-unit",
        .root_module = agentcore_protocol_mod,
        .filters = if (tfilter) |filter_text| &.{filter_text} else &.{},
    });
    agentcore_package_test_step.dependOn(&addTestRunArtifact(b, agentcore_protocol_test).step);
    const agentcore_sdk_test = addRecordedTest(b, .{
        .name = "agentcore-sdk-unit",
        .root_module = agentcore_sdk_mod,
        .filters = if (tfilter) |filter_text| &.{filter_text} else &.{},
    });
    agentcore_package_test_step.dependOn(&addTestRunArtifact(b, agentcore_sdk_test).step);
    const agentcore_zig_package_build_test_mod = b.createModule(.{
        .root_source_file = b.path("sdk/zig/build.zig"),
        .target = b.graph.host,
        .optimize = optimize,
    });
    const agentcore_zig_package_build_test = addRecordedTest(b, .{
        .name = "agentcore-zig-package-build-unit",
        .root_module = agentcore_zig_package_build_test_mod,
        .filters = if (tfilter) |filter_text| &.{filter_text} else &.{},
    });
    agentcore_package_test_step.dependOn(&addTestRunArtifact(b, agentcore_zig_package_build_test).step);
    const agentcore_manifest_contract_mod = b.createModule(.{
        .root_source_file = b.path("tests/agentcore_artifact_consumer/manifest_contract.zig"),
        .target = target,
        .optimize = optimize,
    });
    const agentcore_manifest_contract_test = addRecordedTest(b, .{
        .name = "agentcore-manifest-contract",
        .root_module = agentcore_manifest_contract_mod,
        .filters = if (tfilter) |filter_text| &.{filter_text} else &.{},
    });
    agentcore_package_test_step.dependOn(&addTestRunArtifact(b, agentcore_manifest_contract_test).step);
    const agentcore_manifest_tool_mod = b.createModule(.{
        .root_source_file = b.path("scripts/agentcore_manifest.zig"),
        .target = b.graph.host,
        .optimize = .ReleaseSafe,
    });
    const agentcore_manifest_types_mod = b.createModule(.{
        .root_source_file = b.path("sdk/zig/types.zig"),
        .target = b.graph.host,
        .optimize = .ReleaseSafe,
    });
    agentcore_manifest_tool_mod.addImport("metask_agentcore_types", agentcore_manifest_types_mod);
    const agentcore_manifest_tool = b.addExecutable(.{
        .name = "agentcore-manifest",
        .root_module = agentcore_manifest_tool_mod,
    });
    const agentcore_manifest_tool_test = addRecordedTest(b, .{
        .name = "agentcore-manifest-unit",
        .root_module = agentcore_manifest_tool_mod,
        .filters = if (tfilter) |filter_text| &.{filter_text} else &.{},
    });
    agentcore_package_test_step.dependOn(&addTestRunArtifact(b, agentcore_manifest_tool_test).step);

    // ── release:manifest / release:check / release:verify (#80, #47 stage 5) ──
    // The CLI release unit is the staged prefix sealed with manifest.json
    // (release/LAYOUT.md). The generator is a host tool beside the AgentCore
    // one; release/manifest_contract.zig is the reader's side of the contract;
    // scripts/verify_release_bundle.py runs the fail-closed checks, the
    // executable-running ones only on the native target.
    const release_contract_mod = b.createModule(.{
        .root_source_file = b.path("packages/base/src/release_contract.zig"),
        .target = b.graph.host,
        .optimize = .ReleaseSafe,
    });
    const release_manifest_tool_mod = b.createModule(.{
        .root_source_file = b.path("scripts/release_manifest.zig"),
        .target = b.graph.host,
        .optimize = .ReleaseSafe,
    });
    release_manifest_tool_mod.addImport("metask_agentcore_types", agentcore_manifest_types_mod);
    release_manifest_tool_mod.addImport("metacodes_release_contract", release_contract_mod);
    // The generator writes exactly the files and schema the reader validates.
    release_manifest_tool_mod.addImport("metacodes_manifest_contract", b.createModule(.{
        .root_source_file = b.path("release/manifest_contract.zig"),
        .target = b.graph.host,
        .optimize = .ReleaseSafe,
    }));
    const release_manifest_tool = b.addExecutable(.{
        .name = "release-manifest",
        .root_module = release_manifest_tool_mod,
    });
    const release_manifest_tool_test = addRecordedTest(b, .{
        .name = "release-manifest-unit",
        .root_module = release_manifest_tool_mod,
        .filters = if (tfilter) |filter_text| &.{filter_text} else &.{},
    });
    const manifest_common_test = addRecordedTest(b, .{
        .name = "manifest-common-unit",
        .root_module = b.createModule(.{
            .root_source_file = b.path("scripts/manifest_common.zig"),
            .target = b.graph.host,
            .optimize = .ReleaseSafe,
        }),
        .filters = if (tfilter) |filter_text| &.{filter_text} else &.{},
    });
    const release_contract_test = addRecordedTest(b, .{
        .name = "release-manifest-contract",
        .root_module = b.createModule(.{
            .root_source_file = b.path("release/manifest_contract.zig"),
            .target = b.graph.host,
            .optimize = .ReleaseSafe,
        }),
        .filters = if (tfilter) |filter_text| &.{filter_text} else &.{},
    });
    const release_test_step = b.step("release:test", "Unit tests of the release manifest generator and contract");
    release_test_step.dependOn(&addTestRunArtifact(b, release_manifest_tool_test).step);
    release_test_step.dependOn(&addTestRunArtifact(b, manifest_common_test).step);
    release_test_step.dependOn(&addTestRunArtifact(b, release_contract_test).step);

    const release_manifest_cmd = b.addRunArtifact(release_manifest_tool);
    release_manifest_cmd.addArgs(&.{
        b.install_path,
        b.fmt("{s}-{s}-{s}", .{ @tagName(target.result.cpu.arch), @tagName(target.result.os.tag), @tagName(target.result.abi) }),
        @tagName(target.result.cpu.arch),
        @tagName(target.result.os.tag),
        @tagName(target.result.abi),
        @tagName(release_mod.optimize orelse optimize),
        if (release_mod.strip orelse false) "true" else "false",
        manifest.version,
    });
    release_manifest_cmd.setCwd(b.path("."));
    release_manifest_cmd.has_side_effects = true;
    release_manifest_cmd.step.dependOn(release_stage_step);
    const release_manifest_step = b.step("release:manifest", "Write manifest.json for the staged release prefix (after release:stage)");
    release_manifest_step.dependOn(&release_manifest_cmd.step);

    const release_python = if (@import("builtin").os.tag == .windows) "python" else "python3";
    const release_check_cmd = b.addSystemCommand(&.{ release_python, "scripts/verify_release_bundle.py", b.install_path });
    release_check_cmd.setCwd(b.path("."));
    release_check_cmd.has_side_effects = true;
    release_check_cmd.step.dependOn(&release_manifest_cmd.step);
    const release_check_step = b.step("release:check", "Static release checks: schema, digests, whitelist, licences (any target)");
    release_check_step.dependOn(&release_check_cmd.step);

    const release_verify_step = b.step("release:verify", "release:check plus the executable-running checks (native target only)");
    const release_target_is_native = target.result.os.tag == b.graph.host.result.os.tag and
        target.result.cpu.arch == b.graph.host.result.cpu.arch and
        target.result.abi == b.graph.host.result.abi;
    if (release_target_is_native) {
        const release_verify_cmd = b.addSystemCommand(&.{ release_python, "scripts/verify_release_bundle.py", b.install_path, "--native" });
        release_verify_cmd.setCwd(b.path("."));
        release_verify_cmd.has_side_effects = true;
        release_verify_cmd.step.dependOn(&release_manifest_cmd.step);
        release_verify_step.dependOn(&release_verify_cmd.step);
    } else {
        release_verify_step.dependOn(&b.addFail("use release:check for cross-target validation").step);
    }

    // ── release:archive / release:sums (#81, #47 stage 6) ───────────────────
    // The verified prefix becomes one immutable archive (zip on Windows,
    // tar.gz elsewhere) plus its .sha256 sidecar; two runs are byte-identical
    // (scripts/release_archive.py, shared with the AgentCore packager). A
    // stable version archives only from a clean tree tagged with the bare
    // X.Y.Z; a pre-release from any commit. Archives never land inside the
    // bundle root: the default is <build root>/dist (ignored by git).
    const release_archive_dir = b.option(
        []const u8,
        "release-archive-dir",
        "Output directory for the CLI release archive and SHA256SUMS (default: dist/)",
    ) orelse b.pathFromRoot("dist");
    const release_archive_test_cmd = b.addSystemCommand(&.{ release_python, "scripts/release_archive.py", "--self-test" });
    release_archive_test_cmd.setCwd(b.path("."));
    const release_archive_cmd = b.addSystemCommand(&.{
        release_python,
        "scripts/release_archive.py",
        "--kind",
        "cli",
        b.install_path,
        release_archive_dir,
    });
    release_archive_cmd.setCwd(b.path("."));
    release_archive_cmd.has_side_effects = true;
    release_archive_cmd.step.dependOn(&release_archive_test_cmd.step);
    release_archive_cmd.step.dependOn(if (release_target_is_native) release_verify_step else release_check_step);
    const release_archive_step = b.step("release:archive", "Create the immutable CLI release archive plus .sha256 (after release:verify, or release:check for a cross target)");
    release_archive_step.dependOn(&release_archive_cmd.step);
    // With -Drelease-symbols the split's symbol file becomes its own archive
    // beside the unit's, `metacodes-<version>-<target-id>-debug.tar.gz`; the
    // packager refuses it unless the unit's bin/metacodes names that file.
    if (cli_install.debug_file) |debug_file| {
        const symbols_archive_cmd = b.addSystemCommand(&.{
            release_python,
            "scripts/release_archive.py",
            "--kind",
            "symbols",
            b.install_path,
            release_archive_dir,
            "--debug-file",
        });
        symbols_archive_cmd.addFileArg(debug_file);
        symbols_archive_cmd.setCwd(b.path("."));
        symbols_archive_cmd.has_side_effects = true;
        symbols_archive_cmd.step.dependOn(&release_archive_test_cmd.step);
        symbols_archive_cmd.step.dependOn(if (release_target_is_native) release_verify_step else release_check_step);
        release_archive_step.dependOn(&symbols_archive_cmd.step);
    }

    const release_sums_test_cmd = b.addSystemCommand(&.{ release_python, "scripts/release_sums.py", "--self-test" });
    release_sums_test_cmd.setCwd(b.path("."));
    const release_sums_cmd = b.addSystemCommand(&.{ release_python, "scripts/release_sums.py", release_archive_dir, manifest.version });
    release_sums_cmd.setCwd(b.path("."));
    release_sums_cmd.has_side_effects = true;
    release_sums_cmd.step.dependOn(&release_sums_test_cmd.step);
    // Every archive of the unit, the symbols one included, before the sums.
    release_sums_cmd.step.dependOn(release_archive_step);
    const release_sums_step = b.step("release:sums", "Join the .sha256 sidecars under the archive directory into metacodes-<version>-SHA256SUMS");
    release_sums_step.dependOn(&release_sums_cmd.step);
    const agentcore_symbol_gate_mod = b.createModule(.{
        .root_source_file = b.path("scripts/agentcore_symbol_gate.zig"),
        .target = b.graph.host,
        .optimize = .ReleaseSafe,
    });
    const agentcore_symbol_gate_tool = b.addExecutable(.{
        .name = "agentcore-symbol-gate",
        .root_module = agentcore_symbol_gate_mod,
    });
    const agentcore_symbol_gate_test = addRecordedTest(b, .{
        .name = "agentcore-symbol-gate-unit",
        .root_module = agentcore_symbol_gate_mod,
        .filters = if (tfilter) |filter_text| &.{filter_text} else &.{},
    });
    agentcore_package_test_step.dependOn(&addTestRunArtifact(b, agentcore_symbol_gate_test).step);
    // header 可编译性检查:走 zig 构建系统原生 C 对象(不 install,只编译)。
    // 不用系统 cc(Windows 没有),也不用 `zig cc -fsyntax-only`(zig 0.16 Windows 实测
    // 对任何输入报 FileNotFound;`-c` 正常)。对象编译 = 语法+类型检查,跨平台等价。
    const agentcore_header_mod = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    agentcore_header_mod.addCSourceFile(.{
        .file = b.path("tests/agentcore_header_compile.c"),
        .flags = &.{"-std=c11"},
    });
    agentcore_header_mod.addIncludePath(b.path("sdk"));
    const agentcore_header_obj = b.addObject(.{ .name = "agentcore-header-compile", .root_module = agentcore_header_mod });
    agentcore_package_test_step.dependOn(&agentcore_header_obj.step);
    const agentcore_cpp_header_mod = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    agentcore_cpp_header_mod.addCSourceFile(.{
        .file = b.path("tests/agentcore_artifact_consumer/link_probe.cpp"),
        .flags = &.{"-std=c++17"},
    });
    agentcore_cpp_header_mod.addIncludePath(b.path("sdk"));
    const agentcore_cpp_header_obj = b.addObject(.{ .name = "agentcore-cpp-header-compile", .root_module = agentcore_cpp_header_mod });
    agentcore_package_test_step.dependOn(&agentcore_cpp_header_obj.step);
    const agentcore_contract_mod = b.createModule(.{
        .root_source_file = b.path("tests/component/agentcore_abi_test.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    agentcore_contract_mod.addImport("harness", test_harness_mod); // 共享模块(perf,见 debug exe 后注释)
    agentcore_contract_mod.addImport("agentcore-abi", agentcore_abi_test_mod);
    agentcore_contract_mod.addImport("agentcore-sdk", agentcore_sdk_mod);
    agentcore_contract_mod.addImport("metacodes-core", core_mod);
    addPlatform(b, agentcore_contract_mod);
    const agentcore_contract_test = addRecordedTest(b, .{
        .name = "agentcore-abi-contract",
        .root_module = agentcore_contract_mod,
        .filters = if (tfilter) |filter_text| &.{filter_text} else &.{},
    });
    agentcore_test_step.dependOn(&addTestRunArtifact(b, agentcore_contract_test).step);

    const agentcore_lib = b.addLibrary(.{
        .name = "metask_agentcore",
        .linkage = .static,
        .root_module = agentcore_abi_bundle_mod,
    });
    // Non-Zig consumers do not implicitly link Zig's compiler_rt builtins.
    agentcore_lib.bundle_compiler_rt = true;
    const agentcore_symbol_gate_cmd = b.addRunArtifact(agentcore_symbol_gate_tool);
    agentcore_symbol_gate_cmd.addFileArg(agentcore_lib.getEmittedBin());
    agentcore_package_test_step.dependOn(&agentcore_symbol_gate_cmd.step);
    // The same module as a shared library for Hosts that can only load one
    // (ctypes, Node FFI, JNA, P/Invoke; #182). It exports only the discovery
    // entry point: ELF through a version script, Mach-O and PE because only
    // Zig `export` declarations are exported there. macOS keeps Zig's
    // default install name, @rpath/libmetask_agentcore.dylib.
    const agentcore_shared_lib = b.addLibrary(.{
        .name = "metask_agentcore",
        .linkage = .dynamic,
        .root_module = agentcore_abi_bundle_mod,
        // The self-hosted x86_64 ELF linker (Debug) ignores the version
        // script and exported the UBSan runtime; LLD honors it in every
        // mode. LLD does not link Mach-O, where Zig's own linker is used.
        .use_llvm = true,
        .use_lld = target.result.ofmt != .macho,
    });
    if (target.result.ofmt == .elf)
        agentcore_shared_lib.setVersionScript(b.path("packages/agentcore/shared_exports.map"));
    const agentcore_shared_gate_cmd = b.addRunArtifact(agentcore_symbol_gate_tool);
    agentcore_shared_gate_cmd.addArg("--shared");
    agentcore_shared_gate_cmd.addFileArg(agentcore_shared_lib.getEmittedBin());
    if (target.result.os.tag == .windows and target.result.abi == .msvc)
        agentcore_shared_gate_cmd.addArg("--msvc-runtime");
    agentcore_package_test_step.dependOn(&agentcore_shared_gate_cmd.step);
    const resolved_agentcore_target = target.result.zigTriple(b.allocator) catch @panic("OOM");
    const agentcore_architecture = @tagName(target.result.cpu.arch);
    const agentcore_os = @tagName(target.result.os.tag);
    const agentcore_abi = @tagName(target.result.abi);
    const agentcore_library_file = agentcore_lib.out_filename;
    const agentcore_bundle_rel = b.fmt("agentcore/{s}", .{resolved_agentcore_target});
    const agentcore_lib_rel = b.fmt("{s}/lib", .{agentcore_bundle_rel});
    const agentcore_install_root = b.getInstallPath(.prefix, agentcore_bundle_rel);
    const agentcore_install_root_abs = b.pathFromRoot(agentcore_install_root);
    const install_agentcore_lib = b.addInstallArtifact(agentcore_lib, .{
        .dest_dir = .{ .override = .{ .custom = agentcore_lib_rel } },
    });
    const installed_agentcore_library = b.fmt(
        "{s}/lib/{s}",
        .{ agentcore_install_root, agentcore_library_file },
    );
    var installed_agentcore_lib_ready: *std.Build.Step = &install_agentcore_lib.step;
    if (target.result.os.tag == .macos) {
        if (b.graph.host.result.os.tag != .macos) {
            installed_agentcore_lib_ready = &b.addFail(
                "AgentCore macOS archives require Apple ar/libtool repacking on a macOS build host",
            ).step;
        } else {
            const repack_agentcore_archive = b.addSystemCommand(&.{
                "sh",
                "scripts/repack_agentcore_macos_archive.sh",
                installed_agentcore_library,
            });
            repack_agentcore_archive.setCwd(b.path("."));
            repack_agentcore_archive.step.dependOn(&install_agentcore_lib.step);
            const installed_symbol_gate = b.addRunArtifact(agentcore_symbol_gate_tool);
            installed_symbol_gate.addArg(installed_agentcore_library);
            installed_symbol_gate.step.dependOn(&repack_agentcore_archive.step);
            installed_agentcore_lib_ready = &installed_symbol_gate.step;
        }
    }
    // lib/libmetask_agentcore.{so,dylib} or lib/metask_agentcore.dll. No
    // import library (on MSVC it would collide with the static
    // metask_agentcore.lib), PDB, header or version symlinks: an FFI Host
    // loads this one file.
    const agentcore_shared_file = agentcore_shared_lib.out_filename;
    const install_agentcore_shared = b.addInstallArtifact(agentcore_shared_lib, .{
        .dest_dir = .{ .override = .{ .custom = agentcore_lib_rel } },
        .pdb_dir = .disabled,
        .h_dir = .disabled,
        .implib_dir = .disabled,
        .dylib_symlinks = false,
    });
    const install_agentcore_sandbox_helper = b.addInstallArtifact(sandbox_helper_exe, .{
        .dest_dir = .{ .override = .{ .custom = b.fmt("{s}/bin", .{agentcore_bundle_rel}) } },
        .pdb_dir = .disabled,
    });
    const install_agentcore_header = b.addInstallFileWithDir(
        b.path("sdk/metask/agentcore.h"),
        .prefix,
        b.fmt("{s}/include/metask/agentcore.h", .{agentcore_bundle_rel}),
    );
    const install_agentcore_sdk = b.addInstallFileWithDir(
        b.path("sdk/zig/root.zig"),
        .prefix,
        b.fmt("{s}/bindings/zig/src/root.zig", .{agentcore_bundle_rel}),
    );
    const install_agentcore_protocol = b.addInstallFileWithDir(
        b.path("sdk/zig/protocol.zig"),
        .prefix,
        b.fmt("{s}/bindings/zig/src/protocol.zig", .{agentcore_bundle_rel}),
    );
    const install_agentcore_types = b.addInstallFileWithDir(
        b.path("sdk/zig/types.zig"),
        .prefix,
        b.fmt("{s}/bindings/zig/src/types.zig", .{agentcore_bundle_rel}),
    );
    const install_agentcore_zig_build = b.addInstallFileWithDir(
        b.path("sdk/zig/build.zig"),
        .prefix,
        b.fmt("{s}/bindings/zig/build.zig", .{agentcore_bundle_rel}),
    );
    const install_agentcore_rust_build = b.addInstallFileWithDir(
        b.path("sdk/rust/build.rs"),
        .prefix,
        b.fmt("{s}/bindings/rust/build.rs", .{agentcore_bundle_rel}),
    );
    const install_agentcore_rust_lib = b.addInstallFileWithDir(
        b.path("sdk/rust/src/lib.rs"),
        .prefix,
        b.fmt("{s}/bindings/rust/src/lib.rs", .{agentcore_bundle_rel}),
    );
    const install_agentcore_rust_raw = b.addInstallFileWithDir(
        b.path("sdk/rust/src/raw.rs"),
        .prefix,
        b.fmt("{s}/bindings/rust/src/raw.rs", .{agentcore_bundle_rel}),
    );
    const install_agentcore_rust_link_probe = b.addInstallFileWithDir(
        b.path("sdk/rust/examples/link_probe.rs"),
        .prefix,
        b.fmt("{s}/bindings/rust/examples/link_probe.rs", .{agentcore_bundle_rel}),
    );
    // rg 是再分发的 MIT OR Unlicense 上游二进制:许可文本随资产同行。
    const install_agentcore_ripgrep_license = b.addInstallFileWithDir(
        b.path("vendor/ripgrep/LICENSE-MIT"),
        .prefix,
        b.fmt("{s}/bin/ripgrep-LICENSE-MIT", .{agentcore_bundle_rel}),
    );
    // Glob/Grep 的运行期依赖随包分发:按 target 从 vendor/ripgrep manifest 选
    // 二进制,SHA-256 校验后 staging 为 bundle 内 bin/rg[.exe],再进 manifest
    // 的 files allowlist 与 runtime_assets 声明。无对应 vendored 二进制的
    // target 在此 fail-closed,而不是发一个 Glob/Grep 无法执行的 bundle。
    const agentcore_stage_python = if (@import("builtin").os.tag == .windows) "python" else "python3";
    const stage_agentcore_ripgrep = b.addSystemCommand(&.{
        agentcore_stage_python,
        "scripts/stage_ripgrep_binary.py",
        agentcore_architecture,
        agentcore_os,
        b.getInstallPath(.prefix, b.fmt("{s}/bin", .{agentcore_bundle_rel})),
    });
    stage_agentcore_ripgrep.setCwd(b.path("."));
    const missing_agentcore_target = if (target_was_explicit)
        null
    else
        b.addFail("AgentCore bundle requires explicit -Dtarget=<triple>");
    const manifest_cmd = b.addRunArtifact(agentcore_manifest_tool);
    const install_agentcore_quickjs_license = b.addInstallFileWithDir(
        b.path("vendor/quickjs/LICENSE"),
        .prefix,
        b.fmt("{s}/licenses/quickjs-LICENSE", .{agentcore_bundle_rel}),
    );
    manifest_cmd.step.dependOn(&install_agentcore_quickjs_license.step);
    manifest_cmd.addArgs(&.{
        agentcore_install_root,
        resolved_agentcore_target,
        agentcore_architecture,
        agentcore_os,
        agentcore_abi,
        @tagName(optimize),
        if (agentcore_strip) "true" else "false",
        agentcore_library_file,
        agentcore_shared_file,
    });
    manifest_cmd.setCwd(b.path("."));
    if (missing_agentcore_target) |failure| manifest_cmd.step.dependOn(&failure.step);
    manifest_cmd.step.dependOn(&agentcore_symbol_gate_cmd.step);
    manifest_cmd.step.dependOn(&agentcore_shared_gate_cmd.step);
    manifest_cmd.step.dependOn(installed_agentcore_lib_ready);
    manifest_cmd.step.dependOn(&install_agentcore_shared.step);
    manifest_cmd.step.dependOn(&install_agentcore_sandbox_helper.step);
    manifest_cmd.step.dependOn(&install_agentcore_header.step);
    manifest_cmd.step.dependOn(&install_agentcore_sdk.step);
    manifest_cmd.step.dependOn(&install_agentcore_protocol.step);
    manifest_cmd.step.dependOn(&install_agentcore_types.step);
    manifest_cmd.step.dependOn(&install_agentcore_zig_build.step);
    manifest_cmd.step.dependOn(&install_agentcore_rust_build.step);
    manifest_cmd.step.dependOn(&install_agentcore_rust_lib.step);
    manifest_cmd.step.dependOn(&install_agentcore_rust_raw.step);
    manifest_cmd.step.dependOn(&install_agentcore_rust_link_probe.step);
    manifest_cmd.step.dependOn(&stage_agentcore_ripgrep.step);
    manifest_cmd.step.dependOn(&install_agentcore_ripgrep_license.step);
    const consumer_link_cmd = b.addSystemCommand(&.{ b.graph.zig_exe, "build" });
    addNestedBuildCacheArgs(b, consumer_link_cmd);
    consumer_link_cmd.addArgs(&.{
        "--build-file",
        "tests/agentcore_artifact_consumer/build.zig",
        "link",
        b.fmt("-Doptimize={s}", .{@tagName(optimize)}),
        b.fmt("-Dtarget={s}", .{resolved_agentcore_target}),
        b.fmt("-Dbundle-root={s}", .{agentcore_install_root}),
        b.fmt("-Dlibrary-file={s}", .{agentcore_library_file}),
        b.fmt("-Dshared-library-file={s}", .{agentcore_shared_file}),
        b.fmt("-Dexpected-strip={s}", .{if (agentcore_strip) "true" else "false"}),
    });
    consumer_link_cmd.setCwd(b.path("."));
    consumer_link_cmd.step.dependOn(&manifest_cmd.step);
    const zig_package_check_cmd = b.addSystemCommand(&.{ b.graph.zig_exe, "build" });
    addNestedBuildCacheArgs(b, zig_package_check_cmd);
    zig_package_check_cmd.addArgs(&.{
        "--build-file",
        b.fmt("{s}/bindings/zig/build.zig", .{agentcore_install_root}),
        "check",
        b.fmt("-Doptimize={s}", .{@tagName(optimize)}),
        b.fmt("-Dtarget={s}", .{resolved_agentcore_target}),
    });
    zig_package_check_cmd.setCwd(b.path("."));
    zig_package_check_cmd.step.dependOn(&manifest_cmd.step);
    const agentcore_rust_step = b.step("agentcore:rust", "Build the bundled metask-agentcore-sys crate for the selected target");
    if (agentcoreRustTarget(target.result)) |rust_target| {
        const rust_manifest_path = b.fmt("{s}/bindings/rust/Cargo.toml", .{agentcore_install_root});
        const rust_target_dir = b.getInstallPath(.prefix, b.fmt(".cargo-agentcore/{s}", .{resolved_agentcore_target}));
        const rust_check_cmd = b.addSystemCommand(&.{ "cargo", "build", "--locked", "--example", "link_probe" });
        rust_check_cmd.addArgs(&.{
            "--manifest-path",
            rust_manifest_path,
            "--target",
            rust_target,
            "--target-dir",
            rust_target_dir,
        });
        rust_check_cmd.setEnvironmentVariable("METASK_AGENTCORE_BUNDLE_DIR", agentcore_install_root_abs);
        rust_check_cmd.setCwd(b.path("."));
        rust_check_cmd.step.dependOn(&manifest_cmd.step);
        agentcore_rust_step.dependOn(&rust_check_cmd.step);
    } else {
        agentcore_rust_step.dependOn(&b.addFail("selected target has no supported AgentCore Rust triple").step);
    }

    const bindgen_path = b.option([]const u8, "agentcore-bindgen", "bindgen 0.72.1 executable for the AgentCore Rust regen gate") orelse "bindgen";
    const rust_bindgen_cmd = if (b.graph.host.result.os.tag == .windows) blk: {
        const command = b.addSystemCommand(&.{ "powershell", "-NoProfile", "-File", "scripts/check_agentcore_rust_bindings.ps1" });
        command.addArgs(&.{ "-Bindgen", bindgen_path });
        break :blk command;
    } else blk: {
        const command = b.addSystemCommand(&.{ "sh", "scripts/check_agentcore_rust_bindings.sh" });
        command.setEnvironmentVariable("BINDGEN", bindgen_path);
        break :blk command;
    };
    rust_bindgen_cmd.setCwd(b.path("."));
    const agentcore_rust_bindgen_step = b.step("agentcore:rust-bindgen-check", "Regenerate Rust raw bindings with bindgen 0.72.1 and require no diff");
    agentcore_rust_bindgen_step.dependOn(&rust_bindgen_cmd.step);
    const agentcore_bundle_step = b.step("agentcore:bundle", "Build and link-check an AgentCore bundle (static and shared library) for an explicit target");
    agentcore_bundle_step.dependOn(&consumer_link_cmd.step);
    agentcore_bundle_step.dependOn(&zig_package_check_cmd.step);

    const agentcore_python = if (@import("builtin").os.tag == .windows) "python" else "python3";
    const agentcore_archive_dir = b.option(
        []const u8,
        "agentcore-archive-dir",
        "Output directory for immutable AgentCore archives",
    ) orelse b.getInstallPath(.prefix, "agentcore-archives");
    const agentcore_archive_test_cmd = b.addSystemCommand(&.{
        agentcore_python,
        "scripts/package_agentcore.py",
        "--self-test",
    });
    agentcore_archive_test_cmd.setCwd(b.path("."));
    const agentcore_archive_cmd = b.addSystemCommand(&.{
        agentcore_python,
        "scripts/package_agentcore.py",
        agentcore_install_root,
        agentcore_archive_dir,
    });
    agentcore_archive_cmd.setCwd(b.path("."));
    agentcore_archive_cmd.step.dependOn(&consumer_link_cmd.step);
    agentcore_archive_cmd.step.dependOn(&zig_package_check_cmd.step);
    agentcore_archive_cmd.step.dependOn(&agentcore_archive_test_cmd.step);
    const agentcore_archive_step = b.step("agentcore:archive", "Create an immutable AgentCore zip or tar.gz plus SHA-256");
    agentcore_archive_step.dependOn(&agentcore_archive_cmd.step);

    const consumer_cmd = b.addSystemCommand(&.{ b.graph.zig_exe, "build" });
    addNestedBuildCacheArgs(b, consumer_cmd);
    consumer_cmd.addArgs(&.{
        "--build-file",
        "tests/agentcore_artifact_consumer/build.zig",
        "test",
        b.fmt("-Doptimize={s}", .{@tagName(optimize)}),
        b.fmt("-Dtarget={s}", .{resolved_agentcore_target}),
        b.fmt("-Dbundle-root={s}", .{agentcore_install_root}),
        b.fmt("-Dlibrary-file={s}", .{agentcore_library_file}),
        b.fmt("-Dshared-library-file={s}", .{agentcore_shared_file}),
        b.fmt("-Dexpected-strip={s}", .{if (agentcore_strip) "true" else "false"}),
    });
    consumer_cmd.setCwd(b.path("."));
    consumer_cmd.step.dependOn(&manifest_cmd.step);
    const agentcore_consumer_step = b.step("agentcore:consumer", "Run the AgentCore bundle consumer (source-free linking proven by agentcore:bundle's link probes)");
    const host_agentcore_target = b.graph.host.result;
    const agentcore_cpu_is_native = switch (target.query.cpu_model) {
        .baseline, .determined_by_arch_os, .native => true,
        .explicit => host_agentcore_target.cpu.features.isSuperSetOf(target.result.cpu.features),
    } and host_agentcore_target.cpu.features.isSuperSetOf(target.query.cpu_features_add);
    const agentcore_target_is_native = target.result.cpu.arch == host_agentcore_target.cpu.arch and
        target.result.os.tag == host_agentcore_target.os.tag and
        target.result.abi == host_agentcore_target.abi and
        agentcore_cpu_is_native;
    const agentcore_bundle_target_is_native = agentcore_target_is_native or
        (target.result.cpu.arch == host_agentcore_target.cpu.arch and
            target.result.os.tag == .windows and host_agentcore_target.os.tag == .windows and
            agentcore_cpu_is_native);
    const host_agentcore_triple = host_agentcore_target.zigTriple(b.allocator) catch @panic("OOM");
    const native_agentcore_failure = if (!target_was_explicit)
        b.addFail("AgentCore native execution requires explicit -Dtarget=<triple>")
    else if (!agentcore_bundle_target_is_native)
        b.addFail(b.fmt(
            "AgentCore native gate cannot run target {s} on host {s}; use agentcore:bundle for cross-target validation",
            .{ resolved_agentcore_target, host_agentcore_triple },
        ))
    else
        null;
    if (native_agentcore_failure) |failure|
        agentcore_consumer_step.dependOn(&failure.step)
    else {
        agentcore_consumer_step.dependOn(&consumer_cmd.step);
        agentcore_consumer_step.dependOn(&zig_package_check_cmd.step);
    }

    const agentcore_gate_step = b.step("agentcore:gate", "Build, link and run the native source-free AgentCore delivery gate");
    if (native_agentcore_failure) |failure| {
        agentcore_gate_step.dependOn(&failure.step);
    } else {
        agentcore_gate_step.dependOn(agentcore_test_step);
        agentcore_gate_step.dependOn(&consumer_cmd.step);
        agentcore_gate_step.dependOn(&zig_package_check_cmd.step);
        if (agentcoreRustTarget(target.result)) |rust_target| {
            const rust_native_cmd = b.addSystemCommand(&.{ "cargo", "run", "--locked", "--example", "link_probe" });
            rust_native_cmd.addArgs(&.{
                "--manifest-path",
                b.fmt("{s}/bindings/rust/Cargo.toml", .{agentcore_install_root}),
                "--target",
                rust_target,
                "--target-dir",
                b.getInstallPath(.prefix, b.fmt(".cargo-agentcore-native/{s}", .{resolved_agentcore_target})),
            });
            rust_native_cmd.setEnvironmentVariable("METASK_AGENTCORE_BUNDLE_DIR", agentcore_install_root_abs);
            rust_native_cmd.setCwd(b.path("."));
            rust_native_cmd.step.dependOn(&manifest_cmd.step);
            agentcore_gate_step.dependOn(&rust_native_cmd.step);
            const rust_test_cmd = b.addSystemCommand(&.{ "cargo", "test", "--locked" });
            rust_test_cmd.addArgs(&.{
                "--manifest-path",
                b.fmt("{s}/bindings/rust/Cargo.toml", .{agentcore_install_root}),
                "--target",
                rust_target,
                "--target-dir",
                b.getInstallPath(.prefix, b.fmt(".cargo-agentcore-test/{s}", .{resolved_agentcore_target})),
            });
            rust_test_cmd.setEnvironmentVariable("METASK_AGENTCORE_BUNDLE_DIR", agentcore_install_root_abs);
            rust_test_cmd.setCwd(b.path("."));
            rust_test_cmd.step.dependOn(&manifest_cmd.step);
            agentcore_gate_step.dependOn(&rust_test_cmd.step);
        } else {
            agentcore_gate_step.dependOn(&b.addFail("selected target has no supported AgentCore Rust triple").step);
        }
    }
    if (tfilter != null) agentcore_gate_step.dependOn(&b.addFail(
        "agentcore:gate does not accept -Dtfilter; use agentcore:test for filtered diagnostics",
    ).step);

    // test:lib —— 编译库全图(refAllDeclsRecursive),绿即证库与 UI 物理隔离。
    const core_test_mod = createCoreModule(b, target, optimize);
    const project_harness_eval_driver_mod = b.createModule(.{
        .root_source_file = b.path("scripts/project_harness_eval_driver.zig"),
        .target = target,
        .optimize = .ReleaseSafe,
        .link_libc = true,
    });
    project_harness_eval_driver_mod.addImport("cc", core_test_mod);
    const project_harness_eval_driver = b.addExecutable(.{
        .name = "metacodes-project-harness-eval",
        .root_module = project_harness_eval_driver_mod,
    });
    const install_project_harness_eval_driver = b.addInstallArtifact(
        project_harness_eval_driver,
        .{},
    );
    const project_harness_eval_driver_step = b.step(
        "eval:project-harness-driver",
        "Build the zero-provider project-Harness causal calibration driver",
    );
    project_harness_eval_driver_step.dependOn(&install_project_harness_eval_driver.step);
    const jev_recall_eval_driver_mod = b.createModule(.{
        .root_source_file = b.path("scripts/jev_recall_eval_driver.zig"),
        .target = target,
        .optimize = .ReleaseSafe,
        .link_libc = true,
    });
    jev_recall_eval_driver_mod.addImport("cc", core_test_mod);
    const jev_recall_eval_driver = b.addExecutable(.{
        .name = "metacodes-jev-recall-eval",
        .root_module = jev_recall_eval_driver_mod,
    });
    const jev_recall_eval_driver_step = b.step(
        "eval:jev-recall-driver",
        "Build the zero-provider System-One scoped-recall evaluation driver",
    );
    jev_recall_eval_driver_step.dependOn(&b.addInstallArtifact(jev_recall_eval_driver, .{}).step);
    const project_harness_lifecycle_driver_mod = b.createModule(.{
        .root_source_file = b.path("scripts/project_harness_lifecycle_driver.zig"),
        .target = target,
        .optimize = .ReleaseSafe,
        .link_libc = true,
    });
    project_harness_lifecycle_driver_mod.addImport("cc", core_test_mod);
    const project_harness_lifecycle_driver = b.addExecutable(.{
        .name = "metacodes-project-harness-lifecycle",
        .root_module = project_harness_lifecycle_driver_mod,
    });
    const install_project_harness_lifecycle_driver = b.addInstallArtifact(
        project_harness_lifecycle_driver,
        .{},
    );
    const project_harness_lifecycle_driver_step = b.step(
        "eval:project-harness-lifecycle-driver",
        "Build the zero-provider real correction-to-promotion lifecycle driver",
    );
    project_harness_lifecycle_driver_step.dependOn(
        &install_project_harness_lifecycle_driver.step,
    );
    const rule_impact_driver_mod = b.createModule(.{
        .root_source_file = b.path("scripts/rule_impact_driver.zig"),
        .target = target,
        .optimize = .ReleaseSafe,
        .link_libc = true,
    });
    rule_impact_driver_mod.addImport("cc", core_test_mod);
    const rule_impact_driver = b.addExecutable(.{
        .name = "metacodes-rule-impact-driver",
        .root_module = rule_impact_driver_mod,
    });
    const install_rule_impact_driver = b.addInstallArtifact(rule_impact_driver, .{});
    const rule_impact_driver_step = b.step(
        "eval:rule-impact-driver",
        "Build the zero-provider authenticated RuleImpact evaluation bridge",
    );
    rule_impact_driver_step.dependOn(&install_rule_impact_driver.step);
    // Explicit, expensive native L2: it builds a real promoted rule, starts a
    // loopback provider, and runs both full CLI artifacts. Keep it out of the
    // default aggregate so routine CI health does not pay Lean-build latency.
    const project_harness_kernel_cmd = b.addSystemCommand(&.{
        "bash",
        "scripts/build-project-harness-kernel.sh",
    });
    const project_harness_python = if (@import("builtin").os.tag == .windows) "python" else "python3";
    const project_harness_binary_boundary_cmd = b.addSystemCommand(&.{
        project_harness_python,
    });
    // The Python entrypoint and its local imports are evidence-producing build
    // inputs.  Passing only string paths lets Zig reuse a cached command after
    // an assertion changes, which can make a stale report look freshly green.
    project_harness_binary_boundary_cmd.addFileArg(
        b.path("scripts/eval/project_harness_binary_boundary.py"),
    );
    project_harness_binary_boundary_cmd.addFileInput(
        b.path("scripts/eval/project_harness_evolution.py"),
    );
    project_harness_binary_boundary_cmd.addFileInput(
        b.path("scripts/eval/memory_agent_runtime.py"),
    );
    project_harness_binary_boundary_cmd.addFileInput(
        b.path("scripts/build_project_rule.py"),
    );
    project_harness_binary_boundary_cmd.addArgs(&.{
        "--repo",
        b.build_root.path orelse ".",
        "--production",
    });
    project_harness_binary_boundary_cmd.addArtifactArg(exe);
    project_harness_binary_boundary_cmd.addArg("--shadow");
    project_harness_binary_boundary_cmd.addArtifactArg(project_harness_shadow_exe);
    project_harness_binary_boundary_cmd.addArg("--driver");
    project_harness_binary_boundary_cmd.addArtifactArg(project_harness_lifecycle_driver);
    project_harness_binary_boundary_cmd.addArgs(&.{
        "--kernel",
        b.pathFromRoot("zig-out/libexec/metacodes/metacodes-project-kernel"),
        "--builder",
        b.pathFromRoot("scripts/build_project_rule.py"),
        "--output",
        b.pathFromRoot("zig-out/reports/project-harness-binary-boundary.json"),
    });
    project_harness_binary_boundary_cmd.step.dependOn(&project_harness_kernel_cmd.step);
    const project_harness_binary_boundary_step = b.step(
        "test:project-harness-binary-boundary",
        "Run the real production/enforced vs eval/shadow loopback-provider L2",
    );
    project_harness_binary_boundary_step.dependOn(&project_harness_binary_boundary_cmd.step);
    const rule_impact_driver_l2_cmd = b.addSystemCommand(&.{project_harness_python});
    rule_impact_driver_l2_cmd.addFileArg(b.path("scripts/eval/rule_impact_driver_l2.py"));
    rule_impact_driver_l2_cmd.addArg("--eval-driver");
    rule_impact_driver_l2_cmd.addArtifactArg(project_harness_eval_driver);
    rule_impact_driver_l2_cmd.addArg("--impact-driver");
    rule_impact_driver_l2_cmd.addArtifactArg(rule_impact_driver);
    rule_impact_driver_l2_cmd.addArgs(&.{
        "--kernel",
        b.pathFromRoot("zig-out/libexec/metacodes/metacodes-project-kernel"),
    });
    rule_impact_driver_l2_cmd.step.dependOn(&project_harness_kernel_cmd.step);
    const rule_impact_driver_l2_step = b.step(
        "test:rule-impact-driver-l2",
        "Run the zero-provider journal-to-receipt-to-Lean RuleImpact L2",
    );
    rule_impact_driver_l2_step.dependOn(&rule_impact_driver_l2_cmd.step);
    const core_suites = addCoreSuites(b, target, optimize, core_test_mod, tfilter, lib_test_shards);
    const core_shard_reporter = b.addExecutable(.{
        .name = "metacodes-core-shard-reporter",
        .root_module = b.createModule(.{
            .root_source_file = b.path("scripts/sharded_test_reporter.zig"),
            .target = b.graph.host,
            .optimize = .ReleaseSafe,
        }),
    });
    const core_test_step = b.step("test:lib", "Run the complete metacodes-core suite in checked deterministic shards");
    core_test_step.dependOn(addCoreSuitesRun(b, "core suites", &core_suites, core_shard_reporter, staged_lean_kernels));

    const core_test_monolithic_step = b.step("test:lib-monolithic", "Run the complete metacodes-core suite with one diagnostic process per package");
    for (core_suites) |suite| {
        const core_monolithic_run = addTestRunArtifact(b, suite.compile);
        core_monolithic_run.setEnvironmentVariable("METACODES_TEST_SHARD_COUNT", "1");
        core_monolithic_run.setEnvironmentVariable("METACODES_TEST_SHARD_INDEX", "0");
        wireLeanKernelTestInputs(core_monolithic_run, staged_lean_kernels);
        core_test_monolithic_step.dependOn(&core_monolithic_run.step);
    }

    const shard_runner_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("scripts/sharded_test_runner.zig"),
            .target = b.graph.host,
            .optimize = .ReleaseSafe,
        }),
    });
    const shard_reporter_tests = addRecordedTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("scripts/sharded_test_reporter.zig"),
            .target = b.graph.host,
            .optimize = .ReleaseSafe,
        }),
    });
    const core_shard_harness_step = b.step("test:lib-shard-harness", "Test core shard partition and aggregate fail-closed checks");
    core_shard_harness_step.dependOn(&b.addRunArtifact(shard_runner_tests).step);
    core_shard_harness_step.dependOn(&addTestRunArtifact(b, shard_reporter_tests).step);

    // Diagnostic companion to test:lib. It runs the identical test graph and
    // semantics, but emits per-test timings plus slow-test buckets/top-N so
    // performance work is driven by evidence instead of guessed timeouts.
    const core_test_times_step = b.step("test:lib-times", "Run metacodes-core tests with per-test timing diagnostics");
    for (core_suites) |suite| {
        const core_timed_test = b.addTest(.{
            .name = b.fmt("{s}-times", .{suite.compile.name}),
            .root_module = suite.compile.root_module,
            .filters = if (tfilter) |filter_text| &.{filter_text} else &.{},
            .test_runner = .{
                .path = b.path("scripts/time_test_runner.zig"),
                .mode = .simple,
            },
        });
        const core_timed_run = addTestRunArtifact(b, core_timed_test);
        wireLeanKernelTestInputs(core_timed_run, staged_lean_kernels);
        core_test_times_step.dependOn(&core_timed_run.step);
    }
    core_test_step.dependOn(http_status_gate_step);

    // test:mcp —— #405: the shared MCP client alone, with no CLI, AgentCore or
    // AgentLoop in its graph. Same shape and reason as test:provider below; its
    // tests also run in the main suites, this is the proof of independence.
    const mcp_test_mod = b.createModule(.{
        .root_source_file = b.path("packages/coding/src/mcp_test_root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    addPackageFileImports(b, mcp_test_mod, "coding");
    const mcp_test = addRecordedTest(b, .{
        .name = "mcp-test",
        .root_module = mcp_test_mod,
        .filters = if (tfilter) |filter_text| &.{filter_text} else &.{},
    });
    const mcp_test_step = b.step("test:mcp", "Test the shared MCP client in isolation (#405)");
    mcp_test_step.dependOn(&addTestRunArtifact(b, mcp_test).step);

    // test:provider —— issue #16 provider offer kernel, in isolation.
    // Compiles the subsystem from a narrow root, which proves it *builds*
    // standalone. It does not enforce the import boundary — the module root is
    // `src/`, so any file under it is importable — that is
    // `subsystem:boundary`'s job. `test` runs it: left to be run by hand, this
    // root and the picker's came to compile the whole application, then
    // stopped compiling, and nothing noticed. It is also the only root that
    // reaches `provider/capability_matrix_test.zig`.
    const provider_test_mod = b.createModule(.{
        .root_source_file = b.path("packages/ai/src/provider_test_root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    addPackageFileImports(b, provider_test_mod, "ai");
    const provider_test = addRecordedTest(b, .{ .name = "provider-test", .root_module = provider_test_mod });
    const provider_test_step = b.step("test:provider", "Test the provider offer kernel in isolation (issue #16)");
    provider_test_step.dependOn(&addTestRunArtifact(b, provider_test).step);

    // subsystem:boundary —— the provider kernel, the picker and the MCP client
    // may import only what their doc comments say, and so may every file they
    // reach; nothing metacodes-core reaches from `src/lib.zig` may import the
    // application side beyond a baseline that only shrinks (#448), and no
    // file under `apps/cli/src/daemon/` or `apps/cli/src/web/` may import the AgentLoop beyond
    // another such baseline (#445). The
    // compile-from-a-narrow-root gates and `test:lib` cannot enforce it: their
    // module root is `src/`, so any file under it is importable, and lazy
    // analysis skips imports in code nothing calls. This checks the rule where
    // the rule lives, in the source.
    const subsystem_boundary_mod = b.createModule(.{
        .root_source_file = b.path("scripts/subsystem_boundary_gate.zig"),
        .target = b.graph.host,
        .optimize = .ReleaseSafe,
    });
    const subsystem_boundary_exe = b.addExecutable(.{
        .name = "subsystem-boundary-gate",
        .root_module = subsystem_boundary_mod,
    });
    const subsystem_boundary_run = b.addRunArtifact(subsystem_boundary_exe);
    subsystem_boundary_run.setCwd(b.path("."));
    subsystem_boundary_run.addArg(".");
    const subsystem_boundary_unit = addRecordedTest(b, .{
        .name = "subsystem-boundary-gate-unit",
        .root_module = subsystem_boundary_mod,
    });
    const subsystem_boundary_step = b.step(
        "subsystem:boundary",
        "Enforce the provider, picker, MCP client, metacodes-core and host import boundaries (#16, #405, #445, #448)",
    );
    subsystem_boundary_step.dependOn(&subsystem_boundary_run.step);
    subsystem_boundary_step.dependOn(&addTestRunArtifact(b, subsystem_boundary_unit).step);

    // test:picker —— issue #16 cross-UI model picker, in isolation.
    // Same shape as `test:provider`, and run by `test` for the same reason: it
    // proves the picker builds standalone. The rule that it may reach only the
    // provider kernel and the terminal theme is enforced by
    // `subsystem:boundary`.
    const picker_test_mod = b.createModule(.{
        .root_source_file = b.path("apps/cli/src/picker_test_root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    addPlatform(b, addInternal(b, picker_test_mod, false));
    const picker_test = addRecordedTest(b, .{ .name = "picker-test", .root_module = picker_test_mod });
    const picker_test_step = b.step("test:picker", "Test the cross-UI model picker in isolation (issue #16)");
    picker_test_step.dependOn(&addTestRunArtifact(b, picker_test).step);

    // test:platform —— 可移植抽象层(sync/process/fs/signal/rng/paths)。platform 成独立命名模块后
    // 其测试不再聚合进 cc-test，故独立入口，并由 `test` 依赖。fork 真子进程的测试需
    // METACODES_PROC_TEST=1,`test` 里不设 —— 并行的 build runner 下 fork 会崩(见 process.zig
    // `procSpawnTestsEnabled`);它们由 CI 的 "Native platform modules" 用独立 `zig test` 跑。
    const platform_test_mod = b.createModule(.{
        .root_source_file = b.path("packages/base/src/platform/platform.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    const platform_test = addRecordedTest(b, .{ .name = "platform-test", .root_module = platform_test_mod });
    const platform_test_step = b.step("test:platform", "Test the portable platform abstraction layer");
    const platform_test_run = addTestRunArtifact(b, platform_test);
    platform_test_step.dependOn(&platform_test_run.step);

    // example —— 独立消费者,经 module 用库跑一轮 agent loop(见 example/main.zig)。
    const example_mod = b.createModule(.{
        .root_source_file = b.path("example/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    example_mod.addImport("metacodes-core", core_mod);
    // 注:不在 example_mod 上 addHl —— hl module 随 core_mod 传入,无需重复接。
    const example_exe = b.addExecutable(.{ .name = "example", .root_module = example_mod });
    const example_step = b.step("example", "Build & run the metacodes-core example");
    example_step.dependOn(&b.addRunArtifact(example_exe).step);

    // Zero-provider paired microbenchmark for the once-per-generation plugin
    // snapshot/inventory cost. This is a performance regression gate, not
    // coding-quality evidence (see doc/PLUGIN_EVALUATION.md).
    const plugin_bench_mod = b.createModule(.{
        .root_source_file = b.path("scripts/plugin_snapshot_bench.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    plugin_bench_mod.addImport("metacodes-core", core_mod);
    const plugin_bench_exe = b.addExecutable(.{
        .name = "plugin-snapshot-bench",
        .root_module = plugin_bench_mod,
    });
    const plugin_bench_step = b.step(
        "plugin:bench",
        "Run the zero-provider immutable plugin snapshot regression benchmark",
    );
    plugin_bench_step.dependOn(&b.addRunArtifact(plugin_bench_exe).step);

    // Load benchmark for the sealed gateway (doc/SEALED_GATEWAY_SCALE_DESIGN.md
    // §10): in-process mock model, N concurrent clients, Steps per second and
    // gateway overhead percentiles. No provider is called.
    const sealed_bench_mod = b.createModule(.{
        .root_source_file = b.path("scripts/sealed_gateway_bench.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    sealed_bench_mod.addImport("metacodes-core", core_mod);
    addPlatform(b, sealed_bench_mod);
    const sealed_bench_exe = b.addExecutable(.{
        .name = "sealed-gateway-bench",
        .root_module = sealed_bench_mod,
    });
    const sealed_bench_run = b.addRunArtifact(sealed_bench_exe);
    if (b.args) |args| sealed_bench_run.addArgs(args);
    const sealed_bench_step = b.step(
        "sealed:bench",
        "Run the sealed gateway load benchmark (mock model; --concurrency/--runs/--steps/--latency-ms)",
    );
    sealed_bench_step.dependOn(&sealed_bench_run.step);

    const run_step = b.step("run", "Run the release app");
    const run_cmd = b.addRunArtifact(exe);
    run_step.dependOn(&run_cmd.step);
    if (b.args) |args| {
        run_cmd.addArgs(args);
    }

    const run_debug_step = b.step("run-debug", "Run the debug app");
    const run_debug_cmd = b.addRunArtifact(debug_exe);
    run_debug_step.dependOn(&run_debug_cmd.step);
    if (b.args) |args| {
        run_debug_cmd.addArgs(args);
    }

    // `test` is exactly its three parts; nothing else is wired into it
    // (scripts/tests/test_gate_manifest.py checks this). CI runs the parts on
    // separate runners, so a check wired straight into `test` would run on no
    // CI runner at all (doc/CI_DESIGN.md §4).
    // `test:units` is the unit and component test binaries and the
    // repository's script unit suites; `test:integration` is the integration
    // suite (in its shards) and the spikes, which wait for the ReleaseSmall
    // app; `test:product` drives the built product end to end (the evaluation
    // harness, the smokes, the daemon and the TinyKG transport).
    const test_step = b.step("test", "Run tests");
    const units_test_step = b.step("test:units", "Run the unit and component test binaries and the script unit suites (part of `test`)");
    const integration_test_step = b.step("test:integration", "Run the integration suite against the installed CLI, and the spikes (part of `test`)");
    const product_test_step = b.step("test:product", "Run the built product end to end: evaluation harness, smokes, daemon (part of `test`)");
    const product_runtime_step = b.step("test:product-runtime", "Run product runtime smokes for a change outside the evaluation harness");
    const eval_test_step = b.step("test:eval", "Test the harness evaluation framework");
    const bench_test_step = b.step("test:bench", "Run the Bench/Harbor Python unit suites");
    const bench_smoke_step = b.step("test:bench-smoke", "Run the Bench CLI smoke against the built binary");
    product_test_step.dependOn(product_runtime_step);
    product_test_step.dependOn(eval_test_step);
    test_step.dependOn(units_test_step);
    test_step.dependOn(integration_test_step);
    test_step.dependOn(product_test_step);
    // `test:cli` is the cli package's tests: the inline tests of apps/cli/src,
    // the picker root, apps/cli/tests in its shards and the termios spike. It is
    // part of `test:units`, and what CI runs for a change scripts/ci_scope.py
    // confines to the cli package.
    const facade_test_step = b.step("test:facade", "Run the facade package's tests: src/lib.zig and src/internal.zig (part of `test:units`)");
    units_test_step.dependOn(facade_test_step);
    const cli_test_step = b.step("test:cli", "Run the cli package's tests: apps/cli/src inline tests, the picker root and apps/cli/tests (part of `test:units`)");
    units_test_step.dependOn(cli_test_step);
    const package_test_steps = [lower_packages.len]*std.Build.Step{
        b.step("test:base", "Run the base package's inline tests and the platform and release-contract roots (part of `test:units`)"),
        b.step("test:lsp", "Run the lsp package's inline tests (part of `test:units`)"),
        b.step("test:ai", "Run the ai package's inline tests and the provider root (part of `test:units`)"),
        b.step("test:kernel", "Run the kernel package's tests, fake provider and fake tools only (part of `test:units`)"),
        b.step("test:guard", "Run the guard package's inline tests (part of `test:units`)"),
        b.step("test:jev", "Run the jev package's inline tests (part of `test:units`)"),
        b.step("test:telemetry", "Run the telemetry package's inline tests (part of `test:units`)"),
        b.step("test:coding", "Run the coding package's inline tests and the MCP root (part of `test:units`)"),
        b.step("test:session", "Run the session package's inline tests (part of `test:units`)"),
        b.step("test:teamwork", "Run the teamwork package's inline tests (part of `test:units`)"),
    };
    for (package_test_steps) |package_test_step| units_test_step.dependOn(package_test_step);
    // Built by nothing else in the suite; compiling it here keeps it in step
    // with the runtime API it calls.
    eval_test_step.dependOn(&jev_recall_eval_driver.step);
    // The same holds for the rule-author probe and the project-rule pilot:
    // left to their eval steps, both stopped compiling when the state root
    // became an explicit parameter and nothing noticed. Check-only compiles
    // (no binary is requested, so no code generation). The pilot is zero-paid
    // and hermetic, so macOS also runs it: a drifted TinyKG daemon or provider
    // contract fails here rather than on the next manual run.
    if (@import("builtin").os.tag != .windows) {
        eval_test_step.dependOn(&b.addExecutable(.{
            .name = "rule-author-feasibility-check",
            .root_module = rule_author_trial_mod,
        }).step);
        eval_test_step.dependOn(&b.addExecutable(.{
            .name = "project-rule-mac-pilot-check",
            .root_module = project_rule_mac_pilot_mod,
        }).step);
    }
    if (@import("builtin").os.tag == .macos) eval_test_step.dependOn(&project_rule_mac_pilot_run.step);
    package_test_steps[packageIndex("base")].dependOn(release_test_step);
    units_test_step.dependOn(http_status_gate_step);
    units_test_step.dependOn(subsystem_boundary_step);
    package_test_steps[packageIndex("ai")].dependOn(provider_test_step);
    package_test_steps[packageIndex("coding")].dependOn(mcp_test_step);
    cli_test_step.dependOn(picker_test_step);
    package_test_steps[packageIndex("base")].dependOn(platform_test_step);
    const tinykg_contract_test_cmd = b.addSystemCommand(&.{
        if (@import("builtin").os.tag == .windows) "python" else "python3",
        "-m",
        "unittest",
        "scripts.tests.test_stage_tinykg_binary",
        "scripts.tests.test_build_tinykg_bundle",
        "-v",
    });
    const tinykg_contract_test_step = b.step(
        "test:tinykg-binary",
        "Test the bundled and explicit manually maintained TinyKG boundary",
    );
    tinykg_contract_test_step.dependOn(&tinykg_contract_test_cmd.step);
    units_test_step.dependOn(&tinykg_contract_test_cmd.step);

    // QuickJS is upstream bytes plus patches/*.patch: the verifier fails on a
    // drifted, undeclared or edited file and on a patch that no longer applies.
    const quickjs_sources_test_cmd = b.addSystemCommand(&.{
        if (@import("builtin").os.tag == .windows) "python" else "python3",
        "-m",
        "unittest",
        "scripts.tests.test_stage_quickjs_sources",
        "-v",
    });
    const quickjs_sources_test_step = b.step(
        "test:quickjs-sources",
        "Verify the vendored QuickJS sources, patches and manifest",
    );
    quickjs_sources_test_step.dependOn(&quickjs_sources_test_cmd.step);
    units_test_step.dependOn(&quickjs_sources_test_cmd.step);

    // The trajectory audit itself only runs against a real ~/.metacodes, which
    // CI does not have - but its parsing does not need one, and two defects in
    // it were caught by these tests rather than by the real data (which
    // happened not to exercise them).
    const audit_test_cmd = b.addSystemCommand(&.{
        if (@import("builtin").os.tag == .windows) "python" else "python3",
        "-m",
        "unittest",
        "scripts.tests.test_audit_trajectories",
        "-v",
    });
    const audit_test_step = b.step(
        "test:trajectory-audit",
        "Test the session-transcript audit (parsing, pairing, privacy)",
    );
    audit_test_step.dependOn(&audit_test_cmd.step);
    units_test_step.dependOn(&audit_test_cmd.step);
    const doc_check_cmd = b.addSystemCommand(&.{
        if (@import("builtin").os.tag == .windows) "python" else "python3",
        "scripts/check_doc_links.py",
    });
    const doc_facts_cmd = b.addSystemCommand(&.{
        if (@import("builtin").os.tag == .windows) "python" else "python3",
        "scripts/check_doc_facts.py",
    });
    // A version without `-dev` is legal only on its tagged commit or on a
    // `release/<version>` head: closes the window between a release PR merging
    // and the reopen PR (doc/RELEASE_AUTOMATION_DESIGN.md stage D).
    const version_state_cmd = b.addSystemCommand(&.{
        if (@import("builtin").os.tag == .windows) "python" else "python3",
        "scripts/check_version_state.py",
    });
    const doc_check_step = b.step("doc:check", "Check documentation links, facts and the version state");
    doc_check_step.dependOn(&doc_check_cmd.step);
    doc_check_step.dependOn(&doc_facts_cmd.step);
    doc_check_step.dependOn(&version_state_cmd.step);
    const doc_references_cmd = b.addSystemCommand(&.{
        if (@import("builtin").os.tag == .windows) "python" else "python3",
        "scripts/eval/plugin_release_gate.py",
        "--validate-only",
    });
    const doc_references_step = b.step("doc:references", "Validate protocol paths and pins without running the product or providers");
    doc_references_step.dependOn(&doc_references_cmd.step);
    doc_check_step.dependOn(doc_references_step);
    const release_docs_sources_cmd = b.addSystemCommand(&.{
        if (@import("builtin").os.tag == .windows) "python" else "python3",
        "scripts/check_release_docs.py",
    });
    doc_check_step.dependOn(&release_docs_sources_cmd.step);
    const notices_cmd = b.addSystemCommand(&.{ if (@import("builtin").os.tag == .windows) "python" else "python3", "scripts/gen_third_party_notices.py", "--check" });
    const notices_step = b.step("release:notices", "Check generated third-party notices");
    notices_step.dependOn(&notices_cmd.step);
    doc_check_step.dependOn(notices_step);
    const release_docs_check_cmd = b.addSystemCommand(&.{
        if (@import("builtin").os.tag == .windows) "python" else "python3",
        "scripts/check_release_docs.py",
        "--prefix",
        b.getInstallPath(.prefix, ""),
    });
    release_docs_check_cmd.step.dependOn(release_docs_step);
    release_docs_check_cmd.step.dependOn(notices_step);
    const release_docs_check_step = b.step("release:docs:check", "Stage and verify only release documents, licences and generated notices");
    release_docs_check_step.dependOn(&release_docs_check_cmd.step);
    const release_docs_test_cmd = b.addSystemCommand(&.{
        if (@import("builtin").os.tag == .windows) "python" else "python3",
        "-m",
        "unittest",
        "scripts.tests.test_check_release_docs",
        "-v",
    });
    units_test_step.dependOn(&release_docs_test_cmd.step);
    const doc_facts_test_cmd = b.addSystemCommand(&.{
        if (@import("builtin").os.tag == .windows) "python" else "python3",
        "-m",
        "unittest",
        "scripts.tests.test_check_doc_facts",
        "-v",
    });
    const doc_facts_test_step = b.step("test:doc-facts", "Test documentation fact checks");
    doc_facts_test_step.dependOn(&doc_facts_test_cmd.step);
    units_test_step.dependOn(&doc_facts_test_cmd.step);
    // Every std.Io.Threaded goes through platform.signal.threadedIo (SIGPIPE
    // must stay ignored; see packages/base/src/platform/signal.zig).
    const io_threaded_test_cmd = b.addSystemCommand(&.{
        if (@import("builtin").os.tag == .windows) "python" else "python3",
        "-m",
        "unittest",
        "scripts.tests.test_io_threaded_discipline",
        "-v",
    });
    const io_threaded_test_step = b.step("test:io-threaded", "Test that std.Io.Threaded is created only through platform.signal.threadedIo");
    io_threaded_test_step.dependOn(&io_threaded_test_cmd.step);
    units_test_step.dependOn(&io_threaded_test_cmd.step);
    // Production threads state their stack through platform.thread.spawn: std's
    // 16 MiB default is a 16 MiB commit per thread on Windows (#503).
    const thread_stack_test_cmd = b.addSystemCommand(&.{
        if (@import("builtin").os.tag == .windows) "python" else "python3",
        "-m",
        "unittest",
        "scripts.tests.test_thread_stack_discipline",
        "-v",
    });
    const thread_stack_test_step = b.step("test:thread-stack", "Test that production threads spawn through platform.thread.spawn with a stated stack");
    thread_stack_test_step.dependOn(&thread_stack_test_cmd.step);
    units_test_step.dependOn(&thread_stack_test_cmd.step);
    // The REPL's SIGWINCH handler has no SA_RESTART: its terminal reads retry
    // EINTR and its terminal writes go through pfs.writeAll (#340).
    const terminal_io_test_cmd = b.addSystemCommand(&.{
        if (@import("builtin").os.tag == .windows) "python" else "python3",
        "-m",
        "unittest",
        "scripts.tests.test_terminal_io_discipline",
        "-v",
    });
    const terminal_io_test_step = b.step("test:terminal-io", "Test that REPL terminal reads retry EINTR and writes go through pfs.writeAll");
    terminal_io_test_step.dependOn(&terminal_io_test_cmd.step);
    units_test_step.dependOn(&terminal_io_test_cmd.step);
    // Only the Renderer writes past the inline viewport: no ED 1/2/3 outside
    // RenderRegion.resetScreen, no cursor save/restore, no direct terminal
    // write outside the listed functions (doc/TUI_VIEWPORT_OWNERSHIP.md).
    const scrollback_test_cmd = b.addSystemCommand(&.{
        if (@import("builtin").os.tag == .windows) "python" else "python3",
        "-m",
        "unittest",
        "scripts.tests.test_scrollback_discipline",
        "-v",
    });
    const scrollback_test_step = b.step("test:scrollback", "Test that only the TUI Renderer erases the screen and writes the scrollback");
    scrollback_test_step.dependOn(&scrollback_test_cmd.step);
    units_test_step.dependOn(&scrollback_test_cmd.step);
    // No built-in destination that is on by default is cleartext to a public
    // host (#474): the product's `http://` literals name loopback only, except
    // the Jev default no host takes, and the CLI's decision stays off.
    const builtin_egress_test_cmd = b.addSystemCommand(&.{
        if (@import("builtin").os.tag == .windows) "python" else "python3",
        "-m",
        "unittest",
        "scripts.tests.test_builtin_egress_discipline",
        "-v",
    });
    const builtin_egress_test_step = b.step("test:builtin-egress", "Test that no default-on built-in destination is cleartext to a public host");
    builtin_egress_test_step.dependOn(&builtin_egress_test_cmd.step);
    units_test_step.dependOn(&builtin_egress_test_cmd.step);
    const http_answer_test_cmd = b.addSystemCommand(&.{
        if (@import("builtin").os.tag == .windows) "python" else "python3",
        "-m",
        "unittest",
        "scripts.tests.test_http_answer_discipline",
        "-v",
    });
    const http_answer_test_step = b.step("test:http-answer", "Test that every HTTP response head and body in src is read through api/http_connection");
    http_answer_test_step.dependOn(&http_answer_test_cmd.step);
    units_test_step.dependOn(&http_answer_test_cmd.step);
    const keep_server_open_test_cmd = b.addSystemCommand(&.{
        if (@import("builtin").os.tag == .windows) "python" else "python3",
        "-m",
        "unittest",
        "scripts.tests.test_keep_server_open_discipline",
        "-v",
    });
    const keep_server_open_test_step = b.step("test:keep-server-open", "Test that every request in src that closes its own connection asks the server to keep it open");
    keep_server_open_test_step.dependOn(&keep_server_open_test_cmd.step);
    units_test_step.dependOn(&keep_server_open_test_cmd.step);
    const model_name_test_mod = b.createModule(.{
        .root_source_file = b.path("tests/model_name_sources.zig"),
        .target = target,
        .optimize = optimize,
    });
    model_name_test_mod.addImport("metacodes-base", packageModules(b, false)[packageIndex("base")]);
    const model_name_test_cmd = addTestRunArtifact(b, addRecordedTest(b, .{
        .name = "model-name-sources",
        .root_module = model_name_test_mod,
    }));
    model_name_test_cmd.setCwd(b.path("."));
    const model_name_test_step = b.step("test:model-name", "Test that model routing sources match model names through api/model_name");
    model_name_test_step.dependOn(&model_name_test_cmd.step);
    units_test_step.dependOn(&model_name_test_cmd.step);
    const gate_manifest_test_cmd = b.addSystemCommand(&.{
        if (@import("builtin").os.tag == .windows) "python" else "python3",
        "-m",
        "unittest",
        "scripts.tests.test_gate_manifest",
        "-v",
    });
    const gate_manifest_test_step = b.step("test:gate-manifest", "Test the AGENTS.md and CI gate manifest");
    gate_manifest_test_step.dependOn(&gate_manifest_test_cmd.step);
    units_test_step.dependOn(&gate_manifest_test_cmd.step);
    const test_id_fixture = addRecordedTest(b, .{
        .name = "test-id-fixture",
        .root_module = b.createModule(.{
            .root_source_file = b.path("scripts/test_id_fixture.zig"),
            .target = b.graph.host,
        }),
    });
    const test_id_fixture_run = addTestRunArtifact(b, test_id_fixture);
    const test_id_fixture_records = test_id_fixture_run.addPrefixedOutputDirectoryArg("--test-ids-dir=", "test-ids");
    const test_id_fixture_check = b.addSystemCommand(&.{
        if (@import("builtin").os.tag == .windows) "python" else "python3",
        "scripts/test_ids.py",
        "collect",
        "--raw",
    });
    test_id_fixture_check.addDirectoryArg(test_id_fixture_records);
    test_id_fixture_check.expectStdOutEqual(
        "zig:<unnamed>\tscripts.test_id_fixture\tpass\t1\n" ++
            "zig:passes\tscripts.test_id_fixture\tpass\t1\n" ++
            "zig:skips\tscripts.test_id_fixture\tskip\t1\n",
    );
    units_test_step.dependOn(&test_id_fixture_check.step);
    const test_ids_check_cmd = b.addSystemCommand(&.{
        if (@import("builtin").os.tag == .windows) "python" else "python3",
        "scripts/test_ids.py",
        "check",
    });
    const test_ids_test_cmd = b.addSystemCommand(&.{
        if (@import("builtin").os.tag == .windows) "python" else "python3",
        "-m",
        "unittest",
        "scripts.tests.test_test_ids",
        "-v",
    });
    const test_ids_test_step = b.step("test:test-ids", "Test the executed-test ID lists and their base comparison");
    test_ids_test_step.dependOn(&test_ids_test_cmd.step);
    test_ids_test_step.dependOn(&test_id_fixture_check.step);
    units_test_step.dependOn(&test_ids_test_cmd.step);
    const ci_evidence_test_cmd = b.addSystemCommand(&.{
        if (@import("builtin").os.tag == .windows) "python" else "python3",
        "-m",
        "unittest",
        "scripts.tests.test_ci_evidence",
        "-v",
    });
    const ci_evidence_test_step = b.step("test:ci-evidence", "Test CI evidence");
    ci_evidence_test_step.dependOn(&ci_evidence_test_cmd.step);
    units_test_step.dependOn(&ci_evidence_test_cmd.step);
    const release_cut_test_cmd = b.addSystemCommand(&.{
        if (@import("builtin").os.tag == .windows) "python" else "python3",
        "-m",
        "unittest",
        "scripts.tests.test_release_cut",
        "-v",
    });
    const release_cut_test_step = b.step("test:release-cut", "Test the release cut / reopen rules and the version-state gate");
    release_cut_test_step.dependOn(&release_cut_test_cmd.step);
    units_test_step.dependOn(&release_cut_test_cmd.step);
    // The rule-control sensors read source text, so moving the code a sensor
    // reads turns its rule red without failing any product test. Only the
    // dispatch-only rule-control workflow ran them, and three drifted
    // unnoticed. The suite observes every rule on the checked-in tree, which
    // fails the drift in the change that causes it; the Lean decision and
    // replayed feedback stay in `rule-check`.
    const rule_control_test_cmd = b.addSystemCommand(&.{
        if (@import("builtin").os.tag == .windows) "python" else "python3",
        "-m",
        "unittest",
        "scripts.tests.test_rule_control",
        "-v",
    });
    const rule_control_test_step = b.step("test:rule-control", "Test the rule-control sensors on fixtures and on the checked-in tree");
    rule_control_test_step.dependOn(&rule_control_test_cmd.step);
    cli_test_step.dependOn(&rule_control_test_cmd.step);
    const gate_fmt = b.addFmt(.{ .paths = &.{ "build.zig", "src", "apps", "packages", "tests" }, .check = true });
    const gate_coverage = if (@import("builtin").os.tag == .windows)
        b.addSystemCommand(&.{ "cmd", "/C", "echo scripts/test_coverage_audit.sh is bash-only; skipped on Windows" })
    else
        b.addSystemCommand(&.{"scripts/test_coverage_audit.sh"});
    // The checklist ends with `git diff --check`; the aggregate gate runs it too,
    // so the one advertised command really is the whole list.
    const gate_diff_check = b.addSystemCommand(&.{ "git", "diff", "--check" });
    // The checklist runs `zig build test` and `zig build test:lib
    // -Doptimize=ReleaseSafe`, but one invocation has one -Doptimize. So the
    // full suite runs at the invocation's (Debug by default) while the gate owns
    // a ReleaseSafe build of the core suite: the same compilation as that
    // checklist command, so either warms the cache for the other, and none extra
    // when the invocation already is ReleaseSafe.
    const gate_core_suite = if (optimize == .ReleaseSafe) core_test_step else addCoreSuitesRun(
        b,
        "ReleaseSafe core suites",
        &addCoreSuites(b, target, .ReleaseSafe, createCoreModule(b, target, .ReleaseSafe), tfilter, lib_test_shards),
        core_shard_reporter,
        staged_lean_kernels,
    );
    // gate:static —— the guards that only read the source (#587). Inside
    // gate:pr they ran beside every compile and test step, and the build
    // runner has no fail-fast, so a guard that fails in seconds on its own was
    // reported only at the end of the whole gate. The checklist and every CI
    // gate leg run this first; gate:pr still includes it.
    const gate_static_step = b.step("gate:static", "Run the source-level guards alone: fmt, the boundary gates, the discipline scans, git diff --check");
    gate_static_step.dependOn(&gate_fmt.step);
    // The boundary gates' scans only: their self-tests are test binaries,
    // which bring in the fs-helper install (`addTestRunArtifact`), and run
    // in `test:units` with the rest of the suite.
    gate_static_step.dependOn(&http_status_gate_run.step);
    gate_static_step.dependOn(&subsystem_boundary_run.step);
    gate_static_step.dependOn(&io_threaded_test_cmd.step);
    gate_static_step.dependOn(&thread_stack_test_cmd.step);
    gate_static_step.dependOn(&terminal_io_test_cmd.step);
    gate_static_step.dependOn(&scrollback_test_cmd.step);
    gate_static_step.dependOn(&builtin_egress_test_cmd.step);
    gate_static_step.dependOn(&http_answer_test_cmd.step);
    gate_static_step.dependOn(&keep_server_open_test_cmd.step);
    gate_static_step.dependOn(&model_name_test_cmd.step);
    gate_static_step.dependOn(&test_ids_check_cmd.step);
    gate_static_step.dependOn(&gate_diff_check.step);
    const gate_lint = b.addSystemCommand(&.{
        if (@import("builtin").os.tag == .windows) "python" else "python3",
        "scripts/lint.py",
    });
    const lint_step = b.step("lint", "Lint Python, shell scripts and GitHub Actions workflows");
    lint_step.dependOn(&gate_lint.step);
    const gate_pr_step = b.step("gate:pr", "Run the AGENTS.md pre-submit checklist");
    const eval_python_exe = if (@import("builtin").os.tag == .windows) "python" else "python3";
    if (evalPythonFailure(b, eval_python_exe)) |message| {
        gate_pr_step.dependOn(&b.addFail(message).step);
    } else {
        gate_pr_step.dependOn(gate_static_step);
        gate_pr_step.dependOn(&gate_lint.step);
        gate_pr_step.dependOn(test_step);
        gate_pr_step.dependOn(gate_core_suite);
        gate_pr_step.dependOn(&gate_coverage.step);
        gate_pr_step.dependOn(doc_check_step);
    }
    const affected_cmd = b.addSystemCommand(&.{
        if (@import("builtin").os.tag == .windows) "python" else "python3",
        "scripts/ci_scope.py",
        "--event",
        "local",
        "--base",
        b.option([]const u8, "affected-base", "test:affected: the revision whose merge base with HEAD the change is measured from") orelse "origin/main",
        "--candidate",
        "",
        "--github-summary",
        "",
        "--run",
        "--zig",
        b.graph.zig_exe,
    });
    affected_cmd.setCwd(b.path("."));
    affected_cmd.has_side_effects = true;
    b.step("test:affected", "Run the tests CI selects for the change against origin/main, working tree included (scripts/ci_scope.py)").dependOn(&affected_cmd.step);

    const update_contract = b.option(bool, "update-contract", "test:contract: rewrite the snapshots under tests/contract instead of comparing") orelse false;
    const contract_step = b.step("test:contract", "Compare the external contracts with their snapshots under tests/contract: ABI, Zig API, provider requests, events, on-disk formats, CLI");
    const zig_api_snapshot_tool = b.addExecutable(.{
        .name = "zig-api-snapshot",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/contract/zig_api.zig"),
            .target = b.graph.host,
            .optimize = .ReleaseSafe,
        }),
    });
    const zig_api_snapshot = b.addRunArtifact(zig_api_snapshot_tool);
    zig_api_snapshot.has_side_effects = true;
    zig_api_snapshot.setCwd(b.path("."));
    zig_api_snapshot.addArgs(&.{ "src/lib.zig", "metacodes-core", "tests/contract", "zig_api/metacodes-core.txt", manifest.version, manifest.minimum_zig_version });
    if (update_contract) zig_api_snapshot.addArg("--update");
    gate_static_step.dependOn(&zig_api_snapshot.step);
    units_test_step.dependOn(&zig_api_snapshot.step);
    contract_step.dependOn(&zig_api_snapshot.step);

    const agentcore_h = b.addTranslateC(.{
        .root_source_file = b.path("sdk/metask/agentcore.h"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    const contract_mod = b.createModule(.{
        .root_source_file = b.path("tests/contract/contract_test.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .strip = true,
    });
    contract_mod.addImport("harness", test_harness_mod);
    contract_mod.addImport("cc", test_cc_mod);
    contract_mod.addImport("agentcore_h", agentcore_h.createModule());
    contract_mod.addImport("agentcore_binary", b.createModule(.{ .root_source_file = b.path("scripts/agentcore_binary.zig") }));
    contract_mod.addImport("agentcore-sdk", agentcore_sdk_mod);
    addPlatform(b, contract_mod);
    const contract_test = addRecordedTest(b, .{
        .name = "contract",
        .root_module = contract_mod,
        .filters = if (tfilter) |filter_text| &.{filter_text} else &.{},
    });
    const contract_run = addTestRunArtifact(b, contract_test);
    contract_run.setCwd(b.path("."));
    contract_run.setEnvironmentVariable("TZ", "UTC");
    contract_run.setEnvironmentVariable("SHELL", "/bin/sh");
    contract_run.setEnvironmentVariable("METACODES_CONTRACT_ROOT", b.pathFromRoot("tests/contract"));
    contract_run.setEnvironmentVariable("METACODES_CONTRACT_UPDATE", if (update_contract) "1" else "0");
    contract_run.setEnvironmentVariable("METACODES_CONTRACT_VERSION", manifest.version);
    contract_run.setEnvironmentVariable("METACODES_CONTRACT_AGENTCORE_HEADER", b.pathFromRoot("sdk/metask/agentcore.h"));
    contract_run.setEnvironmentVariable("METACODES_TEST_CLI_BIN", b.getInstallPath(.bin, exe.out_filename));
    contract_run.setEnvironmentVariable("METACODES_CONTRACT_MOCK_MCP", b.getInstallPath(.bin, mock_mcp_exe.out_filename));
    const contract_agentcore_shared = b.addInstallArtifact(agentcore_shared_lib, .{
        .dest_dir = .{ .override = .{ .custom = "contract" } },
        .implib_dir = .disabled,
        .pdb_dir = .disabled,
        .h_dir = .disabled,
    });
    contract_run.setEnvironmentVariable("METACODES_CONTRACT_AGENTCORE_SHARED", b.getInstallPath(.{ .custom = "contract" }, agentcore_shared_lib.out_filename));
    contract_run.step.dependOn(&contract_agentcore_shared.step);
    const contract_c_consumer_mod = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    contract_c_consumer_mod.addCSourceFile(.{
        .file = b.path("tests/agentcore_artifact_consumer/consumer.c"),
        .flags = &.{ "-std=c11", "-DMETASK_AGENTCORE_CONSUMER_DYNAMIC=1" },
    });
    contract_c_consumer_mod.addIncludePath(.{ .cwd_relative = b.pathJoin(&.{ agentcore_install_root_abs, "include" }) });
    if (target.result.os.tag == .windows) contract_c_consumer_mod.linkSystemLibrary("ws2_32", .{ .use_pkg_config = .no });
    if (target.result.os.tag == .linux) contract_c_consumer_mod.linkSystemLibrary("dl", .{ .use_pkg_config = .no });
    const contract_c_consumer = b.addExecutable(.{ .name = "agentcore-contract-c-consumer", .root_module = contract_c_consumer_mod });
    contract_c_consumer.step.dependOn(&install_agentcore_header.step);
    const install_contract_c_consumer = b.addInstallArtifact(contract_c_consumer, .{
        .dest_dir = .{ .override = .{ .custom = "contract" } },
    });
    contract_run.setEnvironmentVariable("METACODES_CONTRACT_C_CONSUMER", b.getInstallPath(.{ .custom = "contract" }, contract_c_consumer.out_filename));
    contract_run.step.dependOn(&install_contract_c_consumer.step);
    wireTinyKgTestInput(contract_run, staged_tinykg);
    wireTinyKgdTestInput(contract_run, staged_tinykgd);
    contract_run.step.dependOn(install_cli);
    contract_run.step.dependOn(&install_mock_mcp.step);
    contract_step.dependOn(&contract_run.step);

    const contract_units = addRecordedTest(b, .{
        .name = "contract-units",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/contract/units.zig"),
            .target = target,
            .optimize = optimize,
        }),
        .filters = if (tfilter) |filter_text| &.{filter_text} else &.{},
    });
    units_test_step.dependOn(&addTestRunArtifact(b, contract_units).step);
    const test_obj = addRecordedTest(b, .{
        .name = "cc-test",
        .root_module = test_cc_mod, // 共享模块(perf,见 debug exe 后注释)
        .filters = if (tfilter) |filter_text| &.{filter_text} else &.{},
    });
    const test_run = addTestRunArtifact(b, test_obj);
    selectInlineTests(b, test_run, "cli");
    wireTinyKgTestInput(test_run, staged_tinykg);
    wireTinyKgdTestInput(test_run, staged_tinykgd);
    wireLeanKernelTestInputs(test_run, staged_lean_kernels);
    cli_test_step.dependOn(&test_run.step);
    const internal_test = addRecordedTest(b, .{
        .name = "internal-test",
        .root_module = test_cc_mod.import_table.get("metacodes-internal").?,
        .filters = if (tfilter) |filter_text| &.{filter_text} else &.{},
    });
    facade_test_step.dependOn(&core_suites[lower_packages.len].compile.step);
    facade_test_step.dependOn(&addTestRunArtifact(b, internal_test).step);
    for (lower_packages, package_test_steps, 0..) |name, package_test_step, index| {
        const package_test = addRecordedTest(b, .{
            .name = b.fmt("{s}-test", .{name}),
            .root_module = packageTestModule(b, index, target, optimize),
            .filters = if (tfilter) |filter_text| &.{filter_text} else &.{},
        });
        const package_test_run = addTestRunArtifact(b, package_test);
        selectInlineTests(b, package_test_run, name);
        wireTinyKgTestInput(package_test_run, staged_tinykg);
        wireTinyKgdTestInput(package_test_run, staged_tinykgd);
        wireLeanKernelTestInputs(package_test_run, staged_lean_kernels);
        package_test_step.dependOn(&package_test_run.step);
    }

    // Two independent Metacodes processes share one authenticated StoreActor.
    // This is the runtime actuator for the daemon transport control plane.
    const kg_transport_probe_mod = b.createModule(.{
        .root_source_file = b.path("tests/helpers/kg_daemon_transport_probe.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    kg_transport_probe_mod.addImport("cc", test_cc_mod);
    addPlatform(b, kg_transport_probe_mod);
    const kg_transport_probe = b.addExecutable(.{
        .name = "kg-daemon-transport-probe",
        .root_module = kg_transport_probe_mod,
    });
    const kg_transport_runtime = b.addSystemCommand(&.{
        if (@import("builtin").os.tag == .windows) "python" else "python3",
        "scripts/test_kg_daemon_transport.py",
        "--probe",
    });
    kg_transport_runtime.addArtifactArg(kg_transport_probe);
    const kg_transport_step = b.step("test:kg-daemon-transport", "Run authenticated shared-Store daemon transport L2");
    kg_transport_step.dependOn(&kg_transport_runtime.step);
    product_runtime_step.dependOn(&kg_transport_runtime.step);

    // test:eval —— harness 评估控制面（suite/readiness/rollout/judgement/
    // compare/gate）。Python 合同测试 + 同宿主原生零付费 smoke；不访问真实模型，
    // 默认 test 也执行，避免评估器或 native 接线漂移后继续给出看似可信的分数。
    // The suite runs as shards (scripts/eval/tests/run_shard.py: every N-th
    // module), each with its output captured. As one process inheriting the
    // terminal it ran after every smoke, since the build runner runs such
    // commands one at a time, and it was the longest of them
    // (doc/CI_DESIGN.md §4). Captured, the shards run beside the smokes and
    // each other; the build runner prints a shard's output when it ends.
    const eval_test_shards = 3;
    var eval_test_cmds: [eval_test_shards]*std.Build.Step.Run = undefined;
    for (&eval_test_cmds, 1..) |*slot, shard| {
        const eval_test_cmd = b.addSystemCommand(&.{
            eval_python_exe,
            "scripts/eval/tests/run_shard.py",
            b.fmt("{d}/{d}", .{ shard, eval_test_shards }),
            "-v",
        });
        eval_test_cmd.expectExitCode(0);
        eval_test_step.dependOn(&eval_test_cmd.step);
        slot.* = eval_test_cmd;
    }
    const bench_unit_cmd = b.addSystemCommand(&.{
        eval_python_exe,
        "scripts/eval/tests/run_shard.py",
        "--bench-only",
        "--jobs",
        "4",
        "-v",
    });
    bench_test_step.dependOn(&bench_unit_cmd.step);
    const runtime_tests_can_execute_target =
        target.result.os.tag == @import("builtin").os.tag and
        target.result.cpu.arch == @import("builtin").cpu.arch;
    if (runtime_tests_can_execute_target) {
        const bench_cli_smoke = b.addSystemCommand(&.{ eval_python_exe, "scripts/eval/bench_cli_smoke.py", "--binary" });
        bench_cli_smoke.addArtifactArg(exe);
        eval_test_step.dependOn(&bench_cli_smoke.step);
        product_runtime_step.dependOn(&bench_cli_smoke.step);
        bench_smoke_step.dependOn(&bench_cli_smoke.step);
        if (staged_tinykg) |tinykg| {
            // Native Python cases discover the installed TinyKG by path.  On
            // a clean checkout they must wait for installation; otherwise
            // test discovery races the build and silently turns coverage into
            // machine-state-dependent skips.
            for (eval_test_cmds) |eval_test_cmd| {
                eval_test_cmd.step.dependOn(tinykg.install_step);
                eval_test_cmd.setEnvironmentVariable("METACODES_TEST_TINYKG_BIN", tinykg.installed_path);
                eval_test_cmd.setEnvironmentVariable("METACODES_TEST_TINYKG_SHA256", tinykg.source_sha256);
                if (staged_tinykgd) |daemon| {
                    eval_test_cmd.step.dependOn(daemon.install_step);
                    eval_test_cmd.setEnvironmentVariable("METACODES_TEST_TINYKGD_BIN", daemon.installed_path);
                }
            }
            const arm_smoke = b.addSystemCommand(&.{
                eval_python_exe,
                "scripts/eval/runtime_arm_smoke.py",
                "--binary",
            });
            arm_smoke.addArtifactArg(exe);
            arm_smoke.addArg("--tinykg-binary");
            arm_smoke.addFileArg(tinykg.artifact);
            arm_smoke.addArgs(&.{ "--expected-version", manifest.version });
            wireTinyKgdTestInput(arm_smoke, staged_tinykgd);
            eval_test_step.dependOn(&arm_smoke.step);

            // A session must not keep what it frees: memory growth over a
            // scripted tool session stays below the bytes it sent, and the
            // REPL exits cleanly (paid=0, loopback only). The release binary
            // is what users run; the Debug one adds DebugAllocator's leak and
            // invalid-free checks at exit.
            for ([_]*std.Build.Step.Compile{ exe, debug_exe }) |binary| {
                const session_memory_smoke = b.addSystemCommand(&.{
                    eval_python_exe,
                    "scripts/session_memory_smoke.py",
                    "--binary",
                });
                session_memory_smoke.addArtifactArg(binary);
                product_runtime_step.dependOn(&session_memory_smoke.step);
            }

            // A replay fixture cannot prove that memory adapters cross the
            // real agent-loop/tool/runtime boundary.  Run all three adapters
            // against the native binary and hash-pinned local TinyKG with a
            // deterministic loopback provider (paid=0, external network=0).
            // The native rollout hands the runtime its metadata as an anonymous
            // inherited descriptor: open, unlink, pass the fd number through
            // METACODES_EVAL_METADATA_FD via pass_fds (memory_agent_runtime.py,
            // evaluation_backend.zig). Windows has no pass_fds, refuses to unlink
            // an open file (sharing violation), and the runtime parses a POSIX fd
            // number, so the smoke is POSIX-only until that hand-off gets a
            // Windows handle design (the Python suite marks the same mechanism
            // "anonymous inherited descriptor requires POSIX").
            //
            // The System-One arm runs too (#474): the CLI no longer falls back
            // to a built-in advisor, so an arm that uses one reaches it only
            // through the service its own environment names (the runner's
            // loopback judge), and this is what fails when it stops doing so.
            if (@import("builtin").os.tag != .windows) {
                const memory_runtime_smoke = b.addSystemCommand(&.{
                    eval_python_exe,
                    "scripts/eval/memory_agent_runtime_smoke.py",
                    "--include-jev-arm",
                    "--binary",
                });
                memory_runtime_smoke.addArtifactArg(exe);
                memory_runtime_smoke.addArg("--tinykg-binary");
                memory_runtime_smoke.addFileArg(tinykg.artifact);
                eval_test_step.dependOn(&memory_runtime_smoke.step);

                // Startup/resume over a persistent store: two fresh processes and
                // the state root's local service (`kg install` + `kgd`), which
                // resolves the TinyKG bundle beside the installed executable, so
                // the smoke runs the installed layout. It stops what it starts.
                // Unwired, it rotted for weeks: it kept writing the store the
                // sessions had stopped reading once the service became the path.
                if (staged_tinykgd) |daemon| {
                    const process_resume_smoke = b.addSystemCommand(&.{ "bash", "tests/e2e/process_dag_resume_smoke.sh" });
                    process_resume_smoke.step.dependOn(b.getInstallStep());
                    process_resume_smoke.step.dependOn(tinykg.install_step);
                    process_resume_smoke.step.dependOn(daemon.install_step);
                    process_resume_smoke.setEnvironmentVariable("METACODES_PROCESS_E2E_BIN", b.getInstallPath(.bin, exe.out_filename));
                    product_runtime_step.dependOn(&process_resume_smoke.step);

                    // Chained attempts carry memory (scripts/eval/chained_runner.py):
                    // the real E2E harness, TinyKG daemon, store export/import and
                    // budget journal, with a loopback provider (paid=0). A lesson
                    // the treatment writes in attempt 1 must reach attempt 2's
                    // request, and must not without the chain's fixed TinyKG
                    // domain. bash harness + POSIX flock journal: POSIX only.
                    const chained_memory_smoke = b.addSystemCommand(&.{
                        eval_python_exe,
                        "scripts/eval/chained_memory_smoke.py",
                        "--binary",
                    });
                    chained_memory_smoke.addArtifactArg(exe);
                    chained_memory_smoke.addArg("--tinykg-binary");
                    chained_memory_smoke.addFileArg(tinykg.artifact);
                    chained_memory_smoke.addArg("--tinykgd-binary");
                    chained_memory_smoke.addFileArg(daemon.artifact);
                    eval_test_step.dependOn(&chained_memory_smoke.step);
                }
            }
        }
        // The native REPL smoke (scripts/eval/tests/test_native_runtime.py)
        // drives the installed product against a loopback provider; it hands
        // the evaluation metadata over inherited descriptors (pass_fds), so
        // it is POSIX-only like the memory runtime smoke.
        if (@import("builtin").os.tag != .windows) for (eval_test_cmds) |eval_test_cmd| {
            eval_test_cmd.step.dependOn(b.getInstallStep());
            eval_test_cmd.setEnvironmentVariable("METACODES_NATIVE_E2E_BIN", b.getInstallPath(.bin, exe.out_filename));
        };
        // The daemon HTTP surface end to end: the installed product's `serve`
        // and `serve --sessions 2 --uds` against a loopback mock provider
        // (paid=0, external network=0, kernel-picked ports, TinyKG autostart
        // off): /health, bearer token, bind address, the non-loopback
        // refusal, routing, UDS, SIGINT shutdown. Unwired, both scripts rotted
        // (fixed ports, a `/mode plan` that no longer exists). POSIX only:
        // they are bash, use curl and Unix-domain sockets, and send SIGINT.
        if (@import("builtin").os.tag != .windows) {
            for ([_][]const u8{ "tests/e2e/daemon_serve_e2e.sh", "tests/e2e/daemon_serve_multi_e2e.sh" }) |script| {
                const daemon_e2e = b.addSystemCommand(&.{ "bash", script });
                daemon_e2e.step.dependOn(b.getInstallStep());
                daemon_e2e.setEnvironmentVariable("METACODES_DAEMON_E2E_BIN", b.getInstallPath(.bin, exe.out_filename));
                product_runtime_step.dependOn(&daemon_e2e.step);
            }
        }
        // The capability exchange (doc/WIRE_PROTOCOL.md §2) end to end: the
        // installed `serve` against the same loopback mock provider, with the
        // script as the second-process frontend that declares what it renders
        // and checks what it is then asked. Python and HTTP only, so every host.
        {
            const caps_e2e = b.addSystemCommand(&.{
                if (@import("builtin").os.tag == .windows) "python" else "python3",
                "tests/e2e/frontend_capabilities_e2e.py",
            });
            caps_e2e.step.dependOn(b.getInstallStep());
            caps_e2e.setEnvironmentVariable("METACODES_DAEMON_E2E_BIN", b.getInstallPath(.bin, exe.out_filename));
            product_runtime_step.dependOn(&caps_e2e.step);
        }
        // What plain `-p` says when a Run fails (#417): real exit code, stdout
        // and stderr against a loopback mock on all four wires.
        {
            const stop_notice_e2e = b.addSystemCommand(&.{
                if (@import("builtin").os.tag == .windows) "python" else "python3",
                "tests/e2e/headless_stop_notice_e2e.py",
            });
            stop_notice_e2e.step.dependOn(b.getInstallStep());
            stop_notice_e2e.setEnvironmentVariable("METACODES_DAEMON_E2E_BIN", b.getInstallPath(.bin, exe.out_filename));
            product_runtime_step.dependOn(&stop_notice_e2e.step);
        }
        // The native project-Harness suites (E3 runtime and templates, the
        // E2 evolution lifecycle, the calibration matrix) run the installed
        // product, both zero-provider drivers, the project kernel and the
        // toolchain's own lake against loopback providers. Unwired, they
        // skipped everywhere while the driver, a replay case and both
        // analyzers drifted from the product for weeks. POSIX only, like the
        // memory runtime smoke above: their fixtures use POSIX paths and modes.
        // On Linux the rule builder isolates Lean in bubblewrap, so a host
        // without bwrap leaves them to skip; CI installs it.
        const rule_sandbox_available = switch (@import("builtin").os.tag) {
            .windows => false,
            .linux => if (b.findProgram(&.{"bwrap"}, &.{})) |_| true else |_| false,
            else => true,
        };
        if (rule_sandbox_available) if (staged_lean_kernels.project != null) for (eval_test_cmds) |eval_test_cmd| {
            wireLeanKernelTestInputs(eval_test_cmd, staged_lean_kernels);
            // The installed layout, not the cached artifact: the runner
            // resolves rg and the kernels beside the executable.
            eval_test_cmd.step.dependOn(b.getInstallStep());
            eval_test_cmd.step.dependOn(&install_project_harness_eval_driver.step);
            eval_test_cmd.step.dependOn(&install_project_harness_lifecycle_driver.step);
            eval_test_cmd.setEnvironmentVariable(
                "METACODES_TEST_PROJECT_HARNESS_PRODUCTION_BIN",
                b.getInstallPath(.bin, exe.out_filename),
            );
            eval_test_cmd.setEnvironmentVariable(
                "METACODES_TEST_PROJECT_HARNESS_DRIVER",
                b.getInstallPath(.bin, project_harness_eval_driver.out_filename),
            );
            eval_test_cmd.setEnvironmentVariable(
                "METACODES_TEST_PROJECT_HARNESS_LIFECYCLE_DRIVER",
                b.getInstallPath(.bin, project_harness_lifecycle_driver.out_filename),
            );
            // A staged project kernel means a lake built control-plane/lean,
            // so the compiled SDK is there: its absence is a failure, not a
            // reason to skip. With -Dlean-kernels=on and no toolchain the
            // kernel is a failing step this run already depends on.
            if (findLake(b)) |lake|
                eval_test_cmd.setEnvironmentVariable("METACODES_TEST_PROJECT_LAKE_PATH", toolchainLake(b, lake) orelse lake);
            eval_test_cmd.setEnvironmentVariable("METACODES_TEST_REQUIRE_LEAN_SDK", "1");
        };
    }

    // ------------------------------------------------------------------
    // Extra test step: spike / standalone harness files under tests/
    // Each file is compiled as an independent test artifact so main src
    // stays clean. Add new files here as they land.
    // ------------------------------------------------------------------
    const spike_step = b.step("test:spike", "Run spike / harness tests");
    const spike_files = [_][]const u8{
        "tests/unit/stream_reader_spike.zig",
        "tests/_harness/mock_sse_server.zig",
    };
    for (spike_files) |f| {
        // mock_sse_server 复用共享 harness 模块做 root(它就是同一份编译);其余 spike 各自建。
        const shared_harness = std.mem.endsWith(u8, f, "mock_sse_server.zig");
        const m = if (shared_harness) test_harness_mod else b.createModule(.{
            .root_source_file = b.path(f),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        });
        if (!shared_harness) addPlatform(b, m);
        const t = addRecordedTest(b, .{
            .name = "spike",
            .root_module = m,
            .filters = if (tfilter) |filter_text| &.{filter_text} else &.{},
        });
        const run_t = addTestRunArtifact(b, t);
        spike_step.dependOn(&run_t.step);
    }
    // POSIX-only (termios): skipped on Windows targets.
    if (target.result.os.tag != .windows) {
        const termios_spike_mod = b.createModule(.{
            .root_source_file = b.path("apps/cli/tests/unit/termios_spike.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        });
        addPlatform(b, termios_spike_mod);
        const termios_spike = addRecordedTest(b, .{
            .name = "spike",
            .root_module = termios_spike_mod,
            .filters = if (tfilter) |filter_text| &.{filter_text} else &.{},
        });
        cli_test_step.dependOn(&addTestRunArtifact(b, termios_spike).step);
    }

    // Integration / Component tests share one compilation root. The old graph
    // built 67 near-identical binaries (409 CPU-seconds in the 2026-08-06
    // baseline). tests/integration_suite.zig is now the inventory source of
    // truth; individual test names are partitioned only after one compilation.
    const integration_suite_mod = b.createModule(.{
        .root_source_file = b.path("tests/integration_suite.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    integration_suite_mod.addImport("harness", test_harness_mod);
    integration_suite_mod.addImport("cc", test_cc_mod);
    addPlatform(b, integration_suite_mod);
    const integration_suite_test = addAggregateSuite(b, "integration-suite", integration_suite_mod, tfilter);
    const aggregate_suite_inputs: AggregateSuiteInputs = .{
        .cli_bin = b.getInstallPath(.bin, exe.out_filename),
        .installs = &.{ install_cli, &install_mock_mcp.step, &install_selfexe_probe.step, &install_update_unit_probe.step },
        .tinykg = staged_tinykg,
        .tinykgd = staged_tinykgd,
        .lean_kernels = staged_lean_kernels,
        .ripgrep = ripgrep_bundle,
    };
    const run_integration_reporter = addAggregateSuiteRun(b, integration_suite_test, "tests/", integration_test_shards, core_shard_reporter, aggregate_suite_inputs);
    spike_step.dependOn(run_integration_reporter);

    // The CLI's component tests: their own inventory, compiled and sharded
    // the same way, and run by `test:cli` (and so by `test:units`).
    const cli_suite_mod = b.createModule(.{
        .root_source_file = b.path("apps/cli/tests/suite.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    cli_suite_mod.addImport("harness", test_harness_mod);
    cli_suite_mod.addImport("cc", test_cc_mod);
    cli_suite_mod.addImport("tinykg_binary", test_tinykg_binary_mod);
    cli_suite_mod.addAnonymousImport("vterm_screen_parity", .{ .root_source_file = b.path("tests/fixtures/vterm/screen_parity.jsonl") });
    addPlatform(b, cli_suite_mod);
    const cli_suite_test = addAggregateSuite(b, "cli-suite", cli_suite_mod, tfilter);
    cli_test_step.dependOn(addAggregateSuiteRun(b, cli_suite_test, "apps/cli/tests/", integration_test_shards, core_shard_reporter, aggregate_suite_inputs));

    const integration_monolithic_run = addTestRunArtifact(b, integration_suite_test);
    integration_monolithic_run.setEnvironmentVariable("METACODES_TEST_SHARD_COUNT", "1");
    integration_monolithic_run.setEnvironmentVariable("METACODES_TEST_SHARD_INDEX", "0");
    integration_monolithic_run.setEnvironmentVariable("METACODES_TEST_SOURCE_ROOT", "tests/");
    wireAggregateSuiteInputs(b, integration_monolithic_run, aggregate_suite_inputs);
    const integration_monolithic_step = b.step("test:integration-monolithic", "Run the aggregate component/integration suite in one process");
    integration_monolithic_step.dependOn(&integration_monolithic_run.step);

    const integration_timed_test = b.addTest(.{
        .name = "integration-suite-times",
        .root_module = integration_suite_mod,
        .filters = if (tfilter) |filter_text| &.{filter_text} else &.{},
        .test_runner = .{
            .path = b.path("scripts/time_test_runner.zig"),
            .mode = .simple,
        },
    });
    const integration_timed_run = addTestRunArtifact(b, integration_timed_test);
    wireAggregateSuiteInputs(b, integration_timed_run, aggregate_suite_inputs);
    const integration_times_step = b.step("test:integration-times", "Run aggregate component/integration tests with per-test timings");
    integration_times_step.dependOn(&integration_timed_run.step);

    // ToolDispatcher metadata 验收(issue #5):直接消费 AgentCore 包装层
    // (session_budget/mcp_session/model_skill_tool)与 metacodes-core 目录的
    // 组合。cc(main.zig 根)与 metacodes-core(lib.zig 根)不能共存于同一个
    // 编译图,故此文件从 aggregate 套件排除(见 aggregate_test_exclusions),
    // 走独立 artifact 并挂进主 test gate。
    const dispatcher_metadata_mod = b.createModule(.{
        .root_source_file = b.path("tests/component/tool_dispatcher_metadata_test.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    dispatcher_metadata_mod.addImport("harness", test_harness_mod);
    dispatcher_metadata_mod.addImport("metacodes-core", core_mod);
    dispatcher_metadata_mod.addImport("agentcore-abi", agentcore_abi_test_mod);
    addPlatform(b, dispatcher_metadata_mod);
    const dispatcher_metadata_test = addRecordedTest(b, .{
        .name = "tool-dispatcher-metadata",
        .root_module = dispatcher_metadata_mod,
        .filters = if (tfilter) |filter_text| &.{filter_text} else &.{},
    });
    const dispatcher_metadata_run = addTestRunArtifact(b, dispatcher_metadata_test);
    const dispatcher_metadata_step = b.step("test:dispatcher-metadata", "Run the ToolDispatcher metadata acceptance suite");
    dispatcher_metadata_step.dependOn(&dispatcher_metadata_run.step);
    agentcore_package_test_step.dependOn(&dispatcher_metadata_run.step);
    units_test_step.dependOn(&dispatcher_metadata_run.step);

    // Focused Skill Runtime gate. Keep this work independently
    // runnable instead of forcing every unrelated spike/component artifact
    // through the broad `test` graph.
    const skill_runtime_step = b.step(
        "test:skill-runtime",
        "Run the shared Skill Runtime and CLI adapter integration tests",
    );
    const skill_runtime_files = [_][]const u8{
        "tests/integration/skills_e2e_test.zig",
        "tests/component/skill_fork_test.zig",
    };
    for (skill_runtime_files) |f| {
        const m = b.createModule(.{
            .root_source_file = b.path(f),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        });
        m.addImport("harness", test_harness_mod);
        m.addImport("cc", test_cc_mod);
        addPlatform(b, m);
        const t = addRecordedTest(b, .{
            .name = "skill-runtime",
            .root_module = m,
            .filters = if (tfilter) |filter_text| &.{filter_text} else &.{},
        });
        const run_t = addTestRunArtifact(b, t);
        skill_runtime_step.dependOn(&run_t.step);
    }
    for ([_][]const u8{ "coding", "guard" }) |package| {
        const skill_runtime_unit = addRecordedTest(b, .{
            .name = b.fmt("skill-runtime-unit-{s}", .{package}),
            .root_module = packageTestModule(b, packageIndex(package), target, optimize),
            .filters = &.{
                "skills.runtime",
                "skills.active",
                "skills.skill",
                "skills.tool_pool_filter",
            },
        });
        skill_runtime_step.dependOn(&addTestRunArtifact(b, skill_runtime_unit).step);
    }

    integration_test_step.dependOn(spike_step);

    // test:new —— 只跑本次 e2e 框架新增的 L2 component 测试(隔离运行,绕开主套件已知
    // 的 integration 挂起)。每个文件独立 artifact,带 cc + harness imports。
    const new_step = b.step("test:new", "Run only the new e2e-framework L2 component tests");
    const new_files = [_][]const u8{
        "tests/component/user_context_inject_test.zig",
        "tests/component/subagent_agentdef_fields_test.zig",
        "tests/component/agent_session_tools_test.zig",
        "tests/component/sealed_publication_test.zig",
        "tests/component/recovery_allowance_test.zig",
        "tests/component/agent_session_host_tools_test.zig",
        "apps/cli/tests/component/plugin_runtime_test.zig",
        "apps/cli/tests/component/plugin_process_test.zig",
        "tests/component/agent_session_ui_test.zig",
        "tests/component/http_error_test.zig",
        "tests/component/answer_queue_test.zig",
        "apps/cli/tests/component/base_url_flag_test.zig",
        "tests/component/task_error_test.zig",
        "tests/component/tool_loop_breaker_test.zig",
        "tests/component/rule_author_test.zig",
        "tests/component/self_evolution_test.zig",
        "tests/component/plan_mode_inject_test.zig",
        "tests/component/agent_background_test.zig",
        "tests/component/skill_fileref_test.zig",
        "tests/component/transcript_roundtrip_test.zig",
        "apps/cli/tests/component/headless_json_test.zig",
        "tests/component/compound_perm_test.zig",
        "tests/component/protected_skill_inject_test.zig",
        "tests/component/read_state_test.zig",
        "tests/component/tool_concurrency_test.zig",
        "tests/component/tool_result_storage_test.zig",
        "tests/component/cache_break_test.zig",
        "tests/component/microcompact_test.zig",
        "tests/component/kg_task_projection_test.zig",
        "apps/cli/tests/component/goal_state_test.zig",
        "apps/cli/tests/component/usage_report_test.zig",
        "apps/cli/tests/component/auth_test.zig",
        "tests/component/schema_validation_test.zig",
        "tests/component/tool_schema_coverage_test.zig",
        "tests/component/tool_smoke_test.zig",
        "tests/component/compact_summary_test.zig",
        "tests/component/auto_compact_request_test.zig",
        "apps/cli/tests/component/render_region_test.zig",
        "tests/component/stream_retry_test.zig",
        "apps/cli/tests/component/ui_state_test.zig",
        "apps/cli/tests/component/ui_render_test.zig",
        "apps/cli/tests/component/ui_backend_test.zig",
        "tests/component/ui_multifrontend_test.zig",
        "tests/component/diagnostics_test.zig",
        "tests/component/provider_vtable_test.zig",
        "tests/component/capability_gate_test.zig",
        "tests/component/openai_provider_test.zig",
        "tests/component/gemini_provider_test.zig",
        "tests/component/background_main_test.zig",
        "tests/component/harnessmm_test.zig",
        "tests/component/suspend_resume_test.zig",
        "apps/cli/tests/component/diff_highlight_test.zig",
        "tests/component/prompt_override_test.zig",
        "tests/component/weak_model_test.zig",
        "tests/component/task_batch_test.zig",
        "tests/component/teammate_runtime_test.zig",
        "tests/component/swarm_tools_test.zig",
        "tests/component/swarm_dag_test.zig",
        "tests/component/swarm_security_test.zig",
        "apps/cli/tests/component/swarm_process_test.zig",
        "tests/component/add_dir_test.zig",
        "tests/component/dialect_matrix_test.zig",
    };
    for (new_files) |f| {
        const m = b.createModule(.{
            .root_source_file = b.path(f),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        });
        m.addImport("harness", test_harness_mod); // 共享模块(见 integ 循环前注释:perf)
        m.addImport("cc", test_cc_mod);
        addPlatform(b, m); // 测试文件用 platform 的可移植 env/net 封装(setEnv、clientRoundtrip)
        const t = addRecordedTest(b, .{
            .name = "new-l2",
            .root_module = m,
            .filters = if (tfilter) |filter_text| &.{filter_text} else &.{},
        });
        new_step.dependOn(&addTestRunArtifact(b, t).step);
    }

    // 五个 AgentDef 运行字段的聚焦门；开发时无需编译整套 component artifacts。
    const agentdef_fields_step = b.step("test:agentdef-fields", "Run AgentDef runtime field L2/L3 tests");
    {
        const m = b.createModule(.{
            .root_source_file = b.path("tests/component/subagent_agentdef_fields_test.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        });
        m.addImport("harness", test_harness_mod);
        m.addImport("cc", test_cc_mod);
        addPlatform(b, m);
        const t = addRecordedTest(b, .{
            .name = "agentdef-fields",
            .root_module = m,
            .filters = if (tfilter) |filter_text| &.{filter_text} else &.{},
        });
        agentdef_fields_step.dependOn(&addTestRunArtifact(b, t).step);
    }

    // test:mem —— 记忆系统 L2 组件测试(隔离 artifact,绕开主套件 integration 挂起)。
    // 通道 A:user_context_inject;通道 B:memdir_inject。MockServer 断言端到端进请求体。
    const mem_step = b.step("test:mem", "Run memory-system L2 component tests (isolated)");
    {
        const mem_files = [_][]const u8{
            "tests/component/user_context_inject_test.zig",
            "tests/component/memdir_inject_test.zig",
        };
        for (mem_files) |f| {
            const m = b.createModule(.{
                .root_source_file = b.path(f),
                .target = target,
                .optimize = optimize,
                .link_libc = true,
            });
            m.addImport("harness", test_harness_mod); // 共享模块(见 integ 循环前注释:perf)
            m.addImport("cc", test_cc_mod);
            addPlatform(b, m); // 测试文件用 platform 的可移植 env/net 封装
            const t = addRecordedTest(b, .{
                .name = "mem-l2",
                .root_module = m,
                .filters = if (tfilter) |filter_text| &.{filter_text} else &.{},
            });
            mem_step.dependOn(&addTestRunArtifact(b, t).step);
        }
    }

    // 专用的知识治理闭环反馈门：只编译 Kg 自动召回、真实 API prompt 和真 TinyKG
    // KgContext 纵切，避免 rule-control 为三个测试冷编译整个 test:spike 图。
    const kg_governance_step = b.step("test:kg-governance", "Run TinyKG evidence/freshness governance L2 tests");
    {
        const m = b.createModule(.{
            .root_source_file = b.path("apps/cli/tests/component/kg_integration_test.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        });
        m.addImport("harness", test_harness_mod);
        m.addImport("cc", test_cc_mod);
        m.addImport("tinykg_binary", test_tinykg_binary_mod);
        addPlatform(b, m);
        const t = addRecordedTest(b, .{
            .name = "kg-governance-l2",
            .root_module = m,
            .filters = if (tfilter) |filter_text| &.{filter_text} else &.{"L2 KG governance:"},
        });
        const run_t = addTestRunArtifact(b, t);
        wireTinyKgTestInput(run_t, staged_tinykg);
        wireTinyKgdTestInput(run_t, staged_tinykgd);
        kg_governance_step.dependOn(&run_t.step);
    }

    // Focused feedback actuator for the execution-grounded ontology loop. The
    // rule controller observes this exact production L2 instead of accepting a
    // manifest or prompt claim as proof of runtime wiring.
    const kg_ontology_feedback_step = b.step("test:kg-ontology-feedback", "Run host-execution to TinyKG ontology feedback L2");
    {
        const m = b.createModule(.{
            .root_source_file = b.path("apps/cli/tests/component/kg_integration_test.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        });
        m.addImport("harness", test_harness_mod);
        m.addImport("cc", test_cc_mod);
        m.addImport("tinykg_binary", test_tinykg_binary_mod);
        addPlatform(b, m);
        const t = addRecordedTest(b, .{
            .name = "kg-ontology-feedback-l2",
            .root_module = m,
            .filters = if (tfilter) |filter_text| &.{filter_text} else &.{"L2 KG ontology feedback:"},
        });
        const run_t = addTestRunArtifact(b, t);
        wireTinyKgTestInput(run_t, staged_tinykg);
        wireTinyKgdTestInput(run_t, staged_tinykgd);
        kg_ontology_feedback_step.dependOn(&run_t.step);
    }

    // Focused feedback actuator for the read side of the ontology loop: a new
    // task claim must receive verified, execution-grounded history before the
    // next model request can perform work.
    const kg_experience_feedback_step = b.step("test:kg-experience-feedback", "Run TinyKG prior-execution decision feedback L2");
    {
        const m = b.createModule(.{
            .root_source_file = b.path("apps/cli/tests/component/kg_integration_test.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        });
        m.addImport("harness", test_harness_mod);
        m.addImport("cc", test_cc_mod);
        m.addImport("tinykg_binary", test_tinykg_binary_mod);
        addPlatform(b, m);
        const t = addRecordedTest(b, .{
            .name = "kg-experience-feedback-l2",
            .root_module = m,
            .filters = if (tfilter) |filter_text| &.{filter_text} else &.{"L2 KG experience feedback:"},
        });
        const run_t = addTestRunArtifact(b, t);
        wireTinyKgTestInput(run_t, staged_tinykg);
        wireTinyKgdTestInput(run_t, staged_tinykgd);
        kg_experience_feedback_step.dependOn(&run_t.step);
    }

    // 注:TTY 渲染测试(tests/tty/)用独立 python runner 跑,**不接 zig build**——
    // PTY(pty.fork)在 zig build-runner 的进程/stdio 监管下时序不稳(直接跑 12/12 全过,
    // 经 build SystemCommand 跑会大面积假失败)。跑法:
    //   zig build && python3 tests/tty/run_tty_tests.py --bin zig-out/bin/metacodes-debug
    // 这与 e2e(走 shell 而非 zig build)同理。CI 的 `TTY (Linux)` job 就是这样跑的
    // (ci.yml);Windows 走下面的 windows:tty。

    // test:e2e-tty —— tty 真模型工具 e2e(cases/test_e2e_*.py)。与渲染测试不同:这些用例
    // 自建 PTY、断言靠落盘的 transcript.jsonl(非 build-runner 捕获的屏幕字节),所以经
    // SystemCommand 跑不受 PTY 时序假失败影响(已实测 stdin=/dev/null 下通过)。
    // 打真模型(凭证来自 ~/.metacodes/auth.json 或 METASK_API_KEY,无硬编码)→ 默认应设 TTY_SKIP_MODEL=1
    // 跳过(CI/离线);显式 `TTY_SKIP_MODEL= zig build test:e2e-tty` 才真打模型、真副作用
    // (真联网/真排程/真发通知/真改 git)。先 build debug 二进制 + mock_mcp_server。
    const e2e_tty_step = b.step("test:e2e-tty", "Run tty real-model tool e2e (打真模型, 设 TTY_SKIP_MODEL=1 跳过)");
    // python 命令名:Windows 官方发行版只有 python(无 python3 别名);POSIX 惯例 python3。
    const python_exe = if (@import("builtin").os.tag == .windows) "python" else "python3";
    const tty_bin = if (@import("builtin").os.tag == .windows) "zig-out/bin/metacodes-debug.exe" else "zig-out/bin/metacodes-debug";
    const e2e_tty_cmd = b.addSystemCommand(&.{
        python_exe, "tests/tty/run_tty_tests.py",
        "--bin",    tty_bin,
        "-k",       "e2e_",
    });
    e2e_tty_cmd.step.dependOn(&install_debug.step);
    e2e_tty_cmd.step.dependOn(&install_mock_mcp.step);
    e2e_tty_cmd.step.dependOn(&install_replay.step);
    e2e_tty_step.dependOn(&e2e_tty_cmd.step);

    const windows_gate_failure = if (!target_was_explicit)
        b.addFail("windows:gate and windows:tty require explicit -Dtarget=x86_64-windows-gnu")
    else if (target.result.os.tag != .windows or !agentcore_target_is_native)
        b.addFail(b.fmt(
            "Windows native gate cannot run target {s} on host {s}",
            .{ resolved_agentcore_target, host_agentcore_triple },
        ))
    else
        null;
    const windows_gate_step = b.step(
        "windows:gate",
        "Run native Windows platform keystones + CLI smoke (full suite: zig build test)",
    );
    const windows_tty_step = b.step("windows:tty", "Run optional offline Windows ConPTY tests (requires python + pywinpty)");
    if (windows_gate_failure) |failure| {
        windows_gate_step.dependOn(&failure.step);
        windows_tty_step.dependOn(&failure.step);
    } else {
        const windows_help_cmd = b.addRunArtifact(exe);
        windows_help_cmd.addArg("--help");
        windows_help_cmd.step.dependOn(b.getInstallStep());
        // This gate proves the Windows portability layer and installed CLI can
        // execute natively. The repository-wide suite is a separate gate: the
        // `units`, `integration` and `product` legs of ci.yml's windows-gates
        // job run its three parts on native Windows runners (#53 wired it;
        // before that no workflow ran it and Windows regressions accumulated
        // silently).
        // Keep the two decoupled: do not couple the full suite's unrelated
        // subsystem timing/concurrency failures to this platform gate.
        windows_gate_step.dependOn(platform_test_step);
        // The LSP subsystem's server lookup is native-platform logic (PATH
        // separator, path joiner, PATHEXT probing), so its suite belongs on the
        // native Windows gate rather than only on POSIX hosts. It is a leaf
        // subsystem with no timing/concurrency coupling to the rest of the
        // repository suite, so it does not reintroduce the flakiness the
        // comment above is guarding against.
        windows_gate_step.dependOn(package_test_steps[packageIndex("lsp")]);
        windows_gate_step.dependOn(&windows_help_cmd.step);

        const windows_tty_cmd = b.addSystemCommand(&.{
            "python", "tests/tty/run_tty_tests.py",
            "--bin",  "zig-out/bin/metacodes-debug.exe",
        });
        windows_tty_cmd.setEnvironmentVariable("TTY_SKIP_MODEL", "1");
        windows_tty_cmd.step.dependOn(&install_debug.step);
        windows_tty_cmd.step.dependOn(&install_mock_mcp.step);
        windows_tty_cmd.step.dependOn(&install_replay.step);
        windows_tty_step.dependOn(&windows_tty_cmd.step);
    }

    _ = b.addFmt(.{
        .paths = &.{ "src/", "apps/", "packages/" },
        .exclude_paths = &.{},
    });

    addLayerCheck(b, gate_static_step, units_test_step);
}

fn evalPythonFailure(b: *std.Build, python: []const u8) ?[]const u8 {
    if (b.dep_prefix.len != 0) return null;
    const result = std.process.run(b.allocator, b.graph.io, .{
        .argv = &.{ python, b.pathFromRoot("scripts/check_eval_python.py") },
        .environ_map = &b.graph.environ_map,
    }) catch |err| return b.fmt("Cannot run Eval interpreter {s} ({s}). Put Python >= 3.9 on PATH and run {s} -m pip install -r requirements-dev.txt", .{ python, @errorName(err), python });
    if (result.term == .exited and result.term.exited == 0) return null;
    return b.fmt("Eval preflight failed ({s}): {s}", .{ python, std.mem.trim(u8, result.stderr, " \t\r\n") });
}

fn addLayerCheck(b: *std.Build, gate_static_step: *std.Build.Step, units_test_step: *std.Build.Step) void {
    const wiring = b.addWriteFiles().add("layer_wiring.tsv", layerWiring(b));
    const layer_mod = b.createModule(.{
        .root_source_file = b.path("scripts/layer_gate.zig"),
        .target = b.graph.host,
        .optimize = .ReleaseSafe,
    });
    const layer_exe = b.addExecutable(.{ .name = "layer-gate", .root_module = layer_mod });
    const layer_run = b.addRunArtifact(layer_exe);
    layer_run.setCwd(b.path("."));
    layer_run.addArg(".");
    layer_run.addFileArg(wiring);
    if (b.option([]const u8, "layer-base", "Git ref whose layer_baseline.zon and kernel_budget layer:check may not exceed")) |base| {
        layer_run.addArgs(&.{ "--base", base });
    }
    layer_run.addFileInput(b.path("layers.zon"));
    layer_run.addFileInput(b.path("layer_baseline.zon"));
    layer_run.has_side_effects = true;
    const layer_unit = addRecordedTest(b, .{ .name = "layer-gate-unit", .root_module = layer_mod });
    const layer_step = b.step("layer:check", "Enforce layers.zon: owned files, downward imports, no package cycles, module wiring, a shrinking baseline");
    layer_step.dependOn(&layer_run.step);
    layer_step.dependOn(&addTestRunArtifact(b, layer_unit).step);
    gate_static_step.dependOn(&layer_run.step);
    units_test_step.dependOn(layer_step);

    const baseline_run = b.addRunArtifact(layer_exe);
    baseline_run.setCwd(b.path("."));
    baseline_run.addArg(".");
    baseline_run.addFileArg(wiring);
    baseline_run.addArg("--print-baseline");
    baseline_run.has_side_effects = true;
    b.step("layer:baseline", "Print the layer_baseline.zon that matches the tree").dependOn(&baseline_run.step);
}

fn layerWiring(b: *std.Build) []const u8 {
    var lines: std.ArrayList([]const u8) = .empty;
    var seen_steps: std.AutoHashMapUnmanaged(*std.Build.Step, void) = .empty;
    var seen_modules: std.AutoHashMapUnmanaged(*std.Build.Module, void) = .empty;
    var pending: std.ArrayList(*std.Build.Step) = .empty;
    for (b.top_level_steps.values()) |top| pending.append(b.allocator, &top.step) catch @panic("OOM");
    for (b.modules.values()) |module| addModuleWiring(b, module, &seen_modules, &lines);
    while (pending.pop()) |step| {
        if ((seen_steps.getOrPut(b.allocator, step) catch @panic("OOM")).found_existing) continue;
        pending.appendSlice(b.allocator, step.dependencies.items) catch @panic("OOM");
        const compile = step.cast(std.Build.Step.Compile) orelse continue;
        addModuleWiring(b, compile.root_module, &seen_modules, &lines);
    }
    std.mem.sort([]const u8, lines.items, {}, struct {
        fn lessThan(_: void, left: []const u8, right: []const u8) bool {
            return std.mem.lessThan(u8, left, right);
        }
    }.lessThan);
    return std.mem.join(b.allocator, "", lines.items) catch @panic("OOM");
}

fn addModuleWiring(
    b: *std.Build,
    module: *std.Build.Module,
    seen: *std.AutoHashMapUnmanaged(*std.Build.Module, void),
    lines: *std.ArrayList([]const u8),
) void {
    if ((seen.getOrPut(b.allocator, module) catch @panic("OOM")).found_existing) return;
    const root = sourcePath(b, module);
    if (root) |path| lines.append(b.allocator, b.fmt("module\t{s}\n", .{path})) catch @panic("OOM");
    for (module.import_table.keys(), module.import_table.values()) |name, imported| {
        if (root) |path| {
            if (sourcePath(b, imported)) |target| {
                lines.append(b.allocator, b.fmt("import\t{s}\t{s}\t{s}\n", .{ path, name, target })) catch @panic("OOM");
            }
        }
        addModuleWiring(b, imported, seen, lines);
    }
}

fn sourcePath(b: *std.Build, module: *std.Build.Module) ?[]const u8 {
    const file = module.root_source_file orelse return null;
    return switch (file) {
        .src_path => |source| if (source.owner == b) std.mem.replaceOwned(u8, b.allocator, source.sub_path, "\\", "/") catch @panic("OOM") else null,
        else => null,
    };
}
