const std = @import("std");
const builtin = @import("builtin");
const pfs = @import("platform").fs;
const runtime = @import("runtime.zig");
const project_runtime = @import("project_harness_runtime.zig");
const impact_aggregate = @import("../core/rule_impact_aggregate_receipt.zig");

pub const MANIFEST_SCHEMA = "metacodes-lean-kernel-artifact-v1";
pub const BUILD_RECEIPT_SCHEMA = "metacodes-lean-kernel-build-receipt-v1";
pub const FORMAL_AXIOM_POLICY = "propext,Quot.sound";
pub const PROJECT_AXIOM_POLICY = "propext";
const MAX_MANIFEST_BYTES: usize = 64 * 1024;

const Raw = struct {
    schema_version: []const u8,
    formal_checker_version: []const u8,
    formal_request_schema: []const u8,
    memory_request_schema: []const u8,
    artifact_request_schema: []const u8,
    formal_verdict_schema: []const u8,
    project_checker_version: []const u8,
    project_request_schema: []const u8,
    project_verdict_schema: []const u8,
    batch_request_schema: []const u8,
    batch_verdict_schema: []const u8,
    impact_request_schema: []const u8,
    impact_verdict_schema: []const u8,
    impact_aggregate_request_schema: []const u8,
    impact_aggregate_verdict_schema: []const u8,
    max_batch_requests: u64,
    max_impact_aggregate_members: u64,
    binary_sha256: []const u8,
    binary_bytes: u64,
    formal_kernel_source_sha256: []const u8,
    memory_kernel_source_sha256: []const u8,
    artifact_kernel_source_sha256: []const u8,
    formal_entry_source_sha256: []const u8,
    formal_axiom_audit_source_sha256: []const u8,
    project_kernel_source_sha256: []const u8,
    rule_source_sha256: []const u8,
    impact_source_sha256: []const u8,
    impact_aggregate_source_sha256: []const u8,
    project_entry_source_sha256: []const u8,
    project_axiom_audit_source_sha256: []const u8,
    main_source_sha256: []const u8,
    formal_axiom_policy: []const u8,
    formal_axiom_audit: []const u8,
    project_axiom_policy: []const u8,
    project_axiom_audit: []const u8,
    host_os: []const u8,
    host_arch: []const u8,
    linker: []const u8,
    strip_mode: []const u8,
    lean_version: []const u8,
    native_smoke: []const u8,
    native_subcommand_usage_smoke: []const u8,
    native_rule_author_promotion_smoke: []const u8,
    native_batch_smoke: []const u8,
    native_recovery_smoke: []const u8,
    native_impact_smoke: []const u8,
    native_impact_aggregate_smoke: []const u8,
};

const RawBuildReceipt = struct {
    schema_version: []const u8,
    artifact_manifest_sha256: []const u8,
    binary_sha256: []const u8,
    built_at_utc: []const u8,
};

