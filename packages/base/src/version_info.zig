//! Build identity of the running executable (#78, #47 stage 3).
//!
//! `build.zig` fixes every value at configure time — git commit and dirty
//! state, Zig version, target, optimize mode, the `-Drelease-layout` flag, the
//! AgentCore ABI version and revision from `sdk/zig/types.zig`, and the
//! ripgrep / TinyKG versions with the digests the vendored manifests pin for
//! the target — and injects them as the `build_info` module of the two app
//! modules. `--version` renders `metacodes <full_version>` on one line;
//! `--version --verbose` renders the full build identity as text whose first
//! line stays `metacodes <full_version>`; `--version --json` renders the same
//! identity as one JSON document, which `scripts/eval/runtime_arm_smoke.py`
//! checks against the repository sources with the real binary. The library
//! `build_info`, so this file takes a plain `BuildInfo` and never imports the
//! module itself.
const std = @import("std");
const release_contract = @import("release_contract.zig");

/// Everything `build_info` declares, in one value. `fromOptions` copies the
/// module's declarations so `main.zig` is the only place that names it.
pub const BuildInfo = struct {
    commit: []const u8,
    dirty: bool,
    zig: []const u8,
    target: []const u8,
    optimize: []const u8,
    release_layout: bool,
    abi_version: u32,
    abi_revision: u32,
    ripgrep_version: []const u8,
    ripgrep_revision: []const u8,
    /// Digest the vendored bundle pins for this target; null when it has no
    /// artifact for the target and rg resolves from the environment.
    ripgrep_sha256: ?[]const u8,
    tinykg_version: []const u8,
    tinykg_commit: []const u8,
    /// Digest of the TinyKG binary selected for this build (bundled or the
    /// maintainer override); null when TinyKG is disabled or unavailable.
    tinykg_sha256: ?[]const u8,

    pub fn fromOptions(comptime Options: type) BuildInfo {
        return .{
            .commit = Options.commit,
            .dirty = Options.dirty,
            .zig = Options.zig_version,
            .target = Options.target_triple,
            .optimize = Options.optimize,
            .release_layout = Options.release_layout,
            .abi_version = Options.abi_version,
            .abi_revision = Options.abi_revision,
            .ripgrep_version = Options.ripgrep_version,
            .ripgrep_revision = Options.ripgrep_revision,
            .ripgrep_sha256 = Options.ripgrep_expected_sha256,
            .tinykg_version = Options.tinykg_version,
            .tinykg_commit = Options.tinykg_source_commit,
            .tinykg_sha256 = Options.tinykg_expected_sha256,
        };
    }
};

/// One entry of `expected_runtime_assets`.
pub const RuntimeAsset = struct {
    name: []const u8,
    version: []const u8,
    sha256: ?[]const u8,
};

/// The `--version --json` document (doc/API.md, CLI surface). Field order is
/// the wire order; a consumer keys on names, not positions.
pub const Document = struct {
    name: []const u8,
    version: []const u8,
    commit: []const u8,
    dirty: bool,
    zig: []const u8,
    target: []const u8,
    optimize: []const u8,
    release_layout: bool,
    contract: struct {
        binary_abi_version: u32,
        binary_abi_revision: u32,
        config_schema_version: u32,
    },
    expected_runtime_assets: [2]RuntimeAsset,

    pub fn init(semver: []const u8, info: BuildInfo) Document {
        return .{
            .name = "metacodes",
            .version = semver,
            .commit = info.commit,
            .dirty = info.dirty,
            .zig = info.zig,
            .target = info.target,
            .optimize = info.optimize,
            .release_layout = info.release_layout,
            .contract = .{
                .binary_abi_version = info.abi_version,
                .binary_abi_revision = info.abi_revision,
                .config_schema_version = release_contract.CONFIG_SCHEMA_VERSION,
            },
            .expected_runtime_assets = .{
                .{ .name = "ripgrep", .version = info.ripgrep_version, .sha256 = info.ripgrep_sha256 },
                .{ .name = "tinykg", .version = info.tinykg_version, .sha256 = info.tinykg_sha256 },
            },
        };
    }
};

pub const MAX_VERSION_LEN: usize = 96;

