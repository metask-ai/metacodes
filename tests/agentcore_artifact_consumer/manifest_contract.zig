const std = @import("std");

pub const FileEntry = struct {
    path: []const u8,
    sha256: []const u8,
};

pub const RuntimeAsset = struct {
    name: []const u8,
    version: []const u8,
    revision: []const u8,
    path: []const u8,
    upstream: []const u8,
    license: []const u8,
    role: []const u8,
};

pub const SharedLibrary = struct {
    path: []const u8,
    entry_point: []const u8,
    install_name: ?[]const u8,
    needed: []const []const u8,
};

pub const LinkInputs = struct {
    requires_c_runtime: bool,
    system_libraries: []const []const u8,
    system_frameworks: []const []const u8,
};

pub const Manifest = struct {
    schema_version: u32,
    vendor: []const u8,
    name: []const u8,
    version: []const u8,
    source: struct {
        commit: []const u8,
        dirty: bool,
    },
    toolchain: struct { zig_version: []const u8 },
    target: struct {
        id: []const u8,
        architecture: []const u8,
        os: []const u8,
        abi: []const u8,
        zig_target: []const u8,
        rust_target: []const u8,
    },
    build: struct {
        optimize: []const u8,
        strip: bool,
    },
    link: LinkInputs,
    contract: struct {
        binary_abi_status: []const u8,
        binary_abi_version: u32,
        binary_abi_revision: u32,
        binary_abi_table_size: u32,
    },
    shared_library: SharedLibrary,
    runtime_assets: []const RuntimeAsset,
    files: []const FileEntry,
};

pub const Expected = struct {
    target_id: []const u8,
    resolved_target: []const u8,
    rust_target: []const u8,
    architecture: []const u8,
    os: []const u8,
    abi: []const u8,
    optimize: []const u8,
    strip: bool,
    zig_version: []const u8,
};

pub const Error = error{
    InvalidSchema,
    InvalidVendor,
    InvalidName,
    InvalidCommit,
    InvalidVersion,
    ZigVersionMismatch,
    TargetMismatch,
    RustTargetMismatch,
    ArchitectureMismatch,
    OsMismatch,
    TargetAbiMismatch,
    OptimizeMismatch,
    StripMismatch,
    AbiMismatch,
    AbiStatusMismatch,
    LinkInputsMismatch,
    InvalidSha256,
    UnexpectedFile,
    DuplicateFile,
    MissingFile,
    InvalidRuntimeAssets,
    InvalidSharedLibrary,
};

pub const fixed_artifact_files = [_][]const u8{
    "bin/ripgrep-LICENSE-MIT",
    "licenses/quickjs-LICENSE",
    "include/metask/agentcore.h",
    "bindings/zig/build.zig",
    "bindings/zig/build.zig.zon",
    "bindings/zig/src/root.zig",
    "bindings/zig/src/request_gate.zig",
    "bindings/zig/src/protocol.zig",
    "bindings/zig/src/types.zig",
    "bindings/rust/Cargo.toml",
    "bindings/rust/Cargo.lock",
    "bindings/rust/link.cfg",
    "bindings/rust/build.rs",
    "bindings/rust/src/lib.rs",
    "bindings/rust/src/constraints.rs",
    "bindings/rust/src/raw.rs",
    "bindings/rust/examples/link_probe.rs",
    "bindings/rust/tests/background_host.rs",
    "README.md",
};

pub const default_system_link_inputs = [_][]const u8{};
pub const windows_system_link_inputs = [_][]const u8{ "advapi32", "crypt32", "ws2_32" };

pub fn expectedLinkInputs(os: []const u8) LinkInputs {
    return .{
        .requires_c_runtime = true,
        .system_libraries = if (std.mem.eql(u8, os, "windows")) &windows_system_link_inputs else &default_system_link_inputs,
        .system_frameworks = &.{},
    };
}

