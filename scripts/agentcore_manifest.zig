const std = @import("std");
const builtin = @import("builtin");
const abi_types = @import("metask_agentcore_types");
const common = @import("manifest_common.zig");
const binary = @import("agentcore_binary.zig");
const contract = @import("agentcore_manifest_contract");
const bundle_sources = @import("agentcore_bundle_sources");

const FileEntry = struct {
    path: []const u8,
    sha256: []const u8,
};

/// An executable the bundled tools spawn at run time. Shipping it as a
/// manifest asset closes the Glob/Grep dependency loop: the Host that
/// redistributes the bundle also receives the executable and its pin,
/// instead of relying on ambient rg installations.
const RuntimeAsset = struct {
    name: []const u8,
    version: []const u8,
    revision: []const u8,
    path: []const u8,
    upstream: []const u8,
    license: []const u8,
    role: []const u8,
};

/// Upstream identity of the vendored ripgrep set, read from the repository's
/// pin authority (vendor/ripgrep/manifest.json) so the bundle manifest cannot
/// drift from the staged binary's provenance.
const RipgrepPin = struct {
    upstream_release: []const u8,
    upstream_revision: []const u8,
    source_repository: []const u8,
    license: []const u8,
};

const Manifest = struct {
    schema_version: u32 = 1,
    vendor: []const u8 = "metask",
    name: []const u8 = "agentcore",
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
    link: struct {
        requires_c_runtime: bool = true,
        system_libraries: []const []const u8,
        system_frameworks: []const []const u8,
    },
    contract: struct {
        binary_abi_status: []const u8 = "experimental",
        binary_abi_version: u32 = abi_types.ABI_VERSION_V1,
        binary_abi_revision: u32 = abi_types.ABI_REVISION,
        binary_abi_table_size: u32 = @sizeOf(abi_types.ApiV1),
    },
    shared_library: SharedLibrary,
    runtime_assets: []const RuntimeAsset,
    files: []const FileEntry,
};

/// The bundle's shared library for Hosts that load one at run time (#182):
/// the file (also pinned in `files`), its only ABI export, its own load name,
/// and the system libraries the loader must find.
const SharedLibrary = struct {
    path: []const u8,
    entry_point: []const u8 = "metask_agentcore_get_api",
    install_name: ?[]const u8,
    needed: []const []const u8,
};

const SourceIdentity = common.SourceIdentity;

