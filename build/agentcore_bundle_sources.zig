pub const InstalledFile = struct {
    source: []const u8,
    bundle_path: []const u8,
};

pub const installed_files = [_]InstalledFile{
    .{ .source = "vendor/ripgrep/LICENSE-MIT", .bundle_path = "bin/ripgrep-LICENSE-MIT" },
    .{ .source = "vendor/quickjs/LICENSE", .bundle_path = "licenses/quickjs-LICENSE" },
    .{ .source = "sdk/metask/agentcore.h", .bundle_path = "include/metask/agentcore.h" },
    .{ .source = "sdk/zig/build.zig", .bundle_path = "bindings/zig/build.zig" },
    .{ .source = "sdk/zig/root.zig", .bundle_path = "bindings/zig/src/root.zig" },
    .{ .source = "sdk/zig/request_gate.zig", .bundle_path = "bindings/zig/src/request_gate.zig" },
    .{ .source = "sdk/zig/protocol.zig", .bundle_path = "bindings/zig/src/protocol.zig" },
    .{ .source = "sdk/zig/types.zig", .bundle_path = "bindings/zig/src/types.zig" },
    .{ .source = "sdk/rust/build.rs", .bundle_path = "bindings/rust/build.rs" },
    .{ .source = "sdk/rust/src/lib.rs", .bundle_path = "bindings/rust/src/lib.rs" },
    .{ .source = "sdk/rust/src/constraints.rs", .bundle_path = "bindings/rust/src/constraints.rs" },
    .{ .source = "sdk/rust/src/raw.rs", .bundle_path = "bindings/rust/src/raw.rs" },
    .{ .source = "sdk/rust/examples/link_probe.rs", .bundle_path = "bindings/rust/examples/link_probe.rs" },
    .{ .source = "sdk/rust/tests/background_host.rs", .bundle_path = "bindings/rust/tests/background_host.rs" },
};