pub fn validateManifest(manifest: Manifest, expected: Expected) Error!void {
    if (manifest.schema_version != 1) return error.InvalidSchema;
    if (!std.mem.eql(u8, manifest.vendor, "metask")) return error.InvalidVendor;
    if (!std.mem.eql(u8, manifest.name, "agentcore")) return error.InvalidName;
    if (manifest.source.commit.len != 40 or !isLowerHex(manifest.source.commit)) return error.InvalidCommit;
    try validateVersion(manifest);
    if (!std.mem.eql(u8, manifest.toolchain.zig_version, expected.zig_version)) return error.ZigVersionMismatch;
    if (!std.mem.eql(u8, manifest.target.id, expected.target_id)) return error.TargetMismatch;
    if (!std.mem.eql(u8, manifest.target.zig_target, expected.resolved_target)) return error.TargetMismatch;
    if (!std.mem.eql(u8, manifest.target.rust_target, expected.rust_target)) return error.RustTargetMismatch;
    if (!std.mem.eql(u8, manifest.target.architecture, expected.architecture)) return error.ArchitectureMismatch;
    if (!std.mem.eql(u8, manifest.target.os, expected.os)) return error.OsMismatch;
    if (!std.mem.eql(u8, manifest.target.abi, expected.abi)) return error.TargetAbiMismatch;
    if (!std.mem.eql(u8, manifest.build.optimize, expected.optimize)) return error.OptimizeMismatch;
    if (manifest.build.strip != expected.strip) return error.StripMismatch;
    if (manifest.contract.binary_abi_version != 1 or
        manifest.contract.binary_abi_revision != 36 or
        manifest.contract.binary_abi_table_size != 144)
        return error.AbiMismatch;
    if (!std.mem.eql(u8, manifest.contract.binary_abi_status, "experimental")) return error.AbiStatusMismatch;
    const expected_link_inputs = expectedLinkInputs(expected.os);
    if (manifest.link.requires_c_runtime != expected_link_inputs.requires_c_runtime or
        !equalStrings(manifest.link.system_libraries, expected_link_inputs.system_libraries) or
        !equalStrings(manifest.link.system_frameworks, expected_link_inputs.system_frameworks))
        return error.LinkInputsMismatch;
}

fn equalStrings(actual: []const []const u8, expected: []const []const u8) bool {
    if (actual.len != expected.len) return false;
    for (actual, expected) |left, right| {
        if (!std.mem.eql(u8, left, right)) return false;
    }
    return true;
}

fn validateVersion(manifest: Manifest) Error!void {
    _ = std.SemanticVersion.parse(manifest.version) catch return error.InvalidVersion;
}

fn isLowerHex(bytes: []const u8) bool {
    for (bytes) |byte| if (!std.ascii.isDigit(byte) and !(byte >= 'a' and byte <= 'f')) return false;
    return true;
}

pub fn validateManifestFiles(
    files: []const FileEntry,
    library_path: []const u8,
    shared_library_path: []const u8,
    ripgrep_path: []const u8,
) Error!void {
    const os = libraryOs(shared_library_path);
    const runner_files = runnerRuntimeFiles(os);
    const lean_files = leanKernelFiles(os);
    const base_count = 3 + fixed_artifact_files.len + sandboxHelperFiles(os).len + runner_files.len;
    const max_count = comptime 3 + fixed_artifact_files.len + sandboxHelperFiles("linux").len + runnerRuntimeFiles("windows").len + lean_kernel_file_count;
    var seen = [_]bool{false} ** max_count;
    for (files) |file| {
        const index = artifactFileIndex(file.path, library_path, shared_library_path, ripgrep_path) orelse
            return error.UnexpectedFile;
        if (seen[index]) return error.DuplicateFile;
        if (file.sha256.len != 64 or !isLowerHex(file.sha256)) return error.InvalidSha256;
        seen[index] = true;
    }
    for (seen[0..base_count]) |present| if (!present) return error.MissingFile;
    var lean_present_count: usize = 0;
    for (seen[base_count .. base_count + lean_files.len]) |present| {
        if (present) lean_present_count += 1;
    }
    if (lean_present_count != 0 and lean_present_count != lean_files.len) return error.MissingFile;
}

pub const lean_runtime_license_files = [_][]const u8{
    "licenses/lean4-LICENSE",
    "licenses/gmp-COPYINGv2",
    "licenses/gmp-COPYINGv3",
    "licenses/gmp-COPYING.LESSERv3",
    "licenses/libuv-LICENSE",
    "licenses/libuv-LICENSE-extra",
};

pub const lean_kernel_file_count = 5 + lean_runtime_license_files.len;

pub fn leanKernelFiles(os: []const u8) []const []const u8 {
    if (std.mem.eql(u8, os, "windows")) return &([_][]const u8{
        "libexec/metacodes/metacodes-formal-kernel.exe",
        "libexec/metacodes/metacodes-formal-kernel.exe.provenance.json",
        "libexec/metacodes/metacodes-formal-kernel.exe.build-receipt.json",
        "libexec/metacodes/metacodes-project-kernel.exe",
        "libexec/metacodes/metacodes-project-kernel.exe.provenance.json",
    } ++ lean_runtime_license_files);
    return &([_][]const u8{
        "libexec/metacodes/metacodes-formal-kernel",
        "libexec/metacodes/metacodes-formal-kernel.provenance.json",
        "libexec/metacodes/metacodes-formal-kernel.build-receipt.json",
        "libexec/metacodes/metacodes-project-kernel",
        "libexec/metacodes/metacodes-project-kernel.provenance.json",
    } ++ lean_runtime_license_files);
}