pub fn main(init: std.process.Init) !void {
    const allocator = init.arena.allocator();
    var args = std.process.Args.iterateAllocator(init.minimal.args, allocator) catch
        return error.InvalidArguments;
    defer args.deinit();
    _ = args.next();

    const bundle_root = args.next() orelse return usage();
    const resolved_target = args.next() orelse return usage();
    const architecture = args.next() orelse return usage();
    const os = args.next() orelse return usage();
    const abi = args.next() orelse return usage();
    const optimize = args.next() orelse return usage();
    const strip_text = args.next() orelse return usage();
    const library_file = args.next() orelse return usage();
    const shared_file = args.next() orelse return usage();
    const formal_kernel_sha256 = args.next();
    const project_kernel_sha256 = if (formal_kernel_sha256 != null)
        args.next() orelse return usage()
    else
        null;
    if (args.next() != null) return usage();

    if (bundle_root.len == 0 or resolved_target.len == 0 or architecture.len == 0 or
        os.len == 0 or abi.len == 0 or optimize.len == 0 or library_file.len == 0 or
        shared_file.len == 0)
        return error.EmptyMetadata;
    const has_lean_kernels = formal_kernel_sha256 != null;
    if (formal_kernel_sha256) |pin| if (!isLowerSha256(pin)) return error.InvalidKernelPin;
    if (project_kernel_sha256) |pin| if (!isLowerSha256(pin)) return error.InvalidKernelPin;
    const strip = parseBool(strip_text) orelse return error.InvalidBoolean;

    const source = try common.sourceIdentity(allocator, init.io, "AgentCore manifest");
    const sdk_version_bytes = try std.Io.Dir.cwd().readFileAlloc(
        init.io,
        "sdk/VERSION",
        allocator,
        .limited(256),
    );
    const sdk_version = std.mem.trim(u8, sdk_version_bytes, " \r\n\t");
    const version = try packageVersion(allocator, sdk_version, source);
    if (version.len > 32) return error.PackageVersionTooLong;
    const target_id = try common.packageTargetId(allocator, architecture, os, abi);
    const rust_target = try rustTarget(architecture, os, abi);
    const no_link_inputs = [_][]const u8{};
    const windows_libraries = [_][]const u8{ "advapi32", "crypt32", "ws2_32" };
    const system_libraries: []const []const u8 = if (std.mem.eql(u8, os, "windows"))
        &windows_libraries
    else
        &no_link_inputs;
    const system_frameworks: []const []const u8 = &no_link_inputs;
    const ripgrep_rel: []const u8 = if (std.mem.eql(u8, os, "windows")) "bin/rg.exe" else "bin/rg";
    const sandbox_helper_rel: []const u8 = if (std.mem.eql(u8, os, "windows")) "bin/metacodes-fs-helper.exe" else "bin/metacodes-fs-helper";
    const ripgrep_pin = try loadRipgrepPin(allocator, init.io);
    const readme = try renderReadme(
        allocator,
        version,
        target_id,
        resolved_target,
        rust_target,
        source.commit,
        ripgrep_rel,
        ripgrep_pin.upstream_release,
        shared_file,
        has_lean_kernels,
    );
    const zon = try renderZon(allocator, version);
    const cargo = try renderCargoToml(allocator, version);
    const cargo_lock = try renderCargoLock(allocator, version);
    const rust_link_config = try renderRustLinkConfig(allocator, rust_target, system_libraries, system_frameworks);
    const generated = std.EnumArray(GeneratedFile, []const u8).init(.{
        .readme = readme,
        .zig_package = zon,
        .cargo_manifest = cargo,
        .cargo_lock = cargo_lock,
        .rust_link_config = rust_link_config,
    });
    for (std.enums.values(GeneratedFile)) |file|
        try common.writeBundleFile(allocator, init.io, bundle_root, file.bundlePath(), generated.get(file));

    const library_rel = try std.fmt.allocPrint(allocator, "lib/{s}", .{library_file});
    const shared_rel = try std.fmt.allocPrint(allocator, "lib/{s}", .{shared_file});
    const shared_bytes = try std.Io.Dir.cwd().readFileAlloc(
        init.io,
        try std.fs.path.join(allocator, &.{ bundle_root, shared_rel }),
        allocator,
        .limited(1024 * 1024 * 1024),
    );
    const shared_image = try binary.read(allocator, shared_bytes);
    const target_paths = [_][]const u8{ library_rel, shared_rel, ripgrep_rel, sandbox_helper_rel };
    var relative_paths: std.ArrayList([]const u8) = .empty;
    try relative_paths.appendSlice(allocator, &target_paths);
    try relative_paths.appendSlice(allocator, &contract.fixed_artifact_files);
    try relative_paths.appendSlice(allocator, contract.runnerRuntimeFiles(os));
    if (has_lean_kernels) try relative_paths.appendSlice(allocator, contract.leanKernelFiles(os));
    const digests = try allocator.alloc([64]u8, relative_paths.items.len);
    const files = try allocator.alloc(FileEntry, relative_paths.items.len);
    for (relative_paths.items, 0..) |relative_path, index| {
        const installed_path = try std.fs.path.join(allocator, &.{ bundle_root, relative_path });
        digests[index] = std.fmt.bytesToHex(try common.fileSha256(init.io, installed_path), .lower);
        files[index] = .{ .path = relative_path, .sha256 = &digests[index] };
    }
    if (has_lean_kernels) {
        const lean_files = contract.leanKernelFiles(os);
        try verifyPinnedKernel(allocator, init.io, bundle_root, files, lean_files[0], lean_files[1], formal_kernel_sha256.?);
        try verifyPinnedKernel(allocator, init.io, bundle_root, files, lean_files[3], lean_files[4], project_kernel_sha256.?);
    }

    const manifest = Manifest{
        .version = version,
        .source = .{
            .commit = source.commit,
            .dirty = source.dirty,
        },
        .toolchain = .{ .zig_version = builtin.zig_version_string },
        .target = .{
            .id = target_id,
            .architecture = architecture,
            .os = os,
            .abi = abi,
            .zig_target = resolved_target,
            .rust_target = rust_target,
        },
        .build = .{
            .optimize = optimize,
            .strip = strip,
        },
        .link = .{
            .system_libraries = system_libraries,
            .system_frameworks = system_frameworks,
        },
        .contract = .{},
        .shared_library = .{
            .path = shared_rel,
            .install_name = shared_image.install_name,
            .needed = shared_image.needed,
        },
        .runtime_assets = &.{.{
            .name = "ripgrep",
            .version = ripgrep_pin.upstream_release,
            .revision = ripgrep_pin.upstream_revision,
            .path = ripgrep_rel,
            .upstream = ripgrep_pin.source_repository,
            .license = ripgrep_pin.license,
            .role = "bundled workspace search executable",
        }},
        .files = files,
    };
    const json = try std.json.Stringify.valueAlloc(allocator, manifest, .{ .whitespace = .indent_2 });
    const json_with_newline = try std.fmt.allocPrint(allocator, "{s}\n", .{json});
    const manifest_path = try std.fs.path.join(allocator, &.{ bundle_root, "manifest.json" });
    try common.writeAtomic(init.io, manifest_path, json_with_newline);
}

