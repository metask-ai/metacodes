const std = @import("std");
const root = @import("../build.zig");
const link_probes = @import("../tests/agentcore_artifact_consumer/link_probes.zig");
const manifest_contract = @import("../tests/agentcore_artifact_consumer/manifest_contract.zig");
const bundle_sources = @import("agentcore_bundle_sources.zig");
const toolchain_homes = @import("agentcore_toolchain_homes.zig");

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
    sandbox_helper_exe: ?*std.Build.Step.Compile,
    runner_exe: *std.Build.Step.Compile,
    separate_runner_exe: *std.Build.Step.Compile,
    http_status_gate_step: *std.Build.Step,
    tinykg: ?root.StagedTinyKg,
    tinykgd: ?root.StagedTinyKgd,
    lean_kernels_mode: root.LeanKernelsMode,
    lean_kernels: root.StagedLeanKernels,
    lean_kernel_sha256: ?[]const u8,
};

pub const Outputs = struct {
    agentcore_manifest_types_mod: *std.Build.Module,
    agentcore_abi_test_mod: *std.Build.Module,
    agentcore_sdk_mod: *std.Build.Module,
    agentcore_package_test_step: *std.Build.Step,
    agentcore_abi_test: *std.Build.Step.Compile,
    agentcore_contract_test: *std.Build.Step.Compile,
    agentcore_lib: *std.Build.Step.Compile,
    agentcore_shared_lib: *std.Build.Step.Compile,
    install_agentcore_sources: *std.Build.Step,
    agentcore_install_root_abs: []const u8,
    agentcore_target_is_native: bool,
    host_agentcore_triple: []const u8,
    resolved_agentcore_target: []const u8,
    agentcore_gate_step: *std.Build.Step,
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
    agentcore_package_test_step.dependOn(&addIsolatedTestRun(b, agentcore_abi_test).step);
    const agentcore_types_test = addRecordedTest(b, .{
        .name = "agentcore-types-unit",
        .root_module = agentcore_types_mod,
        .filters = if (tfilter) |filter_text| &.{filter_text} else &.{},
    });
    agentcore_package_test_step.dependOn(&addIsolatedTestRun(b, agentcore_types_test).step);
    const agentcore_protocol_test = addRecordedTest(b, .{
        .name = "agentcore-protocol-unit",
        .root_module = agentcore_protocol_mod,
        .filters = if (tfilter) |filter_text| &.{filter_text} else &.{},
    });
    agentcore_package_test_step.dependOn(&addIsolatedTestRun(b, agentcore_protocol_test).step);
    const agentcore_sdk_test = addRecordedTest(b, .{
        .name = "agentcore-sdk-unit",
        .root_module = agentcore_sdk_mod,
        .filters = if (tfilter) |filter_text| &.{filter_text} else &.{},
    });
    agentcore_package_test_step.dependOn(&addIsolatedTestRun(b, agentcore_sdk_test).step);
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
    agentcore_package_test_step.dependOn(&addIsolatedTestRun(b, agentcore_zig_package_build_test).step);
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
    agentcore_package_test_step.dependOn(&addIsolatedTestRun(b, agentcore_manifest_contract_test).step);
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
    agentcore_manifest_tool_mod.addImport("agentcore_manifest_contract", b.createModule(.{
        .root_source_file = b.path("tests/agentcore_artifact_consumer/manifest_contract.zig"),
        .target = b.graph.host,
        .optimize = .ReleaseSafe,
    }));
    agentcore_manifest_tool_mod.addImport("agentcore_bundle_sources", b.createModule(.{
        .root_source_file = b.path("build/agentcore_bundle_sources.zig"),
        .target = b.graph.host,
        .optimize = .ReleaseSafe,
    }));
    const agentcore_manifest_tool = b.addExecutable(.{
        .name = "agentcore-manifest",
        .root_module = agentcore_manifest_tool_mod,
    });
    const agentcore_manifest_tool_test = addRecordedTest(b, .{
        .name = "agentcore-manifest-unit",
        .root_module = agentcore_manifest_tool_mod,
        .filters = if (tfilter) |filter_text| &.{filter_text} else &.{},
    });
    agentcore_package_test_step.dependOn(&addIsolatedTestRun(b, agentcore_manifest_tool_test).step);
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
    agentcore_package_test_step.dependOn(&addIsolatedTestRun(b, agentcore_symbol_gate_test).step);
    const agentcore_toolchain_homes_test = addRecordedTest(b, .{
        .name = "agentcore-toolchain-homes-unit",
        .root_module = b.createModule(.{
            .root_source_file = b.path("build/agentcore_toolchain_homes.zig"),
            .target = b.graph.host,
            .optimize = optimize,
        }),
        .filters = if (tfilter) |filter_text| &.{filter_text} else &.{},
    });
    agentcore_package_test_step.dependOn(&addIsolatedTestRun(b, agentcore_toolchain_homes_test).step);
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
    agentcore_contract_mod.addImport("metacodes-base", core_mod.import_table.get("metacodes-base").?);
    addPlatform(b, agentcore_contract_mod);
    const agentcore_contract_test = addRecordedTest(b, .{
        .name = "agentcore-abi-contract",
        .root_module = agentcore_contract_mod,
        .filters = if (tfilter) |filter_text| &.{filter_text} else &.{},
    });
    const agentcore_contract_run = addIsolatedTestRun(b, agentcore_contract_test);
    root.wireTinyKgTestInput(agentcore_contract_run, inputs.tinykg);
    const agentcore_contract_step = b.step("agentcore:abi-contract", "Run AgentCore binary ABI v1 contract tests");
    agentcore_contract_step.dependOn(&agentcore_contract_run.step);
    agentcore_test_step.dependOn(agentcore_contract_step);

    const agentcore_lib = b.addLibrary(.{
        .name = "metask_agentcore",
        .linkage = .static,
        .root_module = agentcore_abi_bundle_mod,
    });
    // Non-Zig consumers do not implicitly link Zig's compiler_rt builtins.
    agentcore_lib.bundle_compiler_rt = true;
    agentcore_lib.link_data_sections = root.needsCoffTlsDataSections(target.result);
    const agentcore_symbol_gate_cmd = b.addRunArtifact(agentcore_symbol_gate_tool);
    agentcore_symbol_gate_cmd.addFileArg(agentcore_lib.getEmittedBin());
    isolateHome(agentcore_symbol_gate_cmd, "agentcore-symbol-gate-static");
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
    agentcore_shared_lib.link_data_sections = root.needsCoffTlsDataSections(target.result);
    if (target.result.ofmt == .elf)
        agentcore_shared_lib.setVersionScript(b.path("packages/agentcore/shared_exports.map"));
    const agentcore_shared_gate_cmd = b.addRunArtifact(agentcore_symbol_gate_tool);
    agentcore_shared_gate_cmd.addArg("--shared");
    agentcore_shared_gate_cmd.addFileArg(agentcore_shared_lib.getEmittedBin());
    if (target.result.os.tag == .windows and target.result.abi == .msvc)
        agentcore_shared_gate_cmd.addArg("--msvc-runtime");
    isolateHome(agentcore_shared_gate_cmd, "agentcore-symbol-gate-shared");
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
            isolateHome(repack_agentcore_archive, "agentcore-macos-archive-repack");
            repack_agentcore_archive.step.dependOn(&install_agentcore_lib.step);
            const installed_symbol_gate = b.addRunArtifact(agentcore_symbol_gate_tool);
            installed_symbol_gate.addArg(installed_agentcore_library);
            isolateHome(installed_symbol_gate, "agentcore-symbol-gate-installed");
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
    const install_agentcore_sandbox_helper: ?*std.Build.Step.InstallArtifact = if (sandbox_helper_exe) |helper| b.addInstallArtifact(helper, .{
        .dest_dir = .{ .override = .{ .custom = b.fmt("{s}/bin", .{agentcore_bundle_rel}) } },
        .pdb_dir = .disabled,
    }) else null;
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
    const has_lean_kernel_pin = inputs.lean_kernel_sha256 != null;
    if (has_lean_kernel_pin) {
        if (inputs.lean_kernels.artifacts) |artifacts| {
            const kernel_name = b.fmt("metacodes-lean-kernel{s}", .{exe_suffix});
            const install_kernel = b.addInstallFileWithDir(artifacts.bin, .prefix, b.fmt("{s}/libexec/metacodes/{s}", .{ agentcore_bundle_rel, kernel_name }));
            const install_provenance = b.addInstallFileWithDir(artifacts.provenance, .prefix, b.fmt("{s}/libexec/metacodes/{s}.provenance.json", .{ agentcore_bundle_rel, kernel_name }));
            const install_receipt = b.addInstallFileWithDir(artifacts.receipt, .prefix, b.fmt("{s}/libexec/metacodes/{s}.build-receipt.json", .{ agentcore_bundle_rel, kernel_name }));
            runner_runtime_step.dependOn(&install_kernel.step);
            runner_runtime_step.dependOn(&install_provenance.step);
            runner_runtime_step.dependOn(&install_receipt.step);
            for (manifest_contract.lean_runtime_license_files) |license_rel| {
                const name = std.fs.path.basename(license_rel);
                const install_license = b.addInstallFileWithDir(
                    b.path(b.fmt("vendor/lean-runtime/{s}", .{name})),
                    .prefix,
                    b.fmt("{s}/{s}", .{ agentcore_bundle_rel, license_rel }),
                );
                runner_runtime_step.dependOn(&install_license.step);
            }
        } else {
            const reason = inputs.lean_kernels.unavailable_reason orelse "Lean governance kernel is unavailable";
            runner_runtime_step.dependOn(&b.addFail(b.fmt(
                "AgentCore bundle pinned Lean governance kernel, but it could not be staged: {s}",
                .{reason},
            )).step);
        }
    } else if (inputs.lean_kernels_mode == .on) {
        runner_runtime_step.dependOn(&b.addFail(
            "AgentCore bundle with -Dlean-kernels=on requires -Dlean-kernel-sha256: build it first (`zig build kernels:stage --prefix <dir>`) and pass its digest, e.g. `$(python3 scripts/kernel_pins.py <dir>)`",
        ).step);
    }
    if (target.result.os.tag == .linux or target.result.os.tag == .windows) {
        const busybox = b.addSystemCommand(&.{
            if (@import("builtin").os.tag == .windows) "python" else "python3",
            "scripts/stage_busybox_binary.py",
            agentcore_architecture,
            agentcore_os,
            b.getInstallPath(.prefix, b.fmt("{s}/bin", .{agentcore_bundle_rel})),
        });
        busybox.setCwd(b.path("."));
        isolateHome(busybox, "agentcore-stage-busybox");
        const license = b.addInstallFileWithDir(b.path("vendor/busybox/LICENSE"), .prefix, b.fmt("{s}/licenses/busybox-LICENSE", .{agentcore_bundle_rel}));
        runner_runtime_step.dependOn(&busybox.step);
        runner_runtime_step.dependOn(&license.step);
    }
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
    isolateHome(stage_agentcore_ripgrep, "agentcore-stage-ripgrep");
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
    const install_agentcore_sources = b.step("agentcore:sources", "Install the AgentCore bundle's SDK sources and license texts");
    for (bundle_sources.installed_files) |file| {
        const install = b.addInstallFileWithDir(b.path(file.source), .prefix, b.fmt("{s}/{s}", .{ agentcore_bundle_rel, file.bundle_path }));
        install_agentcore_sources.dependOn(&install.step);
    }
    const manifest_cmd = b.addRunArtifact(agentcore_manifest_tool);
    manifest_cmd.step.dependOn(install_agentcore_sources);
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
    if (has_lean_kernel_pin) {
        manifest_cmd.addArg(inputs.lean_kernel_sha256.?);
    }
    manifest_cmd.setCwd(b.path("."));
    isolateHome(manifest_cmd, "agentcore-manifest");
    if (missing_agentcore_target) |failure| manifest_cmd.step.dependOn(&failure.step);
    manifest_cmd.step.dependOn(&agentcore_symbol_gate_cmd.step);
    manifest_cmd.step.dependOn(&agentcore_shared_gate_cmd.step);
    manifest_cmd.step.dependOn(installed_agentcore_lib_ready);
    manifest_cmd.step.dependOn(&install_agentcore_shared.step);
    if (install_agentcore_sandbox_helper) |install| manifest_cmd.step.dependOn(&install.step);
    manifest_cmd.step.dependOn(&install_agentcore_runner.step);
    manifest_cmd.step.dependOn(runner_runtime_step);
    manifest_cmd.step.dependOn(&stage_agentcore_ripgrep.step);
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
        b.fmt("-Dexpect-lean-kernels={s}", .{if (has_lean_kernel_pin) "true" else "false"}),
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
    isolateHome(zig_package_check_cmd, "agentcore-zig-package-check");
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
    root.scrubTestGitEnv(agentcore_archive_test_cmd);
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

    const separate_runner_rel = b.fmt("agentcore-runner/{s}", .{resolved_agentcore_target});
    const separate_runner_root = b.pathFromRoot(b.getInstallPath(.prefix, separate_runner_rel));
    const install_separate_runner = b.addInstallArtifact(inputs.separate_runner_exe, .{
        .dest_dir = .{ .override = .{ .custom = b.fmt("{s}/bin", .{separate_runner_rel}) } },
        .pdb_dir = .disabled,
    });
    const separate_runner_manifest_cmd = b.addSystemCommand(&.{
        agentcore_python,
        "scripts/package_agentcore.py",
        agentcore_install_root,
        "--runner",
        separate_runner_root,
        "--runner-optimize",
        @tagName(inputs.separate_runner_exe.root_module.optimize.?),
    });
    separate_runner_manifest_cmd.setCwd(b.path("."));
    isolateHome(separate_runner_manifest_cmd, "agentcore-separate-runner-manifest");
    separate_runner_manifest_cmd.step.dependOn(&install_separate_runner.step);
    separate_runner_manifest_cmd.step.dependOn(&manifest_cmd.step);
    for ([_][2][]const u8{
        .{ "LICENSE", "licenses/metacodes-LICENSE" },
        .{ "vendor/quickjs/LICENSE", "licenses/quickjs-LICENSE" },
    }) |license| {
        const install = b.addInstallFileWithDir(b.path(license[0]), .prefix, b.fmt("{s}/{s}", .{ separate_runner_rel, license[1] }));
        separate_runner_manifest_cmd.step.dependOn(&install.step);
    }
    const separate_runner_step = b.step("agentcore:runner", "Stage the separate runner of an AgentCore bundle, with the manifest that names that bundle");
    separate_runner_step.dependOn(&separate_runner_manifest_cmd.step);
    const separate_runner_archive_cmd = b.addSystemCommand(&.{
        agentcore_python,
        "scripts/package_agentcore.py",
        agentcore_install_root,
        agentcore_archive_dir,
        "--runner",
        separate_runner_root,
    });
    separate_runner_archive_cmd.setCwd(b.path("."));
    separate_runner_archive_cmd.step.dependOn(separate_runner_step);
    separate_runner_archive_cmd.step.dependOn(&agentcore_archive_test_cmd.step);
    const separate_runner_archive_step = b.step("agentcore:runner-archive", "Create the immutable agentcore-runner zip or tar.gz plus SHA-256");
    separate_runner_archive_step.dependOn(&separate_runner_archive_cmd.step);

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
        b.fmt("-Dexpect-lean-kernels={s}", .{if (has_lean_kernel_pin) "true" else "false"}),
    });
    consumer_cmd.setCwd(b.path("."));
    isolateHome(consumer_cmd, "agentcore-consumer");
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
    const runner_doctor_cmd: ?*std.Build.Step.Run = if (native_agentcore_failure == null and has_lean_kernel_pin) blk: {
        const cmd = b.addSystemCommand(&.{
            b.pathJoin(&.{ agentcore_install_root, "bin", b.fmt("metacodes-runner{s}", .{exe_suffix}) }),
            "doctor",
            "--strict",
        });
        cmd.setCwd(b.path("."));
        isolateStagingHome(cmd, "agentcore-runner-doctor");
        cmd.step.dependOn(&manifest_cmd.step);
        break :blk cmd;
    } else null;
    const separate_runner_check_cmd: ?*std.Build.Step.Run = if (runner_doctor_cmd != null) blk: {
        const cmd = b.addSystemCommand(&.{
            agentcore_python,
            "scripts/agentcore_release.py",
            "check-runner",
            "--bundle",
            agentcore_install_root,
            "--runner",
            separate_runner_root,
        });
        cmd.setCwd(b.path("."));
        isolateStagingHome(cmd, "agentcore-separate-runner-check");
        cmd.step.dependOn(separate_runner_step);
        break :blk cmd;
    } else null;
    if (native_agentcore_failure) |failure|
        agentcore_consumer_step.dependOn(&failure.step)
    else {
        agentcore_consumer_step.dependOn(&consumer_cmd.step);
        agentcore_consumer_step.dependOn(&zig_package_check_cmd.step);
        if (runner_doctor_cmd) |cmd| agentcore_consumer_step.dependOn(&cmd.step);
        if (separate_runner_check_cmd) |cmd| agentcore_consumer_step.dependOn(&cmd.step);
    }

    const agentcore_gate_step = b.step("agentcore:gate", "Build, link and run the native source-free AgentCore delivery gate");
    if (native_agentcore_failure) |failure| {
        agentcore_gate_step.dependOn(&failure.step);
    } else {
        agentcore_gate_step.dependOn(agentcore_test_step);
        agentcore_gate_step.dependOn(&consumer_cmd.step);
        agentcore_gate_step.dependOn(&zig_package_check_cmd.step);
        if (runner_doctor_cmd) |cmd| agentcore_gate_step.dependOn(&cmd.step);
        agentcore_gate_step.dependOn(separate_runner_step);
        if (separate_runner_check_cmd) |cmd| agentcore_gate_step.dependOn(&cmd.step);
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
            isolateRustHome(rust_native_cmd, "agentcore-rust-link-probe");
            rust_native_cmd.step.dependOn(&manifest_cmd.step);
            agentcore_gate_step.dependOn(&rust_native_cmd.step);
            const rust_test_cmd = b.addSystemCommand(&.{ "cargo", "test", "--locked" });
            root.scrubTestGitEnv(rust_test_cmd);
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
            isolateRustHome(rust_test_cmd, "agentcore-rust-test");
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
        .agentcore_abi_test = agentcore_abi_test,
        .agentcore_contract_test = agentcore_contract_test,
        .agentcore_lib = agentcore_lib,
        .agentcore_shared_lib = agentcore_shared_lib,
        .install_agentcore_sources = install_agentcore_sources,
        .agentcore_install_root_abs = agentcore_install_root_abs,
        .agentcore_target_is_native = agentcore_target_is_native,
        .host_agentcore_triple = host_agentcore_triple,
        .resolved_agentcore_target = resolved_agentcore_target,
        .agentcore_gate_step = agentcore_gate_step,
    };
}