pub fn hasLeanKernelFiles(files: []const FileEntry, os: []const u8) bool {
    return fileSha256(files, leanKernelFiles(os)[0]) != null;
}

pub fn sandboxHelperFiles(os: []const u8) []const []const u8 {
    if (std.mem.eql(u8, os, "linux") or std.mem.eql(u8, os, "macos")) return &.{"bin/metacodes-fs-helper"};
    return &.{};
}

pub fn runnerRuntimeFiles(os: []const u8) []const []const u8 {
    const shared = [_][]const u8{
        "vendor/tinykg/tinykg.provenance.json",
        "vendor/tinykg/tinykgd.provenance.json",
        "licenses/tinykg-LICENSE",
    };
    if (std.mem.eql(u8, os, "windows")) return &(shared ++ [_][]const u8{
        "bin/metacodes-runner.exe",
        "vendor/tinykg/tinykg.exe",
        "vendor/tinykg/tinykgd.exe",
        "bin/busybox.exe",
        "licenses/busybox-LICENSE",
    });
    if (std.mem.eql(u8, os, "linux")) return &(shared ++ [_][]const u8{
        "bin/metacodes-runner",
        "vendor/tinykg/tinykg",
        "vendor/tinykg/tinykgd",
        "bin/busybox",
        "licenses/busybox-LICENSE",
    });
    return &(shared ++ [_][]const u8{
        "bin/metacodes-runner",
        "vendor/tinykg/tinykg",
        "vendor/tinykg/tinykgd",
    });
}

fn libraryOs(shared_library_path: []const u8) []const u8 {
    if (std.mem.endsWith(u8, shared_library_path, ".dll")) return "windows";
    if (std.mem.endsWith(u8, shared_library_path, ".so")) return "linux";
    return "macos";
}

/// The bundle must declare exactly one ripgrep runtime asset covering the
/// staged `bin/rg[.exe]` file: the bundled workspace search executable ships with
/// the bundle instead of being an ambient environment assumption.
pub fn validateRuntimeAssets(assets: []const RuntimeAsset, ripgrep_path: []const u8) Error!void {
    if (assets.len != 1) return error.InvalidRuntimeAssets;
    const asset = assets[0];
    if (!std.mem.eql(u8, asset.name, "ripgrep") or
        !std.mem.eql(u8, asset.path, ripgrep_path) or
        asset.version.len == 0 or asset.revision.len == 0 or
        asset.upstream.len == 0 or asset.license.len == 0 or asset.role.len == 0)
        return error.InvalidRuntimeAssets;
}

/// The shared library file name each OS uses (#182).
pub fn sharedLibraryFile(os: []const u8) []const u8 {
    if (std.mem.eql(u8, os, "windows")) return "metask_agentcore.dll";
    if (std.mem.eql(u8, os, "macos")) return "libmetask_agentcore.dylib";
    return "libmetask_agentcore.so";
}

/// The shared library record names the pinned file, the single ABI export,
/// the library's own load name (Mach-O install name, ELF soname, none on
/// Windows) and a non-empty, duplicate-free list of needed system libraries.
pub fn validateSharedLibrary(shared: SharedLibrary, shared_library_path: []const u8, os: []const u8) Error!void {
    if (!std.mem.eql(u8, shared.path, shared_library_path) or
        !std.mem.eql(u8, shared.entry_point, "metask_agentcore_get_api"))
        return error.InvalidSharedLibrary;
    const expected_name: ?[]const u8 = if (std.mem.eql(u8, os, "windows"))
        null
    else if (std.mem.eql(u8, os, "macos"))
        "@rpath/libmetask_agentcore.dylib"
    else
        "libmetask_agentcore.so";
    if (expected_name) |name| {
        const actual = shared.install_name orelse return error.InvalidSharedLibrary;
        if (!std.mem.eql(u8, actual, name)) return error.InvalidSharedLibrary;
    } else if (shared.install_name != null) return error.InvalidSharedLibrary;
    if (shared.needed.len == 0) return error.InvalidSharedLibrary;
    for (shared.needed, 0..) |name, index| {
        if (name.len == 0) return error.InvalidSharedLibrary;
        for (shared.needed[0..index]) |earlier|
            if (std.mem.eql(u8, earlier, name)) return error.InvalidSharedLibrary;
    }
}

pub fn fileSha256(files: []const FileEntry, path: []const u8) ?[]const u8 {
    for (files) |file| {
        if (std.mem.eql(u8, file.path, path)) return file.sha256;
    }
    return null;
}

