const std = @import("std");
const root = @import("../build.zig");

const addNestedBuildCacheArgs = root.addNestedBuildCacheArgs;
const addPlatform = root.addPlatform;
const addRecordedTest = root.addRecordedTest;
const addTestRunArtifact = root.addTestRunArtifact;
const agentcoreRustTarget = root.agentcoreRustTarget;
const createAgentCoreAbiModule = root.createAgentCoreAbiModule;

pub const Inputs = struct {
    target: std.Build.ResolvedTarget,
    target_was_explicit: bool,
    optimize: std.builtin.OptimizeMode,
    tfilter: ?[]const u8,
    agentcore_strip: bool,
    core_mod: *std.Build.Module,
    test_harness_mod: *std.Build.Module,
    sandbox_helper_exe: *std.Build.Step.Compile,
    runner_exe: *std.Build.Step.Compile,
    http_status_gate_step: *std.Build.Step,
    tinykg: ?root.StagedTinyKg,
    tinykgd: ?root.StagedTinyKgd,
};

pub const Outputs = struct {
    agentcore_manifest_types_mod: *std.Build.Module,
    agentcore_abi_test_mod: *std.Build.Module,
    agentcore_sdk_mod: *std.Build.Module,
    agentcore_package_test_step: *std.Build.Step,
    agentcore_shared_lib: *std.Build.Step.Compile,
    install_agentcore_header: *std.Build.Step.InstallFile,
    agentcore_install_root_abs: []const u8,
    agentcore_target_is_native: bool,
    host_agentcore_triple: []const u8,
    resolved_agentcore_target: []const u8,
};

pub fn add(b: *std.Build, inputs: Inputs) Outputs {
    const target = inputs.target;
    const target_was_explicit = inputs.target_was_explicit;
    const optimize = inputs.optimize;
    const tfilter = inputs.tfilter;
    const agentcore_strip = inputs.agentcore_strip;
    const core_mod = inputs.core_mod;
    const test_harness_mod = inputs.test_harness_mod;
    const sandbox_helper_exe = inputs.sandbox_helper_exe;
    const http_status_gate_step = inputs.http_status_gate_step;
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
    const agentcore_contract_run = addTestRunArtifact(b, agentcore_contract_test);
    root.wireTinyKgTestInput(agentcore_contract_run, inputs.tinykg);
    agentcore_test_step.dependOn(&agentcore_contract_run.step);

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
    const agentcore_install_root = b.pathFromRoot(b.getInstallPath(.prefix, agentcore_bundle_rel));
    const agentcore_install_root_abs = agentcore_install_root;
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
    const install_agentcore_runner = b.addInstallArtifact(inputs.runner_exe, .{
        .dest_dir = .{ .override = .{ .custom = b.fmt("{s}/bin", .{agentcore_bundle_rel}) } },
        .pdb_dir = .disabled,
    });
    const runner_runtime_step = b.step("agentcore:runner-runtime", "Stage the headless runner's pinned runtime assets");
    const exe_suffix = target.result.exeFileExt();
    if (inputs.tinykg) |client| {
        const binary = b.addInstallFileWithDir(client.artifact, .prefix, b.fmt("{s}/vendor/tinykg/tinykg{s}", .{ agentcore_bundle_rel, exe_suffix }));
        const receipt = b.addInstallFileWithDir(client.receipt_artifact, .prefix, b.fmt("{s}/vendor/tinykg/tinykg.provenance.json", .{agentcore_bundle_rel}));
        runner_runtime_step.dependOn(&binary.step);
        runner_runtime_step.dependOn(&receipt.step);
    } else runner_runtime_step.dependOn(&b.addFail("AgentCore runner needs the validated TinyKG client for its target").step);
    if (inputs.tinykgd) |daemon| {
        const binary = b.addInstallFileWithDir(daemon.artifact, .prefix, b.fmt("{s}/vendor/tinykg/tinykgd{s}", .{ agentcore_bundle_rel, exe_suffix }));
        const receipt = b.addInstallFileWithDir(daemon.receipt_artifact, .prefix, b.fmt("{s}/vendor/tinykg/tinykgd.provenance.json", .{agentcore_bundle_rel}));
        runner_runtime_step.dependOn(&binary.step);
        runner_runtime_step.dependOn(&receipt.step);
    } else runner_runtime_step.dependOn(&b.addFail("AgentCore runner needs the validated TinyKG daemon for its target").step);
    const tinykg_license = b.addInstallFileWithDir(b.path("vendor/tinykg/LICENSE"), .prefix, b.fmt("{s}/licenses/tinykg-LICENSE", .{agentcore_bundle_rel}));
    runner_runtime_step.dependOn(&tinykg_license.step);
    if (target.result.os.tag == .linux or target.result.os.tag == .windows) {
        const busybox = b.addSystemCommand(&.{
            if (@import("builtin").os.tag == .windows) "python" else "python3",
            "scripts/stage_busybox_binary.py",
            agentcore_architecture,
            agentcore_os,
            b.getInstallPath(.prefix, b.fmt("{s}/bin", .{agentcore_bundle_rel})),
        });
        busybox.setCwd(b.path("."));
        const license = b.addInstallFileWithDir(b.path("vendor/busybox/LICENSE"), .prefix, b.fmt("{s}/licenses/busybox-LICENSE", .{agentcore_bundle_rel}));
        runner_runtime_step.dependOn(&busybox.step);
        runner_runtime_step.dependOn(&license.step);
    }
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
    const sdk_check_step = addSdkLinkChecks(b, target, optimize, agentcore_sdk_mod, agentcore_lib);
    if (missing_agentcore_target) |failure| sdk_check_step.dependOn(&failure.step);
    sdk_check_step.dependOn(&agentcore_symbol_gate_cmd.step);
    sdk_check_step.dependOn(&agentcore_shared_gate_cmd.step);
    sdk_check_step.dependOn(&agentcore_header_obj.step);
    sdk_check_step.dependOn(&agentcore_cpp_header_obj.step);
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
    manifest_cmd.step.dependOn(&install_agentcore_runner.step);
    manifest_cmd.step.dependOn(runner_runtime_step);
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
            rust_test_cmd.setEnvironmentVariable("METACODES_PERMISSION_MODES_FIXTURE", b.pathFromRoot("tests/contract/abi/permission_modes.tsv"));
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
    return .{
        .agentcore_manifest_types_mod = agentcore_manifest_types_mod,
        .agentcore_abi_test_mod = agentcore_abi_test_mod,
        .agentcore_sdk_mod = agentcore_sdk_mod,
        .agentcore_package_test_step = agentcore_package_test_step,
        .agentcore_shared_lib = agentcore_shared_lib,
        .install_agentcore_header = install_agentcore_header,
        .agentcore_install_root_abs = agentcore_install_root_abs,
        .agentcore_target_is_native = agentcore_target_is_native,
        .host_agentcore_triple = host_agentcore_triple,
        .resolved_agentcore_target = resolved_agentcore_target,
    };
}