fn addIsolatedTestRun(b: *std.Build, artifact: *std.Build.Step.Compile) *std.Build.Step.Run {
    const run = addTestRunArtifact(b, artifact);
    isolateHome(run, artifact.name);
    return run;
}

const IsolatedHome = struct {
    step: std.Build.Step,
    path: []const u8,
    abs_path: []const u8,

    fn create(b: *std.Build, name: []const u8) *IsolatedHome {
        return createWithMode(b, name, false);
    }

    fn createWithMode(b: *std.Build, name: []const u8, relative: bool) *IsolatedHome {
        const abs_path = b.pathFromRoot(b.pathJoin(&.{ b.cache_root.path orelse ".", "agentcore-home", name }));
        const home = b.allocator.create(IsolatedHome) catch @panic("OOM");
        home.* = .{
            .step = std.Build.Step.init(.{
                .id = .custom,
                .name = b.fmt("isolated HOME for {s}", .{name}),
                .owner = b,
                .makeFn = make,
            }),
            .path = if (relative) relativeIsolatedHomePath(b, name) else abs_path,
            .abs_path = abs_path,
        };
        return home;
    }

    fn make(step: *std.Build.Step, options: std.Build.Step.MakeOptions) !void {
        _ = options;
        const home: *IsolatedHome = @fieldParentPtr("step", step);
        const io = step.owner.graph.io;
        const cwd = std.Io.Dir.cwd();
        cwd.deleteTree(io, home.abs_path) catch |err| return step.fail("cannot clear {s}: {t}", .{ home.abs_path, err });
        cwd.createDirPath(io, home.abs_path) catch |err| return step.fail("cannot create {s}: {t}", .{ home.abs_path, err });
        const temporary = step.owner.pathJoin(&.{ home.abs_path, staging_temporary_dir });
        cwd.createDirPath(io, temporary) catch |err| return step.fail("cannot create {s}: {t}", .{ temporary, err });
    }
};