fn artifactFileIndex(
    path: []const u8,
    library_path: []const u8,
    shared_library_path: []const u8,
    ripgrep_path: []const u8,
) ?usize {
    if (std.mem.eql(u8, path, library_path)) return 0;
    if (std.mem.eql(u8, path, shared_library_path)) return 1;
    if (std.mem.eql(u8, path, ripgrep_path)) return 2;
    if (findFixed(&fixed_artifact_files, path)) |index| return index + 3;
    const os = libraryOs(shared_library_path);
    var offset: usize = 3 + fixed_artifact_files.len;
    for ([_][]const []const u8{ sandboxHelperFiles(os), runnerRuntimeFiles(os), leanKernelFiles(os) }) |group| {
        for (group, 0..) |candidate, index| {
            if (std.mem.eql(u8, candidate, path)) return offset + index;
        }
        offset += group.len;
    }
    return null;
}

fn findFixed(comptime expected: []const []const u8, actual: []const u8) ?usize {
    inline for (expected, 0..) |candidate, index| {
        if (std.mem.eql(u8, candidate, actual)) return index;
    }
    return null;
}

const hash = "0000000000000000000000000000000000000000000000000000000000000000";
const macos_library_path = "lib/libmetask_agentcore.a";
const macos_shared_path = "lib/libmetask_agentcore.dylib";
const posix_ripgrep_path = "bin/rg";
const windows_ripgrep_path = "bin/rg.exe";
const valid_files = makeValidFiles("macos");
const valid_runtime_assets = [_]RuntimeAsset{.{
    .name = "ripgrep",
    .version = "15.2.0",
    .revision = "e89fff89ac",
    .path = posix_ripgrep_path,
    .upstream = "https://github.com/BurntSushi/ripgrep",
    .license = "MIT OR Unlicense",
    .role = "bundled workspace search executable",
}};

fn makeValidFiles(comptime os: []const u8) [fixed_artifact_files.len + 3 + sandboxHelperFiles(os).len + runnerRuntimeFiles(os).len]FileEntry {
    var files: [fixed_artifact_files.len + 3 + sandboxHelperFiles(os).len + runnerRuntimeFiles(os).len]FileEntry = undefined;
    files[0] = .{ .path = macos_library_path, .sha256 = hash };
    files[1] = .{ .path = macos_shared_path, .sha256 = hash };
    files[2] = .{ .path = posix_ripgrep_path, .sha256 = hash };
    var next: usize = 3;
    for ([_][]const []const u8{ &fixed_artifact_files, sandboxHelperFiles(os), runnerRuntimeFiles(os) }) |group| {
        for (group) |path| {
            files[next] = .{ .path = path, .sha256 = hash };
            next += 1;
        }
    }
    return files;
}

const valid_shared_library = SharedLibrary{
    .path = macos_shared_path,
    .entry_point = "metask_agentcore_get_api",
    .install_name = "@rpath/libmetask_agentcore.dylib",
    .needed = &.{"/usr/lib/libSystem.B.dylib"},
};

fn validManifest() Manifest {
    return .{
        .schema_version = 1,
        .vendor = "metask",
        .name = "agentcore",
        .version = "0.1.0-dev+0123456789ab",
        .source = .{
            .commit = "0123456789abcdef0123456789abcdef01234567",
            .dirty = false,
        },
        .toolchain = .{ .zig_version = "0.16.0" },
        .target = .{
            .id = "aarch64-macos",
            .architecture = "aarch64",
            .os = "macos",
            .abi = "none",
            .zig_target = "aarch64-macos.13.0...15.6-none",
            .rust_target = "aarch64-apple-darwin",
        },
        .build = .{
            .optimize = "ReleaseSafe",
            .strip = true,
        },
        .link = .{
            .requires_c_runtime = true,
            .system_libraries = &default_system_link_inputs,
            .system_frameworks = &default_system_link_inputs,
        },
        .contract = .{
            .binary_abi_status = "experimental",
            .binary_abi_version = 1,
            .binary_abi_revision = 36,
            .binary_abi_table_size = 144,
        },
        .shared_library = valid_shared_library,
        .runtime_assets = &valid_runtime_assets,
        .files = &valid_files,
    };
}

const valid_expected = Expected{
    .target_id = "aarch64-macos",
    .resolved_target = "aarch64-macos.13.0...15.6-none",
    .rust_target = "aarch64-apple-darwin",
    .architecture = "aarch64",
    .os = "macos",
    .abi = "none",
    .optimize = "ReleaseSafe",
    .strip = true,
    .zig_version = "0.16.0",
};