/// The version the executable reports and the release manifest records
/// (#80): the semver as declared for a release, or, for a `-dev`
/// pre-release, the semver plus `+<commit12>` build metadata (`.dirty`
/// appended when the tree was dirty) — the same rule
/// `scripts/release_manifest.zig` applies, so `--version --json` is a strict
/// subset of `manifest.json`.
pub fn fullVersion(buffer: *[MAX_VERSION_LEN]u8, semver: []const u8, info: BuildInfo) []const u8 {
    const parsed = std.SemanticVersion.parse(semver) catch return semver;
    if (parsed.pre == null or parsed.build != null or info.commit.len < 12) return semver;
    const suffix: []const u8 = if (info.dirty) ".dirty" else "";
    return std.fmt.bufPrint(buffer, "{s}+{s}{s}", .{ semver, info.commit[0..12], suffix }) catch semver;
}

pub fn writeShort(w: *std.Io.Writer, semver: []const u8, info: BuildInfo) std.Io.Writer.Error!void {
    var version_buffer: [MAX_VERSION_LEN]u8 = undefined;
    try w.print("metacodes {s}\n", .{fullVersion(&version_buffer, semver, info)});
}

/// Human-readable identity. The first line is the documented `metacodes
/// <version>` and must not change shape; every later line is `<key> <value...>`.
pub fn writeText(w: *std.Io.Writer, semver: []const u8, info: BuildInfo) std.Io.Writer.Error!void {
    try writeShort(w, semver, info);
    try w.print("commit {s}{s}\n", .{ info.commit, if (info.dirty) " (dirty)" else "" });
    try w.print("zig {s}\n", .{info.zig});
    try w.print("target {s} {s}\n", .{ info.target, info.optimize });
    try w.print("agentcore-abi v{d} revision {d}\n", .{ info.abi_version, info.abi_revision });
    try w.print("config-schema {d}\n", .{release_contract.CONFIG_SCHEMA_VERSION});
    try writeAssetLine(w, "ripgrep", info.ripgrep_version, info.ripgrep_revision, info.ripgrep_sha256);
    try writeAssetLine(w, "tinykg", info.tinykg_version, info.tinykg_commit, info.tinykg_sha256);
    try w.print("layout {s}\n", .{if (info.release_layout) "release" else "development"});
}

fn writeAssetLine(w: *std.Io.Writer, name: []const u8, version: []const u8, revision: []const u8, sha256: ?[]const u8) std.Io.Writer.Error!void {
    if (sha256) |digest| {
        try w.print("{s} {s} ({s}) expected sha256 {s}\n", .{ name, version, revision, digest });
    } else {
        try w.print("{s} {s} ({s}) not bundled for this target\n", .{ name, version, revision });
    }
}

/// The JSON document, one line, newline-terminated.
pub fn writeJson(w: *std.Io.Writer, semver: []const u8, info: BuildInfo) std.Io.Writer.Error!void {
    var version_buffer: [MAX_VERSION_LEN]u8 = undefined;
    try std.json.Stringify.value(Document.init(fullVersion(&version_buffer, semver, info), info), .{}, w);
    try w.writeByte('\n');
}

const test_info: BuildInfo = .{
    .commit = "0123456789abcdef0123456789abcdef01234567",
    .dirty = true,
    .zig = "0.16.0",
    .target = "x86_64-linux-gnu",
    .optimize = "ReleaseSafe",
    .release_layout = true,
    .abi_version = 1,
    .abi_revision = 28,
    .ripgrep_version = "15.2.0",
    .ripgrep_revision = "e89fff89ac",
    .ripgrep_sha256 = null,
    .tinykg_version = "0.2.0",
    .tinykg_commit = "a0544788aeadb3b92c69e539834be54850792285",
    .tinykg_sha256 = "5288e81890f23abc12b796abf7188202c369c9e4be66df30d3509f740a8424ba",
};

test "version text keeps the documented first line and names every source" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try writeText(&out.writer, "1.2.3", test_info);
    const text = out.written();
    try std.testing.expect(std.mem.startsWith(u8, text, "metacodes 1.2.3\n"));
    try std.testing.expect(std.mem.indexOf(u8, text, "\ncommit 0123456789abcdef0123456789abcdef01234567 (dirty)\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "\ntarget x86_64-linux-gnu ReleaseSafe\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "\nagentcore-abi v1 revision 28\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "\nripgrep 15.2.0 (e89fff89ac) not bundled for this target\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "expected sha256 5288e81890f23abc12b796abf7188202c369c9e4be66df30d3509f740a8424ba\n") != null);
    try std.testing.expect(std.mem.endsWith(u8, text, "\nlayout release\n"));
}