fn isRelativeInside(rel: []const u8) bool {
    return !std.fs.path.isAbsolute(rel) and
        !std.mem.eql(u8, rel, "..") and
        !std.mem.startsWith(u8, rel, "../") and
        !std.mem.startsWith(u8, rel, "..\\");
}

fn relativeWithoutEscape(b: *std.Build, base_dir: []const u8, target: []const u8) ?[]const u8 {
    const rel = std.fs.path.relative(b.allocator, ".", &b.graph.environ_map, base_dir, target) catch @panic("OOM");
    if (!isRelativeInside(rel)) return null;
    return if (rel.len == 0) "." else rel;
}

fn realPathOrParent(b: *std.Build, path: []const u8) ?[]const u8 {
    const cwd = std.Io.Dir.cwd();
    if (cwd.realPathFileAlloc(b.graph.io, path, b.allocator)) |real| return real else |_| {}
    const parent = std.fs.path.dirname(path) orelse return null;
    const base = std.fs.path.basename(path);
    const real_parent = cwd.realPathFileAlloc(b.graph.io, parent, b.allocator) catch return null;
    return b.pathJoin(&.{ real_parent, base });
}

fn relativeUnderDir(b: *std.Build, base_dir: []const u8, target: []const u8) ?[]const u8 {
    if (relativeWithoutEscape(b, base_dir, target)) |rel| return rel;
    const real_base = realPathOrParent(b, base_dir) orelse return null;
    const real_target = realPathOrParent(b, target) orelse return null;
    return relativeWithoutEscape(b, real_base, real_target);
}