test "manifest identity accepts semantic versions and records dirty state independently" {
    try validateManifest(validManifest(), valid_expected);
    var dirty = validManifest();
    dirty.source.dirty = true;
    dirty.version = "0.1.0-dev+0123456789ab.dirty";
    try validateManifest(dirty, valid_expected);

    var stable = validManifest();
    stable.version = "0.1.0";
    try validateManifest(stable, valid_expected);

    var invalid = validManifest();
    invalid.version = "not-semver";
    try std.testing.expectError(error.InvalidVersion, validateManifest(invalid, valid_expected));
}

test "manifest accepts target-neutral Linux build metadata" {
    var manifest = validManifest();
    manifest.target.id = "x86_64-linux-gnu";
    manifest.target.zig_target = "x86_64-linux.6.5...6.5-gnu.2.36";
    manifest.target.rust_target = "x86_64-unknown-linux-gnu";
    manifest.target.architecture = "x86_64";
    manifest.target.os = "linux";
    manifest.target.abi = "gnu";
    var expected = valid_expected;
    expected.target_id = manifest.target.id;
    expected.resolved_target = manifest.target.zig_target;
    expected.rust_target = manifest.target.rust_target;
    expected.architecture = manifest.target.architecture;
    expected.os = manifest.target.os;
    expected.abi = manifest.target.abi;
    try validateManifest(manifest, expected);
}

test "manifest requires target-specific system link inputs" {
    var windows = validManifest();
    windows.target.id = "x86_64-windows-gnu";
    windows.target.zig_target = "x86_64-windows.win10...win11_dt-gnu";
    windows.target.rust_target = "x86_64-pc-windows-gnu";
    windows.target.architecture = "x86_64";
    windows.target.os = "windows";
    windows.target.abi = "gnu";
    windows.link.system_libraries = &.{ "advapi32", "crypt32", "ws2_32" };
    var expected = valid_expected;
    expected.target_id = windows.target.id;
    expected.resolved_target = windows.target.zig_target;
    expected.rust_target = windows.target.rust_target;
    expected.architecture = windows.target.architecture;
    expected.os = windows.target.os;
    expected.abi = windows.target.abi;
    try validateManifest(windows, expected);

    windows.link.requires_c_runtime = false;
    try std.testing.expectError(error.LinkInputsMismatch, validateManifest(windows, expected));
    windows.link.requires_c_runtime = true;
    windows.link.system_frameworks = &.{"Security"};
    try std.testing.expectError(error.LinkInputsMismatch, validateManifest(windows, expected));
    windows.link.system_frameworks = &.{};
    windows.link.system_libraries = &default_system_link_inputs;
    try std.testing.expectError(error.LinkInputsMismatch, validateManifest(windows, expected));
    const extra = [_][]const u8{ "advapi32", "crypt32", "ws2_32", "user32" };
    windows.link.system_libraries = &extra;
    try std.testing.expectError(error.LinkInputsMismatch, validateManifest(windows, expected));
}

test "manifest accepts Windows ARM64 target identities" {
    const cases = [_]struct {
        abi: []const u8,
        target_id: []const u8,
        zig_target: []const u8,
        rust_target: []const u8,
    }{
        .{
            .abi = "msvc",
            .target_id = "aarch64-windows-msvc",
            .zig_target = "aarch64-windows.win10...win11_dt-msvc",
            .rust_target = "aarch64-pc-windows-msvc",
        },
        .{
            .abi = "gnu",
            .target_id = "aarch64-windows-gnu",
            .zig_target = "aarch64-windows.win10...win11_dt-gnu",
            .rust_target = "aarch64-pc-windows-gnullvm",
        },
    };

    for (cases) |case| {
        var manifest = validManifest();
        manifest.target.id = case.target_id;
        manifest.target.zig_target = case.zig_target;
        manifest.target.rust_target = case.rust_target;
        manifest.target.architecture = "aarch64";
        manifest.target.os = "windows";
        manifest.target.abi = case.abi;
        manifest.link.system_libraries = &windows_system_link_inputs;

        var expected = valid_expected;
        expected.target_id = case.target_id;
        expected.resolved_target = case.zig_target;
        expected.rust_target = case.rust_target;
        expected.architecture = "aarch64";
        expected.os = "windows";
        expected.abi = case.abi;
        try validateManifest(manifest, expected);
    }
}

