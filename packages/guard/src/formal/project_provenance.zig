const std = @import("std");
const formal_provenance = @import("provenance.zig");
const impact_aggregate = @import("../core/rule_impact_aggregate_receipt.zig");

pub const MANIFEST_SCHEMA = formal_provenance.MANIFEST_SCHEMA;
pub const AXIOM_POLICY = formal_provenance.PROJECT_AXIOM_POLICY;

pub const Loaded = struct {
    arena: std.heap.ArenaAllocator,
    raw: []const u8,
    manifest_sha256: [64]u8,
    binary_sha256: [64]u8,
    binary_bytes: u64,
    kernel_source_sha256: [64]u8,
    rule_source_sha256: [64]u8,
    impact_source_sha256: [64]u8,
    impact_aggregate_source_sha256: [64]u8,
    formal_kernel_source_sha256: [64]u8,
    main_source_sha256: [64]u8,
    axiom_audit_source_sha256: [64]u8,
    host_os: []const u8,
    host_arch: []const u8,
    linker: []const u8,
    lean_version: []const u8,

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
    const merged = try formal_provenance.loadAdjacent(
        allocator,
        checker_path,
        expected_binary_sha256,
        expected_binary_bytes,
    );
    return .{
        .arena = merged.arena,
        .raw = merged.raw,
        .manifest_sha256 = merged.manifest_sha256,
        .binary_sha256 = merged.binary_sha256,
        .binary_bytes = merged.binary_bytes,
        .kernel_source_sha256 = merged.project_kernel_source_sha256,
        .rule_source_sha256 = merged.rule_source_sha256,
        .impact_source_sha256 = merged.impact_source_sha256,
        .impact_aggregate_source_sha256 = merged.impact_aggregate_source_sha256,
        .formal_kernel_source_sha256 = merged.kernel_source_sha256,
        .main_source_sha256 = merged.main_source_sha256,
        .axiom_audit_source_sha256 = merged.project_axiom_audit_source_sha256,
        .host_os = merged.host_os,
        .host_arch = merged.host_arch,
        .linker = merged.linker,
        .lean_version = merged.lean_version,
    };
}

const test_binary_sha256: [64]u8 = ("a" ** 64).*;
const test_binary_bytes: u64 = 7;

const fixtures = @import("kernel_test_fixtures.zig");

const TestSidecar = struct {
    tmp: std.testing.TmpDir,
    checker_path: []u8,

    fn init() !TestSidecar {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
        const checker_path = try std.fmt.allocPrint(std.testing.allocator, "{s}/metacodes-lean-kernel", .{root});
        return .{ .tmp = tmp, .checker_path = checker_path };
    }

    fn deinit(self: *TestSidecar) void {
        std.testing.allocator.free(self.checker_path);
        self.tmp.cleanup();
    }

    fn writeManifest(self: *TestSidecar, bytes: []const u8) !void {
        try self.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "metacodes-lean-kernel.provenance.json", .data = bytes });
    }

    fn writeReceipt(self: *TestSidecar, bytes: []const u8) !void {
        try self.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "metacodes-lean-kernel.build-receipt.json", .data = bytes });
    }

    fn load(self: *TestSidecar) !Loaded {
        return loadAdjacent(std.testing.allocator, self.checker_path, test_binary_sha256, test_binary_bytes);
    }
};

test "project Kernel provenance is mandatory" {
    var sidecar = try TestSidecar.init();
    defer sidecar.deinit();
    try std.testing.expectError(error.ProvenanceOpenFailed, sidecar.load());
}