fn relativeIsolatedHomePath(b: *std.Build, name: []const u8) []const u8 {
    const cache_path = b.cache_root.path orelse ".";
    const cache_rel = if (std.fs.path.isAbsolute(cache_path))
        relativeUnderDir(b, b.build_root.path orelse ".", cache_path) orelse cache_path
    else
        cache_path;
    return b.pathJoin(&.{ cache_rel, "agentcore-home", name });
}

const staging_temporary_dir = "tmp";
const staging_temporary_variables = [_][]const u8{ "TMPDIR", "TEMP", "TMP" };
const staging_kept_variables = [_][]const u8{ "PATH", "ELAN_HOME", "SYSTEMROOT", "SYSTEMDRIVE", "WINDIR", "COMSPEC", "PATHEXT", "PROCESSOR_ARCHITECTURE", "LANG", "LC_ALL", "LC_CTYPE" };
const portable_staging_kept_variables = [_][]const u8{ "SYSTEMROOT", "SYSTEMDRIVE", "WINDIR", "COMSPEC", "PATHEXT", "PROCESSOR_ARCHITECTURE", "LANG", "LC_ALL", "LC_CTYPE" };

fn portableCommandPath(b: *std.Build, resolved_dir: []const u8, is_windows: bool) []const u8 {
    if (is_windows) return resolved_dir;
    var parts: std.ArrayList([]const u8) = .empty;
    parts.append(b.allocator, resolved_dir) catch @panic("OOM");
    for ([_][]const u8{ "/usr/bin", "/bin" }) |sys_dir| {
        if (!std.mem.eql(u8, resolved_dir, sys_dir)) {
            parts.append(b.allocator, sys_dir) catch @panic("OOM");
        }
    }
    return std.mem.join(b.allocator, ":", parts.items) catch @panic("OOM");
}

