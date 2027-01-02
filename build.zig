const std = @import("std");

// 包清单是版本声明的仓库层权威;代码侧唯一拷贝在 packages/base/src/version.zig。两者一致性由
// runtime_arm_smoke 的 --expected-version 在 `zig build test` 中用真实二进制强制。
pub const manifest = @import("build.zig.zon");
const agentcore = @import("build/agentcore.zig");
const release = @import("build/release.zig");
const release_contract = @import("release/manifest_contract.zig");
const docs = @import("build/docs.zig");
const spawn_serial = @import("build/spawn_serial.zig");
const test_git_env = @import("build/test_git_env.zig");
pub const checks = @import("build/checks.zig");
pub const eval = @import("build/eval.zig");

// highlight-zig 轻量高亮库(Y2:已取代 tree-sitter 做 diff 高亮)。纯 Zig + 嵌入 rules_blob.zlib,
// 零 C 依赖,200+ 语言。位于 lib/highlight-zig(独立 repo github.com/shuzuan-org/highlight-zig),
// 是 packages/base 包声明的依赖;主构建经 base 包取 metacodes-base、platform 和同一个 hl 模块
// (doc/BASE_PACKAGE.md)。tree-sitter 已于 2026-07-13 整体移除。
var g_code_mod: ?*std.Build.Module = null;
var g_lean_kernel_sha256: ?[]const u8 = null;
var g_lean_kernel_archive_name: ?[]const u8 = null;
var g_lean_kernel_archive_sha256: ?[]const u8 = null;
var g_lean_kernel_archive_bytes: ?u64 = null;
var g_sandbox_helper_install: ?*std.Build.Step = null;
var g_sandbox_helper_path: ?[]const u8 = null;
fn addHl(b: *std.Build, mod: *std.Build.Module) void {
    addHlWithProjectHarnessActuation(b, mod, false);
}

fn hlModule(b: *std.Build) *std.Build.Module {
    return baseModule(b).import_table.get("hl").?;
}

var g_base_package: ?*std.Build.Dependency = null;
fn basePackage(b: *std.Build) *std.Build.Dependency {
    if (g_base_package == null) g_base_package = b.dependency("metacodes_base", .{});
    return g_base_package.?;
}

fn baseModule(b: *std.Build) *std.Build.Module {
    return basePackage(b).module("metacodes-base");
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
        const code_flags: []const []const u8 = &.{ "-std=gnu11", "-D_GNU_SOURCE", "-DCONFIG_VERSION=\"2025-09-13\"", "-DMETACODES_NO_ATOMICS", "-fwrapv", "-fvisibility=hidden", "-fno-sanitize=function", "-include", agentcore.portableSourcePath(b, "packages/base/src/code/quickjs_port.h") };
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
        project_harness_options.addOption(?[]const u8, "lean_kernel_expected_sha256", g_lean_kernel_sha256);
        project_harness_options.addOption(?[]const u8, "lean_kernel_archive_name", g_lean_kernel_archive_name);
        project_harness_options.addOption(?[]const u8, "lean_kernel_archive_sha256", g_lean_kernel_archive_sha256);
        project_harness_options.addOption(?u64, "lean_kernel_archive_bytes", g_lean_kernel_archive_bytes);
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
    addPlatform(b, mod); // platform 底座与 hl 同套模块（凡编译 app 代码者都需要）
    addProjectHarnessOptions(b, mod, evaluation_shadow);
}

// platform —— 可移植系统抽象层(sync/process/fs/signal/rng/paths)。作为命名模块暴露,
// 让 test:lsp 隔离模块(根在 packages/coding/src/lsp/,无法相对 import 上层 ../platform/)也能用。
pub fn addPlatform(b: *std.Build, mod: *std.Build.Module) void {
    mod.addImport("platform", basePackage(b).module("platform"));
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
    &.{ "base", "lsp", "ai", "kernel", "guard", "jev", "telemetry", "coding" },
    &.{ "base", "ai", "kernel", "guard", "coding" },
};
const PackageModules = [lower_packages.len]*std.Build.Module;
var g_package_modules: [2]?PackageModules = .{ null, null };

pub fn packageIndex(name: []const u8) usize {
    for (lower_packages, 0..) |package, index| {
        if (std.mem.eql(u8, package, name)) return index;
    }
    @panic("unknown package");
}

fn packageRoot(b: *std.Build, index: usize) std.Build.LazyPath {
    return b.path(b.fmt("packages/{s}/src/root.zig", .{lower_packages[index]}));
}

