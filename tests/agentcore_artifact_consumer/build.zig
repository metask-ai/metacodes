const std = @import("std");
const builtin = @import("builtin");
const manifest_contract = @import("manifest_contract.zig");

const Manifest = manifest_contract.Manifest;

fn verifySha256(b: *std.Build, path: []const u8, expected: []const u8) void {
    const bytes = std.Io.Dir.cwd().readFileAlloc(b.graph.io, path, b.allocator, .limited(128 * 1024 * 1024)) catch
        @panic("cannot read AgentCore bundle file");
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    const actual = std.fmt.bytesToHex(digest, .lower);
    if (!std.mem.eql(u8, &actual, expected)) @panic("AgentCore bundle SHA-256 mismatch");
}

fn verifyTextArtifact(b: *std.Build, path: []const u8, expected_sha256: []const u8) void {
    verifySha256(b, path, expected_sha256);
    const bytes = std.Io.Dir.cwd().readFileAlloc(b.graph.io, path, b.allocator, .limited(16 * 1024 * 1024)) catch
        @panic("cannot read AgentCore text artifact");
    verifyNoLegacyNames(path, bytes);
}

fn verifyNoLegacyNames(path: []const u8, bytes: []const u8) void {
    const forbidden = [_][]const u8{
        "metacodes_agentcore",
        "mc_",
        "MC_",
        "metask_agentcore_agentcore",
    };
    for (forbidden) |token| {
        if (std.mem.indexOf(u8, bytes, token) != null)
            std.debug.panic("legacy AgentCore name {s} remains in {s}", .{ token, path });
    }
}

fn verifyPackageProjection(
    b: *std.Build,
    readme_path: []const u8,
    zon_path: []const u8,
    cargo_path: []const u8,
    version: []const u8,
    zig_target: []const u8,
    rust_target: []const u8,
) void {
    const readme = std.Io.Dir.cwd().readFileAlloc(b.graph.io, readme_path, b.allocator, .limited(1024 * 1024)) catch
        @panic("cannot read AgentCore README.md");
    const expected_heading = b.fmt("# metask-agentcore {s}\n", .{version});
    if (!std.mem.startsWith(u8, readme, expected_heading)) @panic("AgentCore README version mismatch");
    const expected_target = b.fmt("Producer Zig target: `{s}`", .{zig_target});
    if (std.mem.indexOf(u8, readme, expected_target) == null) @panic("AgentCore README Zig target mismatch");
    const expected_rust_target = b.fmt("Required Cargo target: `{s}`", .{rust_target});
    if (std.mem.indexOf(u8, readme, expected_rust_target) == null) @panic("AgentCore README Cargo target mismatch");

    const zon = std.Io.Dir.cwd().readFileAlloc(b.graph.io, zon_path, b.allocator, .limited(1024 * 1024)) catch
        @panic("cannot read AgentCore build.zig.zon");
    const expected_zon_version = b.fmt(".version = \"{s}\"", .{version});
    if (std.mem.indexOf(u8, zon, expected_zon_version) == null) @panic("AgentCore Zig package version mismatch");

    const cargo = std.Io.Dir.cwd().readFileAlloc(b.graph.io, cargo_path, b.allocator, .limited(1024 * 1024)) catch
        @panic("cannot read AgentCore Cargo.toml");
    const expected_cargo_version = b.fmt("version = \"{s}\"", .{version});
    if (std.mem.indexOf(u8, cargo, expected_cargo_version) == null) @panic("AgentCore Rust package version mismatch");
    if (std.mem.indexOf(u8, cargo, "links = \"metask_agentcore\"") == null) @panic("AgentCore Rust package links key mismatch");
}

fn applySystemLinkInputs(module: *std.Build.Module, manifest: Manifest) void {
    module.link_libc = manifest.link.requires_c_runtime;
    for (manifest.link.system_libraries) |library|
        module.linkSystemLibrary(library, .{ .use_pkg_config = .no });
    for (manifest.link.system_frameworks) |framework|
        module.linkFramework(framework, .{});
}