test "manifest contract rejects toolchain target optimize and ABI drift" {
    var manifest = validManifest();
    manifest.vendor = "other";
    try std.testing.expectError(error.InvalidVendor, validateManifest(manifest, valid_expected));
    manifest = validManifest();
    manifest.toolchain.zig_version = "0.17.0";
    try std.testing.expectError(error.ZigVersionMismatch, validateManifest(manifest, valid_expected));
    manifest = validManifest();
    manifest.target.zig_target = "x86_64-macos.13.0...15.6-none";
    try std.testing.expectError(error.TargetMismatch, validateManifest(manifest, valid_expected));
    manifest = validManifest();
    manifest.target.rust_target = "x86_64-apple-darwin";
    try std.testing.expectError(error.RustTargetMismatch, validateManifest(manifest, valid_expected));
    manifest = validManifest();
    manifest.target.architecture = "x86_64";
    try std.testing.expectError(error.ArchitectureMismatch, validateManifest(manifest, valid_expected));
    manifest = validManifest();
    manifest.target.os = "linux";
    try std.testing.expectError(error.OsMismatch, validateManifest(manifest, valid_expected));
    manifest = validManifest();
    manifest.target.abi = "gnu";
    try std.testing.expectError(error.TargetAbiMismatch, validateManifest(manifest, valid_expected));
    manifest = validManifest();
    manifest.build.optimize = "Debug";
    try std.testing.expectError(error.OptimizeMismatch, validateManifest(manifest, valid_expected));
    manifest = validManifest();
    manifest.build.strip = false;
    try std.testing.expectError(error.StripMismatch, validateManifest(manifest, valid_expected));
    manifest = validManifest();
    manifest.contract.binary_abi_version = 2;
    try std.testing.expectError(error.AbiMismatch, validateManifest(manifest, valid_expected));
    manifest = validManifest();
    manifest.contract.binary_abi_revision = 6;
    try std.testing.expectError(error.AbiMismatch, validateManifest(manifest, valid_expected));
    manifest = validManifest();
    manifest.contract.binary_abi_table_size = 168;
    try std.testing.expectError(error.AbiMismatch, validateManifest(manifest, valid_expected));
    manifest = validManifest();
    manifest.contract.binary_abi_status = "stable";
    try std.testing.expectError(error.AbiStatusMismatch, validateManifest(manifest, valid_expected));
}

test "runner and every required runtime payload must be pinned on each platform" {
    inline for (.{ "macos", "linux", "windows" }) |os| {
        var files = makeValidFiles(os);
        const windows = std.mem.eql(u8, os, "windows");
        files[1].path = if (windows) "lib/metask_agentcore.dll" else if (std.mem.eql(u8, os, "linux")) "lib/libmetask_agentcore.so" else macos_shared_path;
        files[2].path = if (windows) windows_ripgrep_path else posix_ripgrep_path;
        try validateManifestFiles(&files, files[0].path, files[1].path, files[2].path);
        for (runnerRuntimeFiles(os)) |required| {
            var missing: [files.len - 1]FileEntry = undefined;
            var index: usize = 0;
            for (files) |file| {
                if (std.mem.eql(u8, file.path, required)) continue;
                missing[index] = file;
                index += 1;
            }
            try std.testing.expectError(error.MissingFile, validateManifestFiles(&missing, files[0].path, files[1].path, files[2].path));
        }
    }
}

test "the sandbox helper is pinned on Linux and macOS and absent from a Windows bundle" {
    inline for (.{ "macos", "linux" }) |os| {
        var files = makeValidFiles(os);
        files[1].path = if (std.mem.eql(u8, os, "linux")) "lib/libmetask_agentcore.so" else macos_shared_path;
        try validateManifestFiles(&files, files[0].path, files[1].path, files[2].path);
        var missing: [files.len - 1]FileEntry = undefined;
        var index: usize = 0;
        for (files) |file| {
            if (std.mem.eql(u8, file.path, "bin/metacodes-fs-helper")) continue;
            missing[index] = file;
            index += 1;
        }
        try std.testing.expectEqual(missing.len, index);
        try std.testing.expectError(error.MissingFile, validateManifestFiles(&missing, files[0].path, files[1].path, files[2].path));
    }
    var windows_files = makeValidFiles("windows");
    windows_files[0].path = "lib/metask_agentcore.lib";
    windows_files[1].path = "lib/metask_agentcore.dll";
    windows_files[2].path = windows_ripgrep_path;
    for (windows_files) |file| try std.testing.expect(std.mem.indexOf(u8, file.path, "fs-helper") == null);
    try validateManifestFiles(&windows_files, windows_files[0].path, windows_files[1].path, windows_ripgrep_path);
    for ([_][]const u8{ "bin/metacodes-fs-helper.exe", "bin/metacodes-fs-helper" }) |helper| {
        var with_helper: [windows_files.len + 1]FileEntry = undefined;
        @memcpy(with_helper[0..windows_files.len], &windows_files);
        with_helper[windows_files.len] = .{ .path = helper, .sha256 = hash };
        try std.testing.expectError(error.UnexpectedFile, validateManifestFiles(&with_helper, windows_files[0].path, windows_files[1].path, windows_ripgrep_path));
    }
}