pub fn packageModules(b: *std.Build, evaluation_shadow: bool) PackageModules {
    const slot = &g_package_modules[@intFromBool(evaluation_shadow)];
    if (slot.*) |modules| return modules;
    var modules: PackageModules = undefined;
    for (&modules, 0..) |*module, index| {
        if (index == packageIndex("base")) {
            module.* = baseModule(b);
            continue;
        }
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

fn addAgentCorePackages(b: *std.Build, mod: *std.Build.Module, evaluation_shadow: bool) void {
    const modules = packageModules(b, evaluation_shadow);
    for (modules, lower_packages) |dependency, name| {
        if (std.mem.eql(u8, name, "lsp") or
            std.mem.eql(u8, name, "jev") or
            std.mem.eql(u8, name, "telemetry")) continue;
        mod.addImport(b.fmt("metacodes-{s}", .{name}), dependency);
    }
}

const ReleaseInstall = struct { step: *std.Build.Step, debug_file: ?std.Build.LazyPath };
const windows_main_stack_bytes = 16 * 1024 * 1024;
const ReleaseExecutable = struct { module: *std.Build.Module, exe: *std.Build.Step.Compile, install: ReleaseInstall, stripped: bool };

fn addReleaseExecutable(b: *std.Build, name: []const u8, source: []const u8, target: std.Build.ResolvedTarget, build_info: *std.Build.Step.Options, release_symbols: bool, objcopy_tool: []const u8, cli: bool, tui_lib: ?[]const u8) ReleaseExecutable {
    const mod = b.createModule(.{
        .root_source_file = b.path(source),
        .target = target,
        .optimize = .ReleaseSafe,
        .link_libc = true,
        .unwind_tables = if (target.result.os.tag == .linux) std.builtin.UnwindTables.none else null,
        .strip = if (release_symbols) false else true,
    });
    if (cli) {
        addLauncher(b, mod, build_info, false);
        if (tui_lib) |lib_path| {
            mod.addObjectFile(.{ .cwd_relative = lib_path });
            if (target.result.os.tag == .macos) {
                if (b.graph.host.result.os.tag == .macos) {
                    var exit_code: u8 = 0;
                    const sdk_raw = b.runAllowFail(&.{ "xcrun", "--show-sdk-path" }, &exit_code, .ignore) catch null;
                    if (sdk_raw) |raw| {
                        const sdk_path = std.mem.trim(u8, raw, " \t\r\n");
                        if (sdk_path.len > 0) {
                            mod.addLibraryPath(.{ .cwd_relative = b.fmt("{s}/usr/lib", .{sdk_path}) });
                        }
                    }
                }
                mod.linkSystemLibrary("iconv", .{ .use_pkg_config = .no });
            } else if (target.result.os.tag == .windows and target.result.abi == .gnu) {
                mod.linkSystemLibrary("unwind", .{ .use_pkg_config = .no });
            } else if (target.result.os.tag == .linux) {
                mod.linkSystemLibrary("unwind", .{ .use_pkg_config = .no });
            }
        }
    } else {
        mod.addOptions("build_info", build_info);
        addRunnerInternal(b, mod);
    }
    const exe = b.addExecutable(.{ .name = name, .root_module = mod });
    if (cli) {
        exe.rdynamic = false;
        if (target.result.os.tag == .windows) exe.stack_size = windows_main_stack_bytes;
    }
    const install: ReleaseInstall = if (release_symbols) blk: {
        if (target.result.os.tag != .linux)
            break :blk .{ .step = &b.addFail("-Drelease-symbols splits ELF symbols with objcopy: Linux targets only").step, .debug_file = null };
        exe.build_id = .sha1;
        const keep_debug = b.addSystemCommand(&.{ objcopy_tool, "--only-keep-debug" });
        keep_debug.addArtifactArg(exe);
        const debug_file = keep_debug.addOutputFileArg(b.fmt("{s}.debug", .{name}));
        const strip_cmd = b.addSystemCommand(&.{ objcopy_tool, "--strip-all" });
        strip_cmd.addPrefixedFileArg("--add-gnu-debuglink=", debug_file);
        strip_cmd.addArtifactArg(exe);
        const stripped = strip_cmd.addOutputFileArg(name);
        break :blk .{ .step = &b.addInstallBinFile(stripped, exe.out_filename).step, .debug_file = debug_file };
    } else .{ .step = &b.addInstallArtifact(exe, .{}).step, .debug_file = null };
    const stripped = if (release_symbols)
        target.result.os.tag == .linux
    else
        mod.strip orelse false;
    return .{ .module = mod, .exe = exe, .install = install, .stripped = stripped };
}

/// Every Zig test executable that can run on Windows shares the same legacy
/// `/tmp` compatibility prerequisite. Keep that policy at test-run creation so
/// new isolated suites cannot silently forget it.
fn addInternal(b: *std.Build, mod: *std.Build.Module, evaluation_shadow: bool) *std.Build.Module {
    const internal = internalModule(b, mod, evaluation_shadow);
    mod.addImport("metacodes-internal", internal);
    return internal;
}

fn internalModule(b: *std.Build, mod: *std.Build.Module, evaluation_shadow: bool) *std.Build.Module {
    const internal = b.createModule(.{
        .root_source_file = b.path("src/internal.zig"),
        .target = mod.resolved_target,
        .optimize = mod.optimize,
        .link_libc = mod.link_libc,
    });
    addPackages(b, internal, evaluation_shadow);
    return internal;
}

fn addCliBase(b: *std.Build, mod: *std.Build.Module) void {
    mod.addImport("metacodes-base", baseModule(b));
    addPlatform(b, mod);
}

const CliModules = struct {
    cc: *std.Build.Module,
    runner: *std.Build.Module,
    internal: *std.Build.Module,
    agentcore: CliAgentCore,
};

fn cliModules(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, info: *std.Build.Step.Options, evaluation_shadow: bool) CliModules {
    const cc = b.createModule(.{
        .root_source_file = b.path("apps/cli/src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    cc.addOptions("build_info", info);
    addCliBase(b, cc);
    const core = cliAgentCore(b, target, optimize, evaluation_shadow);
    cc.addImport("agentcore-sdk", core.sdk);
    const internal = internalModule(b, cc, evaluation_shadow);
    addHlWithProjectHarnessActuation(b, internal, evaluation_shadow);
    return .{ .cc = cc, .internal = internal, .runner = runnerModule(b, cc, internal), .agentcore = core };
}

fn addLauncher(b: *std.Build, mod: *std.Build.Module, info: *std.Build.Step.Options, evaluation_shadow: bool) void {
    const modules = cliModules(b, mod.resolved_target.?, mod.optimize.?, info, evaluation_shadow);
    mod.addImport("metacodes-base", baseModule(b));
    mod.addImport("cc", modules.cc);
    mod.addImport("metacodes-runner", modules.runner);
    mod.addImport("agentcore-abi", modules.agentcore.abi);
    mod.addImport("build_info", modules.cc.import_table.get("build_info").?);
}

fn addCliTestImports(b: *std.Build, mod: *std.Build.Module, modules: CliModules, core: *std.Build.Module) void {
    addCliBase(b, mod);
    mod.addImport("cc", modules.cc);
    mod.addImport("test_core", core);
    mod.addImport("metacodes-runner", modules.runner);
    mod.addImport("agentcore-sdk", modules.agentcore.sdk);
}

const CliAgentCore = struct { sdk: *std.Build.Module, abi: *std.Build.Module };
var g_cli_agentcore: [2][4]?CliAgentCore = .{
    .{ null, null, null, null },
    .{ null, null, null, null },
};

fn cliAgentCore(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, evaluation_shadow: bool) CliAgentCore {
    const slot = &g_cli_agentcore[@intFromBool(evaluation_shadow)][@intFromEnum(optimize)];
    if (slot.*) |modules| return modules;
    const types_mod = b.createModule(.{ .root_source_file = b.path("sdk/zig/types.zig"), .target = target, .optimize = optimize });
    const protocol_mod = b.createModule(.{ .root_source_file = b.path("sdk/zig/protocol.zig"), .target = target, .optimize = optimize });
    const sdk = b.createModule(.{ .root_source_file = b.path("sdk/zig/root.zig"), .target = target, .optimize = optimize });
    sdk.addImport("metask_agentcore_types", types_mod);
    sdk.addImport("metask_agentcore_protocol", protocol_mod);
    const abi = b.createModule(.{ .root_source_file = b.path("packages/agentcore/abi_v1.zig"), .target = target, .optimize = optimize, .link_libc = true });
    wireAgentCoreAbiModule(b, abi, target, types_mod, protocol_mod, evaluation_shadow, false);
    slot.* = .{ .sdk = sdk, .abi = abi };
    return slot.*.?;
}

fn addRunnerInternal(b: *std.Build, mod: *std.Build.Module) void {
    mod.addImport("metacodes-base", baseModule(b));
    addHlWithProjectHarnessActuation(b, addInternal(b, mod, false), false);
}

fn runnerModule(b: *std.Build, mod: *std.Build.Module, internal: *std.Build.Module) *std.Build.Module {
    const runner = b.createModule(.{
        .root_source_file = b.path("packages/runner/src/root.zig"),
        .target = mod.resolved_target,
        .optimize = mod.optimize,
        .link_libc = mod.link_libc,
    });
    runner.addImport("metacodes-base", baseModule(b));
    runner.addImport("metacodes-internal", internal);
    if (mod.import_table.get("build_info")) |build_info| runner.addImport("build_info", build_info);
    return runner;
}

pub fn scrubTestGitEnv(run: *std.Build.Step.Run) void {
    const b = run.step.owner;
    test_git_env.scrubTestGitMap(b.allocator, b.graph.io, run.getEnvMap()) catch @panic("OOM");
}

pub fn addTestRunArtifact(
    b: *std.Build,
    artifact: *std.Build.Step.Compile,
) *std.Build.Step.Run {
    const run = b.addRunArtifact(artifact);
    scrubTestGitEnv(run);
    // A test gate must execute on every invocation; a warm build cache may
    // skip recompilation but never test execution. Zig 0.16 re-runs .zig_test
    // steps regardless, but state the doctrine here so a future caching change
    // cannot silently turn cached test binaries into stale green evidence.
    run.has_side_effects = true;
    run.setEnvironmentVariable("METACODES_KG_AUTOSTART", "0");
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

pub fn addRecordedTest(b: *std.Build, options: std.Build.TestOptions) *std.Build.Step.Compile {
    var recorded = options;
    const is_platform_root = if (sourcePath(b, recorded.root_module)) |root|
        std.mem.eql(u8, root, "packages/base/src/platform/platform.zig")
    else
        false;
    if (is_platform_root) recorded.root_module.addImport("platform", recorded.root_module) else addPlatform(b, recorded.root_module);
    recorded.test_runner = .{ .path = b.path("scripts/recording_test_runner.zig"), .mode = .server };
    return b.addTest(recorded);
}

fn compileInTurn(b: *std.Build, optimize: std.builtin.OptimizeMode, compiles: []const *std.Build.Step.Compile) void {
    const host = b.graph.host.result;
    if (host.os.tag != .linux or host.cpu.arch != .aarch64) return;
    if (optimize == .Debug or compiles.len < 2) return;
    for (compiles[0 .. compiles.len - 1], compiles[1..]) |earlier, later| later.step.dependOn(&earlier.step);
}

/// A nested `zig build` is part of the caller's build graph, so it must honor
/// the caller-selected local and global caches instead of creating an implicit
/// second cache under the consumer fixture.
fn addBasePackageConsumer(b: *std.Build) *std.Build.Step {
    const tree = b.addWriteFiles();
    _ = tree.addCopyDirectory(b.path("packages/base"), "packages/base", .{});
    _ = tree.addCopyDirectory(b.path("lib/highlight-zig"), "lib/highlight-zig", .{});
    _ = tree.addCopyDirectory(b.path("tests/base_package_consumer"), "consumer", .{});
    const run = b.addSystemCommand(&.{ b.graph.zig_exe, "build", "run" });
    addNestedBuildCacheArgs(b, run);
    run.addArg("--build-file");
    run.addFileArg(tree.getDirectory().path(b, "consumer/build.zig"));
    return &run.step;
}

pub fn addNestedBuildCacheArgs(b: *std.Build, run: *std.Build.Step.Run) void {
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
    .{ .key = "macos-aarch64", .role = "cli", .path = "vendor/tinykg/bin/tinykg-macos-aarch64", .sha256 = "f9edb69425b653478f86198769e63e038bc1514d32c31cd9fd32abe1b84a420f", .targets = &.{"aarch64-macos"} },
    .{ .key = "macos-aarch64-daemon", .role = "daemon", .path = "vendor/tinykg/bin/tinykgd-macos-aarch64", .sha256 = "6ed68eb49a7c93081d7f2df1fce61600444f495e81647dea9a14c866f5e3b140", .targets = &.{"aarch64-macos"} },
    .{ .key = "macos-x86_64", .role = "cli", .path = "vendor/tinykg/bin/tinykg-macos-x86_64", .sha256 = "5daa5476991c40d8dfeb37dff809dbd060d147367e94cffc2146d6606fd928ea", .targets = &.{"x86_64-macos"} },
    .{ .key = "macos-x86_64-daemon", .role = "daemon", .path = "vendor/tinykg/bin/tinykgd-macos-x86_64", .sha256 = "1244fdd7f14a67f1078b50f482542919f0c7699155eccfd4e8151ab114b51a6b", .targets = &.{"x86_64-macos"} },
    .{ .key = "linux-x86_64", .role = "cli", .path = "vendor/tinykg/bin/tinykg-linux-x86_64", .sha256 = "6ff8346aa0c5e9a9cf10cfa3357bfa2767699bf4735c8fd2e12d39cc12ee1521", .targets = &.{"x86_64-linux"} },
    .{ .key = "linux-x86_64-daemon", .role = "daemon", .path = "vendor/tinykg/bin/tinykgd-linux-x86_64", .sha256 = "5d8f11e3bfe96a3845aa6d1166ac9341a59b622f355dc5de1c27675f0c5e5614", .targets = &.{"x86_64-linux"} },
    .{ .key = "linux-aarch64", .role = "cli", .path = "vendor/tinykg/bin/tinykg-linux-aarch64", .sha256 = "2f601a8d27eba6956f61e87da84f83ad3a247db111233de0d74031bbff87fca0", .targets = &.{"aarch64-linux"} },
    .{ .key = "linux-aarch64-daemon", .role = "daemon", .path = "vendor/tinykg/bin/tinykgd-linux-aarch64", .sha256 = "a5132e77776c607328b5dd7b59b7af643fd406b0ae031dff062d144ac774a3eb", .targets = &.{"aarch64-linux"} },
    .{ .key = "windows-x86_64", .role = "cli", .path = "vendor/tinykg/bin/tinykg-windows-x86_64.exe", .sha256 = "2130dbf74be571eedb2f3a99d975a690e4b41cced5a55321e01662163f11a71b", .targets = &.{"x86_64-windows"} },
    .{ .key = "windows-x86_64-daemon", .role = "daemon", .path = "vendor/tinykg/bin/tinykgd-windows-x86_64.exe", .sha256 = "276372433d64c2961efc52f7679722fafdeba52e05bb20a572fff047538689cf", .targets = &.{"x86_64-windows"} },
    .{ .key = "windows-aarch64", .role = "cli", .path = "vendor/tinykg/bin/tinykg-windows-aarch64.exe", .sha256 = "55811e7caf1b8e1220589ac2e192a7c88e7b6a4b8eb8b7da571ebd398ad43d31", .targets = &.{"aarch64-windows"} },
    .{ .key = "windows-aarch64-daemon", .role = "daemon", .path = "vendor/tinykg/bin/tinykgd-windows-aarch64.exe", .sha256 = "4f5caca07dd3bbf9a0b8165916d40886e309460e9fd726d016e37df458b12a9b", .targets = &.{"aarch64-windows"} },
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
    optimize: std.builtin.OptimizeMode,
    release_layout: bool,
    tinykg_input: TinyKgBinaryInput,
    identity: GitIdentity,
    tui_mode: []const u8,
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
    options.addOption([]const u8, "tui_mode", tui_mode);
    options.addOption([]const u8, "runner_executable", b.fmt("metacodes-runner{s}", .{target.exeFileExt()}));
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
    options.addOption(?[]const u8, "lean_kernel_expected_sha256", g_lean_kernel_sha256);
    options.addOption(?[]const u8, "lean_kernel_archive_name", g_lean_kernel_archive_name);
    options.addOption(?[]const u8, "lean_kernel_archive_sha256", g_lean_kernel_archive_sha256);
    options.addOption(?u64, "lean_kernel_archive_bytes", g_lean_kernel_archive_bytes);
    return options;
}

const GitIdentity = struct { commit: []const u8, dirty: bool };

const RunnerMode = enum { bundled, separate };

fn addRunnerExecutable(b: *std.Build, target: std.Build.ResolvedTarget, build_info: *std.Build.Step.Options, mode: RunnerMode) *std.Build.Step.Compile {
    const module = b.createModule(.{
        .root_source_file = b.path("packages/runner/src/runner_main.zig"),
        .target = target,
        .optimize = switch (mode) {
            .bundled => .ReleaseSmall,
            .separate => .ReleaseSafe,
        },
        .strip = switch (mode) {
            .bundled => null,
            .separate => true,
        },
        .link_libc = true,
        .unwind_tables = if (target.result.os.tag == .linux) std.builtin.UnwindTables.none else null,
    });
    module.addOptions("build_info", build_info);
    addRunnerInternal(b, module);
    const exe = b.addExecutable(.{ .name = "metacodes-runner", .root_module = module });
    exe.link_data_sections = needsCoffTlsDataSections(target.result);
    return exe;
}

pub fn needsCoffTlsDataSections(target: std.Target) bool {
    return target.os.tag == .windows and target.cpu.arch == .aarch64;
}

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

const BusyboxBundleInfo = struct {
    sha256: ?[]const u8,
    path: ?[]const u8,
};

fn shipsSandboxHelper(target: std.Target) bool {
    return release_contract.shipsSandboxHelper(@tagName(target.os.tag));
}

fn busyboxBundleInfo(b: *std.Build, target: std.Target) BusyboxBundleInfo {
    const Manifest = struct {
        artifacts: []const struct { sha256: []const u8, path: []const u8, targets: []const []const u8 },
    };
    const parsed = parseJsonFile(b, Manifest, "vendor/busybox/manifest.json");
    const family = b.fmt("{s}-{s}", .{ @tagName(target.cpu.arch), @tagName(target.os.tag) });
    for (parsed.artifacts) |artifact| {
        for (artifact.targets) |candidate| {
            if (std.mem.eql(u8, candidate, family)) return .{ .sha256 = artifact.sha256, .path = artifact.path };
        }
    }
    return .{ .sha256 = null, .path = null };
}

fn wirePinnedBusyboxTestInput(b: *std.Build, run: *std.Build.Step.Run, busybox: BusyboxBundleInfo) void {
    const path = busybox.path orelse {
        run.setEnvironmentVariable("METACODES_TEST_PINNED_BUSYBOX", "unavailable");
        return;
    };
    run.setEnvironmentVariable("METACODES_TEST_PINNED_BUSYBOX", b.pathFromRoot(b.fmt("vendor/busybox/{s}", .{path})));
    run.setEnvironmentVariable("METACODES_TEST_PINNED_BUSYBOX_SHA256", busybox.sha256.?);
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
    const stage = b.addSystemCommand(&.{if (@import("builtin").os.tag == .windows) "python" else "python3"});
    stage.addFileArg(b.path("scripts/stage_quickjs_sources.py"));
    stage.addArg("--out");
    const out = stage.addOutputDirectoryArg("quickjs");
    agentcore.isolatePortableStagingHome(stage, "quickjs-stage");
    stage.addFileInput(b.path("vendor/quickjs/manifest.json"));
    for (pinned.files) |item| stage.addFileInput(b.path(b.fmt("vendor/quickjs/{s}", .{item.path})));
    for (pinned.patches) |item| stage.addFileInput(b.path(b.fmt("vendor/quickjs/{s}", .{item.path})));
    return out;
}

fn versionSection(allocator: std.mem.Allocator, text: []const u8, version: []const u8) ?[]const u8 {
    const unreleased = std.mem.endsWith(u8, version, "-dev");
    const heading = if (unreleased) "## Unreleased" else std.fmt.allocPrint(allocator, "## {s} \u{2014} ", .{version}) catch @panic("OOM");
    var start: ?usize = null;
    var offset: usize = 0;
    while (offset <= text.len) {
        const line_end = std.mem.indexOfScalarPos(u8, text, offset, '\n') orelse text.len;
        const line = text[offset..line_end];
        if (start) |first| {
            if (std.mem.startsWith(u8, line, "## ")) return sectionBytes(allocator, text[first..offset]);
        } else if (if (unreleased) std.mem.eql(u8, std.mem.trimEnd(u8, line, " \t\r"), heading) else std.mem.startsWith(u8, line, heading)) {
            start = offset;
        }
        offset = line_end + 1;
    }
    return sectionBytes(allocator, text[start orelse return null ..]);
}

fn sectionBytes(allocator: std.mem.Allocator, section: []const u8) []const u8 {
    return std.mem.concat(allocator, u8, &.{ std.mem.trimEnd(u8, section, " \t\r\n"), "\n" }) catch @panic("OOM");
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

pub const StagedTinyKg = struct {
    install_step: *std.Build.Step,
    artifact: std.Build.LazyPath,
    receipt_artifact: std.Build.LazyPath,
    installed_path: []const u8,
    source_sha256: []const u8,
};

pub const StagedTinyKgd = struct {
    install_step: *std.Build.Step,
    /// `vendor/tinykg/tinykgd.provenance.json`, which the release unit ships.
    receipt_install_step: *std.Build.Step,
    artifact: std.Build.LazyPath,
    receipt_artifact: std.Build.LazyPath,
    installed_path: []const u8,
    source_sha256: []const u8,
};

pub fn wireTinyKgTestInput(run: *std.Build.Step.Run, staged: ?StagedTinyKg) void {
    const tinykg = staged orelse return;
    run.step.dependOn(tinykg.install_step);
    run.setEnvironmentVariable("METACODES_TEST_TINYKG_BIN", tinykg.installed_path);
}

pub fn wireTinyKgdTestInput(run: *std.Build.Step.Run, staged: ?StagedTinyKgd) void {
    const daemon = staged orelse return;
    run.step.dependOn(daemon.install_step);
    run.setEnvironmentVariable("METACODES_TEST_TINYKGD_BIN", daemon.installed_path);
}

/// `-Dlean-kernels`: whether this build compiles the two Lean governance
/// kernels from this checkout and installs them into `<prefix>/libexec/metacodes`.
/// `auto` does so whenever a native Lean toolchain (`lake`) is found, so a
/// machine with elan runs every kernel-gated test with no configuration; `on`
/// fails the build instead of skipping when it is not; `off` never builds them.
pub const LeanKernelsMode = enum { auto, on, off };

const StagedLeanKernel = struct {
    install_step: *std.Build.Step,
    installed_path: []const u8,
    /// The test-only variable that hands the kernel to the test process; the
    /// digest comes from the provenance sidecar installed beside it
    /// (packages/guard/src/formal/test_kernel.zig).
    path_variable: []const u8,
};

pub const StagedLeanKernelArtifacts = struct {
    bin: std.Build.LazyPath,
    provenance: std.Build.LazyPath,
    receipt: std.Build.LazyPath,
};

pub const StagedLeanKernels = struct {
    kernel: ?StagedLeanKernel = null,
    artifacts: ?StagedLeanKernelArtifacts = null,
    unavailable_reason: ?[]const u8 = null,
};

pub fn wireLeanKernelTestInputs(run: *std.Build.Step.Run, staged: StagedLeanKernels) void {
    const kernel = staged.kernel orelse return;
    run.step.dependOn(kernel.install_step);
    run.setEnvironmentVariable(kernel.path_variable, kernel.installed_path);
}

/// The `lake` the kernel scripts run: `$LAKE`, else PATH, else elan's default
/// `~/.elan/bin` (`%USERPROFILE%\.elan\bin` on Windows, where cmd and
/// PowerShell set no HOME). The toolchain is the only shared input; every
/// kernel it builds lands in this build's own prefix.
pub fn findLake(b: *std.Build) ?[]const u8 {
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
pub fn toolchainLake(b: *std.Build, lake: []const u8) ?[]const u8 {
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
fn addKernelScript(b: *std.Build, bash: []const u8, name: []const u8, home_name: []const u8, script: []const u8, lake: []const u8) *std.Build.Step.Run {
    const run = b.addSystemCommand(&.{bash});
    run.setName(name);
    run.setStdIn(.{ .bytes = "" });
    agentcore.isolateStagingHome(run, home_name);
    const env = &b.graph.environ_map;
    if (env.get("ELAN_HOME")) |elan_home| {
        if (elan_home.len != 0) run.setEnvironmentVariable("ELAN_HOME", elan_home);
    } else if (env.get("HOME") orelse (if (b.graph.host.result.os.tag == .windows) env.get("USERPROFILE") else null)) |user_home| {
        if (user_home.len != 0) run.setEnvironmentVariable("ELAN_HOME", b.pathJoin(&.{ user_home, ".elan" }));
    }
    run.addFileArg(b.path(script));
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

fn leanKernelRunsOn(target: std.Target, host: std.Target) bool {
    if (target.os.tag != host.os.tag) return false;
    if (target.cpu.arch == host.cpu.arch) return true;
    return target.os.tag == .windows and target.cpu.arch == .aarch64 and host.cpu.arch == .x86_64;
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
        return .{ .unavailable_reason = "disabled by -Dlean-kernels=off" };
    }
    const host = b.graph.host.result;
    const unavailable: ?[]const u8 = if (!leanKernelRunsOn(target.result, host))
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
        if (mode == .auto) return .{ .unavailable_reason = reason };
        // -Dlean-kernels=on: every wired test run that would have needed a
        // staged kernel inherits the failure instead of skipping.
        const env = &b.graph.environ_map;
        return .{
            .kernel = if (env.get("METACODES_TEST_LEAN_KERNEL_PATH") != null) null else .{
                .install_step = fail,
                .installed_path = "",
                .path_variable = "METACODES_TEST_LEAN_KERNEL_PATH",
            },
            .unavailable_reason = reason,
        };
    }
    const lake = findLake(b).?;
    const bash = findBash(b).?;
    const dir: std.Build.InstallDir = .{ .custom = "libexec/metacodes" };
    const exe_suffix = if (target.result.os.tag == .windows) ".exe" else "";
    const kernel_name = b.fmt("metacodes-lean-kernel{s}", .{exe_suffix});

    const kernel = addKernelScript(b, bash, "build lean kernel", "lean-kernel", "scripts/build-lean-kernel.sh", lake);
    const kernel_bin = kernel.addOutputFileArg(kernel_name);
    const kernel_provenance = kernel.addOutputFileArg(b.fmt("{s}.provenance.json", .{kernel_name}));
    const kernel_receipt = kernel.addOutputFileArg(b.fmt("{s}.build-receipt.json", .{kernel_name}));
    addLeanSourceInputs(b, kernel);

    const install_kernel = b.addInstallFileWithDir(kernel_bin, dir, kernel_name);
    const install_provenance = b.addInstallFileWithDir(kernel_provenance, dir, b.fmt("{s}.provenance.json", .{kernel_name}));
    const install_receipt = b.addInstallFileWithDir(kernel_receipt, dir, b.fmt("{s}.build-receipt.json", .{kernel_name}));
    install_kernel.step.dependOn(&install_provenance.step);
    install_kernel.step.dependOn(&install_receipt.step);
    stage_step.dependOn(&install_kernel.step);

    const env = &b.graph.environ_map;
    return .{
        .kernel = if (env.get("METACODES_TEST_LEAN_KERNEL_PATH") != null) null else .{
            .install_step = &install_kernel.step,
            .installed_path = b.getInstallPath(dir, kernel_name),
            .path_variable = "METACODES_TEST_LEAN_KERNEL_PATH",
        },
        .artifacts = .{
            .bin = kernel_bin,
            .provenance = kernel_provenance,
            .receipt = kernel_receipt,
        },
    };
}

const aggregate_test_exclusions = [_][]const u8{
    // Has a dedicated ABI artifact/consumer gate with a different module graph.
    "component/agentcore_abi_test.zig",
    // Dedicated AgentCore ABI DNS-abort L2 test (imports agentcore-abi + agentcore-sdk + metacodes-core).
    "component/agentcore_dns_abort_test.zig",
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

pub fn agentcoreRustTarget(target: std.Target) ?[]const u8 {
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
pub fn createAgentCoreAbiModule(b: *std.Build, options: AgentCoreAbiModuleOptions) *std.Build.Module {
    const mod = b.createModule(.{
        .root_source_file = b.path("packages/agentcore/abi_v1.zig"),
        .target = options.target,
        .optimize = options.optimize,
        .strip = options.strip,
        .link_libc = true,
    });
    wireAgentCoreAbiModule(b, mod, options.target, options.types_mod, options.protocol_mod, false, true);
    return mod;
}

var g_agentcore_abi_options: [2]?*std.Build.Module = .{ null, null };

fn agentcoreAbiOptionsModule(b: *std.Build, export_entry: bool) *std.Build.Module {
    const slot = &g_agentcore_abi_options[@intFromBool(export_entry)];
    if (slot.*) |mod| return mod;
    const opts = b.addOptions();
    opts.addOption(bool, "export_entry", export_entry);
    const mod = opts.createModule();
    slot.* = mod;
    return mod;
}

fn wireAgentCoreAbiModule(
    b: *std.Build,
    mod: *std.Build.Module,
    target: std.Build.ResolvedTarget,
    types_mod: *std.Build.Module,
    protocol_mod: *std.Build.Module,
    evaluation_shadow: bool,
    export_entry: bool,
) void {
    addHlWithProjectHarnessActuation(b, mod, evaluation_shadow);
    addAgentCorePackages(b, mod, evaluation_shadow);
    mod.addImport("metask_agentcore_types", types_mod);
    mod.addImport("metask_agentcore_protocol", protocol_mod);
    mod.addImport("agentcore_abi_options", agentcoreAbiOptionsModule(b, export_entry));
    if (target.result.os.tag == .windows)
        mod.linkSystemLibrary("advapi32", .{ .use_pkg_config = .no });
    if (target.result.os.tag == .windows and target.result.abi == .msvc)
        mod.addCSourceFile(.{ .file = b.path("packages/agentcore/windows_msvc_crt_shims.c"), .flags = &.{"-std=c11"} });
    if (target.result.os.tag == .windows and target.result.abi == .gnu)
        mod.addCSourceFile(.{ .file = b.path("packages/agentcore/windows_gnu_crt_shims.c"), .flags = &.{"-std=c11"} });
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
    isolated_home: bool = false,
};

fn resolvesStateRoot(package: []const u8) bool {
    return std.mem.eql(u8, package, "session");
}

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
            .isolated_home = resolvesStateRoot(name),
        };
    }
    suites[lower_packages.len] = .{ .compile = addCoreSuite(b, "metacodes-core-test", facade, tfilter), .shards = 1 };
    return suites;
}

const StagedMockLsp = struct {
    install_step: *std.Build.Step,
    installed_path: []const u8,
};

fn wireMockLspTestInput(run: *std.Build.Step.Run, staged: StagedMockLsp) void {
    run.step.dependOn(staged.install_step);
    run.setEnvironmentVariable("METACODES_TEST_MOCK_LSP_BIN", staged.installed_path);
}

fn addCoreSuitesRun(
    b: *std.Build,
    name: []const u8,
    suites: []const CoreSuite,
    reporter: *std.Build.Step.Compile,
    lean_kernels: StagedLeanKernels,
    mock_lsp: StagedMockLsp,
) *std.Build.Step {
    const step = b.allocator.create(std.Build.Step) catch @panic("OOM");
    step.* = .init(.{ .id = .custom, .name = name, .owner = b });
    for (suites) |suite| step.dependOn(addCoreSuiteRun(b, suite, reporter, lean_kernels, mock_lsp));
    return step;
}

/// Runs `suite` as `shards` processes that each execute only their own
/// partition. The returned step is the reporter, which accepts the captured
/// reports only when together they cover exactly the compiled test inventory.
fn addCoreSuiteRun(
    b: *std.Build,
    core_suite: CoreSuite,
    reporter: *std.Build.Step.Compile,
    lean_kernels: StagedLeanKernels,
    mock_lsp: StagedMockLsp,
) *std.Build.Step {
    const suite = core_suite.compile;
    const shards = core_suite.shards;
    const reports = b.allocator.alloc(std.Build.LazyPath, shards) catch @panic("OOM");
    for (reports, 0..) |*report, shard_index| {
        const run_shard = addTestRunArtifact(b, suite);
        if (core_suite.isolated_home) agentcore.isolateHome(run_shard, b.fmt("{s}-{t}-shard-{}", .{ suite.name, suite.root_module.optimize.?, shard_index }));
        // captureStdOut would otherwise make the Run step cacheable. A test
        // gate must execute on every invocation; cached reports are evidence
        // from an earlier repository/environment state, not current feedback.
        run_shard.has_side_effects = true;
        run_shard.setEnvironmentVariable("METACODES_TEST_SHARD_COUNT", b.fmt("{}", .{shards}));
        run_shard.setEnvironmentVariable("METACODES_TEST_SHARD_INDEX", b.fmt("{}", .{shard_index}));
        run_shard.expectExitCode(0);
        wireLeanKernelTestInputs(run_shard, lean_kernels);
        if (std.mem.eql(u8, suite.name, "metacodes-lsp-test")) wireMockLspTestInput(run_shard, mock_lsp);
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
    runner_bin: []const u8,
    installs: []const *std.Build.Step,
    tinykg: ?StagedTinyKg,
    tinykgd: ?StagedTinyKgd,
    lean_kernels: StagedLeanKernels,
    ripgrep: RipgrepBundleInfo,
    busybox: BusyboxBundleInfo,
};

fn wireAggregateSuiteInputs(b: *std.Build, run: *std.Build.Step.Run, inputs: AggregateSuiteInputs) void {
    run.setEnvironmentVariable("METACODES_TEST_CLI_BIN", inputs.cli_bin);
    run.setEnvironmentVariable("METACODES_TEST_RUNNER_BIN", inputs.runner_bin);
    for (inputs.installs) |install| run.step.dependOn(install);
    wireTinyKgTestInput(run, inputs.tinykg);
    wireTinyKgdTestInput(run, inputs.tinykgd);
    wireLeanKernelTestInputs(run, inputs.lean_kernels);
    wirePinnedRipgrepTestInput(b, run, inputs.ripgrep);
    wirePinnedBusyboxTestInput(b, run, inputs.busybox);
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
        agentcore.isolateHome(run_shard, b.fmt("{s}-shard-{}", .{ suite.name, shard_index }));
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
    b.graph.io = spawn_serial.serialized(b.graph.io);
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
    b.graph.environ_map.put("METACODES_ERROR_REPORTS", "off") catch @panic("OOM");
    // Tests isolate the product with a temporary HOME, but `CODEX_HOME` names
    // an absolute directory that a temporary HOME does not move: left in place,
    // every App a test builds would load the developer's Codex Skills and start
    // the MCP servers in its config.toml (doc/SKILLS_AND_MCP.md).
    _ = b.graph.environ_map.orderedRemove("CODEX_HOME");
    const target = b.standardTargetOptions(.{});
    const target_was_explicit = b.user_input_options.contains("target");
    const optimize = b.standardOptimizeOption(.{});
    g_lean_kernel_sha256 = b.option([]const u8, "lean-kernel-sha256", "SHA-256 of the adjacent Lean governance kernel");
    if (g_lean_kernel_sha256) |value| if (!isLowerSha256(value))
        @panic("-Dlean-kernel-sha256 must be 64 lowercase hex characters");
    g_lean_kernel_archive_name = b.option([]const u8, "lean-kernel-archive-name", "Filename of the on-demand Lean governance kernel archive");
    g_lean_kernel_archive_sha256 = b.option([]const u8, "lean-kernel-archive-sha256", "SHA-256 of the on-demand Lean governance kernel archive");
    g_lean_kernel_archive_bytes = b.option(u64, "lean-kernel-archive-bytes", "Exact byte size of the on-demand Lean governance kernel archive");
    const archive_pin_count: u8 = @as(u8, @intFromBool(g_lean_kernel_archive_name != null)) +
        @as(u8, @intFromBool(g_lean_kernel_archive_sha256 != null)) +
        @as(u8, @intFromBool(g_lean_kernel_archive_bytes != null));
    if (archive_pin_count != 0 and archive_pin_count != 3)
        @panic("-Dlean-kernel-archive-name, -Dlean-kernel-archive-sha256, and -Dlean-kernel-archive-bytes must be supplied together");
    if (g_lean_kernel_archive_name) |value| if (!release_contract.isSafeArchiveName(value))
        @panic("-Dlean-kernel-archive-name must be a safe filename");
    if (g_lean_kernel_archive_sha256) |value| if (!isLowerSha256(value))
        @panic("-Dlean-kernel-archive-sha256 must be 64 lowercase hex characters");
    if (g_lean_kernel_archive_bytes) |value| if (value == 0)
        @panic("-Dlean-kernel-archive-bytes must be greater than zero");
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
        "Split both release executables' debug symbols with objcopy (Linux, -Drelease-layout=true)",
    ) orelse false;
    const objcopy_tool = b.option([]const u8, "objcopy", "objcopy used by -Drelease-symbols (default: objcopy on PATH)") orelse "objcopy";
    const TuiBuildMode = enum { auto, off };
    const tui_opt = b.option(TuiBuildMode, "tui", "Terminal interface build mode (auto or off)") orelse .auto;
    const tui_lib = b.option([]const u8, "tui-lib", "A built libmetacodes_tui.a static library to link into bin/metacodes");
    const tui_notices = b.option([]const u8, "tui-notices", "Third-party notices installed as share/licenses/metacodes-tui-NOTICES.md");
    const tui_config_err: ?[]const u8 = if (tui_opt == .off and (tui_lib != null or tui_notices != null))
        "-Dtui=off cannot be combined with -Dtui-lib or -Dtui-notices"
    else if (tui_lib != null and tui_notices == null)
        "-Dtui-lib and -Dtui-notices go together: the embedded interface ships with its notices"
    else if (tui_lib == null and tui_notices != null)
        "-Dtui-notices requires -Dtui-lib"
    else
        null;
    if (tui_config_err) |msg| b.getInstallStep().dependOn(&b.addFail(msg).step);
    const cli_tui_mode: []const u8 = if (tui_opt == .off) "off" else if (tui_lib != null) "staticlib" else "external";
    const release_tui_layout: []const u8 = if (tui_lib != null) "embedded" else "off";
    const build_identity = gitIdentity(b);
    const build_info = buildInfoOptions(b, target.result, .ReleaseSafe, release_layout, tinykg_input, build_identity, "external");
    const cli_build_info = buildInfoOptions(b, target.result, .ReleaseSafe, release_layout, tinykg_input, build_identity, cli_tui_mode);
    const debug_build_info = buildInfoOptions(b, target.result, .Debug, release_layout, tinykg_input, build_identity, if (tui_opt == .off) "off" else "external");
    const tfilter = b.option([]const u8, "tfilter", "test filter");
    const lib_test_shards = b.option(u8, "lib-test-shards", "Parallel metacodes-core test shards (1-64)") orelse 4;
    if (lib_test_shards == 0 or lib_test_shards > 64) @panic("-Dlib-test-shards must be between 1 and 64");
    const integration_test_shards = b.option(u8, "integration-test-shards", "Parallel component/integration test shards (1-64)") orelse 8;
    if (integration_test_shards == 0 or integration_test_shards > 64) @panic("-Dintegration-test-shards must be between 1 and 64");
    const agentcore_strip = b.option(bool, "agentcore-strip", "Strip AgentCore library debug information") orelse (optimize != .Debug);

    const cli_release = addReleaseExecutable(b, "metacodes", "apps/metacodes/main.zig", target, cli_build_info, release_symbols, objcopy_tool, true, if (tui_config_err == null) tui_lib else null);
    const release_mod = cli_release.module;
    const exe = cli_release.exe;
    const cli_install = cli_release.install;
    const install_cli = cli_install.step;
    b.getInstallStep().dependOn(install_cli);

    const runner_release = addReleaseExecutable(b, "metacodes-runner", "packages/runner/src/runner_main.zig", target, build_info, false, objcopy_tool, false, null);
    const runner_exe = runner_release.exe;
    const install_runner = runner_release.install.step;
    const runner_step = b.step("runner", "Build and install the headless runner, bin/metacodes-runner");
    runner_step.dependOn(install_runner);

    // A small trusted executor opens native tool files inside the platform
    // sandbox and passes the resulting fd back. Library hosts receive the
    // same helper in their bundle; neither path depends on Python or PATH.
    const sandbox_helper_step = b.step("sandbox:helper", "Build and install the native filesystem sandbox helper (Linux and macOS)");
    const sandbox_helper_exe: ?*std.Build.Step.Compile = if (shipsSandboxHelper(target.result)) helper: {
        const sandbox_helper_mod = b.createModule(.{
            .root_source_file = b.path("packages/guard/src/sandbox_helper_root.zig"),
            .target = target,
            .optimize = .ReleaseSafe,
            .link_libc = true,
            .strip = true,
        });
        addPackageFileImports(b, sandbox_helper_mod, "guard");
        const exe_helper = b.addExecutable(.{
            .name = "metacodes-fs-helper",
            .root_module = sandbox_helper_mod,
        });
        const install_sandbox_helper = b.addInstallArtifact(exe_helper, .{ .pdb_dir = .disabled });
        g_sandbox_helper_install = &install_sandbox_helper.step;
        g_sandbox_helper_path = b.getInstallPath(.bin, exe_helper.out_filename);
        b.getInstallStep().dependOn(&install_sandbox_helper.step);
        sandbox_helper_step.dependOn(&install_sandbox_helper.step);
        break :helper exe_helper;
    } else helper: {
        sandbox_helper_step.dependOn(&b.addFail("the filesystem sandbox helper is built only for Linux and macOS").step);
        break :helper null;
    };

    // E3 causal evaluation only: same product root/provider/agent/tool path,
    // but formal blocks are observed rather than actuated.  There is no env or
    // CLI switch and this artifact is deliberately absent from default install.
    const project_harness_shadow_mod = b.createModule(.{
        .root_source_file = b.path("apps/metacodes/main.zig"),
        .target = target,
        .optimize = .ReleaseSafe,
        .link_libc = true,
    });
    addLauncher(b, project_harness_shadow_mod, build_info, true);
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
            const stage = b.addSystemCommand(&.{python});
            stage.addFileArg(b.path("scripts/stage_tinykg_binary.py"));
            stage.addArgs(&.{ "bundled", "--binary" });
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
            agentcore.isolatePortableStagingHome(stage, "tinykg-stage");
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
                .receipt_artifact = staged_receipt,
                .installed_path = b.getInstallPath(.{ .custom = "vendor/tinykg" }, bin_name),
                .source_sha256 = input.sha256,
            };
            if (bundledTinyKgForTarget(b, target.result, "daemon")) |daemon| {
                const daemon_stage = b.addSystemCommand(&.{python});
                daemon_stage.addFileArg(b.path("scripts/stage_tinykg_binary.py"));
                daemon_stage.addArgs(&.{ "bundled", "--binary" });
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
                agentcore.isolatePortableStagingHome(daemon_stage, "tinykgd-stage");
                const install_daemon = b.addInstallFileWithDir(staged_daemon, .{ .custom = "vendor/tinykg" }, daemon_name);
                const install_daemon_receipt = b.addInstallFileWithDir(staged_daemon_receipt, .{ .custom = "vendor/tinykg" }, "tinykgd.provenance.json");
                // Not part of the default (development) install step; the
                // release layout ships it (`release:stage`, manifest v2), and
                // `tinykg:stage` plus the test wiring stage it everywhere else.
                tinykg_stage_step.dependOn(&install_daemon.step);
                tinykg_stage_step.dependOn(&install_daemon_receipt.step);
                staged_tinykgd = .{ .install_step = &install_daemon.step, .receipt_install_step = &install_daemon_receipt.step, .artifact = staged_daemon, .receipt_artifact = staged_daemon_receipt, .installed_path = b.getInstallPath(.{ .custom = "vendor/tinykg" }, daemon_name), .source_sha256 = daemon.sha256 };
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
            const stage = b.addSystemCommand(&.{python});
            stage.addFileArg(b.path("scripts/stage_tinykg_binary.py"));
            stage.addArgs(&.{ "explicit", "--binary" });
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
            agentcore.isolatePortableStagingHome(stage, "tinykg-stage");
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
                .receipt_artifact = staged_receipt,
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
        "Install the release layout (bin/metacodes, bin/rg, bin/busybox on Linux and Windows, vendor/tinykg CLI + daemon, share/licenses); requires -Drelease-layout=true and pinned Lean kernel + archive digests, and fails closed for a target without vendored runtime assets",
    );
    // Shared file-copy steps: the docs gate exercises exactly the release's
    // documents, without depending on install, executables or Lean kernels.
    const release_documents = parseJsonFile(b, struct {
        schema: []const u8,
        files: []const struct { source: []const u8, destination: []const u8, section: ?[]const u8 = null },
    }, "release/documents.json");
    if (!std.mem.eql(u8, release_documents.schema, "metacodes.release-documents/v1"))
        @panic("unsupported release documents manifest");
    const release_docs_step = b.step("release:docs", "Stage only release documents and licences, without compiling the product");
    const release_document_sections = b.addWriteFiles();
    for (release_documents.files) |document| {
        const destination = std.mem.replaceOwned(u8, b.allocator, document.destination, "{version}", manifest.version) catch @panic("OOM");
        const source: std.Build.LazyPath = if (document.section) |section| selected: {
            if (!std.mem.eql(u8, section, "version")) @panic("unsupported release document section");
            const text = b.build_root.handle.readFileAlloc(b.graph.io, document.source, b.allocator, .limited(64 * 1024 * 1024)) catch |err|
                std.debug.panic("cannot read {s}: {t}", .{ document.source, err });
            const bytes = versionSection(b.allocator, text, manifest.version) orelse {
                release_docs_step.dependOn(&b.addFail(b.fmt("{s} has no section for {s}", .{ document.source, manifest.version })).step);
                continue;
            };
            break :selected release_document_sections.add(std.fs.path.basename(destination), bytes);
        } else b.path(document.source);
        const install_document = b.addInstallFileWithDir(source, .prefix, destination);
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
    if (release_layout and (g_lean_kernel_sha256 == null or g_lean_kernel_archive_name == null or g_lean_kernel_archive_sha256 == null or g_lean_kernel_archive_bytes == null)) {
        release_stage_step.dependOn(&b.addFail(
            "release:stage requires the Lean kernel and archive pins: build `zig build lean:archive --prefix <dir>` first and pass `$(python3 scripts/kernel_pins.py <dir> --archive <archive>)`",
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

    if (tui_config_err == null and tui_lib != null and tui_notices != null) {
        const install_tui_notices = b.addInstallFileWithDir(.{ .cwd_relative = tui_notices.? }, .{ .custom = "share/licenses" }, "metacodes-tui-NOTICES.md");
        b.getInstallStep().dependOn(&install_tui_notices.step);
    }

    const busybox_bundle = busyboxBundleInfo(b, target.result);
    if (busybox_bundle.sha256 != null) {
        const stage_busybox = b.addSystemCommand(&.{
            if (@import("builtin").os.tag == .windows) "python" else "python3",
            "scripts/stage_busybox_binary.py",
            @tagName(target.result.cpu.arch),
            @tagName(target.result.os.tag),
            b.getInstallPath(.bin, ""),
        });
        stage_busybox.setCwd(b.path("."));
        const install_busybox_license = b.addInstallFileWithDir(
            b.path("vendor/busybox/LICENSE"),
            .{ .custom = "share/licenses" },
            "busybox-LICENSE",
        );
        b.getInstallStep().dependOn(&stage_busybox.step);
        b.getInstallStep().dependOn(&install_busybox_license.step);
    } else if (target.result.os.tag == .linux or target.result.os.tag == .windows) {
        release_stage_step.dependOn(&b.addFail(b.fmt(
            "no vendored busybox for {s}; a Linux or Windows release ships one",
            .{target_family},
        )).step);
    }

    const debug_mod = b.createModule(.{
        .root_source_file = b.path("apps/metacodes/main.zig"),
        .target = target,
        .optimize = .Debug,
        .link_libc = true,
    });
    addLauncher(b, debug_mod, debug_build_info, false);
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
    const test_info = if (optimize == .Debug) debug_build_info else buildInfoOptions(b, target.result, optimize, release_layout, tinykg_input, build_identity, "external");
    const cli_tests = cliModules(b, target, optimize, test_info, false);
    cli_tests.cc.addImport("agentcore-abi", cli_tests.agentcore.abi);
    const test_core_mod = b.createModule(.{
        .root_source_file = b.path("tests/helpers/test_core.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    addPlatform(b, addInternal(b, test_core_mod, false));
    const test_runner_mod = b.createModule(.{
        .root_source_file = b.path("tests/helpers/test_runner.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    test_runner_mod.addImport("metacodes-runner", runnerModule(b, test_core_mod, test_core_mod.import_table.get("metacodes-internal").?));
    const cli_test_core_mod = b.createModule(.{
        .root_source_file = b.path("tests/helpers/test_core.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    cli_test_core_mod.addImport("metacodes-internal", cli_tests.internal);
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
    const mock_mcp_abi_mod = b.createModule(.{
        .root_source_file = b.path("tests/_harness/mock_mcp_abi_server.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    addPlatform(b, mock_mcp_abi_mod);
    const mock_mcp_abi_exe = b.addExecutable(.{ .name = "mock_mcp_abi_server", .root_module = mock_mcp_abi_mod });
    const install_mock_mcp_abi = b.addInstallArtifact(mock_mcp_abi_exe, .{});
    const mock_mcp_spawn_probe_mod = b.createModule(.{
        .root_source_file = b.path("tests/_harness/mock_mcp_spawn_probe.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    addPlatform(b, mock_mcp_spawn_probe_mod);
    const mock_mcp_spawn_probe_exe = b.addExecutable(.{
        .name = "mock_mcp_spawn_probe",
        .root_module = mock_mcp_spawn_probe_mod,
    });
    const install_mock_mcp_spawn_probe = b.addInstallArtifact(mock_mcp_spawn_probe_exe, .{});

    const mock_lsp_mod = b.createModule(.{
        .root_source_file = b.path("tests/_harness/mock_lsp_server.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    addPlatform(b, mock_lsp_mod);
    const mock_lsp_exe = b.addExecutable(.{
        .name = "mock_lsp_server",
        .root_module = mock_lsp_mod,
    });
    const install_mock_lsp = b.addInstallArtifact(mock_lsp_exe, .{});
    const staged_mock_lsp: StagedMockLsp = .{
        .install_step = &install_mock_lsp.step,
        .installed_path = b.getInstallPath(.bin, mock_lsp_exe.out_filename),
    };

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

    const handover_probe_mod = b.createModule(.{
        .root_source_file = b.path("tests/_harness/handover_probe.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    addPlatform(b, handover_probe_mod);
    const handover_probe_exe = b.addExecutable(.{
        .name = "handover_probe",
        .root_module = handover_probe_mod,
    });
    const install_handover_probe = b.addInstallArtifact(handover_probe_exe, .{});

    const threaded_io_sigio_probe_mod = b.createModule(.{
        .root_source_file = b.path("tests/_harness/threaded_io_sigio_probe.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    addPlatform(b, threaded_io_sigio_probe_mod);
    const threaded_io_sigio_probe_exe = b.addExecutable(.{
        .name = "threaded_io_sigio_probe",
        .root_module = threaded_io_sigio_probe_mod,
    });
    const install_threaded_io_sigio_probe = b.addInstallArtifact(threaded_io_sigio_probe_exe, .{});

    // update_unit_probe 二进制:`metacodes update` 组件测试里 fixture release unit 的
    // `bin/metacodes`。`install …` 跑真安装器(apps/cli/src/app/install.zig,不做 doctor 自检),
    // 其余调用只记 argv;只链 platform + 安装器那一小块,不拖整个 app 图。
    const install_probe_root_mod = b.createModule(.{
        .root_source_file = b.path("apps/cli/src/install_root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    addCliBase(b, install_probe_root_mod);
    const update_unit_probe_mod = b.createModule(.{
        .root_source_file = b.path("apps/cli/tests/_harness/update_unit_probe.zig"),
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

    const tui_stub_mod = b.createModule(.{
        .root_source_file = b.path("apps/cli/tests/_harness/tui_stub.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    addPlatform(b, tui_stub_mod);
    const tui_stub_exe = b.addExecutable(.{
        .name = "tui_stub",
        .root_module = tui_stub_mod,
    });
    const install_tui_stub = b.addInstallArtifact(tui_stub_exe, .{});

    const session_peer_mod = b.createModule(.{
        .root_source_file = b.path("apps/cli/tests/_harness/session_peer.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    addCliBase(b, session_peer_mod);
    session_peer_mod.addImport("test_core", cli_test_core_mod);
    session_peer_mod.addImport("agentcore-sdk", cli_tests.agentcore.sdk);
    session_peer_mod.addImport("agentcore-abi", cli_tests.agentcore.abi);
    const session_peer_exe = b.addExecutable(.{
        .name = "session_peer",
        .root_module = session_peer_mod,
    });
    session_peer_exe.link_data_sections = needsCoffTlsDataSections(target.result);
    const install_session_peer = b.addInstallArtifact(session_peer_exe, .{});
    b.step("session-peer", "Build only the session_peer test helper, as bin/session_peer (.exe on Windows) under --prefix").dependOn(&install_session_peer.step);

    // replay_server 二进制(Stage 7):从 cassette 起 mock,供 e2e replay。测试专用。
    // 三端可编:曾经的三个 Windows blocker 已清(socket server→platform/net、
    // args→iterateAllocator、cassette 文件 IO→pfs)。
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
    const test_harness_step = b.step("test:harness", "Install the test harness binaries: mock_mcp_server, replay_server, selfexe_probe, handover_probe, update_unit_probe and tui_stub");
    test_harness_step.dependOn(&install_mock_mcp.step);
    test_harness_step.dependOn(&install_mock_mcp_abi.step);
    test_harness_step.dependOn(&install_mock_mcp_spawn_probe.step);
    test_harness_step.dependOn(&install_mock_lsp.step);
    test_harness_step.dependOn(&install_replay.step);
    test_harness_step.dependOn(&install_selfexe_probe.step);
    test_harness_step.dependOn(&install_handover_probe.step);
    test_harness_step.dependOn(&install_threaded_io_sigio_probe.step);
    test_harness_step.dependOn(&install_update_unit_probe.step);
    test_harness_step.dependOn(&install_tui_stub.step);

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
    agentcore.isolateHome(http_status_gate_run, "http-status-boundary-gate");
    const http_status_gate_unit = addRecordedTest(b, .{
        .name = "http-status-boundary-gate-unit",
        .root_module = http_status_gate_mod,
    });
    const http_status_gate_step = b.step(
        "http-status:gate",
        "Enforce the unique HTTP response status boundary",
    );
    http_status_gate_step.dependOn(&http_status_gate_run.step);
    const http_status_gate_unit_run = addTestRunArtifact(b, http_status_gate_unit);
    agentcore.isolateHome(http_status_gate_unit_run, "http-status-boundary-gate-unit");
    http_status_gate_step.dependOn(&http_status_gate_unit_run.step);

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

    const agentcore_runner_exe = if (release_layout) runner_exe else addRunnerExecutable(
        b,
        target,
        buildInfoOptions(b, target.result, .ReleaseSmall, true, tinykg_input, build_identity, "external"),
        .bundled,
    );
    const separate_runner_exe = addRunnerExecutable(
        b,
        target,
        buildInfoOptions(b, target.result, .ReleaseSafe, true, tinykg_input, build_identity, "external"),
        .separate,
    );
    const agentcore_outputs = agentcore.add(b, .{
        .target = target,
        .target_was_explicit = target_was_explicit,
        .optimize = optimize,
        .tfilter = tfilter,
        .agentcore_strip = agentcore_strip,
        .core_mod = core_mod,
        .test_harness_mod = test_harness_mod,
        .sandbox_helper_exe = sandbox_helper_exe,
        .runner_exe = agentcore_runner_exe,
        .separate_runner_exe = separate_runner_exe,
        .http_status_gate_step = http_status_gate_step,
        .tinykg = staged_tinykg,
        .tinykgd = staged_tinykgd,
        .lean_kernels_mode = lean_kernels_mode,
        .lean_kernels = staged_lean_kernels,
        .lean_kernel_sha256 = g_lean_kernel_sha256,
    });
    const agentcore_manifest_types_mod = agentcore_outputs.agentcore_manifest_types_mod;
    const agentcore_abi_test_mod = agentcore_outputs.agentcore_abi_test_mod;
    const agentcore_package_test_step = agentcore_outputs.agentcore_package_test_step;
    const agentcore_shared_lib = agentcore_outputs.agentcore_shared_lib;
    const install_agentcore_sources = agentcore_outputs.install_agentcore_sources;
    const agentcore_install_root_abs = agentcore_outputs.agentcore_install_root_abs;
    const agentcore_target_is_native = agentcore_outputs.agentcore_target_is_native;
    const host_agentcore_triple = agentcore_outputs.host_agentcore_triple;
    const resolved_agentcore_target = agentcore_outputs.resolved_agentcore_target;

    const release_outputs = release.add(b, .{
        .target = target,
        .optimize = optimize,
        .tfilter = tfilter,
        .release_mod = release_mod,
        .release_stripped = cli_release.stripped,
        .release_tui_layout = release_tui_layout,
        .cli_install_debug_file = cli_install.debug_file,
        .release_stage_step = release_stage_step,
        .kernels_stage_step = kernels_stage_step,
        .lean_kernel_sha256 = g_lean_kernel_sha256,
        .lean_kernel_archive_name = g_lean_kernel_archive_name,
        .lean_kernel_archive_sha256 = g_lean_kernel_archive_sha256,
        .lean_kernel_archive_bytes = g_lean_kernel_archive_bytes,
        .agentcore_manifest_types_mod = agentcore_manifest_types_mod,
    });
    const release_test_step = release_outputs.release_test_step;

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
        "scripts/build-lean-kernel.sh",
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
        b.pathFromRoot("zig-out/libexec/metacodes/metacodes-lean-kernel"),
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
        b.pathFromRoot("zig-out/libexec/metacodes/metacodes-lean-kernel"),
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
    core_test_step.dependOn(addCoreSuitesRun(b, "core suites", &core_suites, core_shard_reporter, staged_lean_kernels, staged_mock_lsp));

    const core_test_monolithic_step = b.step("test:lib-monolithic", "Run the complete metacodes-core suite with one diagnostic process per package");
    for (core_suites) |suite| {
        const core_monolithic_run = addTestRunArtifact(b, suite.compile);
        if (suite.isolated_home) agentcore.isolateHome(core_monolithic_run, b.fmt("{s}-monolithic", .{suite.compile.name}));
        core_monolithic_run.setEnvironmentVariable("METACODES_TEST_SHARD_COUNT", "1");
        core_monolithic_run.setEnvironmentVariable("METACODES_TEST_SHARD_INDEX", "0");
        wireLeanKernelTestInputs(core_monolithic_run, staged_lean_kernels);
        if (std.mem.eql(u8, suite.compile.name, "metacodes-lsp-test")) wireMockLspTestInput(core_monolithic_run, staged_mock_lsp);
        core_test_monolithic_step.dependOn(&core_monolithic_run.step);
    }

    const shard_runner_module = b.createModule(.{
        .root_source_file = b.path("scripts/sharded_test_runner.zig"),
        .target = b.graph.host,
        .optimize = .ReleaseSafe,
    });
    addPlatform(b, shard_runner_module);
    const shard_runner_tests = b.addTest(.{
        .root_module = shard_runner_module,
    });
    const shard_reporter_tests = addRecordedTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("scripts/sharded_test_reporter.zig"),
            .target = b.graph.host,
            .optimize = .ReleaseSafe,
        }),
    });
    const core_shard_harness_step = b.step("test:lib-shard-harness", "Test core shard partition and aggregate fail-closed checks");
    const shard_runner_run = b.addRunArtifact(shard_runner_tests);
    scrubTestGitEnv(shard_runner_run);
    core_shard_harness_step.dependOn(&shard_runner_run.step);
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
        if (suite.isolated_home) agentcore.isolateHome(core_timed_run, core_timed_test.name);
        wireLeanKernelTestInputs(core_timed_run, staged_lean_kernels);
        if (std.mem.eql(u8, suite.compile.name, "metacodes-lsp-test")) wireMockLspTestInput(core_timed_run, staged_mock_lsp);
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

    // subsystem:boundary —— the provider kernel and the MCP client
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
        "Enforce the provider, MCP client, metacodes-core and host import boundaries (#16, #405, #445, #448)",
    );
    subsystem_boundary_step.dependOn(&subsystem_boundary_run.step);
    subsystem_boundary_step.dependOn(&addTestRunArtifact(b, subsystem_boundary_unit).step);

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
    addPlatform(b, example_mod);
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

    const session_bench_mod = b.createModule(.{
        .root_source_file = b.path("scripts/saved_session_bench.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    session_bench_mod.addImport("metacodes-core", core_mod);
    const session_bench_run = b.addRunArtifact(b.addExecutable(.{ .name = "saved-session-bench", .root_module = session_bench_mod }));
    if (b.args) |args| session_bench_run.addArgs(args);
    b.step("session:bench", "Time reading a saved session of 1000, 5000 and 20000 messages, and its content id alone (-- <an empty directory>)").dependOn(&session_bench_run.step);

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
    product_test_step.dependOn(product_runtime_step);
    product_test_step.dependOn(eval_test_step);
    test_step.dependOn(units_test_step);
    test_step.dependOn(integration_test_step);
    test_step.dependOn(product_test_step);
    // `test:cli` is the cli package's tests: the inline tests of apps/cli/src,
    // apps/cli/tests in its shards and the termios spike. It is
    // part of `test:units`, and what CI runs for a change scripts/ci_scope.py
    // confines to the cli package.
    const facade_test_step = b.step("test:facade", "Run the facade package's tests: src/lib.zig and src/internal.zig (part of `test:units`)");
    units_test_step.dependOn(facade_test_step);
    const runner_test_step = b.step("test:runner", "Run the runner package's inline tests (part of `test:units`)");
    units_test_step.dependOn(runner_test_step);
    const cli_test_step = b.step("test:cli", "Run the cli package's tests: apps/cli/src inline tests and apps/cli/tests (part of `test:units`)");
    const launcher_test_step = b.step("test:launcher", "Build the executable and run its CLI tests");
    launcher_test_step.dependOn(&debug_exe.step);
    launcher_test_step.dependOn(cli_test_step);
    units_test_step.dependOn(launcher_test_step);
    const package_test_steps = [lower_packages.len]*std.Build.Step{
        b.step("test:base", "Run the base package's inline tests, the platform and release-contract roots and the out-of-repo package consumer (part of `test:units`)"),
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
    package_test_steps[packageIndex("base")].dependOn(platform_test_step);
    package_test_steps[packageIndex("base")].dependOn(addBasePackageConsumer(b));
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
    const docs_outputs = docs.add(b, .{
        .release_docs_step = release_docs_step,
        .units_test_step = units_test_step,
    });
    const doc_check_step = docs_outputs.doc_check_step;
    const checks_outputs = checks.add(b, .{
        .target = target,
        .optimize = optimize,
        .units_test_step = units_test_step,
        .cli_test_step = cli_test_step,
    });
    const io_threaded_test_cmd = checks_outputs.io_threaded_test_cmd;
    const thread_stack_test_cmd = checks_outputs.thread_stack_test_cmd;
    const terminal_io_test_cmd = checks_outputs.terminal_io_test_cmd;
    const builtin_egress_test_cmd = checks_outputs.builtin_egress_test_cmd;
    const terminal_automation_test_cmd = checks_outputs.terminal_automation_test_cmd;
    const http_answer_test_cmd = checks_outputs.http_answer_test_cmd;
    const keep_server_open_test_cmd = checks_outputs.keep_server_open_test_cmd;
    const project_rules_gate_test_cmd = checks_outputs.project_rules_gate_test_cmd;
    const sandbox_routes_test_cmd = checks_outputs.sandbox_routes_test_cmd;
    const bench_consumer_contract_test_cmd = checks_outputs.bench_consumer_contract_test_cmd;
    const model_name_test_cmd = checks_outputs.model_name_test_cmd;
    const test_ids_check_cmd = checks_outputs.test_ids_check_cmd;
    const exit_console_restore_test_cmd = checks_outputs.exit_console_restore_test_cmd;
    const windows_path_env_test_cmd = checks_outputs.windows_path_env_test_cmd;
    const tui_l10n_test_cmd = checks_outputs.tui_l10n_test_cmd;
    const gate_fmt = b.addFmt(.{ .paths = &.{ "build.zig", "build", "src", "apps", "packages", "tests" }, .check = true });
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
        staged_mock_lsp,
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
    gate_static_step.dependOn(&builtin_egress_test_cmd.step);
    gate_static_step.dependOn(&terminal_automation_test_cmd.step);
    gate_static_step.dependOn(&http_answer_test_cmd.step);
    gate_static_step.dependOn(&keep_server_open_test_cmd.step);
    gate_static_step.dependOn(&project_rules_gate_test_cmd.step);
    gate_static_step.dependOn(&sandbox_routes_test_cmd.step);
    gate_static_step.dependOn(&bench_consumer_contract_test_cmd.step);
    gate_static_step.dependOn(&model_name_test_cmd.step);
    gate_static_step.dependOn(&test_ids_check_cmd.step);
    gate_static_step.dependOn(&exit_console_restore_test_cmd.step);
    gate_static_step.dependOn(&windows_path_env_test_cmd.step);
    gate_static_step.dependOn(&tui_l10n_test_cmd.step);
    const path_fold_table_check = b.addSystemCommand(&.{
        if (@import("builtin").os.tag == .windows) "python" else "python3",
        "scripts/gen_path_fold_table.py",
        "--check",
    });
    const path_fold_table_step = b.step("test:path-fold-table", "Test that the path name fold table is byte for byte what scripts/gen_path_fold_table.py writes");
    path_fold_table_step.dependOn(&path_fold_table_check.step);
    gate_static_step.dependOn(&path_fold_table_check.step);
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
    contract_mod.addImport("test_core", test_core_mod);
    contract_mod.addImport("agentcore_h", agentcore_h.createModule());
    contract_mod.addImport("agentcore_binary", b.createModule(.{ .root_source_file = b.path("scripts/agentcore_binary.zig") }));
    contract_mod.addImport("agentcore-sdk", cli_tests.agentcore.sdk);
    const projection_mod = b.createModule(.{
        .root_source_file = b.path("tests/contract/agentcore_projection.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    projection_mod.addImport("agentcore_h", agentcore_h.createModule());
    projection_mod.addImport("agentcore-sdk", cli_tests.agentcore.sdk);
    const projection_test = addRecordedTest(b, .{
        .name = "agentcore-projection",
        .root_module = projection_mod,
    });
    b.step("test:agentcore-projection", "Compare the C projection with the normative Zig ABI schema").dependOn(&addTestRunArtifact(b, projection_test).step);
    addPlatform(b, contract_mod);
    const contract_test = addRecordedTest(b, .{
        .name = "contract",
        .root_module = contract_mod,
        .filters = if (tfilter) |filter_text| &.{filter_text} else &.{},
    });
    const contract_run = addTestRunArtifact(b, contract_test);
    agentcore.isolateHome(contract_run, "contract");
    contract_run.setCwd(b.path("."));
    contract_run.setEnvironmentVariable("TZ", "UTC");
    contract_run.setEnvironmentVariable("SHELL", "/bin/sh");
    contract_run.setEnvironmentVariable("METACODES_CONTRACT_ROOT", b.pathFromRoot("tests/contract"));
    contract_run.setEnvironmentVariable("METACODES_CONTRACT_UPDATE", if (update_contract) "1" else "0");
    contract_run.setEnvironmentVariable("METACODES_CONTRACT_VERSION", manifest.version);
    contract_run.setEnvironmentVariable("METACODES_CONTRACT_AGENTCORE_HEADER", b.pathFromRoot("sdk/metask/agentcore.h"));
    contract_run.setEnvironmentVariable("METACODES_TEST_CLI_BIN", b.getInstallPath(.bin, exe.out_filename));
    contract_run.setEnvironmentVariable("METACODES_TEST_RUNNER_BIN", b.getInstallPath(.bin, runner_exe.out_filename));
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
    contract_c_consumer.step.dependOn(install_agentcore_sources);
    const install_contract_c_consumer = b.addInstallArtifact(contract_c_consumer, .{
        .dest_dir = .{ .override = .{ .custom = "contract" } },
    });
    contract_run.setEnvironmentVariable("METACODES_CONTRACT_C_CONSUMER", b.getInstallPath(.{ .custom = "contract" }, contract_c_consumer.out_filename));
    contract_run.step.dependOn(&install_contract_c_consumer.step);
    wireTinyKgTestInput(contract_run, staged_tinykg);
    wireTinyKgdTestInput(contract_run, staged_tinykgd);
    contract_run.step.dependOn(install_cli);
    contract_run.step.dependOn(install_runner);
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
        .root_module = cli_tests.cc,
        .filters = if (tfilter) |filter_text| &.{filter_text} else &.{},
    });
    const test_run = addTestRunArtifact(b, test_obj);
    selectInlineTests(b, test_run, "cli");
    wireTinyKgTestInput(test_run, staged_tinykg);
    wireTinyKgdTestInput(test_run, staged_tinykgd);
    wireLeanKernelTestInputs(test_run, staged_lean_kernels);
    cli_test_step.dependOn(&test_run.step);
    const runner_test = addRecordedTest(b, .{
        .name = "runner-test",
        .root_module = cli_tests.runner,
        .filters = if (tfilter) |filter_text| &.{filter_text} else &.{},
    });
    const runner_test_run = addTestRunArtifact(b, runner_test);
    agentcore.isolateHome(runner_test_run, runner_test.name);
    selectInlineTests(b, runner_test_run, "runner");
    wireTinyKgTestInput(runner_test_run, staged_tinykg);
    wireTinyKgdTestInput(runner_test_run, staged_tinykgd);
    wireLeanKernelTestInputs(runner_test_run, staged_lean_kernels);
    runner_test_step.dependOn(&runner_test_run.step);
    const internal_test = addRecordedTest(b, .{
        .name = "internal-test",
        .root_module = cli_tests.internal,
        .filters = if (tfilter) |filter_text| &.{filter_text} else &.{},
    });
    facade_test_step.dependOn(&core_suites[lower_packages.len].compile.step);
    facade_test_step.dependOn(&addTestRunArtifact(b, internal_test).step);
    var package_tests: [lower_packages.len]*std.Build.Step.Compile = undefined;
    for (lower_packages, package_test_steps, 0..) |name, package_test_step, index| {
        const package_test = addRecordedTest(b, .{
            .name = b.fmt("{s}-test", .{name}),
            .root_module = packageTestModule(b, index, target, optimize),
            .filters = if (tfilter) |filter_text| &.{filter_text} else &.{},
        });
        package_tests[index] = package_test;
        const package_test_run = addTestRunArtifact(b, package_test);
        if (resolvesStateRoot(name)) agentcore.isolateHome(package_test_run, package_test.name);
        selectInlineTests(b, package_test_run, name);
        wireTinyKgTestInput(package_test_run, staged_tinykg);
        wireTinyKgdTestInput(package_test_run, staged_tinykgd);
        wireLeanKernelTestInputs(package_test_run, staged_lean_kernels);
        if (std.mem.eql(u8, name, "lsp")) wireMockLspTestInput(package_test_run, staged_mock_lsp);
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
    kg_transport_probe_mod.addImport("test_core", test_core_mod);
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

    eval.add(b, .{
        .target = target,
        .exe = exe,
        .debug_exe = debug_exe,
        .eval_python_exe = eval_python_exe,
        .eval_test_step = eval_test_step,
        .product_runtime_step = product_runtime_step,
        .project_harness_eval_driver = project_harness_eval_driver,
        .install_project_harness_eval_driver = install_project_harness_eval_driver,
        .project_harness_lifecycle_driver = project_harness_lifecycle_driver,
        .install_project_harness_lifecycle_driver = install_project_harness_lifecycle_driver,
        .staged_lean_kernels = staged_lean_kernels,
        .staged_tinykg = staged_tinykg,
        .staged_tinykgd = staged_tinykgd,
    });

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
    integration_suite_mod.addImport("test_core", test_core_mod);
    integration_suite_mod.addImport("test_runner", test_runner_mod);
    addPlatform(b, integration_suite_mod);
    const integration_suite_test = addAggregateSuite(b, "integration-suite", integration_suite_mod, tfilter);
    const aggregate_suite_inputs: AggregateSuiteInputs = .{
        .cli_bin = b.getInstallPath(.bin, exe.out_filename),
        .runner_bin = b.getInstallPath(.bin, runner_exe.out_filename),
        .installs = &.{ install_cli, install_runner, &install_mock_mcp.step, &install_mock_mcp_abi.step, &install_mock_mcp_spawn_probe.step, &install_mock_lsp.step, &install_selfexe_probe.step, &install_handover_probe.step, &install_threaded_io_sigio_probe.step, &install_update_unit_probe.step, &install_tui_stub.step },
        .tinykg = staged_tinykg,
        .tinykgd = staged_tinykgd,
        .lean_kernels = staged_lean_kernels,
        .ripgrep = ripgrep_bundle,
        .busybox = busybox_bundle,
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
    addCliTestImports(b, cli_suite_mod, cli_tests, cli_test_core_mod);
    cli_suite_mod.addImport("metacodes-internal", cli_tests.internal);
    cli_suite_mod.addImport("agentcore-abi", cli_tests.agentcore.abi);
    cli_suite_mod.addImport("tinykg_binary", test_tinykg_binary_mod);
    cli_suite_mod.addAnonymousImport("vterm_screen_parity", .{ .root_source_file = b.path("tests/fixtures/vterm/screen_parity.jsonl") });
    const cli_suite_test = addAggregateSuite(b, "cli-suite", cli_suite_mod, tfilter);
    var cli_suite_inputs = aggregate_suite_inputs;
    cli_suite_inputs.installs = std.mem.concat(b.allocator, *std.Build.Step, &.{ aggregate_suite_inputs.installs, &.{&install_session_peer.step} }) catch @panic("OOM");
    cli_test_step.dependOn(addAggregateSuiteRun(b, cli_suite_test, "apps/cli/tests/", integration_test_shards, core_shard_reporter, cli_suite_inputs));

    const integration_monolithic_run = addTestRunArtifact(b, integration_suite_test);
    agentcore.isolateHome(integration_monolithic_run, "integration-suite-monolithic");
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
    agentcore.isolateHome(integration_timed_run, integration_timed_test.name);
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
    agentcore.isolateHome(dispatcher_metadata_run, "tool-dispatcher-metadata");
    const dispatcher_metadata_step = b.step("test:dispatcher-metadata", "Run the ToolDispatcher metadata acceptance suite");
    dispatcher_metadata_step.dependOn(&dispatcher_metadata_run.step);
    agentcore_package_test_step.dependOn(&dispatcher_metadata_run.step);
    units_test_step.dependOn(&dispatcher_metadata_run.step);

    const agentcore_dns_abort_mod = b.createModule(.{
        .root_source_file = b.path("tests/component/agentcore_dns_abort_test.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    agentcore_dns_abort_mod.addImport("harness", test_harness_mod);
    agentcore_dns_abort_mod.addImport("metacodes-core", core_mod);
    agentcore_dns_abort_mod.addImport("agentcore-abi", agentcore_abi_test_mod);
    agentcore_dns_abort_mod.addImport("agentcore-sdk", agentcore_outputs.agentcore_sdk_mod);
    addPlatform(b, agentcore_dns_abort_mod);
    const agentcore_dns_abort_test = addRecordedTest(b, .{
        .name = "agentcore-dns-abort",
        .root_module = agentcore_dns_abort_mod,
        .filters = if (tfilter) |filter_text| &.{filter_text} else &.{},
    });
    compileInTurn(b, optimize, &.{
        agentcore_dns_abort_test,
        dispatcher_metadata_test,
        agentcore_outputs.agentcore_abi_test,
        agentcore_outputs.agentcore_contract_test,
    });
    if (release_layout) {
        compileInTurn(b, optimize, &.{ agentcore_shared_lib, agentcore_outputs.agentcore_lib, separate_runner_exe });
    } else {
        compileInTurn(b, optimize, &.{ agentcore_shared_lib, agentcore_outputs.agentcore_lib, agentcore_runner_exe, separate_runner_exe });
    }
    compileInTurn(b, optimize, &.{
        package_tests[packageIndex("coding")],
        integration_suite_test,
        cli_suite_test,
        test_obj,
    });
    const agentcore_dns_abort_run = addTestRunArtifact(b, agentcore_dns_abort_test);
    agentcore.isolateHome(agentcore_dns_abort_run, "agentcore-dns-abort");
    const agentcore_dns_abort_step = b.step("test:agentcore-dns-abort", "Run the AgentCore ABI DNS-abort cancellation L2 suite");
    agentcore_dns_abort_step.dependOn(&agentcore_dns_abort_run.step);
    agentcore_package_test_step.dependOn(&agentcore_dns_abort_run.step);
    units_test_step.dependOn(&agentcore_dns_abort_run.step);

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
        m.addImport("test_core", test_core_mod);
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
            },
        });
        skill_runtime_step.dependOn(&addTestRunArtifact(b, skill_runtime_unit).step);
    }

    integration_test_step.dependOn(spike_step);

    // test:new —— 只跑本次 e2e 框架新增的 L2 component 测试(隔离运行,绕开主套件已知
    // 的 integration 挂起)。每个文件独立 artifact,带 cc + harness imports。
    const session_autotitle_step = b.step("test:session-autotitle", "Run session_autotitle_test L2 component suite");
    {
        const m = b.createModule(.{
            .root_source_file = b.path("tests/component/session_autotitle_test.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        });
        m.addImport("harness", test_harness_mod);
        m.addImport("test_core", test_core_mod);
        m.addImport("test_runner", test_runner_mod);
        addPlatform(b, m);
        const t = addRecordedTest(b, .{
            .name = "session-autotitle-l2",
            .root_module = m,
            .filters = if (tfilter) |filter_text| &.{filter_text} else &.{},
        });
        const run_t = addTestRunArtifact(b, t);
        agentcore.isolateHome(run_t, t.name);
        session_autotitle_step.dependOn(&run_t.step);
    }

    const session_migrate_step = b.step("test:session-migrate", "Run session_migrate_test L2 component suite");
    {
        const m = b.createModule(.{
            .root_source_file = b.path("tests/component/session_migrate_test.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        });
        m.addImport("harness", test_harness_mod);
        m.addImport("test_core", test_core_mod);
        m.addImport("test_runner", test_runner_mod);
        addPlatform(b, m);
        const t = addRecordedTest(b, .{
            .name = "session-migrate-l2",
            .root_module = m,
            .filters = if (tfilter) |filter_text| &.{filter_text} else &.{},
        });
        const run_t = addTestRunArtifact(b, t);
        agentcore.isolateHome(run_t, t.name);
        session_migrate_step.dependOn(&run_t.step);
    }
    const new_step = b.step("test:new", "Run only the new e2e-framework L2 component tests");
    const new_files = [_][]const u8{
        "tests/component/user_context_inject_test.zig",
        "tests/component/subagent_agentdef_fields_test.zig",
        "tests/component/agent_session_tools_test.zig",
        "tests/component/sealed_publication_test.zig",
        "tests/component/recovery_allowance_test.zig",
        "tests/component/read_artifact_failure_test.zig",
        "tests/component/agent_session_host_tools_test.zig",
        "apps/cli/tests/component/plugin_runtime_test.zig",
        "tests/component/plugin_runtime_test.zig",
        "apps/cli/tests/component/plugin_process_test.zig",
        "tests/component/plugin_process_test.zig",
        "tests/component/agent_session_ui_test.zig",
        "tests/component/http_error_test.zig",
        "tests/component/answer_queue_test.zig",
        "apps/cli/tests/component/base_url_flag_test.zig",
        "tests/component/base_url_flag_test.zig",
        "tests/component/task_error_test.zig",
        "tests/component/tool_loop_breaker_test.zig",
        "tests/component/rule_author_test.zig",
        "tests/component/self_evolution_test.zig",
        "tests/component/plan_mode_inject_test.zig",
        "tests/component/agent_background_test.zig",
        "tests/component/skill_fileref_test.zig",
        "tests/component/transcript_roundtrip_test.zig",
        "tests/component/session_autotitle_test.zig",
        "tests/component/session_migrate_test.zig",
        "tests/component/headless_json_test.zig",
        "tests/component/compound_perm_test.zig",
        "tests/component/protected_skill_inject_test.zig",
        "tests/component/read_state_test.zig",
        "tests/component/tool_concurrency_test.zig",
        "tests/component/tool_result_storage_test.zig",
        "tests/component/cache_break_test.zig",
        "tests/component/microcompact_test.zig",
        "tests/component/kg_task_projection_test.zig",
        "apps/cli/tests/component/goal_state_test.zig",
        "tests/component/goal_state_test.zig",
        "tests/component/usage_report_test.zig",
        "apps/cli/tests/component/auth_test.zig",
        "tests/component/auth_test.zig",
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
        "tests/component/ui_backend_test.zig",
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
        "tests/component/swarm_process_test.zig",
        "tests/component/add_dir_test.zig",
        "tests/component/dialect_matrix_test.zig",
        "tests/component/signed_thinking_test.zig",
    };
    for (new_files) |f| {
        const m = b.createModule(.{
            .root_source_file = b.path(f),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        });
        m.addImport("harness", test_harness_mod); // 共享模块(见 integ 循环前注释:perf)
        if (std.mem.startsWith(u8, f, "apps/cli/")) {
            addCliTestImports(b, m, cli_tests, cli_test_core_mod);
        } else {
            m.addImport("test_core", test_core_mod);
            m.addImport("test_runner", test_runner_mod);
            addPlatform(b, m);
        }
        const t = addRecordedTest(b, .{
            .name = "new-l2",
            .root_module = m,
            .filters = if (tfilter) |filter_text| &.{filter_text} else &.{},
        });
        const run_t = addTestRunArtifact(b, t);
        agentcore.isolateHome(run_t, b.pathJoin(&.{ t.name, f }));
        new_step.dependOn(&run_t.step);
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
        m.addImport("test_core", test_core_mod);
        addPlatform(b, m);
        const t = addRecordedTest(b, .{
            .name = "agentdef-fields",
            .root_module = m,
            .filters = if (tfilter) |filter_text| &.{filter_text} else &.{},
        });
        agentdef_fields_step.dependOn(&addTestRunArtifact(b, t).step);
    }

    const sigio_cancel_step = b.step("test:sigio-cancel", "Run standalone subprocess tests for threadedIo SIGIO cancellation");
    {
        const m = b.createModule(.{
            .root_source_file = b.path("tests/component/threaded_io_sigio_test.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        });
        addPlatform(b, m);
        const t = addRecordedTest(b, .{
            .name = "sigio-cancel",
            .root_module = m,
            .filters = if (tfilter) |filter_text| &.{filter_text} else &.{},
        });
        const run_t = addTestRunArtifact(b, t);
        run_t.step.dependOn(&install_threaded_io_sigio_probe.step);
        sigio_cancel_step.dependOn(&run_t.step);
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
            m.addImport("test_core", test_core_mod);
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
            .root_source_file = b.path("tests/component/kg_integration_test.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        });
        m.addImport("harness", test_harness_mod);
        m.addImport("test_core", test_core_mod);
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
            .root_source_file = b.path("tests/component/kg_integration_test.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        });
        m.addImport("harness", test_harness_mod);
        m.addImport("test_core", test_core_mod);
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
            .root_source_file = b.path("tests/component/kg_integration_test.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        });
        m.addImport("harness", test_harness_mod);
        m.addImport("test_core", test_core_mod);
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

    const windows_gate_failure = if (!target_was_explicit)
        b.addFail("windows:gate requires explicit -Dtarget=x86_64-windows-gnu")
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
    if (windows_gate_failure) |failure| {
        windows_gate_step.dependOn(&failure.step);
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
    }

    _ = b.addFmt(.{
        .paths = &.{ "src/", "apps/", "packages/" },
        .exclude_paths = &.{},
    });

    agentcore.requireIsolatedHomes(b, agentcore_outputs.agentcore_gate_step);
    addLayerCheck(b, gate_static_step, units_test_step);
    agentcore.relativizeCCompilePaths(b);
    scrubSystemTestCommands(b, affected_cmd);
    addScriptSuiteInventoryCheck(b, gate_static_step);
}

fn scrubSystemTestCommands(b: *std.Build, repository_scan: *std.Build.Step.Run) void {
    for (b.top_level_steps.keys(), b.top_level_steps.values()) |name, top| {
        if (!std.mem.startsWith(u8, name, "test:")) continue;
        for (top.step.dependencies.items) |step| {
            const run = step.cast(std.Build.Step.Run) orelse continue;
            if (run != repository_scan and run.argv.items[0] == .bytes) scrubTestGitEnv(run);
        }
    }
}

fn scriptSuiteModule(run: *std.Build.Step.Run) ?[]const u8 {
    var unittest = false;
    var previous: []const u8 = "";
    for (run.argv.items) |arg| switch (arg) {
        .bytes => |word| {
            if (std.mem.eql(u8, previous, "-m") and std.mem.eql(u8, word, "unittest")) unittest = true;
            if (unittest and std.mem.startsWith(u8, word, "scripts.tests.")) return word;
            previous = word;
        },
        else => previous = "",
    };
    return null;
}

fn addScriptSuiteInventoryCheck(b: *std.Build, gate_static_step: *std.Build.Step) void {
    var runs: std.AutoArrayHashMapUnmanaged(*std.Build.Step.Run, void) = .empty;
    var listing: std.ArrayList(u8) = .empty;
    var seen: std.AutoHashMapUnmanaged(*std.Build.Step, void) = .empty;
    var pending: std.ArrayList(*std.Build.Step) = .empty;
    for (b.top_level_steps.keys(), b.top_level_steps.values()) |name, top| {
        seen.clearRetainingCapacity();
        pending.append(b.allocator, &top.step) catch @panic("OOM");
        while (pending.pop()) |step| {
            if ((seen.getOrPut(b.allocator, step) catch @panic("OOM")).found_existing) continue;
            pending.appendSlice(b.allocator, step.dependencies.items) catch @panic("OOM");
            const run = step.cast(std.Build.Step.Run) orelse continue;
            const module = scriptSuiteModule(run) orelse continue;
            const index = (runs.getOrPut(b.allocator, run) catch @panic("OOM")).index;
            listing.print(b.allocator, "{s}\t{d}\t{s}\n", .{ name, index, module }) catch @panic("OOM");
        }
    }
    const listed = b.addWriteFiles().add("script-suite-runs.tsv", listing.items);
    const check = b.addSystemCommand(&.{
        if (@import("builtin").os.tag == .windows) "python" else "python3",
        "scripts/test_id_inventory.py",
        "--script-suite-runs",
    });
    check.addFileArg(listed);
    check.setCwd(b.path("."));
    b.step("test-ids:inventory", "Check the py-scripts-tests counts in tests/test_ids/linux-sources.tsv against the suites each Linux CI leg runs").dependOn(&check.step);
    gate_static_step.dependOn(&check.step);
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
    if (b.option([]const u8, "layer-base", "Git ref whose layer_baseline.zon and kernel_budget layer:check may not exceed (outside CI: where HEAD left origin/main)")) |base| {
        layer_run.addArgs(&.{ "--base", base });
    } else if (b.graph.environ_map.get("CI") == null) {
        // Locally, gate:static and gate:pr compare against origin/main so a
        // growth CI's "Layer baseline only shrinks" would reject fails before
        // the push. CI passes its own base, or none on push and nightly runs.
        layer_run.addArgs(&.{ "--default-base", "origin/main" });
    }
    if (b.option(bool, "layer-allow-cli-internal-growth", "layer:check: let apps/cli/src use metacodes-internal or metacodes-runner more often than the base (the PR's cli-internal-growth label)") orelse false) {
        layer_run.addArg("--allow-cli-internal-growth");
    }
    if (b.option(bool, "layer-allow-widening", "layer:check: let allowed_dependencies widen against the base (the PR's layer-widening label)") orelse false) {
        layer_run.addArg("--allow-widening");
    }
    if (b.option([]const u8, "layer-summary", "layer:check: Markdown file to append the apps/cli/src counts of metacodes-internal and metacodes-runner uses to")) |summary| {
        layer_run.addArgs(&.{ "--summary", summary });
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
    const repo_path = switch (file) {
        .src_path => |source| if (source.owner == b) source.sub_path else dependencyRepoPath(b, source.owner, source.sub_path) orelse return null,
        .dependency => |source| dependencyRepoPath(b, source.dependency.builder, source.sub_path) orelse return null,
        else => return null,
    };
    return std.mem.replaceOwned(u8, b.allocator, repo_path, "\\", "/") catch @panic("OOM");
}

fn dependencyRepoPath(b: *std.Build, owner: *std.Build, sub_path: []const u8) ?[]const u8 {
    const absolute = owner.build_root.join(b.allocator, &.{sub_path}) catch @panic("OOM");
    const repo_path = std.fs.path.relative(b.allocator, ".", &b.graph.environ_map, b.build_root.path orelse ".", absolute) catch @panic("OOM");
    if (std.fs.path.isAbsolute(repo_path) or std.mem.startsWith(u8, repo_path, "..")) return null;
    return repo_path;
}