const GeneratedFile = enum {
    readme,
    zig_package,
    cargo_manifest,
    cargo_lock,
    rust_link_config,

    fn bundlePath(file: GeneratedFile) []const u8 {
        return switch (file) {
            .readme => "README.md",
            .zig_package => "bindings/zig/build.zig.zon",
            .cargo_manifest => "bindings/rust/Cargo.toml",
            .cargo_lock => "bindings/rust/Cargo.lock",
            .rust_link_config => "bindings/rust/link.cfg",
        };
    }
};

fn usage() error{InvalidArguments} {
    std.debug.print(
        "usage: agentcore-manifest <bundle-root> <target> <arch> <os> <abi> <optimize> <strip> <library-file> <shared-library-file> [<formal-kernel-sha256> <project-kernel-sha256>]\n",
        .{},
    );
    return error.InvalidArguments;
}

fn isLowerSha256(value: []const u8) bool {
    if (value.len != 64) return false;
    for (value) |byte| {
        if (!std.ascii.isDigit(byte) and !(byte >= 'a' and byte <= 'f')) return false;
    }
    return true;
}

fn verifyPinnedKernel(
    allocator: std.mem.Allocator,
    io: std.Io,
    bundle_root: []const u8,
    files: []const FileEntry,
    binary_rel: []const u8,
    provenance_rel: []const u8,
    expected_sha256: []const u8,
) !void {
    const actual_sha256 = for (files) |entry| {
        if (std.mem.eql(u8, entry.path, binary_rel)) break entry.sha256;
    } else return error.MissingKernelFile;
    if (!std.mem.eql(u8, actual_sha256, expected_sha256)) return error.KernelDigestMismatch;
    const provenance_path = try std.fs.path.join(allocator, &.{ bundle_root, provenance_rel });
    const provenance_bytes = try std.Io.Dir.cwd().readFileAlloc(io, provenance_path, allocator, .limited(64 * 1024));
    const parsed = try std.json.parseFromSliceLeaky(struct {
        binary_sha256: []const u8,
    }, allocator, provenance_bytes, .{
        .ignore_unknown_fields = true,
    });
    if (!std.mem.eql(u8, parsed.binary_sha256, expected_sha256)) return error.InvalidKernelProvenance;
}

fn parseBool(value: []const u8) ?bool {
    if (std.mem.eql(u8, value, "true")) return true;
    if (std.mem.eql(u8, value, "false")) return false;
    return null;
}

fn loadRipgrepPin(allocator: std.mem.Allocator, io: std.Io) !RipgrepPin {
    const bytes = try std.Io.Dir.cwd().readFileAlloc(
        io,
        "vendor/ripgrep/manifest.json",
        allocator,
        .limited(64 * 1024),
    );
    return parseRipgrepPin(allocator, bytes);
}

