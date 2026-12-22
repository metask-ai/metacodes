//! The reader's side of the CLI release manifest (#80, #47 stage 5).
//!
//! `scripts/release_manifest.zig` writes `manifest.json` for a staged prefix;
//! this file says what a valid one is, one error tag per rule, so
//! `release:check` and any consumer can refuse a bundle for a named reason.
//! `release/manifest.schema.json` is the same contract as a JSON Schema and
//! `release/LAYOUT.md` the prose. Pure: no I/O, nothing allocated.
//!
//! Field names are the wire names — the fixtures parse straight into
//! `Manifest` with `std.json`.
const std = @import("std");

pub const FileEntry = struct {
    path: []const u8,
    sha256: []const u8,
};

pub const Compat = struct {
    storage_format_version: []const u8,
    store_schema_version: []const u8,
};

pub const ArchiveRef = struct {
    name: []const u8,
    sha256: []const u8,
    bytes: u64,
};

pub const Component = struct {
    role: []const u8,
    name: []const u8,
    path: []const u8,
    sha256: []const u8,
    version: []const u8,
    revision: ?[]const u8 = null,
    source_commit: ?[]const u8 = null,
    upstream: ?[]const u8 = null,
    license: ?[]const u8 = null,
    license_path: ?[]const u8 = null,
    provenance_path: ?[]const u8 = null,
    delivery: ?[]const u8 = null,
    archive: ?ArchiveRef = null,
    compat: ?Compat = null,
    purpose: ?[]const u8 = null,
};

pub const Requirement = struct {
    component: []const u8,
    cli_version: []const u8,
    storage_format_version: []const u8,
    store_schema_version: []const u8,
};

pub const Effect = struct {
    component: []const u8,
    effect: []const u8,
};

pub const Manifest = struct {
    schema_version: u32,
    vendor: []const u8,
    name: []const u8,
    release: struct {
        version: []const u8,
        channel: []const u8,
        tag: ?[]const u8 = null,
    },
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
    },
    build: struct {
        optimize: []const u8,
        strip: bool,
        tui: []const u8,
    },
    contract: struct {
        cli_surface_version: u32,
        binary_abi_status: []const u8,
        binary_abi_version: u32,
        binary_abi_revision: u32,
        config_schema_version: u32,
    },
    components: []const Component,
    compatibility: struct {
        requires: []const Requirement,
        fails_without: []const Effect,
        degraded_without: []const Effect,
    },
    files: []const FileEntry,
};

pub const Channel = enum { stable, pre };

pub const SCHEMA_VERSION: u32 = 2;

pub const degraded_components = [_][]const u8{ "tinykg", "tinykgd", "lean_kernel" };

pub const kernels = [_]struct { name: []const u8, stem: []const u8 }{
    .{ .name = "lean_kernel", .stem = "metacodes-lean-kernel" },
};

/// What the build that produced the prefix knows independently of the
/// manifest; every field must be echoed exactly.
pub const Expected = struct {
    version: []const u8,
    channel: Channel,
    commit: []const u8,
    dirty: bool,
    zig_version: []const u8,
    target_id: []const u8,
    architecture: []const u8,
    os: []const u8,
    abi: []const u8,
    zig_target: []const u8,
    optimize: []const u8,
    strip: bool,
    tui: TuiLayout,
    cli_surface_version: u32,
    binary_abi_version: u32,
    binary_abi_revision: u32,
    config_schema_version: u32,
};

pub const Error = error{
    UnsupportedSchemaVersion,
    WrongVendor,
    WrongName,
    InvalidVersion,
    VersionMismatch,
    ChannelMismatch,
    StableTagMismatch,
    StableDirtySource,
    PreBuildMetadataMismatch,
    PreHasTag,
    CommitMismatch,
    DirtyMismatch,
    ToolchainMismatch,
    TargetMismatch,
    BuildMismatch,
    ContractMismatch,
    InvalidDigest,
    MissingFile,
    UnexpectedFile,
    DuplicateFile,
    FilesNotSorted,
    PrimaryExecutableInvalid,
    RipgrepComponentInvalid,
    BusyboxComponentInvalid,
    TinykgComponentInvalid,
    TinykgdComponentInvalid,
    KernelComponentInvalid,
    UnknownComponent,
    ComponentDigestMismatch,
    RequiresMismatch,
    FailsWithoutMismatch,
    DegradedWithoutMismatch,
    CompatibilityUnknownComponent,
};

/// The four validators in order; the first failing rule names the reason.
pub fn validateManifest(manifest: Manifest, expected: Expected, expected_paths: []const []const u8) Error!void {
    try validateIdentity(manifest, expected);
    try validateFiles(manifest.files, expected_paths);
    try validateComponents(manifest.components, manifest.files, manifest.target.os, manifest.release.version);
    try validateCompatibility(manifest);
}

pub fn validateIdentity(manifest: Manifest, expected: Expected) Error!void {
    if (manifest.schema_version != SCHEMA_VERSION) return error.UnsupportedSchemaVersion;
    if (!std.mem.eql(u8, manifest.vendor, "metask")) return error.WrongVendor;
    if (!std.mem.eql(u8, manifest.name, "metacodes-cli")) return error.WrongName;

    const version = std.SemanticVersion.parse(manifest.release.version) catch return error.InvalidVersion;
    if (!std.mem.eql(u8, manifest.release.version, expected.version)) return error.VersionMismatch;
    const channel = std.meta.stringToEnum(Channel, manifest.release.channel) orelse return error.ChannelMismatch;
    if (channel != expected.channel) return error.ChannelMismatch;

    if (manifest.source.commit.len != 40 or !isLowerHex(manifest.source.commit) or
        !std.mem.eql(u8, manifest.source.commit, expected.commit)) return error.CommitMismatch;
    if (manifest.source.dirty != expected.dirty) return error.DirtyMismatch;

    switch (channel) {
        .stable => {
            // The public coordinate is the bare X.Y.Z git tag (#47 Q1): no
            // pre-release, no build metadata, tag equal to the version, and a
            // clean tree behind it.
            if (version.pre != null or version.build != null) return error.StableTagMismatch;
            const tag = manifest.release.tag orelse return error.StableTagMismatch;
            if (!std.mem.eql(u8, tag, manifest.release.version)) return error.StableTagMismatch;
            if (manifest.source.dirty) return error.StableDirtySource;
        },
        .pre => {
            if (version.pre == null) return error.PreBuildMetadataMismatch;
            const build = version.build orelse return error.PreBuildMetadataMismatch;
            // `+<commit12>` or `+<commit12>.dirty`, matching the source.
            if (build.len < 12 or !std.mem.eql(u8, build[0..12], manifest.source.commit[0..12])) return error.PreBuildMetadataMismatch;
            const suffix = build[12..];
            const dirty_suffix = std.mem.eql(u8, suffix, ".dirty");
            if (suffix.len != 0 and !dirty_suffix) return error.PreBuildMetadataMismatch;
            if (dirty_suffix != manifest.source.dirty) return error.PreBuildMetadataMismatch;
            if (manifest.release.tag != null) return error.PreHasTag;
        },
    }

    if (!std.mem.eql(u8, manifest.toolchain.zig_version, expected.zig_version)) return error.ToolchainMismatch;
    if (!std.mem.eql(u8, manifest.target.id, expected.target_id) or
        !std.mem.eql(u8, manifest.target.architecture, expected.architecture) or
        !std.mem.eql(u8, manifest.target.os, expected.os) or
        !std.mem.eql(u8, manifest.target.abi, expected.abi) or
        !std.mem.eql(u8, manifest.target.zig_target, expected.zig_target)) return error.TargetMismatch;
    const tui_layout = std.meta.stringToEnum(TuiLayout, manifest.build.tui) orelse return error.BuildMismatch;
    if (!std.mem.eql(u8, manifest.build.optimize, expected.optimize) or
        manifest.build.strip != expected.strip or
        tui_layout != expected.tui) return error.BuildMismatch;
    if (manifest.contract.cli_surface_version != expected.cli_surface_version or
        !std.mem.eql(u8, manifest.contract.binary_abi_status, "experimental") or
        manifest.contract.binary_abi_version != expected.binary_abi_version or
        manifest.contract.binary_abi_revision != expected.binary_abi_revision or
        manifest.contract.config_schema_version != expected.config_schema_version) return error.ContractMismatch;
}