fn narrowCommandPath(b: *std.Build, run: *std.Build.Step.Run) ?[]const u8 {
    const raw_path = b.graph.environ_map.get("PATH") orelse return null;
    if (run.argv.items.len == 0) return raw_path;
    const program = switch (run.argv.items[0]) {
        .bytes => |bytes| bytes,
        else => return raw_path,
    };
    if (program.len == 0 or std.fs.path.isAbsolute(program) or std.mem.indexOfAny(u8, program, "/\\") != null) return raw_path;
    const is_windows = b.graph.host.result.os.tag == .windows;
    const io = b.graph.io;
    const cwd = std.Io.Dir.cwd();
    const needs_exe = is_windows and std.fs.path.extension(program).len == 0;
    var iter = std.mem.splitScalar(u8, raw_path, std.fs.path.delimiter);
    while (iter.next()) |raw_dir| {
        const dir = std.mem.trim(u8, raw_dir, "\"");
        if (dir.len == 0 or !std.fs.path.isAbsolute(dir)) continue;
        if (needs_exe) {
            const candidate_exe = b.pathJoin(&.{ dir, b.fmt("{s}.exe", .{program}) });
            if (cwd.statFile(io, candidate_exe, .{})) |stat| {
                if (stat.kind == .file) return portableCommandPath(b, dir, is_windows);
            } else |_| {}
        }
        const candidate = b.pathJoin(&.{ dir, program });
        if (cwd.statFile(io, candidate, .{})) |stat| {
            if (stat.kind == .file) {
                if (is_windows) return portableCommandPath(b, dir, is_windows);
                if (std.Io.Dir.accessAbsolute(io, candidate, .{ .execute = true })) |_| return portableCommandPath(b, dir, is_windows) else |_| {}
            }
        } else |_| {}
    }
    return raw_path;
}

