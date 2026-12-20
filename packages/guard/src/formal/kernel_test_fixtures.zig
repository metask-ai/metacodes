const std = @import("std");
const runtime = @import("runtime.zig");
const project_runtime = @import("project_harness_runtime.zig");
const provenance = @import("provenance.zig");
const impact_aggregate = @import("../core/rule_impact_aggregate_receipt.zig");

pub fn leanKernelManifest(allocator: std.mem.Allocator, binary_sha256: []const u8, binary_bytes: u64) ![]u8 {
    const host_os = provenance.expectedHostOs() orelse return error.SkipZigTest;
    const host_arch = provenance.expectedHostArch() orelse return error.SkipZigTest;
    const zeros = "0" ** 64;
    const schemas = try std.fmt.allocPrint(
        allocator,
        "{{\"schema_version\":\"{s}\",\"formal_checker_version\":\"{s}\",\"formal_request_schema\":\"{s}\",\"memory_request_schema\":\"{s}\",\"artifact_request_schema\":\"{s}\",\"formal_verdict_schema\":\"{s}\",\"project_checker_version\":\"{s}\",\"project_request_schema\":\"{s}\",\"project_verdict_schema\":\"{s}\",\"batch_request_schema\":\"{s}\",\"batch_verdict_schema\":\"{s}\",\"impact_request_schema\":\"{s}\",\"impact_verdict_schema\":\"{s}\",\"impact_aggregate_request_schema\":\"{s}\",\"impact_aggregate_verdict_schema\":\"{s}\",\"max_batch_requests\":{d},\"max_impact_aggregate_members\":{d}",
        .{
            provenance.MANIFEST_SCHEMA,
            runtime.CHECKER_VERSION,
            runtime.REQUEST_SCHEMA,
            runtime.MEMORY_REQUEST_SCHEMA,
            runtime.ARTIFACT_REQUEST_SCHEMA,
            runtime.VERDICT_SCHEMA,
            project_runtime.CHECKER_VERSION,
            project_runtime.REQUEST_SCHEMA,
            project_runtime.VERDICT_SCHEMA,
            project_runtime.BATCH_REQUEST_SCHEMA,
            project_runtime.BATCH_VERDICT_SCHEMA,
            project_runtime.IMPACT_REQUEST_SCHEMA,
            project_runtime.IMPACT_VERDICT_SCHEMA,
            project_runtime.IMPACT_AGGREGATE_REQUEST_SCHEMA,
            project_runtime.IMPACT_AGGREGATE_VERDICT_SCHEMA,
            project_runtime.MAX_BATCH_REQUESTS,
            impact_aggregate.MAX_MEMBERS,
        },
    );
    defer allocator.free(schemas);
    return std.fmt.allocPrint(
        allocator,
        "{s},\"binary_sha256\":\"{s}\",\"binary_bytes\":{d},\"formal_kernel_source_sha256\":\"{s}\",\"memory_kernel_source_sha256\":\"{s}\",\"artifact_kernel_source_sha256\":\"{s}\",\"formal_entry_source_sha256\":\"{s}\",\"formal_axiom_audit_source_sha256\":\"{s}\",\"project_kernel_source_sha256\":\"{s}\",\"rule_source_sha256\":\"{s}\",\"impact_source_sha256\":\"{s}\",\"impact_aggregate_source_sha256\":\"{s}\",\"project_entry_source_sha256\":\"{s}\",\"project_axiom_audit_source_sha256\":\"{s}\",\"main_source_sha256\":\"{s}\",\"formal_axiom_policy\":\"{s}\",\"formal_axiom_audit\":\"passed\",\"project_axiom_policy\":\"{s}\",\"project_axiom_audit\":\"passed\",\"host_os\":\"{s}\",\"host_arch\":\"{s}\",\"linker\":\"test\",\"strip_mode\":\"default\",\"lean_version\":\"Lean (version 4.14.0, test)\",\"native_smoke\":\"passed\",\"native_subcommand_usage_smoke\":\"passed\",\"native_rule_author_promotion_smoke\":\"passed\",\"native_batch_smoke\":\"passed\",\"native_recovery_smoke\":\"passed\",\"native_impact_smoke\":\"passed\",\"native_impact_aggregate_smoke\":\"passed\"}}\n",
        .{
            schemas,
            binary_sha256,
            binary_bytes,
            zeros,
            zeros,
            zeros,
            zeros,
            zeros,
            zeros,
            zeros,
            zeros,
            zeros,
            zeros,
            zeros,
            zeros,
            provenance.FORMAL_AXIOM_POLICY,
            provenance.PROJECT_AXIOM_POLICY,
            host_os,
            host_arch,
        },
    );
}

pub fn leanKernelBuildReceipt(allocator: std.mem.Allocator, manifest: []const u8, binary_sha256: []const u8) ![]u8 {
    const manifest_sha256 = provenance.sha256Hex(manifest);
    return std.fmt.allocPrint(
        allocator,
        "{{\"schema_version\":\"{s}\",\"artifact_manifest_sha256\":\"{s}\",\"binary_sha256\":\"{s}\",\"built_at_utc\":\"2026-01-01T00:00:00Z\"}}\n",
        .{ provenance.BUILD_RECEIPT_SCHEMA, manifest_sha256[0..], binary_sha256 },
    );
}

pub fn formalManifest(allocator: std.mem.Allocator, binary_sha256: []const u8, binary_bytes: u64) ![]u8 {
    return leanKernelManifest(allocator, binary_sha256, binary_bytes);
}

pub fn formalBuildReceipt(allocator: std.mem.Allocator, manifest: []const u8, binary_sha256: []const u8) ![]u8 {
    return leanKernelBuildReceipt(allocator, manifest, binary_sha256);
}

pub fn projectManifest(allocator: std.mem.Allocator, binary_sha256: []const u8, binary_bytes: u64) ![]u8 {
    return leanKernelManifest(allocator, binary_sha256, binary_bytes);
}