fn parseRipgrepPin(allocator: std.mem.Allocator, bytes: []const u8) !RipgrepPin {
    const parsed = try std.json.parseFromSliceLeaky(RipgrepPin, allocator, bytes, .{
        .ignore_unknown_fields = true,
    });
    if (parsed.upstream_release.len == 0 or parsed.upstream_revision.len == 0 or
        parsed.source_repository.len == 0 or parsed.license.len == 0)
        return error.InvalidRipgrepPin;
    return parsed;
}

fn packageVersion(allocator: std.mem.Allocator, sdk_version: []const u8, source: SourceIdentity) ![]const u8 {
    if (sdk_version.len == 0) return error.InvalidSdkVersion;
    const parsed = std.SemanticVersion.parse(sdk_version) catch return error.InvalidSdkVersion;
    if (parsed.build != null) return error.InvalidSdkVersion;
    // Between releases `-dev`, and a release is final: scripts/agentcore_contract.py
    // accepts these two shapes and nothing else.
    if (parsed.pre) |pre| if (!std.mem.eql(u8, pre, "dev")) return error.InvalidSdkVersion;

    if (parsed.pre == null) return allocator.dupe(u8, sdk_version);

    const commit_short = source.commit[0..12];
    return if (source.dirty)
        std.fmt.allocPrint(allocator, "{s}+{s}.dirty", .{ sdk_version, commit_short })
    else
        std.fmt.allocPrint(allocator, "{s}+{s}", .{ sdk_version, commit_short });
}

fn rustTarget(architecture: []const u8, os: []const u8, abi: []const u8) ![]const u8 {
    if (std.mem.eql(u8, architecture, "x86_64") and std.mem.eql(u8, os, "windows")) {
        if (std.mem.eql(u8, abi, "msvc")) return "x86_64-pc-windows-msvc";
        if (std.mem.eql(u8, abi, "gnu")) return "x86_64-pc-windows-gnu";
    }
    if (std.mem.eql(u8, architecture, "aarch64") and std.mem.eql(u8, os, "windows")) {
        if (std.mem.eql(u8, abi, "msvc")) return "aarch64-pc-windows-msvc";
        if (std.mem.eql(u8, abi, "gnu")) return "aarch64-pc-windows-gnullvm";
    }
    if (std.mem.eql(u8, architecture, "x86_64") and std.mem.eql(u8, os, "linux") and std.mem.eql(u8, abi, "gnu"))
        return "x86_64-unknown-linux-gnu";
    if (std.mem.eql(u8, architecture, "aarch64") and std.mem.eql(u8, os, "linux") and std.mem.eql(u8, abi, "gnu"))
        return "aarch64-unknown-linux-gnu";
    if (std.mem.eql(u8, architecture, "x86_64") and std.mem.eql(u8, os, "macos"))
        return "x86_64-apple-darwin";
    if (std.mem.eql(u8, architecture, "aarch64") and std.mem.eql(u8, os, "macos"))
        return "aarch64-apple-darwin";
    return error.UnsupportedAgentCoreTarget;
}