pub const Loaded = struct {
    arena: std.heap.ArenaAllocator,
    raw: []const u8,
    build_receipt_raw: []const u8,
    manifest_sha256: [64]u8,
    build_receipt_sha256: [64]u8,
    binary_sha256: [64]u8,
    binary_bytes: u64,
    kernel_source_sha256: [64]u8,
    memory_kernel_source_sha256: [64]u8,
    artifact_kernel_source_sha256: [64]u8,
    formal_entry_source_sha256: [64]u8,
    axiom_audit_source_sha256: [64]u8,
    project_kernel_source_sha256: [64]u8,
    rule_source_sha256: [64]u8,
    impact_source_sha256: [64]u8,
    impact_aggregate_source_sha256: [64]u8,
    project_entry_source_sha256: [64]u8,
    project_axiom_audit_source_sha256: [64]u8,
    main_source_sha256: [64]u8,
    host_os: []const u8,
    host_arch: []const u8,
    linker: []const u8,
    strip_mode: []const u8,
    lean_version: []const u8,
    built_at_utc: []const u8,

    pub fn deinit(self: *Loaded) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

pub fn loadAdjacent(
    allocator: std.mem.Allocator,
    checker_path: []const u8,
    expected_binary_sha256: [64]u8,
    expected_binary_bytes: u64,
) !Loaded {
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const a = arena.allocator();
    const path = try std.fmt.allocPrint(a, "{s}.provenance.json", .{checker_path});
    const raw = try readBounded(a, path);
    const parsed = std.json.parseFromSliceLeaky(Raw, a, raw, .{
        .ignore_unknown_fields = false,
        .allocate = .alloc_always,
        .duplicate_field_behavior = .@"error",
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidProvenanceJson,
    };
    if (!std.mem.eql(u8, parsed.schema_version, MANIFEST_SCHEMA) or
        !std.mem.eql(u8, parsed.formal_checker_version, runtime.CHECKER_VERSION) or
        !std.mem.eql(u8, parsed.formal_request_schema, runtime.REQUEST_SCHEMA) or
        !std.mem.eql(u8, parsed.memory_request_schema, runtime.MEMORY_REQUEST_SCHEMA) or
        !std.mem.eql(u8, parsed.artifact_request_schema, runtime.ARTIFACT_REQUEST_SCHEMA) or
        !std.mem.eql(u8, parsed.formal_verdict_schema, runtime.VERDICT_SCHEMA) or
        !std.mem.eql(u8, parsed.project_checker_version, project_runtime.CHECKER_VERSION) or
        !std.mem.eql(u8, parsed.project_request_schema, project_runtime.REQUEST_SCHEMA) or
        !std.mem.eql(u8, parsed.project_verdict_schema, project_runtime.VERDICT_SCHEMA) or
        !std.mem.eql(u8, parsed.batch_request_schema, project_runtime.BATCH_REQUEST_SCHEMA) or
        !std.mem.eql(u8, parsed.batch_verdict_schema, project_runtime.BATCH_VERDICT_SCHEMA) or
        !std.mem.eql(u8, parsed.impact_request_schema, project_runtime.IMPACT_REQUEST_SCHEMA) or
        !std.mem.eql(u8, parsed.impact_verdict_schema, project_runtime.IMPACT_VERDICT_SCHEMA) or
        !std.mem.eql(u8, parsed.impact_aggregate_request_schema, project_runtime.IMPACT_AGGREGATE_REQUEST_SCHEMA) or
        !std.mem.eql(u8, parsed.impact_aggregate_verdict_schema, project_runtime.IMPACT_AGGREGATE_VERDICT_SCHEMA) or
        parsed.max_batch_requests != project_runtime.MAX_BATCH_REQUESTS or
        parsed.max_impact_aggregate_members != impact_aggregate.MAX_MEMBERS or
        !std.mem.eql(u8, parsed.formal_axiom_policy, FORMAL_AXIOM_POLICY) or
        !std.mem.eql(u8, parsed.formal_axiom_audit, "passed") or
        !std.mem.eql(u8, parsed.project_axiom_policy, PROJECT_AXIOM_POLICY) or
        !std.mem.eql(u8, parsed.project_axiom_audit, "passed") or
        (!std.mem.eql(u8, parsed.strip_mode, "default") and !std.mem.eql(u8, parsed.strip_mode, "debug")) or
        !std.mem.eql(u8, parsed.native_smoke, "passed") or
        !std.mem.eql(u8, parsed.native_subcommand_usage_smoke, "passed") or
        !std.mem.eql(u8, parsed.native_rule_author_promotion_smoke, "passed") or
        !std.mem.eql(u8, parsed.native_batch_smoke, "passed") or
        !std.mem.eql(u8, parsed.native_recovery_smoke, "passed") or
        !std.mem.eql(u8, parsed.native_impact_smoke, "passed") or
        !std.mem.eql(u8, parsed.native_impact_aggregate_smoke, "passed"))
        return error.ProvenanceSchemaMismatch;

    const manifest_sha256 = sha256Hex(raw);
    const binary_sha256 = parseLowerHex64(parsed.binary_sha256) orelse
        return error.InvalidProvenanceHash;
    const kernel_source_sha256 = parseLowerHex64(parsed.formal_kernel_source_sha256) orelse
        return error.InvalidProvenanceHash;
    const memory_kernel_source_sha256 = parseLowerHex64(parsed.memory_kernel_source_sha256) orelse
        return error.InvalidProvenanceHash;
    const artifact_kernel_source_sha256 = parseLowerHex64(parsed.artifact_kernel_source_sha256) orelse
        return error.InvalidProvenanceHash;
    const formal_entry_source_sha256 = parseLowerHex64(parsed.formal_entry_source_sha256) orelse
        return error.InvalidProvenanceHash;
    const axiom_audit_source_sha256 = parseLowerHex64(parsed.formal_axiom_audit_source_sha256) orelse
        return error.InvalidProvenanceHash;
    const project_kernel_source_sha256 = parseLowerHex64(parsed.project_kernel_source_sha256) orelse
        return error.InvalidProvenanceHash;
    const rule_source_sha256 = parseLowerHex64(parsed.rule_source_sha256) orelse
        return error.InvalidProvenanceHash;
    const impact_source_sha256 = parseLowerHex64(parsed.impact_source_sha256) orelse
        return error.InvalidProvenanceHash;
    const impact_aggregate_source_sha256 = parseLowerHex64(parsed.impact_aggregate_source_sha256) orelse
        return error.InvalidProvenanceHash;
    const project_entry_source_sha256 = parseLowerHex64(parsed.project_entry_source_sha256) orelse
        return error.InvalidProvenanceHash;
    const project_axiom_audit_source_sha256 = parseLowerHex64(parsed.project_axiom_audit_source_sha256) orelse
        return error.InvalidProvenanceHash;
    const main_source_sha256 = parseLowerHex64(parsed.main_source_sha256) orelse
        return error.InvalidProvenanceHash;
    if (!std.mem.eql(u8, &binary_sha256, &expected_binary_sha256) or
        parsed.binary_bytes != expected_binary_bytes)
        return error.ProvenanceBinaryMismatch;
    if (!validLabel(parsed.host_os, 64) or !validLabel(parsed.host_arch, 64) or
        !validLabel(parsed.linker, 64) or !validLabel(parsed.lean_version, 512))
        return error.InvalidProvenanceText;
    const host_os = expectedHostOs() orelse return error.UnsupportedProvenanceHost;
    const host_arch = expectedHostArch() orelse return error.UnsupportedProvenanceHost;
    if (!std.mem.eql(u8, parsed.host_os, host_os) or
        !std.mem.eql(u8, parsed.host_arch, host_arch))
        return error.ProvenanceHostMismatch;

    const build_receipt_path = try std.fmt.allocPrint(a, "{s}.build-receipt.json", .{checker_path});
    const build_receipt_raw = try readBounded(a, build_receipt_path);
    const build_receipt = std.json.parseFromSliceLeaky(RawBuildReceipt, a, build_receipt_raw, .{
        .ignore_unknown_fields = false,
        .allocate = .alloc_always,
        .duplicate_field_behavior = .@"error",
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidBuildReceiptJson,
    };
    const receipt_manifest_sha256 = parseLowerHex64(build_receipt.artifact_manifest_sha256) orelse
        return error.InvalidBuildReceiptHash;
    const receipt_binary_sha256 = parseLowerHex64(build_receipt.binary_sha256) orelse
        return error.InvalidBuildReceiptHash;
    if (!std.mem.eql(u8, build_receipt.schema_version, BUILD_RECEIPT_SCHEMA))
        return error.BuildReceiptSchemaMismatch;
    if (!std.mem.eql(u8, &receipt_manifest_sha256, &manifest_sha256) or
        !std.mem.eql(u8, &receipt_binary_sha256, &binary_sha256))
        return error.BuildReceiptBindingMismatch;
    if (!validUtcTimestamp(build_receipt.built_at_utc)) return error.InvalidBuildReceiptTimestamp;

    return .{
        .arena = arena,
        .raw = raw,
        .build_receipt_raw = build_receipt_raw,
        .manifest_sha256 = manifest_sha256,
        .build_receipt_sha256 = sha256Hex(build_receipt_raw),
        .binary_sha256 = binary_sha256,
        .binary_bytes = parsed.binary_bytes,
        .kernel_source_sha256 = kernel_source_sha256,
        .memory_kernel_source_sha256 = memory_kernel_source_sha256,
        .artifact_kernel_source_sha256 = artifact_kernel_source_sha256,
        .formal_entry_source_sha256 = formal_entry_source_sha256,
        .axiom_audit_source_sha256 = axiom_audit_source_sha256,
        .project_kernel_source_sha256 = project_kernel_source_sha256,
        .rule_source_sha256 = rule_source_sha256,
        .impact_source_sha256 = impact_source_sha256,
        .impact_aggregate_source_sha256 = impact_aggregate_source_sha256,
        .project_entry_source_sha256 = project_entry_source_sha256,
        .project_axiom_audit_source_sha256 = project_axiom_audit_source_sha256,
        .main_source_sha256 = main_source_sha256,
        .host_os = parsed.host_os,
        .host_arch = parsed.host_arch,
        .linker = parsed.linker,
        .strip_mode = parsed.strip_mode,
        .lean_version = parsed.lean_version,
        .built_at_utc = build_receipt.built_at_utc,
    };
}

pub fn readBounded(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    const path_z = try allocator.dupeZ(u8, path);
    const fd = pfs.open(path_z.ptr, .{ .ACCMODE = .RDONLY, .NOFOLLOW = true }, 0);
    if (fd < 0) return error.ProvenanceOpenFailed;
    defer _ = pfs.close(fd);
    const before = pfs.fileInfo(fd) catch return error.ProvenanceStatFailed;
    if (!before.is_regular or before.size == 0 or before.size > MAX_MANIFEST_BYTES)
        return error.ProvenanceSizeInvalid;
    const size: usize = @intCast(before.size);
    const bytes = try allocator.alloc(u8, size);
    var offset: usize = 0;
    while (offset < bytes.len) {
        const count = pfs.readZ(fd, bytes[offset..]) catch return error.ProvenanceReadFailed;
        if (count == 0) return error.ProvenanceChangedDuringRead;
        offset += count;
    }
    var probe: [1]u8 = undefined;
    if ((pfs.readZ(fd, &probe) catch return error.ProvenanceReadFailed) != 0)
        return error.ProvenanceChangedDuringRead;
    const after = pfs.fileInfo(fd) catch return error.ProvenanceChangedDuringRead;
    if (!after.is_regular or after.size != before.size)
        return error.ProvenanceChangedDuringRead;
    return bytes;
}

pub fn parseLowerHex64(raw: []const u8) ?[64]u8 {
    if (raw.len != 64) return null;
    var result: [64]u8 = undefined;
    for (raw, 0..) |byte, index| {
        if (!std.ascii.isDigit(byte) and !(byte >= 'a' and byte <= 'f')) return null;
        result[index] = byte;
    }
    return result;
}

pub fn validLabel(raw: []const u8, max: usize) bool {
    if (raw.len == 0 or raw.len > max) return false;
    for (raw) |byte| if (byte < 0x20 or byte > 0x7e) return false;
    return true;
}

pub fn expectedHostOs() ?[]const u8 {
    return switch (builtin.os.tag) {
        .macos => "Darwin",
        .linux => "Linux",
        .windows => "Windows",
        else => null,
    };
}

pub fn expectedHostArch() ?[]const u8 {
    return kernelBuildArch(builtin.os.tag, builtin.cpu.arch);
}

fn kernelBuildArch(os: std.Target.Os.Tag, arch: std.Target.Cpu.Arch) ?[]const u8 {
    return switch (arch) {
        .x86_64 => "x86_64",
        .aarch64 => switch (os) {
            .macos => "arm64",
            .windows => "x86_64",
            else => "aarch64",
        },
        else => null,
    };
}

test "Windows on ARM64 expects the x86_64 Lean kernel" {
    try std.testing.expectEqualStrings("x86_64", kernelBuildArch(.windows, .aarch64).?);
    try std.testing.expectEqualStrings("x86_64", kernelBuildArch(.windows, .x86_64).?);
    try std.testing.expectEqualStrings("aarch64", kernelBuildArch(.linux, .aarch64).?);
    try std.testing.expectEqualStrings("arm64", kernelBuildArch(.macos, .aarch64).?);
    try std.testing.expect(kernelBuildArch(.linux, .riscv64) == null);
}

fn validUtcTimestamp(raw: []const u8) bool {
    if (raw.len != 20 or raw[4] != '-' or raw[7] != '-' or raw[10] != 'T' or
        raw[13] != ':' or raw[16] != ':' or raw[19] != 'Z') return false;
    for (raw, 0..) |byte, index| switch (index) {
        4, 7, 10, 13, 16, 19 => {},
        else => if (!std.ascii.isDigit(byte)) return false,
    };
    const year = std.fmt.parseInt(u16, raw[0..4], 10) catch return false;
    const month = std.fmt.parseInt(u8, raw[5..7], 10) catch return false;
    const day = std.fmt.parseInt(u8, raw[8..10], 10) catch return false;
    const hour = std.fmt.parseInt(u8, raw[11..13], 10) catch return false;
    const minute = std.fmt.parseInt(u8, raw[14..16], 10) catch return false;
    const second = std.fmt.parseInt(u8, raw[17..19], 10) catch return false;
    if (year == 0 or month == 0 or month > 12 or hour > 23 or minute > 59 or second > 59)
        return false;
    const leap = (year % 4 == 0 and year % 100 != 0) or year % 400 == 0;
    const days_in_month = [_]u8{ 31, if (leap) 29 else 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 };
    return day > 0 and day <= days_in_month[month - 1];
}

pub fn sha256Hex(bytes: []const u8) [64]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

const fixtures = @import("kernel_test_fixtures.zig");

test "lean kernel provenance is mandatory for a deployable admission" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buffer);
    const checker_path = try std.fmt.allocPrint(
        std.testing.allocator,
        "{s}/checker-without-manifest",
        .{root_buffer[0..root_len]},
    );
    defer std.testing.allocator.free(checker_path);
    try std.testing.expectError(
        error.ProvenanceOpenFailed,
        loadAdjacent(
            std.testing.allocator,
            checker_path,
            ("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa").*,
            1,
        ),
    );
}

test "lean kernel provenance requires dual axiom policies and hash-bound build receipt" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buffer);
    const checker_path = try std.fmt.allocPrint(
        std.testing.allocator,
        "{s}/metacodes-lean-kernel",
        .{root_buffer[0..root_len]},
    );
    defer std.testing.allocator.free(checker_path);
    const expected_binary_sha256 = ("a" ** 64).*;
    const host_os = expectedHostOs() orelse return error.SkipZigTest;
    const manifest = try fixtures.leanKernelManifest(std.testing.allocator, &expected_binary_sha256, 7);
    defer std.testing.allocator.free(manifest);
    const manifest_hash = sha256Hex(manifest);
    const manifest_path = try std.fmt.allocPrint(std.testing.allocator, "{s}.provenance.json", .{checker_path});
    defer std.testing.allocator.free(manifest_path);
    const receipt_path = try std.fmt.allocPrint(std.testing.allocator, "{s}.build-receipt.json", .{checker_path});
    defer std.testing.allocator.free(receipt_path);
    try writeFixture(manifest_path, manifest);
    const receipt = try fixtures.leanKernelBuildReceipt(std.testing.allocator, manifest, &expected_binary_sha256);
    defer std.testing.allocator.free(receipt);
    try writeFixture(receipt_path, receipt);

    var loaded = try loadAdjacent(std.testing.allocator, checker_path, expected_binary_sha256, 7);
    defer loaded.deinit();
    try std.testing.expectEqualSlices(u8, &manifest_hash, &loaded.manifest_sha256);
    const receipt_hash = sha256Hex(receipt);
    try std.testing.expectEqualSlices(u8, &receipt_hash, &loaded.build_receipt_sha256);
    try std.testing.expectEqualStrings("2026-01-01T00:00:00Z", loaded.built_at_utc);
    try std.testing.expectEqualStrings(receipt, loaded.build_receipt_raw);
    try std.testing.expectEqualStrings("default", loaded.strip_mode);

    const wider_project_axioms = try std.mem.replaceOwned(
        u8,
        std.testing.allocator,
        manifest,
        "\"project_axiom_policy\":\"propext\"",
        "\"project_axiom_policy\":\"propext,Quot.sound\"",
    );
    defer std.testing.allocator.free(wider_project_axioms);
    try writeFixture(manifest_path, wider_project_axioms);
    try std.testing.expectError(
        error.ProvenanceSchemaMismatch,
        loadAdjacent(std.testing.allocator, checker_path, expected_binary_sha256, 7),
    );

    const bad_formal_axioms = try std.mem.replaceOwned(
        u8,
        std.testing.allocator,
        manifest,
        "\"formal_axiom_policy\":\"propext,Quot.sound\"",
        "\"formal_axiom_policy\":\"propext,Classical.choice\"",
    );
    defer std.testing.allocator.free(bad_formal_axioms);
    try writeFixture(manifest_path, bad_formal_axioms);
    try std.testing.expectError(
        error.ProvenanceSchemaMismatch,
        loadAdjacent(std.testing.allocator, checker_path, expected_binary_sha256, 7),
    );

    const bad_usage_smoke = try std.mem.replaceOwned(
        u8,
        std.testing.allocator,
        manifest,
        "\"native_subcommand_usage_smoke\":\"passed\"",
        "\"native_subcommand_usage_smoke\":\"skipped\"",
    );
    defer std.testing.allocator.free(bad_usage_smoke);
    try writeFixture(manifest_path, bad_usage_smoke);
    try std.testing.expectError(
        error.ProvenanceSchemaMismatch,
        loadAdjacent(std.testing.allocator, checker_path, expected_binary_sha256, 7),
    );

    const wrong_host_manifest = try std.mem.replaceOwned(u8, std.testing.allocator, manifest, host_os, "definitely-wrong-host");
    defer std.testing.allocator.free(wrong_host_manifest);
    try writeFixture(manifest_path, wrong_host_manifest);
    try std.testing.expectError(
        error.ProvenanceHostMismatch,
        loadAdjacent(std.testing.allocator, checker_path, expected_binary_sha256, 7),
    );
    try writeFixture(manifest_path, manifest);

    const extra_field = try std.mem.replaceOwned(
        u8,
        std.testing.allocator,
        manifest,
        "\"formal_axiom_audit\":\"passed\"",
        "\"formal_axiom_audit\":\"passed\",\"unexpected\":true",
    );
    defer std.testing.allocator.free(extra_field);
    try writeFixture(manifest_path, extra_field);
    try std.testing.expectError(
        error.InvalidProvenanceJson,
        loadAdjacent(std.testing.allocator, checker_path, expected_binary_sha256, 7),
    );
    try writeFixture(manifest_path, manifest);

    const wrong_receipt =
        "{\"schema_version\":\"metacodes-lean-kernel-build-receipt-v1\",\"artifact_manifest_sha256\":\"ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff\",\"binary_sha256\":\"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\",\"built_at_utc\":\"2026-08-08T00:00:00Z\"}\n";
    try writeFixture(receipt_path, wrong_receipt);
    try std.testing.expectError(
        error.BuildReceiptBindingMismatch,
        loadAdjacent(std.testing.allocator, checker_path, expected_binary_sha256, 7),
    );

    try writeFixture(receipt_path, "{not-json}\n");
    try std.testing.expectError(
        error.InvalidBuildReceiptJson,
        loadAdjacent(std.testing.allocator, checker_path, expected_binary_sha256, 7),
    );

    const impossible_date_receipt = try std.fmt.allocPrint(
        std.testing.allocator,
        "{{\"schema_version\":\"{s}\",\"artifact_manifest_sha256\":\"{s}\",\"binary_sha256\":\"{s}\",\"built_at_utc\":\"2026-02-31T00:00:00Z\"}}\n",
        .{ BUILD_RECEIPT_SCHEMA, manifest_hash[0..], expected_binary_sha256[0..] },
    );
    defer std.testing.allocator.free(impossible_date_receipt);
    try writeFixture(receipt_path, impossible_date_receipt);
    try std.testing.expectError(
        error.InvalidBuildReceiptTimestamp,
        loadAdjacent(std.testing.allocator, checker_path, expected_binary_sha256, 7),
    );
}

fn writeFixture(path: []const u8, bytes: []const u8) !void {
    const path_z = try std.testing.allocator.dupeZ(u8, path);
    defer std.testing.allocator.free(path_z);
    const fd = pfs.open(
        path_z.ptr,
        .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .NOFOLLOW = true },
        @as(std.c.mode_t, 0o600),
    );
    if (fd < 0) return error.FixtureOpenFailed;
    defer _ = pfs.close(fd);
    if (pfs.write(fd, bytes) != @as(isize, @intCast(bytes.len)))
        return error.FixtureWriteFailed;
}