test "lean governance kernels and runtime licenses are all-or-nothing per platform" {
    inline for (.{ "macos", "linux", "windows" }) |os| {
        const base = makeValidFiles(os);
        const lean = leanKernelFiles(os);
        var files: [base.len + lean_kernel_file_count]FileEntry = undefined;
        @memcpy(files[0..base.len], &base);
        const windows = std.mem.eql(u8, os, "windows");
        files[1].path = if (windows) "lib/metask_agentcore.dll" else if (std.mem.eql(u8, os, "linux")) "lib/libmetask_agentcore.so" else macos_shared_path;
        files[2].path = if (windows) windows_ripgrep_path else posix_ripgrep_path;
        for (lean, 0..) |path, index| files[base.len + index] = .{ .path = path, .sha256 = hash };
        try validateManifestFiles(&files, files[0].path, files[1].path, files[2].path);
        try std.testing.expect(hasLeanKernelFiles(&files, os));
        try std.testing.expect(!hasLeanKernelFiles(files[0..base.len], os));
        for (lean) |required| {
            var missing: [files.len - 1]FileEntry = undefined;
            var index: usize = 0;
            for (files) |file| {
                if (std.mem.eql(u8, file.path, required)) continue;
                missing[index] = file;
                index += 1;
            }
            try std.testing.expectError(error.MissingFile, validateManifestFiles(&missing, files[0].path, files[1].path, files[2].path));
        }
    }
}

test "manifest file set validates dynamic library name hashes and exact entries" {
    try validateManifestFiles(&valid_files, macos_library_path, macos_shared_path, posix_ripgrep_path);
    var windows_files = makeValidFiles("windows");
    windows_files[0].path = "lib/metask_agentcore.lib";
    windows_files[1].path = "lib/metask_agentcore.dll";
    windows_files[2].path = windows_ripgrep_path;
    try validateManifestFiles(&windows_files, windows_files[0].path, windows_files[1].path, windows_ripgrep_path);
    try std.testing.expectEqualStrings(hash, fileSha256(&valid_files, macos_library_path).?);
    try std.testing.expect(fileSha256(&valid_files, "lib/missing.lib") == null);
    try std.testing.expectError(error.MissingFile, validateManifestFiles(valid_files[0 .. valid_files.len - 1], macos_library_path, macos_shared_path, posix_ripgrep_path));
    const extra = valid_files ++ [_]FileEntry{.{ .path = "bindings/zig/src/unlisted.zig", .sha256 = hash }};
    try std.testing.expectError(error.UnexpectedFile, validateManifestFiles(&extra, macos_library_path, macos_shared_path, posix_ripgrep_path));
    var duplicate = valid_files;
    duplicate[4] = duplicate[0];
    try std.testing.expectError(error.DuplicateFile, validateManifestFiles(&duplicate, macos_library_path, macos_shared_path, posix_ripgrep_path));
    var invalid_hash = valid_files;
    invalid_hash[0].sha256 = "ABCDEF";
    try std.testing.expectError(error.InvalidSha256, validateManifestFiles(&invalid_hash, macos_library_path, macos_shared_path, posix_ripgrep_path));
    // 缺 rg 条目 = MissingFile:运行期资产是 files allowlist 的强制成员,
    // 不能退化回"环境里碰巧有 rg"的旧状态。
    var missing_rg: [valid_files.len - 1]FileEntry = undefined;
    missing_rg[0] = valid_files[0];
    missing_rg[1] = valid_files[1];
    for (valid_files[3..], 0..) |entry, index| missing_rg[index + 2] = entry;
    try std.testing.expectError(error.MissingFile, validateManifestFiles(&missing_rg, macos_library_path, macos_shared_path, posix_ripgrep_path));
}

test "every fixed bundle file is a mandatory pinned bundle input" {
    for (fixed_artifact_files) |required| {
        const index = for (valid_files, 0..) |entry, i| {
            if (std.mem.eql(u8, entry.path, required)) break i;
        } else return error.FixedFileNotPinned;
        var missing: [valid_files.len - 1]FileEntry = undefined;
        @memcpy(missing[0..index], valid_files[0..index]);
        @memcpy(missing[index..], valid_files[index + 1 ..]);
        try std.testing.expectError(error.MissingFile, validateManifestFiles(&missing, macos_library_path, macos_shared_path, posix_ripgrep_path));
        var invalid = valid_files;
        invalid[index].sha256 = "invalid";
        try std.testing.expectError(error.InvalidSha256, validateManifestFiles(&invalid, macos_library_path, macos_shared_path, posix_ripgrep_path));
    }
}