fn renderReadme(
    allocator: std.mem.Allocator,
    version: []const u8,
    target: []const u8,
    zig_target: []const u8,
    rust_target: []const u8,
    commit: []const u8,
    ripgrep_rel: []const u8,
    ripgrep_version: []const u8,
    shared_file: []const u8,
    has_lean_kernels: bool,
) ![]const u8 {
    const lean_kernel_note = if (has_lean_kernels)
        "The Lean governance checkers (`libexec/metacodes/metacodes-formal-kernel`\nand `libexec/metacodes/metacodes-project-kernel`, `.exe` on Windows) ship\nwith this bundle alongside their provenance sidecars and runtime licenses\nunder `licenses/`, pinned into `bin/metacodes-runner` and `files`."
    else
        "The Lean governance checkers are separate optional executables, as for\nother AgentCore hosts; this SDK bundle does not include them.";
    return std.fmt.allocPrint(allocator,
        \\# metask-agentcore {s}
        \\
        \\Target: `{s}`
        \\Producer Zig target: `{s}`
        \\Required Cargo target: `{s}`
        \\Source commit: `{s}`
        \\
        \\C and C++ consumers include `<metask/agentcore.h>` and link the static library in `lib/`.
        \\Zig consumers use the package in `bindings/zig` and import `metask_agentcore`.
        \\Rust consumers use the raw `metask-agentcore-sys` crate in `bindings/rust`.
        \\Hosts that load a library at run time (Python `ctypes`, Node FFI, JNA, .NET P/Invoke) load
        \\`lib/{s}` and resolve `metask_agentcore_get_api`, its only ABI export.
        \\`shared_library` in `manifest.json` records its path, load name and the system libraries it
        \\needs; keep it loaded while any Runtime it created exists.
        \\
        \\`{s}` is the manifest-pinned ripgrep {s} runtime asset (upstream official release
        \\binary, MIT OR Unlicense; MIT text at `bin/ripgrep-LICENSE-MIT`, declaration in
        \\`runtime_assets` in `manifest.json`). Hosts can invoke the bundled executable directly; installations
        \\on `PATH` also resolve.
        \\
        \\`bin/metacodes-fs-helper` (`.exe` on Windows) is the trusted native filesystem
        \\executor, built from this same revision and pinned in `files`. For sandboxed
        \\file tools on Linux/macOS, deploy it next to the Host executable or set
        \\`METACODES_SANDBOX_HELPER` to its absolute path. An enabled sandbox refuses
        \\the operation if the helper or platform backend cannot run; it never opens
        \\the target on the Host as a fallback. Windows has no sandbox backend.
        \\
        \\`bin/metacodes-runner` (`.exe` on Windows) is the headless runner built
        \\from this source commit with the release layout. Keep the complete bundle
        \\layout: its TinyKG client, daemon and provenance receipts are under
        \\`vendor/tinykg`, with their license under `licenses`. Linux and Windows
        \\also carry the pinned BusyBox beside the runner and its license.
        \\{s}
        \\
        \\The ABI is experimental and requires an exact revision match. Ownership, lifetime, concurrency,
        \\and failure contracts are defined by `doc/AGENTCORE_BINARY_ABI.md` at the source commit above.
        \\Revision {d} of ABI v{d} exposes one {d}-byte root plus {d} mandatory tables ({s}).
        \\It has no capability negotiation and no independent public Completion client.
        \\A Session may carry a prompt profile (Host edits of the named system-prompt sections, with
        \\governance sections locked) and per-Run context blocks; see the ABI document.
        \\The public header and bindings expose the complete Skill catalog resource contract: 16 MiB per
        \\file, 32 MiB/1024 files/4096 entries per Skill, 64 MiB/16384 files/1024 slots per catalog,
        \\65536 traversal entries, depth 64, 4096-byte relative paths, a 4 MiB descriptor, and
        \\256 MiB of retained catalog snapshots per Runtime. `invalid_resource` issues carry a typed
        \\reason; a single invalid Skill degrades the catalog without removing valid siblings.
        \\
    , .{
        version,
        target,
        zig_target,
        rust_target,
        commit,
        shared_file,
        ripgrep_rel,
        ripgrep_version,
        lean_kernel_note,
        abi_types.ABI_REVISION,
        abi_types.ABI_VERSION_V1,
        @sizeOf(abi_types.ApiV1),
        abi_tables.count,
        abi_tables.names,
    });
}

/// The root's mandatory table pointers, read from the type the library exports
/// so the bundle README cannot fall behind a new table or a new revision.
const abi_tables = blk: {
    var count: usize = 0;
    var names: []const u8 = "";
    for (@typeInfo(abi_types.ApiV1).@"struct".fields) |field| {
        if (@typeInfo(field.type) != .optional) continue;
        const child = @typeInfo(@typeInfo(field.type).optional.child);
        if (child != .pointer or @typeInfo(child.pointer.child) != .@"struct") continue;
        names = names ++ (if (count == 0) "`" else ", `") ++ field.name ++ "`";
        count += 1;
    }
    break :blk .{ .count = count, .names = names };
};