/// `files` is exactly `expected_paths` as a set, each digest 64 lowercase hex,
/// no duplicates, sorted by path.
pub fn validateFiles(files: []const FileEntry, expected_paths: []const []const u8) Error!void {
    for (files, 0..) |file, index| {
        if (file.sha256.len != 64 or !isLowerHex(file.sha256)) return error.InvalidDigest;
        if (index > 0 and std.mem.order(u8, files[index - 1].path, file.path) != .lt) {
            return if (std.mem.eql(u8, files[index - 1].path, file.path)) error.DuplicateFile else error.FilesNotSorted;
        }
        for (files[0..index]) |earlier| if (std.mem.eql(u8, earlier.path, file.path)) return error.DuplicateFile;
        if (indexOfPath(expected_paths, file.path) == null) return error.UnexpectedFile;
    }
    for (expected_paths) |path| if (fileSha256(files, path) == null) return error.MissingFile;
}

/// The longest path a component may name (a kernel's sidecar on Windows).
pub const MAX_COMPONENT_PATH = 96;

/// `libexec/metacodes/<stem>[.exe]`, formatted into `buffer`.
pub fn kernelPath(os: []const u8, stem: []const u8, buffer: *[MAX_COMPONENT_PATH]u8) []const u8 {
    const suffix: []const u8 = if (std.mem.eql(u8, os, "windows")) ".exe" else "";
    return std.fmt.bufPrint(buffer, "libexec/metacodes/{s}{s}", .{ stem, suffix }) catch unreachable;
}

/// Exactly the primary executable and the five runtime assets, each at its
/// place for the os, each digest equal to the files entry, each licence and
/// receipt listed; the daemon comes from the same TinyKG bundle as the CLI.
pub fn validateComponents(components: []const Component, files: []const FileEntry, os: []const u8, release_version: []const u8) Error!void {
    const is_windows = std.mem.eql(u8, os, "windows");
    const metacodes_path: []const u8 = if (is_windows) "bin/metacodes.exe" else "bin/metacodes";
    const ripgrep_path: []const u8 = if (is_windows) "bin/rg.exe" else "bin/rg";
    const busybox_path: []const u8 = if (is_windows) "bin/busybox.exe" else "bin/busybox";
    const tinykg_path: []const u8 = if (is_windows) "vendor/tinykg/tinykg.exe" else "vendor/tinykg/tinykg";
    const tinykgd_path: []const u8 = if (is_windows) "vendor/tinykg/tinykgd.exe" else "vendor/tinykg/tinykgd";

    var primary_count: usize = 0;
    var ripgrep_count: usize = 0;
    var busybox_count: usize = 0;
    var tinykg_count: usize = 0;
    var tinykgd_count: usize = 0;
    var kernel_counts = [_]usize{0} ** kernels.len;
    for (components) |component| {
        const runtime_asset = std.mem.eql(u8, component.role, "runtime_asset");
        if (runtime_asset and kernelIndex(component.name) != null) {
            const index = kernelIndex(component.name).?;
            kernel_counts[index] += 1;
            if (component.sha256.len != 64 or !isLowerHex(component.sha256)) return error.InvalidDigest;
            var path_buffer: [MAX_COMPONENT_PATH]u8 = undefined;
            if (!std.mem.eql(u8, component.path, kernelPath(os, kernels[index].stem, &path_buffer))) return error.KernelComponentInvalid;
            if (component.version.len == 0 or component.license == null) return error.KernelComponentInvalid;
            const license_path = component.license_path orelse return error.KernelComponentInvalid;
            if (fileSha256(files, license_path) == null) return error.KernelComponentInvalid;
            const delivery = component.delivery orelse return error.KernelComponentInvalid;
            if (!std.mem.eql(u8, delivery, "on_demand")) return error.KernelComponentInvalid;
            if (component.provenance_path != null) return error.KernelComponentInvalid;
            const archive = component.archive orelse return error.KernelComponentInvalid;
            if (!isSafeArchiveName(archive.name) or archive.sha256.len != 64 or !isLowerHex(archive.sha256) or archive.bytes == 0)
                return error.KernelComponentInvalid;
            continue;
        }
        const listed = fileSha256(files, component.path) orelse return error.ComponentDigestMismatch;
        if (!std.mem.eql(u8, listed, component.sha256)) return error.ComponentDigestMismatch;
        if (component.delivery != null and !std.mem.eql(u8, component.delivery.?, "bundled")) return error.UnknownComponent;
        if (component.archive != null) return error.UnknownComponent;

        if (std.mem.eql(u8, component.role, "primary_executable") and std.mem.eql(u8, component.name, "metacodes")) {
            primary_count += 1;
            if (!std.mem.eql(u8, component.path, metacodes_path)) return error.PrimaryExecutableInvalid;
            if (!std.mem.eql(u8, component.version, release_version)) return error.PrimaryExecutableInvalid;
        } else if (runtime_asset and std.mem.eql(u8, component.name, "ripgrep")) {
            ripgrep_count += 1;
            if (!std.mem.eql(u8, component.path, ripgrep_path)) return error.RipgrepComponentInvalid;
            if (component.revision == null or component.upstream == null or component.license == null) return error.RipgrepComponentInvalid;
            const license_path = component.license_path orelse return error.RipgrepComponentInvalid;
            if (fileSha256(files, license_path) == null) return error.RipgrepComponentInvalid;
        } else if (runtime_asset and std.mem.eql(u8, component.name, "busybox")) {
            busybox_count += 1;
            if (!std.mem.eql(u8, component.path, busybox_path)) return error.BusyboxComponentInvalid;
            if (component.revision == null or component.upstream == null or component.license == null) return error.BusyboxComponentInvalid;
            const license_path = component.license_path orelse return error.BusyboxComponentInvalid;
            if (fileSha256(files, license_path) == null) return error.BusyboxComponentInvalid;
        } else if (runtime_asset and std.mem.eql(u8, component.name, "tinykg")) {
            tinykg_count += 1;
            if (!std.mem.eql(u8, component.path, tinykg_path)) return error.TinykgComponentInvalid;
            if (!tinykgBundleMember(component, files, "vendor/tinykg/tinykg.provenance.json")) return error.TinykgComponentInvalid;
            if (component.compat == null) return error.TinykgComponentInvalid;
        } else if (runtime_asset and std.mem.eql(u8, component.name, "tinykgd")) {
            tinykgd_count += 1;
            if (!std.mem.eql(u8, component.path, tinykgd_path)) return error.TinykgdComponentInvalid;
            if (!tinykgBundleMember(component, files, "vendor/tinykg/tinykgd.provenance.json")) return error.TinykgdComponentInvalid;
        } else {
            return error.UnknownComponent;
        }
    }
    if (primary_count != 1) return error.PrimaryExecutableInvalid;
    if (ripgrep_count != 1) return error.RipgrepComponentInvalid;
    if (busybox_count != @intFromBool(shipsBusybox(os))) return error.BusyboxComponentInvalid;
    if (tinykg_count != 1) return error.TinykgComponentInvalid;
    if (tinykgd_count != 1) return error.TinykgdComponentInvalid;
    for (kernel_counts) |count| if (count != 1) return error.KernelComponentInvalid;
    // One TinyKG bundle: the daemon is the CLI's own release and commit.
    const cli = findComponent(components, "tinykg").?;
    const daemon = findComponent(components, "tinykgd").?;
    if (!std.mem.eql(u8, cli.version, daemon.version) or
        !std.mem.eql(u8, cli.source_commit.?, daemon.source_commit.?)) return error.TinykgdComponentInvalid;
}

fn tinykgBundleMember(component: Component, files: []const FileEntry, receipt_path: []const u8) bool {
    const source_commit = component.source_commit orelse return false;
    if (source_commit.len != 40 or !isLowerHex(source_commit)) return false;
    const license_path = component.license_path orelse return false;
    if (fileSha256(files, license_path) == null) return false;
    const provenance_path = component.provenance_path orelse return false;
    if (!std.mem.eql(u8, provenance_path, receipt_path) or fileSha256(files, provenance_path) == null) return false;
    return component.upstream != null and component.license != null;
}