test "runtime assets must pin exactly the staged ripgrep executable" {
    try validateRuntimeAssets(&valid_runtime_assets, posix_ripgrep_path);
    try std.testing.expectError(error.InvalidRuntimeAssets, validateRuntimeAssets(&.{}, posix_ripgrep_path));
    try std.testing.expectError(
        error.InvalidRuntimeAssets,
        validateRuntimeAssets(&valid_runtime_assets, windows_ripgrep_path),
    );
    var renamed = valid_runtime_assets;
    renamed[0].name = "other";
    try std.testing.expectError(error.InvalidRuntimeAssets, validateRuntimeAssets(&renamed, posix_ripgrep_path));
    var empty_version = valid_runtime_assets;
    empty_version[0].version = "";
    try std.testing.expectError(error.InvalidRuntimeAssets, validateRuntimeAssets(&empty_version, posix_ripgrep_path));
}

test "manifest file set requires the shared library beside the static one" {
    var missing_shared: [valid_files.len - 1]FileEntry = undefined;
    missing_shared[0] = valid_files[0];
    for (valid_files[2..], 0..) |entry, index| missing_shared[index + 1] = entry;
    try std.testing.expectError(
        error.MissingFile,
        validateManifestFiles(&missing_shared, macos_library_path, macos_shared_path, posix_ripgrep_path),
    );
    // A shared library under another name is not the pinned file.
    var renamed = valid_files;
    renamed[1].path = "lib/libmetask_agentcore.1.dylib";
    try std.testing.expectError(
        error.UnexpectedFile,
        validateManifestFiles(&renamed, macos_library_path, macos_shared_path, posix_ripgrep_path),
    );
}

test "shared library record names the file, the entry point and the load name" {
    try validateSharedLibrary(valid_shared_library, macos_shared_path, "macos");
    try std.testing.expectEqualStrings("libmetask_agentcore.dylib", sharedLibraryFile("macos"));
    try std.testing.expectEqualStrings("metask_agentcore.dll", sharedLibraryFile("windows"));
    try std.testing.expectEqualStrings("libmetask_agentcore.so", sharedLibraryFile("linux"));

    const linux = SharedLibrary{
        .path = "lib/libmetask_agentcore.so",
        .entry_point = "metask_agentcore_get_api",
        .install_name = "libmetask_agentcore.so",
        .needed = &.{ "libc.so.6", "libm.so.6" },
    };
    try validateSharedLibrary(linux, "lib/libmetask_agentcore.so", "linux");
    const windows = SharedLibrary{
        .path = "lib/metask_agentcore.dll",
        .entry_point = "metask_agentcore_get_api",
        .install_name = null,
        .needed = &.{ "KERNEL32.dll", "ADVAPI32.dll" },
    };
    try validateSharedLibrary(windows, "lib/metask_agentcore.dll", "windows");

    var wrong = valid_shared_library;
    wrong.path = "lib/other.dylib";
    try std.testing.expectError(error.InvalidSharedLibrary, validateSharedLibrary(wrong, macos_shared_path, "macos"));
    wrong = valid_shared_library;
    wrong.entry_point = "metacodes_agentcore_get_api";
    try std.testing.expectError(error.InvalidSharedLibrary, validateSharedLibrary(wrong, macos_shared_path, "macos"));
    wrong = valid_shared_library;
    wrong.install_name = "/usr/local/lib/libmetask_agentcore.dylib";
    try std.testing.expectError(error.InvalidSharedLibrary, validateSharedLibrary(wrong, macos_shared_path, "macos"));
    wrong = valid_shared_library;
    wrong.install_name = null;
    try std.testing.expectError(error.InvalidSharedLibrary, validateSharedLibrary(wrong, macos_shared_path, "macos"));
    var named_dll = windows;
    named_dll.install_name = "metask_agentcore.dll";
    try std.testing.expectError(error.InvalidSharedLibrary, validateSharedLibrary(named_dll, windows.path, "windows"));
    wrong = valid_shared_library;
    wrong.needed = &.{};
    try std.testing.expectError(error.InvalidSharedLibrary, validateSharedLibrary(wrong, macos_shared_path, "macos"));
    wrong.needed = &.{ "/usr/lib/libSystem.B.dylib", "/usr/lib/libSystem.B.dylib" };
    try std.testing.expectError(error.InvalidSharedLibrary, validateSharedLibrary(wrong, macos_shared_path, "macos"));
}