fn rustTarget(arch: std.Target.Cpu.Arch, os: std.Target.Os.Tag, abi: std.Target.Abi) []const u8 {
    if (arch == .x86_64 and os == .windows and abi == .msvc) return "x86_64-pc-windows-msvc";
    if (arch == .x86_64 and os == .windows and abi == .gnu) return "x86_64-pc-windows-gnu";
    if (arch == .aarch64 and os == .windows and abi == .msvc) return "aarch64-pc-windows-msvc";
    if (arch == .aarch64 and os == .windows and abi == .gnu) return "aarch64-pc-windows-gnullvm";
    if (arch == .x86_64 and os == .linux and abi == .gnu) return "x86_64-unknown-linux-gnu";
    if (arch == .aarch64 and os == .linux and abi == .gnu) return "aarch64-unknown-linux-gnu";
    if (arch == .x86_64 and os == .macos) return "x86_64-apple-darwin";
    if (arch == .aarch64 and os == .macos) return "aarch64-apple-darwin";
    @panic("unsupported AgentCore target");
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const bundle_root = b.option([]const u8, "bundle-root", "Installed AgentCore bundle root") orelse
        @panic("-Dbundle-root is required");
    const library_file = b.option([]const u8, "library-file", "Target AgentCore static library filename") orelse
        @panic("-Dlibrary-file is required");
    const shared_library_file = b.option([]const u8, "shared-library-file", "Target AgentCore shared library filename") orelse
        @panic("-Dshared-library-file is required");
    const expected_strip = b.option(bool, "expected-strip", "Expected AgentCore strip setting") orelse
        @panic("-Dexpected-strip is required");
    const library_rel_path = b.fmt("lib/{s}", .{library_file});
    const lib_path = b.pathJoin(&.{ bundle_root, "lib", library_file });
    const shared_library_rel_path = b.fmt("lib/{s}", .{shared_library_file});
    const shared_library_path = b.pathJoin(&.{ bundle_root, "lib", shared_library_file });
    const header_path = b.pathJoin(&.{ bundle_root, "include", "metask", "agentcore.h" });
    const zig_build_path = b.pathJoin(&.{ bundle_root, "bindings", "zig", "build.zig" });
    const zig_zon_path = b.pathJoin(&.{ bundle_root, "bindings", "zig", "build.zig.zon" });
    const sdk_path = b.pathJoin(&.{ bundle_root, "bindings", "zig", "src", "root.zig" });
    const protocol_path = b.pathJoin(&.{ bundle_root, "bindings", "zig", "src", "protocol.zig" });
    const types_path = b.pathJoin(&.{ bundle_root, "bindings", "zig", "src", "types.zig" });
    const cargo_path = b.pathJoin(&.{ bundle_root, "bindings", "rust", "Cargo.toml" });
    const cargo_lock_path = b.pathJoin(&.{ bundle_root, "bindings", "rust", "Cargo.lock" });
    const rust_link_config_path = b.pathJoin(&.{ bundle_root, "bindings", "rust", "link.cfg" });
    const rust_build_path = b.pathJoin(&.{ bundle_root, "bindings", "rust", "build.rs" });
    const rust_lib_path = b.pathJoin(&.{ bundle_root, "bindings", "rust", "src", "lib.rs" });
    const rust_raw_path = b.pathJoin(&.{ bundle_root, "bindings", "rust", "src", "raw.rs" });
    const rust_link_probe_path = b.pathJoin(&.{ bundle_root, "bindings", "rust", "examples", "link_probe.rs" });
    const readme_path = b.pathJoin(&.{ bundle_root, "README.md" });
    const manifest_path = b.pathJoin(&.{ bundle_root, "manifest.json" });
    const manifest_bytes = std.Io.Dir.cwd().readFileAlloc(b.graph.io, manifest_path, b.allocator, .limited(1024 * 1024)) catch
        @panic("cannot read AgentCore manifest.json");
    verifyNoLegacyNames(manifest_path, manifest_bytes);
    const manifest = std.json.parseFromSlice(Manifest, b.allocator, manifest_bytes, .{
        .ignore_unknown_fields = true,
        .duplicate_field_behavior = .@"error",
    }) catch
        @panic("invalid AgentCore manifest.json");
    defer manifest.deinit();
    const resolved_target = target.result.zigTriple(b.allocator) catch @panic("OOM");
    const architecture = @tagName(target.result.cpu.arch);
    const os = @tagName(target.result.os.tag);
    const abi = @tagName(target.result.abi);
    const target_id = if (target.result.os.tag == .macos)
        b.fmt("{s}-macos", .{architecture})
    else
        b.fmt("{s}-{s}-{s}", .{ architecture, os, abi });
    const rust_target = rustTarget(target.result.cpu.arch, target.result.os.tag, target.result.abi);
    manifest_contract.validateManifest(manifest.value, .{
        .target_id = target_id,
        .resolved_target = resolved_target,
        .rust_target = rust_target,
        .architecture = architecture,
        .os = os,
        .abi = abi,
        .optimize = @tagName(optimize),
        .strip = expected_strip,
        .zig_version = builtin.zig_version_string,
    }) catch |err| std.debug.panic("invalid AgentCore manifest identity: {s}", .{@errorName(err)});
    const ripgrep_rel: []const u8 = if (target.result.os.tag == .windows) "bin/rg.exe" else "bin/rg";
    const ripgrep_path = b.pathJoin(&.{ bundle_root, "bin", if (target.result.os.tag == .windows) "rg.exe" else "rg" });
    if (!std.mem.eql(u8, shared_library_file, manifest_contract.sharedLibraryFile(os)))
        std.debug.panic("unexpected AgentCore shared library name {s}", .{shared_library_file});
    manifest_contract.validateManifestFiles(manifest.value.files, library_rel_path, shared_library_rel_path, ripgrep_rel) catch |err|
        std.debug.panic("invalid AgentCore manifest file set: {s}", .{@errorName(err)});
    manifest_contract.validateSharedLibrary(manifest.value.shared_library, shared_library_rel_path, os) catch |err|
        std.debug.panic("invalid AgentCore manifest shared library: {s}", .{@errorName(err)});
    manifest_contract.validateRuntimeAssets(manifest.value.runtime_assets, ripgrep_rel) catch |err|
        std.debug.panic("invalid AgentCore manifest runtime assets: {s}", .{@errorName(err)});
    verifySha256(b, lib_path, manifest_contract.fileSha256(manifest.value.files, library_rel_path).?);
    verifySha256(b, shared_library_path, manifest_contract.fileSha256(manifest.value.files, shared_library_rel_path).?);
    verifySha256(b, ripgrep_path, manifest_contract.fileSha256(manifest.value.files, ripgrep_rel).?);
    verifyTextArtifact(
        b,
        b.pathJoin(&.{ bundle_root, "bin", "ripgrep-LICENSE-MIT" }),
        manifest_contract.fileSha256(manifest.value.files, "bin/ripgrep-LICENSE-MIT").?,
    );
    verifyTextArtifact(b, header_path, manifest_contract.fileSha256(manifest.value.files, "include/metask/agentcore.h").?);
    verifyTextArtifact(b, zig_build_path, manifest_contract.fileSha256(manifest.value.files, "bindings/zig/build.zig").?);
    verifyTextArtifact(b, zig_zon_path, manifest_contract.fileSha256(manifest.value.files, "bindings/zig/build.zig.zon").?);
    verifyTextArtifact(b, sdk_path, manifest_contract.fileSha256(manifest.value.files, "bindings/zig/src/root.zig").?);
    verifyTextArtifact(b, b.pathJoin(&.{ bundle_root, "bindings/zig/src/request_gate.zig" }), manifest_contract.fileSha256(manifest.value.files, "bindings/zig/src/request_gate.zig").?);
    verifyTextArtifact(b, protocol_path, manifest_contract.fileSha256(manifest.value.files, "bindings/zig/src/protocol.zig").?);
    verifyTextArtifact(b, types_path, manifest_contract.fileSha256(manifest.value.files, "bindings/zig/src/types.zig").?);
    verifyTextArtifact(b, cargo_path, manifest_contract.fileSha256(manifest.value.files, "bindings/rust/Cargo.toml").?);
    verifyTextArtifact(b, cargo_lock_path, manifest_contract.fileSha256(manifest.value.files, "bindings/rust/Cargo.lock").?);
    verifyTextArtifact(b, rust_link_config_path, manifest_contract.fileSha256(manifest.value.files, "bindings/rust/link.cfg").?);
    verifyTextArtifact(b, rust_build_path, manifest_contract.fileSha256(manifest.value.files, "bindings/rust/build.rs").?);
    verifyTextArtifact(b, rust_lib_path, manifest_contract.fileSha256(manifest.value.files, "bindings/rust/src/lib.rs").?);
    verifyTextArtifact(b, b.pathJoin(&.{ bundle_root, "bindings/rust/src/constraints.rs" }), manifest_contract.fileSha256(manifest.value.files, "bindings/rust/src/constraints.rs").?);
    verifyTextArtifact(b, rust_raw_path, manifest_contract.fileSha256(manifest.value.files, "bindings/rust/src/raw.rs").?);
    verifyTextArtifact(b, rust_link_probe_path, manifest_contract.fileSha256(manifest.value.files, "bindings/rust/examples/link_probe.rs").?);
    verifyTextArtifact(b, readme_path, manifest_contract.fileSha256(manifest.value.files, "README.md").?);
    for (manifest_contract.runnerRuntimeFiles(os)) |relative| {
        verifySha256(b, b.pathJoin(&.{ bundle_root, relative }), manifest_contract.fileSha256(manifest.value.files, relative).?);
    }
    verifyPackageProjection(
        b,
        readme_path,
        zig_zon_path,
        cargo_path,
        manifest.value.version,
        manifest.value.target.zig_target,
        manifest.value.target.rust_target,
    );

    const types = b.createModule(.{ .root_source_file = .{ .cwd_relative = types_path }, .target = target, .optimize = optimize });
    const protocol = b.createModule(.{ .root_source_file = .{ .cwd_relative = protocol_path }, .target = target, .optimize = optimize });
    const sdk = b.createModule(.{ .root_source_file = .{ .cwd_relative = sdk_path }, .target = target, .optimize = optimize });
    sdk.addImport("metask_agentcore_types", types);
    sdk.addImport("metask_agentcore_protocol", protocol);

    const zig_link_probe = b.createModule(.{
        .root_source_file = b.path("link_probe.zig"),
        .target = target,
        .optimize = optimize,
    });
    zig_link_probe.addImport("metask_agentcore", sdk);
    zig_link_probe.addObjectFile(.{ .cwd_relative = lib_path });
    applySystemLinkInputs(zig_link_probe, manifest.value);
    const zig_link_exe = b.addExecutable(.{ .name = "agentcore-artifact-zig-link-probe", .root_module = zig_link_probe });
    _ = zig_link_exe.getEmittedBin();

    const c_link_probe = b.createModule(.{
        .target = target,
        .optimize = optimize,
    });
    c_link_probe.addCSourceFile(.{ .file = b.path("link_probe.c"), .flags = &.{"-std=c11"} });
    c_link_probe.addIncludePath(.{ .cwd_relative = b.pathJoin(&.{ bundle_root, "include" }) });
    c_link_probe.addObjectFile(.{ .cwd_relative = lib_path });
    applySystemLinkInputs(c_link_probe, manifest.value);
    const c_link_exe = b.addExecutable(.{ .name = "agentcore-artifact-c-link-probe", .root_module = c_link_probe });
    _ = c_link_exe.getEmittedBin();

    const cpp_link_probe = b.createModule(.{
        .target = target,
        .optimize = optimize,
    });
    cpp_link_probe.addCSourceFile(.{ .file = b.path("link_probe.cpp"), .flags = &.{"-std=c++17"} });
    cpp_link_probe.addIncludePath(.{ .cwd_relative = b.pathJoin(&.{ bundle_root, "include" }) });
    cpp_link_probe.addObjectFile(.{ .cwd_relative = lib_path });
    applySystemLinkInputs(cpp_link_probe, manifest.value);
    const cpp_link_exe = b.addExecutable(.{ .name = "agentcore-artifact-cpp-link-probe", .root_module = cpp_link_probe });
    const cpp_run = b.addRunArtifact(cpp_link_exe);

    const app = b.createModule(.{
        .root_source_file = b.path("main.zig"),
        .target = target,
        .optimize = optimize,
    });
    app.addImport("metask_agentcore", sdk);
    // The Zig test's loopback mock server (mock_server.zig) uses the repo's
    // packages/base/src/platform sockets for deterministic Windows accept/close behavior.
    // This is runner scaffolding, not an AgentCore bundle input: the
    // source-free link attestation lives in the `link` step's probes, which
    // build from the installed bundle alone.
    app.addImport("platform", b.createModule(.{
        .root_source_file = b.path("../../packages/base/src/platform/platform.zig"),
        .target = target,
        .optimize = optimize,
    }));
    app.addObjectFile(.{ .cwd_relative = lib_path });
    applySystemLinkInputs(app, manifest.value);
    const exe = b.addExecutable(.{ .name = "agentcore-artifact-consumer", .root_module = app });
    const run = b.addRunArtifact(exe);

    const c_app = b.createModule(.{
        .target = target,
        .optimize = optimize,
    });
    c_app.addCSourceFile(.{ .file = b.path("consumer.c"), .flags = &.{"-std=c11"} });
    c_app.addIncludePath(.{ .cwd_relative = b.pathJoin(&.{ bundle_root, "include" }) });
    c_app.addObjectFile(.{ .cwd_relative = lib_path });
    applySystemLinkInputs(c_app, manifest.value);
    // The C test's loopback mock server uses Winsock directly. This is a test
    // dependency, not an AgentCore library link input recorded in the manifest.
    if (target.result.os.tag == .windows)
        c_app.linkSystemLibrary("ws2_32", .{ .use_pkg_config = .no });
    const c_exe = b.addExecutable(.{ .name = "agentcore-artifact-c-consumer", .root_module = c_app });
    const c_run = b.addRunArtifact(c_exe);

    // The same C consumer against the shared library (#182): no AgentCore
    // link input at all; the API comes from dlopen/LoadLibrary of the pinned
    // file, the way a ctypes or FFI Host obtains it.
    const c_dynamic_app = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    c_dynamic_app.addCSourceFile(.{
        .file = b.path("consumer.c"),
        .flags = &.{ "-std=c11", "-DMETASK_AGENTCORE_CONSUMER_DYNAMIC=1" },
    });
    c_dynamic_app.addIncludePath(.{ .cwd_relative = b.pathJoin(&.{ bundle_root, "include" }) });
    if (target.result.os.tag == .windows)
        c_dynamic_app.linkSystemLibrary("ws2_32", .{ .use_pkg_config = .no });
    if (target.result.os.tag == .linux)
        c_dynamic_app.linkSystemLibrary("dl", .{ .use_pkg_config = .no });
    const c_dynamic_exe = b.addExecutable(.{ .name = "agentcore-artifact-c-dynamic-consumer", .root_module = c_dynamic_app });
    const c_dynamic_run = b.addRunArtifact(c_dynamic_exe);
    c_dynamic_run.addArg(shared_library_path);

    const link_step = b.step("link", "Link source-free Zig, C and C++ consumers");
    link_step.dependOn(&zig_link_exe.step);
    link_step.dependOn(&c_link_exe.step);
    link_step.dependOn(&cpp_link_exe.step);
    link_step.dependOn(&c_dynamic_exe.step);

    const test_step = b.step("test", "Run consumers against the installed AgentCore bundle");
    test_step.dependOn(&run.step);
    test_step.dependOn(&c_run.step);
    test_step.dependOn(&c_dynamic_run.step);
    test_step.dependOn(&cpp_run.step);
}
