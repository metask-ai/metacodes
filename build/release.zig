const std = @import("std");
const root = @import("../build.zig");

const addRecordedTest = root.addRecordedTest;
const addTestRunArtifact = root.addTestRunArtifact;
const manifest = root.manifest;

pub const Inputs = struct {
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    tfilter: ?[]const u8,
    release_mod: *std.Build.Module,
    release_stripped: bool,
    release_tui_layout: []const u8,
    cli_install_debug_file: ?std.Build.LazyPath,
    release_stage_step: *std.Build.Step,
    kernels_stage_step: *std.Build.Step,
    lean_kernel_sha256: ?[]const u8,
    lean_kernel_archive_name: ?[]const u8,
    lean_kernel_archive_sha256: ?[]const u8,
    lean_kernel_archive_bytes: ?u64,
    agentcore_manifest_types_mod: *std.Build.Module,
};

pub const Outputs = struct {
    release_test_step: *std.Build.Step,
};

pub fn add(b: *std.Build, inputs: Inputs) Outputs {
    const target = inputs.target;
    const optimize = inputs.optimize;
    const tfilter = inputs.tfilter;
    const release_mod = inputs.release_mod;
    const cli_install_debug_file = inputs.cli_install_debug_file;
    const release_stage_step = inputs.release_stage_step;
    const agentcore_manifest_types_mod = inputs.agentcore_manifest_types_mod;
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
        if (inputs.release_stripped) "true" else "false",
        inputs.release_tui_layout,
        manifest.version,
        inputs.lean_kernel_sha256 orelse "",
        inputs.lean_kernel_archive_name orelse "",
        inputs.lean_kernel_archive_sha256 orelse "",
        if (inputs.lean_kernel_archive_bytes) |bytes| b.fmt("{d}", .{bytes}) else "",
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
    root.scrubTestGitEnv(release_archive_test_cmd);
    release_archive_test_cmd.setCwd(b.path("."));
    const lean_target_id = if (target.result.os.tag == .macos)
        b.fmt("{s}-macos", .{@tagName(target.result.cpu.arch)})
    else
        b.fmt("{s}-{s}-{s}", .{ @tagName(target.result.cpu.arch), @tagName(target.result.os.tag), @tagName(target.result.abi) });
    const lean_archive_cmd = b.addSystemCommand(&.{
        release_python,
        "scripts/release_archive.py",
        "--kind",
        "lean-kernel",
        b.install_path,
        release_archive_dir,
        "--resolve-version",
        "--target-id",
        lean_target_id,
        "--os",
        @tagName(target.result.os.tag),
    });
    lean_archive_cmd.setCwd(b.path("."));
    lean_archive_cmd.has_side_effects = true;
    lean_archive_cmd.step.dependOn(&release_archive_test_cmd.step);
    lean_archive_cmd.step.dependOn(inputs.kernels_stage_step);
    const lean_archive_step = b.step("lean:archive", "Create the immutable standalone Lean kernel archive plus .sha256");
    lean_archive_step.dependOn(&lean_archive_cmd.step);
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
    if (cli_install_debug_file) |debug_file| {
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
    root.scrubTestGitEnv(release_sums_test_cmd);
    release_sums_test_cmd.setCwd(b.path("."));
    const release_sums_cmd = b.addSystemCommand(&.{ release_python, "scripts/release_sums.py", release_archive_dir, manifest.version });
    release_sums_cmd.setCwd(b.path("."));
    release_sums_cmd.has_side_effects = true;
    release_sums_cmd.step.dependOn(&release_sums_test_cmd.step);
    // Every archive of the unit, the symbols one included, before the sums.
    release_sums_cmd.step.dependOn(release_archive_step);
    const release_sums_step = b.step("release:sums", "Join the .sha256 sidecars under the archive directory into metacodes-<version>-SHA256SUMS");
    release_sums_step.dependOn(&release_sums_cmd.step);
    return .{
        .release_test_step = release_test_step,
    };
}