fn renderZon(allocator: std.mem.Allocator, version: []const u8) ![]const u8 {
    return std.fmt.allocPrint(allocator,
        \\.{{
        \\    .name = .metask_agentcore,
        \\    .version = "{s}",
        \\    .fingerprint = 0xd94cf2aa2005a43c,
        \\    .minimum_zig_version = "0.16.0",
        \\    .paths = .{{ "build.zig", "build.zig.zon", "src" }},
        \\    .dependencies = .{{}},
        \\}}
        \\
    , .{version});
}

fn renderCargoToml(allocator: std.mem.Allocator, version: []const u8) ![]const u8 {
    return std.fmt.allocPrint(allocator,
        \\[package]
        \\name = "metask-agentcore-sys"
        \\version = "{s}"
        \\edition = "2021"
        \\links = "metask_agentcore"
        \\build = "build.rs"
        \\publish = false
        \\
        \\[lib]
        \\path = "src/lib.rs"
        \\
    , .{version});
}

fn renderCargoLock(allocator: std.mem.Allocator, version: []const u8) ![]const u8 {
    return std.fmt.allocPrint(allocator,
        \\# This file is automatically @generated by Cargo.
        \\# It is not intended for manual editing.
        \\version = 4
        \\
        \\[[package]]
        \\name = "metask-agentcore-sys"
        \\version = "{s}"
        \\
    , .{version});
}

fn renderRustLinkConfig(
    allocator: std.mem.Allocator,
    rust_target: []const u8,
    system_libraries: []const []const u8,
    system_frameworks: []const []const u8,
) ![]const u8 {
    var output: std.Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    try output.writer.print("target={s}\n", .{rust_target});
    for (system_libraries) |library|
        try output.writer.print("library={s}\n", .{library});
    for (system_frameworks) |framework|
        try output.writer.print("framework={s}\n", .{framework});
    return output.toOwnedSlice();
}

test "ripgrep pin parses the vendor manifest identity and rejects empty fields" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const pin = try parseRipgrepPin(arena.allocator(),
        \\{"artifacts":[],"bundle_schema":"metacodes.ripgrep-bundle/v1",
        \\ "license":"MIT OR Unlicense","source_repository":"https://github.com/BurntSushi/ripgrep",
        \\ "upstream_release":"15.2.0","upstream_revision":"e89fff89ac"}
    );
    try std.testing.expectEqualStrings("15.2.0", pin.upstream_release);
    try std.testing.expectEqualStrings("e89fff89ac", pin.upstream_revision);
    try std.testing.expectError(error.InvalidRipgrepPin, parseRipgrepPin(
        arena.allocator(),
        \\{"license":"","source_repository":"x","upstream_release":"y","upstream_revision":"z"}
        ,
    ));
}

test "the bundle README states the current ABI revision, root size and tables" {
    const allocator = std.testing.allocator;
    const readme = try renderReadme(allocator, "1.2.3", "t", "zt", "rt", "c", "bin/rg", "15", "lib.so", true);
    defer allocator.free(readme);
    const revision_line = try std.fmt.allocPrint(allocator, "Revision {d} of ABI v{d} exposes one {d}-byte root plus {d} mandatory tables", .{
        abi_types.ABI_REVISION,
        abi_types.ABI_VERSION_V1,
        @sizeOf(abi_types.ApiV1),
        @typeInfo(abi_types.ApiV1).@"struct".fields.len - 5,
    });
    defer allocator.free(revision_line);
    try std.testing.expect(std.mem.indexOf(u8, readme, revision_line) != null);
    try std.testing.expect(std.mem.indexOf(u8, readme, "libexec/metacodes/metacodes-formal-kernel") != null);
    for ([_][]const u8{ "`runtime`", "`session`", "`session_control`", "`skill`", "`mcp`", "`goal`", "`team`" }) |table|
        try std.testing.expect(std.mem.indexOf(u8, readme, table) != null);

    const readme_without_lean = try renderReadme(allocator, "1.2.3", "t", "zt", "rt", "c", "bin/rg", "15", "lib.so", false);
    defer allocator.free(readme_without_lean);
    try std.testing.expect(std.mem.indexOf(u8, readme_without_lean, "libexec/metacodes/metacodes-formal-kernel") == null);
}