test "version json has the documented shape" {
    const allocator = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try writeJson(&out.writer, "1.2.3", test_info);
    const json = out.written();
    try std.testing.expect(std.mem.endsWith(u8, json, "}\n"));
    try std.testing.expect(std.mem.startsWith(u8, json, "{\"name\":\"metacodes\",\"version\":\"1.2.3\",\"commit\":\""));

    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, json, .{});
    defer parsed.deinit();
    const root = parsed.value.object;
    try std.testing.expectEqual(@as(usize, 10), root.count());
    try std.testing.expect(root.get("dirty").?.bool);
    try std.testing.expect(root.get("release_layout").?.bool);
    try std.testing.expectEqualStrings("x86_64-linux-gnu", root.get("target").?.string);
    const contract = root.get("contract").?.object;
    try std.testing.expectEqual(@as(i64, 1), contract.get("binary_abi_version").?.integer);
    try std.testing.expectEqual(@as(i64, 28), contract.get("binary_abi_revision").?.integer);
    try std.testing.expectEqual(@as(i64, release_contract.CONFIG_SCHEMA_VERSION), contract.get("config_schema_version").?.integer);
    const assets = root.get("expected_runtime_assets").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), assets.len);
    try std.testing.expectEqualStrings("ripgrep", assets[0].object.get("name").?.string);
    try std.testing.expect(assets[0].object.get("sha256").? == .null);
    try std.testing.expectEqualStrings("tinykg", assets[1].object.get("name").?.string);
    try std.testing.expectEqualStrings("0.2.0", assets[1].object.get("version").?.string);
    try std.testing.expectEqualStrings(
        "5288e81890f23abc12b796abf7188202c369c9e4be66df30d3509f740a8424ba",
        assets[1].object.get("sha256").?.string,
    );
}

test "a dev pre-release reports the commit as build metadata; a release version stays bare" {
    var buffer: [MAX_VERSION_LEN]u8 = undefined;
    try std.testing.expectEqualStrings("0.2.0-dev+0123456789ab.dirty", fullVersion(&buffer, "0.2.0-dev", test_info));
    var clean = test_info;
    clean.dirty = false;
    try std.testing.expectEqualStrings("0.2.0-dev+0123456789ab", fullVersion(&buffer, "0.2.0-dev", clean));
    try std.testing.expectEqualStrings("0.2.0", fullVersion(&buffer, "0.2.0", test_info));
    var unknown = test_info;
    unknown.commit = "unknown";
    try std.testing.expectEqualStrings("0.2.0-dev", fullVersion(&buffer, "0.2.0-dev", unknown));

    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try writeText(&out.writer, "0.2.0-dev", clean);
    try std.testing.expect(std.mem.startsWith(u8, out.written(), "metacodes 0.2.0-dev+0123456789ab\n"));
}

test "version short writes one line matching writeText's first line" {
    var short_out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer short_out.deinit();
    try writeShort(&short_out.writer, "1.2.3", test_info);
    try std.testing.expectEqualStrings("metacodes 1.2.3\n", short_out.written());
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, short_out.written(), "\n"));

    var text_out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer text_out.deinit();
    try writeText(&text_out.writer, "1.2.3", test_info);
    try std.testing.expect(std.mem.startsWith(u8, text_out.written(), short_out.written()));

    var dirty_dev: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer dirty_dev.deinit();
    try writeShort(&dirty_dev.writer, "0.2.0-dev", test_info);
    try std.testing.expectEqualStrings("metacodes 0.2.0-dev+0123456789ab.dirty\n", dirty_dev.written());

    var clean = test_info;
    clean.dirty = false;
    var clean_dev: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer clean_dev.deinit();
    try writeShort(&clean_dev.writer, "0.2.0-dev", clean);
    try std.testing.expectEqualStrings("metacodes 0.2.0-dev+0123456789ab\n", clean_dev.written());
}