fn kernelIndex(name: []const u8) ?usize {
    for (kernels, 0..) |kernel, index| if (std.mem.eql(u8, kernel.name, name)) return index;
    return null;
}

/// The behaviour without a component is part of the contract: TinyKG is
/// required at its minor series with the probed store schemas, ripgrep's
/// absence disables Grep/Glob, and each of `degraded_components` degrades
/// its own capability only (the agent loop keeps running; the kernels' gates
/// fail closed).
pub fn validateCompatibility(manifest: Manifest) Error!void {
    const compatibility = manifest.compatibility;
    for (compatibility.requires) |requirement| if (findComponent(manifest.components, requirement.component) == null) return error.CompatibilityUnknownComponent;
    for (compatibility.fails_without) |effect| if (findComponent(manifest.components, effect.component) == null) return error.CompatibilityUnknownComponent;
    for (compatibility.degraded_without) |effect| if (findComponent(manifest.components, effect.component) == null) return error.CompatibilityUnknownComponent;

    if (compatibility.requires.len != 1) return error.RequiresMismatch;
    const requirement = compatibility.requires[0];
    if (!std.mem.eql(u8, requirement.component, "tinykg")) return error.RequiresMismatch;
    const tinykg = findComponent(manifest.components, "tinykg") orelse return error.RequiresMismatch;
    const compat = tinykg.compat orelse return error.RequiresMismatch;
    if (!std.mem.eql(u8, requirement.storage_format_version, compat.storage_format_version) or
        !std.mem.eql(u8, requirement.store_schema_version, compat.store_schema_version)) return error.RequiresMismatch;
    if (!isMinorSeriesOf(requirement.cli_version, tinykg.version)) return error.RequiresMismatch;

    if (compatibility.fails_without.len != 1 or !std.mem.eql(u8, compatibility.fails_without[0].component, "ripgrep")) return error.FailsWithoutMismatch;
    if (compatibility.degraded_without.len != degraded_components.len) return error.DegradedWithoutMismatch;
    for (degraded_components) |name| {
        var count: usize = 0;
        for (compatibility.degraded_without) |effect| {
            if (std.mem.eql(u8, effect.component, name)) count += 1;
        }
        if (count != 1) return error.DegradedWithoutMismatch;
    }
}

/// `0.2.x` is the series of `0.2.0`.
fn isMinorSeriesOf(series: []const u8, version: []const u8) bool {
    const parsed = std.SemanticVersion.parse(version) catch return false;
    var buffer: [48]u8 = undefined;
    const rendered = std.fmt.bufPrint(&buffer, "{d}.{d}.x", .{ parsed.major, parsed.minor }) catch return false;
    return std.mem.eql(u8, rendered, series);
}

pub fn fileSha256(files: []const FileEntry, path: []const u8) ?[]const u8 {
    for (files) |file| if (std.mem.eql(u8, file.path, path)) return file.sha256;
    return null;
}

pub fn findComponent(components: []const Component, name: []const u8) ?*const Component {
    for (components) |*component| if (std.mem.eql(u8, component.name, name)) return component;
    return null;
}

fn indexOfPath(paths: []const []const u8, path: []const u8) ?usize {
    for (paths, 0..) |candidate, index| if (std.mem.eql(u8, candidate, path)) return index;
    return null;
}

fn isLowerHex(bytes: []const u8) bool {
    for (bytes) |byte| if (!std.ascii.isDigit(byte) and !(byte >= 'a' and byte <= 'f')) return false;
    return true;
}

pub fn isSafeArchiveName(name: []const u8) bool {
    if (name.len == 0 or name.len > 255) return false;
    if (name[0] == '-' or name[0] == '.') return false;
    if (std.mem.indexOf(u8, name, "..") != null) return false;
    for (name) |c| {
        if (c < 0x20 or c == 0x7f or c == '/' or c == '\\' or c == ':' or c == '?' or c == '#') return false;
    }
    return true;
}

/// Licence texts of the Lean runtime the kernels statically link
/// (vendor/lean-runtime/manifest.json), shipped under `share/licenses/`.
pub const lean_runtime_licenses = [_][]const u8{
    "share/licenses/gmp-COPYING.LESSERv3",
    "share/licenses/gmp-COPYINGv2",
    "share/licenses/gmp-COPYINGv3",
    "share/licenses/lean4-LICENSE",
    "share/licenses/libuv-LICENSE",
    "share/licenses/libuv-LICENSE-extra",
};

pub const MAX_EXPECTED_FILES: usize = 16;
pub const MAX_LEAN_EXPECTED_FILES: usize = 9;

pub const tui_notices_path = "share/licenses/metacodes-tui-NOTICES.md";

pub const TuiLayout = enum {
    embedded,
    off,
};

pub fn shipsBusybox(os: []const u8) bool {
    return std.mem.eql(u8, os, "linux") or std.mem.eql(u8, os, "windows");
}

pub fn shipsSandboxHelper(os: []const u8) bool {
    return std.mem.eql(u8, os, "linux") or std.mem.eql(u8, os, "macos");
}

/// The whitelist for a target, sorted by path. `changelog_name` is
/// `share/doc/CHANGELOG-<version>.md`, formatted by the caller into memory it
/// owns; `include_license` is false only on the pre channel when the prefix
/// carries no `share/licenses/metacodes-LICENSE` (the generator warned).
/// `path_storage` holds the kernel paths the result points into.
pub fn expectedFiles(
    os: []const u8,
    changelog_name: []const u8,
    include_license: bool,
    tui_layout: TuiLayout,
    buffer: *[MAX_EXPECTED_FILES][]const u8,
    path_storage: *[5][MAX_COMPONENT_PATH]u8,
) []const []const u8 {
    _ = path_storage;
    const is_windows = std.mem.eql(u8, os, "windows");
    var count: usize = 0;
    const fixed = [_][]const u8{
        if (is_windows) "bin/metacodes.exe" else "bin/metacodes",
        if (is_windows) "bin/rg.exe" else "bin/rg",
        changelog_name,
        "share/doc/README.md",
        "share/licenses/THIRD_PARTY_NOTICES.md",
        "share/licenses/metacodes-LICENSE",
        "share/licenses/ripgrep-LICENSE-MIT",
        "share/licenses/tinykg-LICENSE",
        if (is_windows) "vendor/tinykg/tinykg.exe" else "vendor/tinykg/tinykg",
        "vendor/tinykg/tinykg.provenance.json",
        if (is_windows) "vendor/tinykg/tinykgd.exe" else "vendor/tinykg/tinykgd",
        "vendor/tinykg/tinykgd.provenance.json",
    };
    for (fixed) |path| {
        if (!include_license and std.mem.eql(u8, path, "share/licenses/metacodes-LICENSE")) continue;
        buffer[count] = path;
        count += 1;
    }
    if (shipsSandboxHelper(os)) {
        buffer[count] = "bin/metacodes-fs-helper";
        count += 1;
    }
    if (shipsBusybox(os)) {
        buffer[count] = if (is_windows) "bin/busybox.exe" else "bin/busybox";
        buffer[count + 1] = "share/licenses/busybox-LICENSE";
        count += 2;
    }
    switch (tui_layout) {
        .off => {},
        .embedded => {
            buffer[count] = tui_notices_path;
            count += 1;
        },
    }
    std.mem.sort([]const u8, buffer[0..count], {}, lessThanPath);
    return buffer[0..count];
}

pub fn expectedLeanFiles(
    os: []const u8,
    buffer: *[MAX_LEAN_EXPECTED_FILES][]const u8,
    path_storage: *[3][MAX_COMPONENT_PATH]u8,
) []const []const u8 {
    const kernel = kernelPath(os, kernels[0].stem, &path_storage[0]);
    const kernel_provenance = std.fmt.bufPrint(&path_storage[1], "{s}.provenance.json", .{kernel}) catch unreachable;
    const kernel_receipt = std.fmt.bufPrint(&path_storage[2], "{s}.build-receipt.json", .{kernel}) catch unreachable;
    var count: usize = 0;
    buffer[count] = kernel;
    count += 1;
    buffer[count] = kernel_provenance;
    count += 1;
    buffer[count] = kernel_receipt;
    count += 1;
    for (lean_runtime_licenses) |path| {
        buffer[count] = path;
        count += 1;
    }
    std.mem.sort([]const u8, buffer[0..count], {}, lessThanPath);
    return buffer[0..count];
}