test "strict boolean parser" {
    try std.testing.expectEqual(true, parseBool("true").?);
    try std.testing.expectEqual(false, parseBool("false").?);
    try std.testing.expect(parseBool("TRUE") == null);
}

test "package version is derived from sdk version and source identity" {
    const allocator = std.testing.allocator;
    const clean = SourceIdentity{
        .commit = "0123456789abcdef0123456789abcdef01234567",
        .dirty = false,
    };
    const clean_version = try packageVersion(allocator, "0.1.0-dev", clean);
    defer allocator.free(clean_version);
    try std.testing.expectEqualStrings("0.1.0-dev+0123456789ab", clean_version);

    const stable_version = try packageVersion(allocator, "0.1.0", clean);
    defer allocator.free(stable_version);
    try std.testing.expectEqualStrings("0.1.0", stable_version);

    var dirty = clean;
    dirty.dirty = true;
    const dirty_version = try packageVersion(allocator, "0.1.0-dev", dirty);
    defer allocator.free(dirty_version);
    try std.testing.expectEqualStrings("0.1.0-dev+0123456789ab.dirty", dirty_version);
    const dirty_stable_version = try packageVersion(allocator, "0.1.0", dirty);
    defer allocator.free(dirty_stable_version);
    try std.testing.expectEqualStrings("0.1.0", dirty_stable_version);
    try std.testing.expectError(error.InvalidSdkVersion, packageVersion(allocator, "0.1.0+local", clean));
    try std.testing.expectError(error.InvalidSdkVersion, packageVersion(allocator, "0.1.0-rc.1", clean));
}

test "generated development versions fit the Zig package limit" {
    const allocator = std.testing.allocator;
    const source = SourceIdentity{
        .commit = "0123456789abcdef0123456789abcdef01234567",
        .dirty = true,
    };
    const version = try packageVersion(allocator, "0.1.0-dev", source);
    defer allocator.free(version);
    try std.testing.expect(version.len <= 32);
}

test "Windows ARM64 targets project to supported Rust targets" {
    try std.testing.expectEqualStrings(
        "aarch64-pc-windows-msvc",
        try rustTarget("aarch64", "windows", "msvc"),
    );
    try std.testing.expectEqualStrings(
        "aarch64-pc-windows-gnullvm",
        try rustTarget("aarch64", "windows", "gnu"),
    );
    try std.testing.expectError(
        error.UnsupportedAgentCoreTarget,
        rustTarget("aarch64", "windows", "itanium"),
    );
}

test "Linux targets project to glibc Rust targets only" {
    try std.testing.expectEqualStrings(
        "x86_64-unknown-linux-gnu",
        try rustTarget("x86_64", "linux", "gnu"),
    );
    try std.testing.expectEqualStrings(
        "aarch64-unknown-linux-gnu",
        try rustTarget("aarch64", "linux", "gnu"),
    );
    try std.testing.expectError(
        error.UnsupportedAgentCoreTarget,
        rustTarget("aarch64", "linux", "musl"),
    );
}

test "installed sources and generated files produce exactly the contract's fixed bundle files" {
    var produced = [_]bool{false} ** contract.fixed_artifact_files.len;
    for (bundle_sources.installed_files) |file| try markProduced(&produced, file.bundle_path);
    for (std.enums.values(GeneratedFile)) |file| try markProduced(&produced, file.bundlePath());
    for (produced, contract.fixed_artifact_files) |present, path| {
        if (present) continue;
        std.debug.print("{s} is neither installed nor generated\n", .{path});
        return error.FixedFileNotProduced;
    }
}

fn markProduced(produced: []bool, path: []const u8) !void {
    for (contract.fixed_artifact_files, 0..) |candidate, index| {
        if (!std.mem.eql(u8, candidate, path)) continue;
        if (produced[index]) return error.FixedFileProducedTwice;
        produced[index] = true;
        return;
    }
    std.debug.print("{s} is not a fixed file of the manifest contract\n", .{path});
    return error.FileOutsideContract;
}