pub fn isolateStagingHome(run: *std.Build.Step.Run, name: []const u8) void {
    const b = run.step.owner;
    run.clearEnvironment();
    for (staging_kept_variables) |variable| if (b.graph.environ_map.get(variable)) |value| run.setEnvironmentVariable(variable, value);
    isolateHome(run, name);
    const home = isolatedHomeOf(run).?;
    for (staging_temporary_variables) |variable| run.setEnvironmentVariable(variable, b.pathJoin(&.{ home.path, staging_temporary_dir }));
}

pub fn isolatePortableStagingHome(run: *std.Build.Step.Run, name: []const u8) void {
    const b = run.step.owner;
    run.clearEnvironment();
    for (portable_staging_kept_variables) |variable| if (b.graph.environ_map.get(variable)) |value| run.setEnvironmentVariable(variable, value);
    if (narrowCommandPath(b, run)) |dir| run.setEnvironmentVariable("PATH", dir);
    isolateHomeWithMode(run, name, true);
    const home = isolatedHomeOf(run).?;
    for (staging_temporary_variables) |variable| run.setEnvironmentVariable(variable, b.pathJoin(&.{ home.path, staging_temporary_dir }));
}

const removed_home_variables = [_][]const u8{ "CODEX_HOME", "METACODES_HOME", "METACODES_SESSIONS_DIR", "METASK_HOME" };

const isolated_xdg_dirs = [_]struct { []const u8, []const u8 }{
    .{ "XDG_CONFIG_HOME", ".config" },
    .{ "XDG_DATA_HOME", ".local/share" },
    .{ "XDG_STATE_HOME", ".local/state" },
    .{ "XDG_CACHE_HOME", ".cache" },
};

pub fn isolateHome(run: *std.Build.Step.Run, name: []const u8) void {
    isolateHomeWithMode(run, name, false);
}

fn isolateHomeWithMode(run: *std.Build.Step.Run, name: []const u8, relative: bool) void {
    const b = run.step.owner;
    const home = IsolatedHome.createWithMode(b, name, relative);
    run.step.dependOn(&home.step);
    run.setEnvironmentVariable("HOME", home.path);
    for (isolated_xdg_dirs) |entry| run.setEnvironmentVariable(entry[0], b.pathJoin(&.{ home.path, entry[1] }));
    for (removed_home_variables) |variable| run.removeEnvironmentVariable(variable);
}

pub fn requireIsolatedHomes(b: *std.Build, top: *std.Build.Step) void {
    var seen: std.AutoHashMapUnmanaged(*std.Build.Step, void) = .empty;
    var homes: std.StringHashMapUnmanaged(void) = .empty;
    var pending: std.ArrayList(*std.Build.Step) = .empty;
    var problems: std.ArrayList(u8) = .empty;
    pending.append(b.allocator, top) catch @panic("OOM");
    while (pending.pop()) |step| {
        if ((seen.getOrPut(b.allocator, step) catch @panic("OOM")).found_existing) continue;
        pending.appendSlice(b.allocator, step.dependencies.items) catch @panic("OOM");
        if (step.cast(std.Build.Step.Compile)) |compile| appendModuleImpliedSteps(b, compile, &pending);
        const run = step.cast(std.Build.Step.Run) orelse continue;
        const problem = isolationProblem(b, run, &homes) orelse continue;
        problems.print(b.allocator, "\n  {s}: {s}", .{ step.name, problem }) catch @panic("OOM");
    }
    if (problems.items.len != 0) top.dependOn(&b.addFail(b.fmt(
        "{s} runs processes outside a HOME of their own; wrap each in isolateHome (build/agentcore.zig):{s}",
        .{ top.name, problems.items },
    )).step);
}

fn isolationProblem(b: *std.Build, run: *std.Build.Step.Run, homes: *std.StringHashMapUnmanaged(void)) ?[]const u8 {
    const home = isolatedHomeOf(run) orelse return "no isolated HOME step precedes it";
    const env = run.environ_map orelse return "it inherits the build environment";
    const value = env.get("HOME") orelse return "HOME is unset";
    if (!std.mem.eql(u8, value, home.path)) return b.fmt("HOME is {s}, not {s}", .{ value, home.path });
    for (isolated_xdg_dirs) |entry| {
        const expected = b.pathJoin(&.{ home.path, entry[1] });
        const actual = env.get(entry[0]) orelse return b.fmt("{s} is unset", .{entry[0]});
        if (!std.mem.eql(u8, actual, expected)) return b.fmt("{s} is {s}, not {s}", .{ entry[0], actual, expected });
    }
    for (removed_home_variables) |name| if (env.get(name) != null) return b.fmt("{s} is set", .{name});
    if (runsCargo(run) and b.graph.host.result.os.tag != .windows) for (rust_toolchain_variables) |name| {
        const toolchain = env.get(name) orelse return b.fmt("{s} is not passed to Cargo", .{name});
        if (!std.fs.path.isAbsolute(toolchain) or std.mem.startsWith(u8, toolchain, home.path)) return b.fmt("{s} is {s}, not the developer's toolchain", .{ name, toolchain });
    };
    if (producesCachedOutput(run)) for (env.keys()) |key| {
        if (!stagingVariable(key)) return b.fmt("its cached output depends on the ambient {s}; isolate it with isolateStagingHome", .{key});
    };
    if ((homes.getOrPut(b.allocator, home.abs_path) catch @panic("OOM")).found_existing) return b.fmt("another process shares HOME {s}", .{home.abs_path});
    return null;
}