fn lessThanPath(_: void, lhs: []const u8, rhs: []const u8) bool {
    return std.mem.order(u8, lhs, rhs) == .lt;
}

// ── tests ────────────────────────────────────────────────────────────────────

const testing = std.testing;

const test_commit = "0123456789abcdef0123456789abcdef01234567";
const digest_a = "a" ** 64;
const digest_b = "b" ** 64;
const digest_c = "c" ** 64;
const digest_d = "d" ** 64;
const digest_e = "e" ** 64;
const digest_f = "f" ** 64;
const digest_g = "0" ** 64;

const digest_h = "1" ** 64;

const linux_files = [_]FileEntry{
    .{ .path = "bin/busybox", .sha256 = digest_h },
    .{ .path = "bin/metacodes", .sha256 = digest_a },
    .{ .path = "bin/metacodes-fs-helper", .sha256 = digest_a },
    .{ .path = "bin/rg", .sha256 = digest_b },
    .{ .path = "share/doc/CHANGELOG-0.1.0.md", .sha256 = digest_d },
    .{ .path = "share/doc/README.md", .sha256 = digest_d },
    .{ .path = "share/licenses/THIRD_PARTY_NOTICES.md", .sha256 = digest_d },
    .{ .path = "share/licenses/busybox-LICENSE", .sha256 = digest_d },
    .{ .path = "share/licenses/metacodes-LICENSE", .sha256 = digest_d },
    .{ .path = "share/licenses/ripgrep-LICENSE-MIT", .sha256 = digest_d },
    .{ .path = "share/licenses/tinykg-LICENSE", .sha256 = digest_d },
    .{ .path = "vendor/tinykg/tinykg", .sha256 = digest_c },
    .{ .path = "vendor/tinykg/tinykg.provenance.json", .sha256 = digest_d },
    .{ .path = "vendor/tinykg/tinykgd", .sha256 = digest_g },
    .{ .path = "vendor/tinykg/tinykgd.provenance.json", .sha256 = digest_d },
};

const kernel_license = "MIT AND Apache-2.0 AND (LGPL-3.0-or-later OR GPL-2.0-or-later)";

fn linuxComponents(version: []const u8) [6]Component {
    return .{
        .{ .role = "primary_executable", .name = "metacodes", .path = "bin/metacodes", .sha256 = digest_a, .version = version },
        .{
            .role = "runtime_asset",
            .name = "ripgrep",
            .path = "bin/rg",
            .sha256 = digest_b,
            .version = "15.2.0",
            .revision = "e89fff89ac",
            .upstream = "https://github.com/BurntSushi/ripgrep",
            .license = "MIT OR Unlicense",
            .license_path = "share/licenses/ripgrep-LICENSE-MIT",
            .purpose = "Glob/Grep execution dependency",
        },
        .{
            .role = "runtime_asset",
            .name = "tinykg",
            .path = "vendor/tinykg/tinykg",
            .sha256 = digest_c,
            .version = "0.2.0",
            .source_commit = test_commit,
            .upstream = "https://github.com/metask-ai/tinykg",
            .license = "Apache-2.0",
            .license_path = "share/licenses/tinykg-LICENSE",
            .provenance_path = "vendor/tinykg/tinykg.provenance.json",
            .compat = .{ .storage_format_version = "3", .store_schema_version = "3" },
            .purpose = "memory / task control plane",
        },
        .{
            .role = "runtime_asset",
            .name = "tinykgd",
            .path = "vendor/tinykg/tinykgd",
            .sha256 = digest_g,
            .version = "0.2.0",
            .source_commit = test_commit,
            .upstream = "https://github.com/metask-ai/tinykg",
            .license = "Apache-2.0",
            .license_path = "share/licenses/tinykg-LICENSE",
            .provenance_path = "vendor/tinykg/tinykgd.provenance.json",
            .purpose = "shared TinyKG store service",
        },
        .{
            .role = "runtime_asset",
            .name = "lean_kernel",
            .path = "libexec/metacodes/metacodes-lean-kernel",
            .sha256 = digest_e,
            .version = "metacodes-lean-kernel-artifact-v1",
            .license = kernel_license,
            .license_path = "share/licenses/THIRD_PARTY_NOTICES.md",
            .delivery = "on_demand",
            .archive = .{
                .name = "metacodes-lean-kernel-0.1.0-x86_64-linux-gnu.tar.xz",
                .sha256 = digest_f,
                .bytes = 123456,
            },
            .purpose = "Lean formal and project-harness governance kernel",
        },
        .{
            .role = "runtime_asset",
            .name = "busybox",
            .path = "bin/busybox",
            .sha256 = digest_h,
            .version = "1.37.0",
            .revision = "1:1.37.0-6+b9",
            .upstream = "https://salsa.debian.org/installer-team/busybox",
            .license = "GPL-2.0-only",
            .license_path = "share/licenses/busybox-LICENSE",
            .purpose = "fallback shell for the Bash tool",
        },
    };
}

const requires = [_]Requirement{.{ .component = "tinykg", .cli_version = "0.2.x", .storage_format_version = "3", .store_schema_version = "3" }};
const fails_without = [_]Effect{.{ .component = "ripgrep", .effect = "Grep / Glob unavailable" }};
const degraded_without = [_]Effect{
    .{ .component = "tinykg", .effect = "KG memory/task degrade; agent loop unaffected" },
    .{ .component = "tinykgd", .effect = "no shared KG service; sessions use the exclusive TinyKG CLI store" },
    .{ .component = "lean_kernel", .effect = "formal task audit, governed memory migration, and promoted project rules fail closed" },
};

fn validManifest(components: []const Component, files: []const FileEntry) Manifest {
    return .{
        .schema_version = SCHEMA_VERSION,
        .vendor = "metask",
        .name = "metacodes-cli",
        .release = .{ .version = "0.1.0", .channel = "stable", .tag = "0.1.0" },
        .source = .{ .commit = test_commit, .dirty = false },
        .toolchain = .{ .zig_version = "0.16.0" },
        .target = .{ .id = "x86_64-linux-gnu", .architecture = "x86_64", .os = "linux", .abi = "gnu", .zig_target = "x86_64-linux-gnu" },
        .build = .{ .optimize = "ReleaseSafe", .strip = true, .tui = "off" },
        .contract = .{ .cli_surface_version = 1, .binary_abi_status = "experimental", .binary_abi_version = 1, .binary_abi_revision = 28, .config_schema_version = 1 },
        .components = components,
        .compatibility = .{ .requires = &requires, .fails_without = &fails_without, .degraded_without = &degraded_without },
        .files = files,
    };
}

fn expectedStable() Expected {
    return .{
        .version = "0.1.0",
        .channel = .stable,
        .commit = test_commit,
        .dirty = false,
        .zig_version = "0.16.0",
        .target_id = "x86_64-linux-gnu",
        .architecture = "x86_64",
        .os = "linux",
        .abi = "gnu",
        .zig_target = "x86_64-linux-gnu",
        .optimize = "ReleaseSafe",
        .strip = true,
        .tui = .off,
        .cli_surface_version = 1,
        .binary_abi_version = 1,
        .binary_abi_revision = 28,
        .config_schema_version = 1,
    };
}

const PathStorage = [5][MAX_COMPONENT_PATH]u8;

fn linuxExpectedPaths(buffer: *[MAX_EXPECTED_FILES][]const u8, storage: *PathStorage) []const []const u8 {
    return expectedFiles("linux", "share/doc/CHANGELOG-0.1.0.md", true, .off, buffer, storage);
}

test "a valid stable manifest passes every validator" {
    const components = linuxComponents("0.1.0");
    var buffer: [MAX_EXPECTED_FILES][]const u8 = undefined;
    var storage: PathStorage = undefined;
    try validateManifest(validManifest(&components, &linux_files), expectedStable(), linuxExpectedPaths(&buffer, &storage));
}