fn addSdkLinkChecks(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    sdk: *std.Build.Module,
    library: *std.Build.Step.Compile,
) *std.Build.Step {
    const step = b.step("agentcore:sdk-check", "Compile AgentCore libraries and link Zig, C and C++ SDK consumers");
    const zig_module = b.createModule(.{
        .root_source_file = b.path("tests/agentcore_artifact_consumer/link_probe.zig"),
        .target = target,
        .optimize = optimize,
    });
    zig_module.addImport("metask_agentcore", sdk);
    linkSdkLibrary(zig_module, library, target.result.os.tag);
    const zig_exe = b.addExecutable(.{ .name = "agentcore-sdk-zig-link-probe", .root_module = zig_module });
    _ = zig_exe.getEmittedBin();
    step.dependOn(&zig_exe.step);

    inline for (.{
        .{ "c", "-std=c11" },
        .{ "cpp", "-std=c++17" },
    }) |language| {
        const module = b.createModule(.{ .target = target, .optimize = optimize });
        module.addCSourceFile(.{
            .file = b.path("tests/agentcore_artifact_consumer/link_probe." ++ language[0]),
            .flags = &.{language[1]},
        });
        module.addIncludePath(b.path("sdk"));
        linkSdkLibrary(module, library, target.result.os.tag);
        const exe = b.addExecutable(.{ .name = "agentcore-sdk-" ++ language[0] ++ "-link-probe", .root_module = module });
        _ = exe.getEmittedBin();
        step.dependOn(&exe.step);
    }

    const dynamic_module = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    dynamic_module.addCSourceFile(.{
        .file = b.path("tests/agentcore_artifact_consumer/consumer.c"),
        .flags = &.{ "-std=c11", "-DMETASK_AGENTCORE_CONSUMER_DYNAMIC=1" },
    });
    dynamic_module.addIncludePath(b.path("sdk"));
    if (target.result.os.tag == .windows)
        dynamic_module.linkSystemLibrary("ws2_32", .{ .use_pkg_config = .no });
    if (target.result.os.tag == .linux)
        dynamic_module.linkSystemLibrary("dl", .{ .use_pkg_config = .no });
    const dynamic_exe = b.addExecutable(.{ .name = "agentcore-sdk-dynamic-link-probe", .root_module = dynamic_module });
    _ = dynamic_exe.getEmittedBin();
    step.dependOn(&dynamic_exe.step);
    return step;
}

fn linkSdkLibrary(module: *std.Build.Module, library: *std.Build.Step.Compile, os: std.Target.Os.Tag) void {
    module.linkLibrary(library);
    if (os == .windows) {
        const contract = @import("../tests/agentcore_artifact_consumer/manifest_contract.zig");
        for (contract.windows_system_link_inputs) |name|
            module.linkSystemLibrary(name, .{ .use_pkg_config = .no });
    }
}