fn producesCachedOutput(run: *std.Build.Step.Run) bool {
    if (run.has_side_effects) return false;
    if (run.captured_stdout != null or run.captured_stderr != null) return true;
    for (run.argv.items) |arg| switch (arg) {
        .output_file, .output_directory => return true,
        else => {},
    };
    return false;
}

fn stagingVariable(key: []const u8) bool {
    if (std.ascii.eqlIgnoreCase(key, "HOME")) return true;
    for (isolated_xdg_dirs) |entry| if (std.ascii.eqlIgnoreCase(key, entry[0])) return true;
    for (staging_temporary_variables) |variable| if (std.ascii.eqlIgnoreCase(key, variable)) return true;
    for (staging_kept_variables) |variable| if (std.ascii.eqlIgnoreCase(key, variable)) return true;
    return false;
}

fn runsCargo(run: *std.Build.Step.Run) bool {
    if (run.argv.items.len == 0) return false;
    return switch (run.argv.items[0]) {
        .bytes => |program| std.mem.eql(u8, std.fs.path.stem(program), "cargo"),
        else => false,
    };
}

fn appendModuleImpliedSteps(b: *std.Build, compile: *std.Build.Step.Compile, pending: *std.ArrayList(*std.Build.Step)) void {
    var modules: std.AutoArrayHashMapUnmanaged(*std.Build.Module, void) = .empty;
    modules.put(b.allocator, compile.root_module, {}) catch @panic("OOM");
    var index: usize = 0;
    while (index < modules.count()) : (index += 1) {
        const module = modules.keys()[index];
        for (module.import_table.values()) |imported| modules.put(b.allocator, imported, {}) catch @panic("OOM");
        if (module.root_source_file) |path| appendGeneratingStep(b, path, pending);
        for (module.include_dirs.items) |include_dir| switch (include_dir) {
            .path, .path_system, .path_after, .framework_path, .framework_path_system, .embed_path => |path| appendGeneratingStep(b, path, pending),
            .other_step => |other| pending.append(b.allocator, &other.step) catch @panic("OOM"),
            .config_header_step => |other| pending.append(b.allocator, &other.step) catch @panic("OOM"),
        };
        for (module.lib_paths.items) |path| appendGeneratingStep(b, path, pending);
        for (module.rpaths.items) |rpath| switch (rpath) {
            .lazy_path => |path| appendGeneratingStep(b, path, pending),
            .special => {},
        };
        for (module.link_objects.items) |link_object| switch (link_object) {
            .static_path, .assembly_file => |path| appendGeneratingStep(b, path, pending),
            .other_step => |other| pending.append(b.allocator, &other.step) catch @panic("OOM"),
            .system_lib => {},
            .c_source_file => |source| appendGeneratingStep(b, source.file, pending),
            .c_source_files => |sources| appendGeneratingStep(b, sources.root, pending),
            .win32_resource_file => |resource| {
                appendGeneratingStep(b, resource.file, pending);
                for (resource.include_paths) |path| appendGeneratingStep(b, path, pending);
            },
        };
    }
}

fn appendGeneratingStep(b: *std.Build, path: std.Build.LazyPath, pending: *std.ArrayList(*std.Build.Step)) void {
    switch (path) {
        .src_path, .cwd_relative, .dependency => {},
        .generated => |generated| pending.append(b.allocator, generated.file.step) catch @panic("OOM"),
    }
}

pub fn portableSourcePath(b: *std.Build, sub_path: []const u8) []const u8 {
    const abs = b.pathFromRoot(sub_path);
    return relativeUnderDir(b, b.graph.cache.cwd, abs) orelse abs;
}

pub fn relativizeCCompilePaths(b: *std.Build) void {
    var seen_steps: std.AutoHashMapUnmanaged(*std.Build.Step, void) = .empty;
    var seen_modules: std.AutoHashMapUnmanaged(*std.Build.Module, void) = .empty;
    var pending_steps: std.ArrayList(*std.Build.Step) = .empty;

    pending_steps.append(b.allocator, b.default_step) catch @panic("OOM");
    for (b.top_level_steps.values()) |top| {
        pending_steps.append(b.allocator, &top.step) catch @panic("OOM");
    }
    for (b.modules.values()) |module| {
        relativizeModuleCPaths(b, module, &seen_modules, &pending_steps);
    }

    while (pending_steps.pop()) |step| {
        if ((seen_steps.getOrPut(b.allocator, step) catch @panic("OOM")).found_existing) continue;
        pending_steps.appendSlice(b.allocator, step.dependencies.items) catch @panic("OOM");
        const compile = step.cast(std.Build.Step.Compile) orelse continue;
        relativizeModuleCPaths(b, compile.root_module, &seen_modules, &pending_steps);
    }
}