test "a valid Windows manifest names the .exe files and their sidecars and no sandbox helper" {
    var files: [linux_files.len - 1]FileEntry = undefined;
    var count: usize = 0;
    for (linux_files) |file| {
        if (std.mem.eql(u8, file.path, "bin/metacodes-fs-helper")) continue;
        const index = count;
        count += 1;
        files[index] = file;
        const renames = [_][2][]const u8{
            .{ "bin/metacodes", "bin/metacodes.exe" },
            .{ "bin/rg", "bin/rg.exe" },
            .{ "bin/busybox", "bin/busybox.exe" },
            .{ "vendor/tinykg/tinykg", "vendor/tinykg/tinykg.exe" },
            .{ "vendor/tinykg/tinykgd", "vendor/tinykg/tinykgd.exe" },
        };
        for (renames) |rename| if (std.mem.eql(u8, file.path, rename[0])) {
            files[index].path = rename[1];
        };
    }
    std.mem.sort(FileEntry, &files, {}, struct {
        fn less(_: void, lhs: FileEntry, rhs: FileEntry) bool {
            return std.mem.order(u8, lhs.path, rhs.path) == .lt;
        }
    }.less);
    var components = linuxComponents("0.1.0");
    components[0].path = "bin/metacodes.exe";
    components[1].path = "bin/rg.exe";
    components[2].path = "vendor/tinykg/tinykg.exe";
    components[3].path = "vendor/tinykg/tinykgd.exe";
    components[4].path = "libexec/metacodes/metacodes-lean-kernel.exe";
    components[4].archive = .{
        .name = "metacodes-lean-kernel-0.1.0-x86_64-windows-gnu.zip",
        .sha256 = digest_f,
        .bytes = 234567,
    };
    components[5].path = "bin/busybox.exe";
    var manifest = validManifest(&components, &files);
    manifest.target = .{ .id = "x86_64-windows-gnu", .architecture = "x86_64", .os = "windows", .abi = "gnu", .zig_target = "x86_64-windows-gnu" };
    var expected = expectedStable();
    expected.target_id = "x86_64-windows-gnu";
    expected.os = "windows";
    expected.zig_target = "x86_64-windows-gnu";
    var buffer: [MAX_EXPECTED_FILES][]const u8 = undefined;
    var storage: PathStorage = undefined;
    try validateManifest(manifest, expected, expectedFiles("windows", "share/doc/CHANGELOG-0.1.0.md", true, .off, &buffer, &storage));
    var with_helper: [linux_files.len]FileEntry = undefined;
    @memcpy(with_helper[0..files.len], &files);
    with_helper[files.len] = .{ .path = "bin/metacodes-fs-helper.exe", .sha256 = digest_a };
    std.mem.sort(FileEntry, &with_helper, {}, struct {
        fn less(_: void, lhs: FileEntry, rhs: FileEntry) bool {
            return std.mem.order(u8, lhs.path, rhs.path) == .lt;
        }
    }.less);
    manifest.files = &with_helper;
    try testing.expectError(error.UnexpectedFile, validateManifest(manifest, expected, expectedFiles("windows", "share/doc/CHANGELOG-0.1.0.md", true, .off, &buffer, &storage)));
}

test "a valid pre manifest carries the commit as build metadata and no tag" {
    const components = linuxComponents("0.2.0-dev+0123456789ab");
    var manifest = validManifest(&components, &linux_files);
    manifest.release = .{ .version = "0.2.0-dev+0123456789ab", .channel = "pre", .tag = null };
    var expected = expectedStable();
    expected.version = "0.2.0-dev+0123456789ab";
    expected.channel = .pre;
    try validateIdentity(manifest, expected);

    // A dirty tree is spelled out in the metadata, and must agree with source.
    manifest.release.version = "0.2.0-dev+0123456789ab.dirty";
    manifest.source.dirty = true;
    expected.version = manifest.release.version;
    expected.dirty = true;
    try validateIdentity(manifest, expected);
    manifest.source.dirty = false;
    expected.dirty = false;
    try testing.expectError(error.PreBuildMetadataMismatch, validateIdentity(manifest, expected));
}