test "project Kernel merged manifest loads and binds binary, receipt, sources and host" {
    var sidecar = try TestSidecar.init();
    defer sidecar.deinit();
    const manifest = try fixtures.leanKernelManifest(std.testing.allocator, &test_binary_sha256, test_binary_bytes);
    defer std.testing.allocator.free(manifest);
    const receipt = try fixtures.leanKernelBuildReceipt(std.testing.allocator, manifest, &test_binary_sha256);
    defer std.testing.allocator.free(receipt);
    try sidecar.writeManifest(manifest);
    try sidecar.writeReceipt(receipt);

    var loaded = try sidecar.load();
    defer loaded.deinit();
    try std.testing.expectEqualSlices(u8, &formal_provenance.sha256Hex(manifest), &loaded.manifest_sha256);
    try std.testing.expectEqualSlices(u8, &test_binary_sha256, &loaded.binary_sha256);
    try std.testing.expectEqual(test_binary_bytes, loaded.binary_bytes);
    try std.testing.expectEqualStrings("test", loaded.linker);
    try std.testing.expectEqualStrings(manifest, loaded.raw);

    try std.testing.expectError(
        error.ProvenanceBinaryMismatch,
        loadAdjacent(std.testing.allocator, sidecar.checker_path, ("b" ** 64).*, test_binary_bytes),
    );
    try std.testing.expectError(
        error.ProvenanceBinaryMismatch,
        loadAdjacent(std.testing.allocator, sidecar.checker_path, test_binary_sha256, test_binary_bytes + 1),
    );

    const host_os = formal_provenance.expectedHostOs() orelse return error.SkipZigTest;
    const wrong_host = try std.mem.replaceOwned(u8, std.testing.allocator, manifest, host_os, "definitely-wrong-host");
    defer std.testing.allocator.free(wrong_host);
    try sidecar.writeManifest(wrong_host);
    try std.testing.expectError(error.ProvenanceHostMismatch, sidecar.load());
}

test "project Kernel loader rejects schema drift, missing receipt, wider axiom policy and bad hashes" {
    var sidecar = try TestSidecar.init();
    defer sidecar.deinit();
    const manifest = try fixtures.leanKernelManifest(std.testing.allocator, &test_binary_sha256, test_binary_bytes);
    defer std.testing.allocator.free(manifest);
    const receipt = try fixtures.leanKernelBuildReceipt(std.testing.allocator, manifest, &test_binary_sha256);
    defer std.testing.allocator.free(receipt);
    try sidecar.writeManifest(manifest);
    try std.testing.expectError(error.ProvenanceOpenFailed, sidecar.load());

    try sidecar.writeReceipt(receipt);
    const bound_needle = try std.fmt.allocPrint(std.testing.allocator, "\"max_impact_aggregate_members\":{d}", .{impact_aggregate.MAX_MEMBERS});
    defer std.testing.allocator.free(bound_needle);
    const bound_other = try std.fmt.allocPrint(std.testing.allocator, "\"max_impact_aggregate_members\":{d}", .{impact_aggregate.MAX_MEMBERS + 1});
    defer std.testing.allocator.free(bound_other);
    const other_bound = try std.mem.replaceOwned(u8, std.testing.allocator, manifest, bound_needle, bound_other);
    defer std.testing.allocator.free(other_bound);
    try std.testing.expect(!std.mem.eql(u8, other_bound, manifest));
    try sidecar.writeManifest(other_bound);
    try std.testing.expectError(error.ProvenanceSchemaMismatch, sidecar.load());

    const failed_smoke = try std.mem.replaceOwned(u8, std.testing.allocator, manifest, "\"native_recovery_smoke\":\"passed\"", "\"native_recovery_smoke\":\"skipped\"");
    defer std.testing.allocator.free(failed_smoke);
    try sidecar.writeManifest(failed_smoke);
    try std.testing.expectError(error.ProvenanceSchemaMismatch, sidecar.load());

    const wider_axioms = try std.mem.replaceOwned(u8, std.testing.allocator, manifest, "\"project_axiom_policy\":\"propext\"", "\"project_axiom_policy\":\"propext,Quot.sound\"");
    defer std.testing.allocator.free(wider_axioms);
    try sidecar.writeManifest(wider_axioms);
    try std.testing.expectError(error.ProvenanceSchemaMismatch, sidecar.load());

    const bad_hash = try std.mem.replaceOwned(u8, std.testing.allocator, manifest, "\"rule_source_sha256\":\"" ++ ("0" ** 64) ++ "\"", "\"rule_source_sha256\":\"" ++ ("0" ** 63) ++ "G\"");
    defer std.testing.allocator.free(bad_hash);
    try std.testing.expect(!std.mem.eql(u8, bad_hash, manifest));
    try sidecar.writeManifest(bad_hash);
    try std.testing.expectError(error.InvalidProvenanceHash, sidecar.load());
}