fn relativizeModuleCPaths(
    b: *std.Build,
    module: *std.Build.Module,
    seen_modules: *std.AutoHashMapUnmanaged(*std.Build.Module, void),
    pending_steps: *std.ArrayList(*std.Build.Step),
) void {
    if ((seen_modules.getOrPut(b.allocator, module) catch @panic("OOM")).found_existing) return;
    for (module.import_table.values()) |imported| {
        relativizeModuleCPaths(b, imported, seen_modules, pending_steps);
    }
    for (module.include_dirs.items) |*include_dir| switch (include_dir.*) {
        .path, .path_system, .path_after, .framework_path, .framework_path_system => |*path| relativizeLazyPath(b, path),
        .other_step => |other| pending_steps.append(b.allocator, &other.step) catch @panic("OOM"),
        .config_header_step => |other| pending_steps.append(b.allocator, &other.step) catch @panic("OOM"),
        .embed_path => {},
    };
    for (module.link_objects.items) |*link_object| switch (link_object.*) {
        .assembly_file => |*path| relativizeLazyPath(b, path),
        .other_step => |other| pending_steps.append(b.allocator, &other.step) catch @panic("OOM"),
        .c_source_file => |source| relativizeLazyPath(b, &source.file),
        .c_source_files => |sources| relativizeLazyPath(b, &sources.root),
        .static_path, .system_lib, .win32_resource_file => {},
    };
}

fn relativizeLazyPath(b: *std.Build, path: *std.Build.LazyPath) void {
    if (relativizedLazyPath(b, path.*)) |rel| path.* = rel;
}

fn relativizedLazyPath(b: *std.Build, path: std.Build.LazyPath) ?std.Build.LazyPath {
    const abs = switch (path) {
        .src_path => |sp| sp.owner.build_root.join(b.allocator, &.{sp.sub_path}) catch @panic("OOM"),
        .dependency => |dep| dep.dependency.builder.build_root.join(b.allocator, &.{dep.sub_path}) catch @panic("OOM"),
        .cwd_relative => |p| if (std.fs.path.isAbsolute(p)) p else return null,
        .generated => return null,
    };
    const rel = if (std.fs.path.isAbsolute(abs))
        relativeUnderDir(b, b.graph.cache.cwd, abs) orelse return null
    else if (isRelativeInside(abs))
        (if (abs.len == 0) "." else abs)
    else
        return null;
    return .{ .cwd_relative = rel };
}

fn isolatedHomeOf(run: *std.Build.Step.Run) ?*IsolatedHome {
    for (run.step.dependencies.items) |dependency| {
        if (dependency.makeFn == &IsolatedHome.make) return @fieldParentPtr("step", dependency);
    }
    return null;
}

const rust_toolchain_variables = [_][]const u8{ "CARGO_HOME", "RUSTUP_HOME" };

fn isolateRustHome(run: *std.Build.Step.Run, name: []const u8) void {
    const b = run.step.owner;
    if (b.graph.host.result.os.tag != .windows) {
        const environ = &b.graph.environ_map;
        const environment: toolchain_homes.Environment = .{
            .home = environ.get("HOME"),
            .cargo_home = environ.get("CARGO_HOME"),
            .rustup_home = environ.get("RUSTUP_HOME"),
        };
        const home_is_set = if (environment.home) |home| home.len != 0 else false;
        const account_home = if (home_is_set) null else toolchain_homes.accountHome(b.graph.io, b.allocator);
        if (toolchain_homes.resolve(b.allocator, environment, account_home) catch @panic("OOM")) |homes| {
            run.setEnvironmentVariable("CARGO_HOME", homes.cargo);
            run.setEnvironmentVariable("RUSTUP_HOME", homes.rustup);
        } else run.step.dependOn(&b.addFail(b.fmt(
            "{s} cannot find the Rust toolchain: HOME is unset and the account has no home directory; set CARGO_HOME and RUSTUP_HOME",
            .{name},
        )).step);
    }
    isolateHome(run, name);
}

fn addSdkLinkChecks(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    sdk: *std.Build.Module,
    library: *std.Build.Step.Compile,
) *std.Build.Step {
    const step = b.step("agentcore:sdk-check", "Compile AgentCore libraries and link Zig, C and C++ SDK consumers");
    const probes = link_probes.addLinkProbes(b, .{
        .target = target,
        .optimize = optimize,
        .name_prefix = "agentcore-sdk",
        .probe_dir = b.path("tests/agentcore_artifact_consumer"),
        .include_dir = b.path("sdk"),
        .zig_sdk = sdk,
        .static_library = library.getEmittedBin(),
        .link = manifest_contract.expectedLinkInputs(@tagName(target.result.os.tag)),
    });
    step.dependOn(&probes.zig.step);
    step.dependOn(&probes.c.step);
    step.dependOn(&probes.cpp.step);
    step.dependOn(&probes.dynamic.step);
    const contract_test = addRecordedTest(b, .{
        .name = "agentcore-sdk-manifest-contract",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/agentcore_artifact_consumer/manifest_contract.zig"),
            .target = b.graph.host,
            .optimize = optimize,
        }),
    });
    const contract_run = b.addRunArtifact(contract_test);
    root.scrubTestGitEnv(contract_run);
    step.dependOn(&contract_run.step);
    return step;
}