test "the schema example parses into Manifest" {
    const allocator = testing.allocator;
    const json =
        \\{"schema_version":2,"vendor":"metask","name":"metacodes-cli",
        \\ "release":{"version":"0.1.0","channel":"stable","tag":"0.1.0"},
        \\ "source":{"commit":"0123456789abcdef0123456789abcdef01234567","dirty":false},
        \\ "toolchain":{"zig_version":"0.16.0"},
        \\ "target":{"id":"x86_64-linux-gnu","architecture":"x86_64","os":"linux","abi":"gnu","zig_target":"x86_64-linux-gnu"},
        \\ "build":{"optimize":"ReleaseSafe","strip":true,"tui":"off"},
        \\ "contract":{"cli_surface_version":1,"binary_abi_status":"experimental","binary_abi_version":1,"binary_abi_revision":28,"config_schema_version":1},
        \\ "components":[{"role":"primary_executable","name":"metacodes","path":"bin/metacodes","sha256":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","version":"0.1.0"}],
        \\ "compatibility":{"requires":[],"fails_without":[],"degraded_without":[]},
        \\ "files":[{"path":"bin/metacodes","sha256":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}]}
    ;
    const parsed = try std.json.parseFromSlice(Manifest, allocator, json, .{});
    defer parsed.deinit();
    try validateIdentity(parsed.value, expectedStable());
    try testing.expectEqualStrings("0.1.0", parsed.value.release.tag.?);
    try testing.expect(parsed.value.components[0].revision == null);
}

test "identity rules each have their own error" {
    const components = linuxComponents("0.1.0");
    const base = validManifest(&components, &linux_files);
    const expected = expectedStable();

    var m = base;
    m.schema_version = 1;
    try testing.expectError(error.UnsupportedSchemaVersion, validateIdentity(m, expected));
    m.schema_version = 3;
    try testing.expectError(error.UnsupportedSchemaVersion, validateIdentity(m, expected));
    m = base;
    m.vendor = "someone";
    try testing.expectError(error.WrongVendor, validateIdentity(m, expected));
    m = base;
    m.name = "metacodes";
    try testing.expectError(error.WrongName, validateIdentity(m, expected));
    m = base;
    m.release.version = "not-a-version";
    try testing.expectError(error.InvalidVersion, validateIdentity(m, expected));
    m = base;
    m.release.version = "0.1.1";
    m.release.tag = "0.1.1";
    try testing.expectError(error.VersionMismatch, validateIdentity(m, expected));
    m = base;
    m.release.channel = "nightly";
    try testing.expectError(error.ChannelMismatch, validateIdentity(m, expected));
    m = base;
    m.release.channel = "pre";
    try testing.expectError(error.ChannelMismatch, validateIdentity(m, expected));
    m = base;
    m.release.tag = "v0.1.0";
    try testing.expectError(error.StableTagMismatch, validateIdentity(m, expected));
    m = base;
    m.release.tag = null;
    try testing.expectError(error.StableTagMismatch, validateIdentity(m, expected));
    m = base;
    m.source.dirty = true;
    var dirty_expected = expected;
    dirty_expected.dirty = true;
    try testing.expectError(error.StableDirtySource, validateIdentity(m, dirty_expected));
    m = base;
    m.source.commit = "ffffffffffffffffffffffffffffffffffffffff";
    try testing.expectError(error.CommitMismatch, validateIdentity(m, expected));
    m = base;
    m.source.commit = "0123";
    try testing.expectError(error.CommitMismatch, validateIdentity(m, expected));
    m = base;
    m.source.dirty = true;
    try testing.expectError(error.DirtyMismatch, validateIdentity(m, expected));
    m = base;
    m.toolchain.zig_version = "0.15.1";
    try testing.expectError(error.ToolchainMismatch, validateIdentity(m, expected));
    m = base;
    m.target.abi = "musl";
    try testing.expectError(error.TargetMismatch, validateIdentity(m, expected));
    m = base;
    m.build.strip = false;
    try testing.expectError(error.BuildMismatch, validateIdentity(m, expected));
    m = base;
    m.build.tui = "embedded";
    try testing.expectError(error.BuildMismatch, validateIdentity(m, expected));
    m = base;
    m.build.tui = "separate";
    try testing.expectError(error.BuildMismatch, validateIdentity(m, expected));
    m = base;
    m.build.tui = "none";
    try testing.expectError(error.BuildMismatch, validateIdentity(m, expected));
    m = base;
    m.contract.binary_abi_revision = 14;
    try testing.expectError(error.ContractMismatch, validateIdentity(m, expected));
    m = base;
    m.contract.binary_abi_status = "stable";
    try testing.expectError(error.ContractMismatch, validateIdentity(m, expected));

    // pre channel rules
    var pre_expected = expected;
    pre_expected.channel = .pre;
    pre_expected.version = "0.2.0-dev+0123456789ab";
    m = base;
    m.release = .{ .version = "0.2.0-dev+0123456789ab", .channel = "pre", .tag = "0.2.0" };
    try testing.expectError(error.PreHasTag, validateIdentity(m, pre_expected));
    m.release.tag = null;
    m.release.version = "0.2.0-dev+ffffffffffff";
    pre_expected.version = m.release.version;
    try testing.expectError(error.PreBuildMetadataMismatch, validateIdentity(m, pre_expected));
    m.release.version = "0.2.0-dev";
    pre_expected.version = m.release.version;
    try testing.expectError(error.PreBuildMetadataMismatch, validateIdentity(m, pre_expected));
}

test "build strip matches both true and false expected states" {
    const components = linuxComponents("0.1.0");
    var m = validManifest(&components, &linux_files);
    var expected = expectedStable();

    m.build.strip = true;
    expected.strip = true;
    try validateIdentity(m, expected);

    m.build.strip = false;
    try testing.expectError(error.BuildMismatch, validateIdentity(m, expected));

    expected.strip = false;
    try validateIdentity(m, expected);

    m.build.strip = true;
    try testing.expectError(error.BuildMismatch, validateIdentity(m, expected));
}

test "file rules each have their own error" {
    var buffer: [MAX_EXPECTED_FILES][]const u8 = undefined;
    var storage: PathStorage = undefined;
    const paths = linuxExpectedPaths(&buffer, &storage);
    try validateFiles(&linux_files, paths);

    var files = linux_files;
    files[1].sha256 = "ABCD";
    try testing.expectError(error.InvalidDigest, validateFiles(&files, paths));

    files = linux_files;
    files[2].path = "bin/metacodes";
    try testing.expectError(error.DuplicateFile, validateFiles(&files, paths));

    files = linux_files;
    const swapped = files[1];
    files[1] = files[2];
    files[2] = swapped;
    try testing.expectError(error.FilesNotSorted, validateFiles(&files, paths));

    files = linux_files;
    files[5].path = "share/doc/EXTRA.md";
    try testing.expectError(error.UnexpectedFile, validateFiles(&files, paths));

    try testing.expectError(error.MissingFile, validateFiles(linux_files[0 .. linux_files.len - 2], paths));
    var with_bundled_kernel: [linux_files.len + 1]FileEntry = undefined;
    @memcpy(with_bundled_kernel[0..linux_files.len], &linux_files);
    with_bundled_kernel[linux_files.len] = .{ .path = "libexec/metacodes/metacodes-lean-kernel", .sha256 = digest_e };
    std.mem.sort(FileEntry, &with_bundled_kernel, {}, struct {
        fn less(_: void, lhs: FileEntry, rhs: FileEntry) bool {
            return std.mem.order(u8, lhs.path, rhs.path) == .lt;
        }
    }.less);
    try testing.expectError(error.UnexpectedFile, validateFiles(&with_bundled_kernel, paths));

    // The pre channel may ship without the licence; stable never does.
    var pre_buffer: [MAX_EXPECTED_FILES][]const u8 = undefined;
    var pre_storage: PathStorage = undefined;
    const pre_paths = expectedFiles("linux", "share/doc/CHANGELOG-0.1.0.md", false, .off, &pre_buffer, &pre_storage);
    try testing.expectEqual(@as(usize, MAX_EXPECTED_FILES - 2), pre_paths.len);
    var without_license: [linux_files.len - 1]FileEntry = undefined;
    var count: usize = 0;
    for (linux_files) |file| {
        if (std.mem.eql(u8, file.path, "share/licenses/metacodes-LICENSE")) continue;
        without_license[count] = file;
        count += 1;
    }
    try validateFiles(&without_license, pre_paths);
    try testing.expectError(error.MissingFile, validateFiles(&without_license, paths));
}

test "component rules each have their own error" {
    const base = linuxComponents("0.1.0");
    try validateComponents(&base, &linux_files, "linux", "0.1.0");

    var components = base;
    components[0].sha256 = digest_b;
    try testing.expectError(error.ComponentDigestMismatch, validateComponents(&components, &linux_files, "linux", "0.1.0"));

    components = base;
    components[0].version = "0.0.9";
    try testing.expectError(error.PrimaryExecutableInvalid, validateComponents(&components, &linux_files, "linux", "0.1.0"));
    try testing.expectError(error.PrimaryExecutableInvalid, validateComponents(&base, &linux_files, "windows", "0.1.0"));

    components = base;
    components[1].license_path = "share/licenses/absent";
    try testing.expectError(error.RipgrepComponentInvalid, validateComponents(&components, &linux_files, "linux", "0.1.0"));
    components = base;
    components[1].revision = null;
    try testing.expectError(error.RipgrepComponentInvalid, validateComponents(&components, &linux_files, "linux", "0.1.0"));

    components = base;
    components[2].source_commit = "abc";
    try testing.expectError(error.TinykgComponentInvalid, validateComponents(&components, &linux_files, "linux", "0.1.0"));
    components = base;
    components[2].provenance_path = null;
    try testing.expectError(error.TinykgComponentInvalid, validateComponents(&components, &linux_files, "linux", "0.1.0"));
    components = base;
    components[2].compat = null;
    try testing.expectError(error.TinykgComponentInvalid, validateComponents(&components, &linux_files, "linux", "0.1.0"));

    // The daemon names its own receipt and comes from the CLI's bundle.
    components = base;
    components[3].provenance_path = "vendor/tinykg/tinykg.provenance.json";
    try testing.expectError(error.TinykgdComponentInvalid, validateComponents(&components, &linux_files, "linux", "0.1.0"));
    components = base;
    components[3].version = "0.3.0";
    try testing.expectError(error.TinykgdComponentInvalid, validateComponents(&components, &linux_files, "linux", "0.1.0"));
    components = base;
    components[3].source_commit = "ffffffffffffffffffffffffffffffffffffffff";
    try testing.expectError(error.TinykgdComponentInvalid, validateComponents(&components, &linux_files, "linux", "0.1.0"));

    components = base;
    components[4].provenance_path = "libexec/metacodes/metacodes-lean-kernel.provenance.json";
    try testing.expectError(error.KernelComponentInvalid, validateComponents(&components, &linux_files, "linux", "0.1.0"));
    components = base;
    components[4].license = null;
    try testing.expectError(error.KernelComponentInvalid, validateComponents(&components, &linux_files, "linux", "0.1.0"));
    components = base;
    components[4].delivery = null;
    try testing.expectError(error.KernelComponentInvalid, validateComponents(&components, &linux_files, "linux", "0.1.0"));
    components = base;
    components[4].delivery = "bundled";
    try testing.expectError(error.KernelComponentInvalid, validateComponents(&components, &linux_files, "linux", "0.1.0"));
    components = base;
    components[4].archive = null;
    try testing.expectError(error.KernelComponentInvalid, validateComponents(&components, &linux_files, "linux", "0.1.0"));
    components = base;
    components[4].archive = .{ .name = "../evil.tar.xz", .sha256 = digest_f, .bytes = 123 };
    try testing.expectError(error.KernelComponentInvalid, validateComponents(&components, &linux_files, "linux", "0.1.0"));
    components = base;
    components[4].archive = .{ .name = "ok.tar.xz", .sha256 = "BAD", .bytes = 123 };
    try testing.expectError(error.KernelComponentInvalid, validateComponents(&components, &linux_files, "linux", "0.1.0"));
    components = base;
    components[4].archive = .{ .name = "ok.tar.xz", .sha256 = digest_f, .bytes = 0 };
    try testing.expectError(error.KernelComponentInvalid, validateComponents(&components, &linux_files, "linux", "0.1.0"));
    components = base;
    components[4].sha256 = "not-hex";
    try testing.expectError(error.InvalidDigest, validateComponents(&components, &linux_files, "linux", "0.1.0"));
    components = base;
    components[0].archive = .{ .name = "a.tar.xz", .sha256 = digest_f, .bytes = 1 };
    try testing.expectError(error.UnknownComponent, validateComponents(&components, &linux_files, "linux", "0.1.0"));
    components = base;
    components[1].delivery = "on_demand";
    try testing.expectError(error.UnknownComponent, validateComponents(&components, &linux_files, "linux", "0.1.0"));

    components = base;
    components[5].path = "bin/rg";
    components[5].sha256 = digest_b;
    try testing.expectError(error.BusyboxComponentInvalid, validateComponents(&components, &linux_files, "linux", "0.1.0"));
    components = base;
    components[5].license_path = "share/licenses/absent";
    try testing.expectError(error.BusyboxComponentInvalid, validateComponents(&components, &linux_files, "linux", "0.1.0"));
    try testing.expectError(error.BusyboxComponentInvalid, validateComponents(base[0..5], &linux_files, "linux", "0.1.0"));
    try testing.expectError(error.BusyboxComponentInvalid, validateComponents(&base, &linux_files, "macos", "0.1.0"));
    try validateComponents(base[0..5], &linux_files, "macos", "0.1.0");

    components = base;
    components[1].name = "fd";
    try testing.expectError(error.UnknownComponent, validateComponents(&components, &linux_files, "linux", "0.1.0"));

    try testing.expectError(error.RipgrepComponentInvalid, validateComponents(&.{ base[0], base[2], base[3], base[4], base[5] }, &linux_files, "linux", "0.1.0"));
    try testing.expectError(error.TinykgComponentInvalid, validateComponents(&.{ base[0], base[1], base[3], base[4], base[5] }, &linux_files, "linux", "0.1.0"));
    try testing.expectError(error.TinykgdComponentInvalid, validateComponents(&.{ base[0], base[1], base[2], base[4], base[5] }, &linux_files, "linux", "0.1.0"));
    try testing.expectError(error.KernelComponentInvalid, validateComponents(&.{ base[0], base[1], base[2], base[3], base[5] }, &linux_files, "linux", "0.1.0"));
    try testing.expectError(error.PrimaryExecutableInvalid, validateComponents(base[1..], &linux_files, "linux", "0.1.0"));
}

test "main bundle manifest stays readable by 0.18.2 UnitManifest schema 2 parser" {
    const Legacy0182UnitManifest = struct {
        schema_version: u32,
        name: []const u8,
        release: struct { version: []const u8, channel: []const u8 = "" },
        source: struct { commit: []const u8 = "", dirty: bool = false } = .{},
        target: struct { id: []const u8 = "" } = .{},
        files: []const FileEntry,
    };
    const components = linuxComponents("0.1.0");
    const manifest = validManifest(&components, &linux_files);
    var buffer: [MAX_EXPECTED_FILES][]const u8 = undefined;
    var storage: PathStorage = undefined;
    try validateManifest(manifest, expectedStable(), linuxExpectedPaths(&buffer, &storage));
    const encoded = try std.json.Stringify.valueAlloc(testing.allocator, manifest, .{ .emit_null_optional_fields = false });
    defer testing.allocator.free(encoded);
    const parsed = try std.json.parseFromSlice(Legacy0182UnitManifest, testing.allocator, encoded, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    try testing.expectEqual(@as(u32, 2), parsed.value.schema_version);
    try testing.expectEqualStrings("metacodes-cli", parsed.value.name);
    try testing.expectEqualStrings("0.1.0", parsed.value.release.version);
    try testing.expectEqualStrings("stable", parsed.value.release.channel);
    try testing.expectEqualStrings("x86_64-linux-gnu", parsed.value.target.id);
    try testing.expectEqual(linux_files.len, parsed.value.files.len);
    var bad = manifest;
    bad.schema_version = 3;
    const bad_encoded = try std.json.Stringify.valueAlloc(testing.allocator, bad, .{ .emit_null_optional_fields = false });
    defer testing.allocator.free(bad_encoded);
    const bad_parsed = try std.json.parseFromSlice(Legacy0182UnitManifest, testing.allocator, bad_encoded, .{ .ignore_unknown_fields = true });
    defer bad_parsed.deinit();
    try testing.expect(bad_parsed.value.schema_version != 2);
}

test "compatibility rules each have their own error" {
    const components = linuxComponents("0.1.0");
    const base = validManifest(&components, &linux_files);
    try validateCompatibility(base);

    var m = base;
    const wrong_series = [_]Requirement{.{ .component = "tinykg", .cli_version = "0.3.x", .storage_format_version = "3", .store_schema_version = "3" }};
    m.compatibility.requires = &wrong_series;
    try testing.expectError(error.RequiresMismatch, validateCompatibility(m));

    m = base;
    const wrong_schema = [_]Requirement{.{ .component = "tinykg", .cli_version = "0.2.x", .storage_format_version = "4", .store_schema_version = "3" }};
    m.compatibility.requires = &wrong_schema;
    try testing.expectError(error.RequiresMismatch, validateCompatibility(m));

    m = base;
    const no_requirement = [_]Requirement{};
    m.compatibility.requires = &no_requirement;
    try testing.expectError(error.RequiresMismatch, validateCompatibility(m));

    m = base;
    const wrong_fails = [_]Effect{.{ .component = "tinykg", .effect = "x" }};
    m.compatibility.fails_without = &wrong_fails;
    try testing.expectError(error.FailsWithoutMismatch, validateCompatibility(m));

    m = base;
    const only_tinykg = [_]Effect{degraded_without[0]};
    m.compatibility.degraded_without = &only_tinykg;
    try testing.expectError(error.DegradedWithoutMismatch, validateCompatibility(m));

    m = base;
    const repeated = [_]Effect{ degraded_without[0], degraded_without[1], degraded_without[2], degraded_without[2] };
    m.compatibility.degraded_without = &repeated;
    try testing.expectError(error.DegradedWithoutMismatch, validateCompatibility(m));

    m = base;
    const unknown = [_]Effect{.{ .component = "fd", .effect = "x" }};
    m.compatibility.degraded_without = &unknown;
    try testing.expectError(error.CompatibilityUnknownComponent, validateCompatibility(m));
}

test "the expected file list is sorted and target-specific" {
    var buffer: [MAX_EXPECTED_FILES][]const u8 = undefined;
    var storage: PathStorage = undefined;
    const linux = expectedFiles("linux", "share/doc/CHANGELOG-0.1.0.md", true, .off, &buffer, &storage);
    try testing.expectEqual(MAX_EXPECTED_FILES - 1, linux.len);
    for (linux[1..], 0..) |path, index| try testing.expect(std.mem.order(u8, linux[index], path) == .lt);
    try testing.expectEqualStrings("bin/busybox", linux[0]);
    try testing.expectEqualStrings("bin/metacodes", linux[1]);
    for (linux, linux_files) |path, file| try testing.expectEqualStrings(file.path, path);
    var windows_buffer: [MAX_EXPECTED_FILES][]const u8 = undefined;
    var windows_storage: PathStorage = undefined;
    const windows = expectedFiles("windows", "share/doc/CHANGELOG-0.1.0.md", true, .off, &windows_buffer, &windows_storage);
    try testing.expectEqual(MAX_EXPECTED_FILES - 2, windows.len);
    try testing.expectEqualStrings("bin/busybox.exe", windows[0]);
    try testing.expectEqualStrings("bin/metacodes.exe", windows[1]);
    for (windows) |path| try testing.expect(std.mem.indexOf(u8, path, "fs-helper") == null);
    for (windows) |path| try testing.expect(std.mem.indexOf(u8, path, "lean-kernel") == null);
    for (windows) |path| try testing.expect(std.mem.indexOf(u8, path, "lean4-LICENSE") == null);
    for (linux) |path| try testing.expect(std.mem.indexOf(u8, path, "lean-kernel") == null);
    try testing.expectEqualStrings("vendor/tinykg/tinykgd.exe", windows[windows.len - 2]);
    var macos_buffer: [MAX_EXPECTED_FILES][]const u8 = undefined;
    var macos_storage: PathStorage = undefined;
    const macos = expectedFiles("macos", "share/doc/CHANGELOG-0.1.0.md", true, .off, &macos_buffer, &macos_storage);
    try testing.expectEqual(MAX_EXPECTED_FILES - 3, macos.len);
    for (macos) |path| try testing.expect(std.mem.indexOf(u8, path, "busybox") == null);
}

test "the expected lean archive file list is sorted and target-specific" {
    var linux_buf: [MAX_LEAN_EXPECTED_FILES][]const u8 = undefined;
    var linux_storage: [3][MAX_COMPONENT_PATH]u8 = undefined;
    const linux = expectedLeanFiles("linux", &linux_buf, &linux_storage);
    try testing.expectEqual(@as(usize, MAX_LEAN_EXPECTED_FILES), linux.len);
    for (linux[1..], 0..) |path, index| try testing.expect(std.mem.order(u8, linux[index], path) == .lt);
    try testing.expectEqualStrings("libexec/metacodes/metacodes-lean-kernel", linux[0]);
    try testing.expectEqualStrings("libexec/metacodes/metacodes-lean-kernel.build-receipt.json", linux[1]);
    try testing.expectEqualStrings("libexec/metacodes/metacodes-lean-kernel.provenance.json", linux[2]);
    try testing.expectEqualStrings("share/licenses/gmp-COPYING.LESSERv3", linux[3]);
    try testing.expectEqualStrings("share/licenses/libuv-LICENSE-extra", linux[linux.len - 1]);

    var win_buf: [MAX_LEAN_EXPECTED_FILES][]const u8 = undefined;
    var win_storage: [3][MAX_COMPONENT_PATH]u8 = undefined;
    const windows = expectedLeanFiles("windows", &win_buf, &win_storage);
    try testing.expectEqual(@as(usize, MAX_LEAN_EXPECTED_FILES), windows.len);
    try testing.expectEqualStrings("libexec/metacodes/metacodes-lean-kernel.exe", windows[0]);
    try testing.expectEqualStrings("libexec/metacodes/metacodes-lean-kernel.exe.build-receipt.json", windows[1]);
    try testing.expectEqualStrings("libexec/metacodes/metacodes-lean-kernel.exe.provenance.json", windows[2]);
}

test "embedded and off tui layouts validate notices and forbid a separate binary" {
    var storage: PathStorage = undefined;
    var off_buffer: [MAX_EXPECTED_FILES][]const u8 = undefined;
    const off = expectedFiles("linux", "share/doc/CHANGELOG-0.1.0.md", true, .off, &off_buffer, &storage);
    try testing.expectEqual(MAX_EXPECTED_FILES - 1, off.len);
    try testing.expect(indexOfPath(off, "bin/metacodes-tui") == null);
    try testing.expect(indexOfPath(off, tui_notices_path) == null);

    var embedded_buffer: [MAX_EXPECTED_FILES][]const u8 = undefined;
    const embedded = expectedFiles("linux", "share/doc/CHANGELOG-0.1.0.md", true, .embedded, &embedded_buffer, &storage);
    try testing.expectEqual(MAX_EXPECTED_FILES, embedded.len);
    for (embedded[1..], 0..) |path, index| try testing.expect(std.mem.order(u8, embedded[index], path) == .lt);
    try testing.expect(indexOfPath(embedded, "bin/metacodes-tui") == null);
    try testing.expect(indexOfPath(embedded, tui_notices_path) != null);

    var embedded_files: [linux_files.len + 1]FileEntry = undefined;
    for (linux_files, 0..) |file, index| embedded_files[index] = file;
    embedded_files[linux_files.len] = .{ .path = tui_notices_path, .sha256 = digest_a };
    std.mem.sort(FileEntry, &embedded_files, {}, struct {
        fn less(_: void, lhs: FileEntry, rhs: FileEntry) bool {
            return std.mem.order(u8, lhs.path, rhs.path) == .lt;
        }
    }.less);

    var with_separate_files: [linux_files.len + 2]FileEntry = undefined;
    for (embedded_files, 0..) |file, index| with_separate_files[index] = file;
    with_separate_files[embedded_files.len] = .{ .path = "bin/metacodes-tui", .sha256 = digest_a };
    std.mem.sort(FileEntry, &with_separate_files, {}, struct {
        fn less(_: void, lhs: FileEntry, rhs: FileEntry) bool {
            return std.mem.order(u8, lhs.path, rhs.path) == .lt;
        }
    }.less);

    try validateFiles(&embedded_files, embedded);
    try testing.expectError(error.MissingFile, validateFiles(&linux_files, embedded));
    try testing.expectError(error.UnexpectedFile, validateFiles(&with_separate_files, embedded));
    try validateFiles(&linux_files, off);
    try testing.expectError(error.UnexpectedFile, validateFiles(&embedded_files, off));
    try testing.expectError(error.UnexpectedFile, validateFiles(&with_separate_files, off));

    var windows_buffer: [MAX_EXPECTED_FILES][]const u8 = undefined;
    const windows_embedded = expectedFiles("windows", "share/doc/CHANGELOG-0.1.0.md", true, .embedded, &windows_buffer, &storage);
    try testing.expect(indexOfPath(windows_embedded, "bin/metacodes-tui.exe") == null);
    try testing.expect(indexOfPath(windows_embedded, tui_notices_path) != null);

    var win_base_files: [linux_files.len - 1]FileEntry = undefined;
    var win_count: usize = 0;
    for (linux_files) |file| {
        if (std.mem.eql(u8, file.path, "bin/metacodes-fs-helper")) continue;
        var entry = file;
        const renames_tui = [_][2][]const u8{
            .{ "bin/metacodes", "bin/metacodes.exe" },
            .{ "bin/rg", "bin/rg.exe" },
            .{ "bin/busybox", "bin/busybox.exe" },
            .{ "vendor/tinykg/tinykg", "vendor/tinykg/tinykg.exe" },
            .{ "vendor/tinykg/tinykgd", "vendor/tinykg/tinykgd.exe" },
        };
        for (renames_tui) |rename| if (std.mem.eql(u8, file.path, rename[0])) {
            entry.path = rename[1];
        };
        win_base_files[win_count] = entry;
        win_count += 1;
    }
    var win_embedded_files: [win_base_files.len + 1]FileEntry = undefined;
    @memcpy(win_embedded_files[0..win_base_files.len], &win_base_files);
    win_embedded_files[win_base_files.len] = .{ .path = tui_notices_path, .sha256 = digest_a };
    std.mem.sort(FileEntry, &win_base_files, {}, struct {
        fn less(_: void, lhs: FileEntry, rhs: FileEntry) bool {
            return std.mem.order(u8, lhs.path, rhs.path) == .lt;
        }
    }.less);
    std.mem.sort(FileEntry, &win_embedded_files, {}, struct {
        fn less(_: void, lhs: FileEntry, rhs: FileEntry) bool {
            return std.mem.order(u8, lhs.path, rhs.path) == .lt;
        }
    }.less);
    var win_with_tui_exe: [win_embedded_files.len + 1]FileEntry = undefined;
    @memcpy(win_with_tui_exe[0..win_embedded_files.len], &win_embedded_files);
    win_with_tui_exe[win_embedded_files.len] = .{ .path = "bin/metacodes-tui.exe", .sha256 = digest_a };
    std.mem.sort(FileEntry, &win_with_tui_exe, {}, struct {
        fn less(_: void, lhs: FileEntry, rhs: FileEntry) bool {
            return std.mem.order(u8, lhs.path, rhs.path) == .lt;
        }
    }.less);
    try validateFiles(&win_embedded_files, windows_embedded);
    try testing.expectError(error.MissingFile, validateFiles(&win_base_files, windows_embedded));
    try testing.expectError(error.UnexpectedFile, validateFiles(&win_with_tui_exe, windows_embedded));
}
