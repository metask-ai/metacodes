//! Test-only resolver for the native Lean kernels that kernel-gated tests run.
//!
//! `zig build` stages each kernel from this checkout's own Lean sources and
//! hands the test process only its path (`METACODES_TEST_<KIND>_KERNEL_PATH`):
//! the digest is a build-time fact, so it is read from the provenance sidecar
//! the build script writes beside the binary after its native smoke. An
//! operator may still pin a kernel explicitly with the PATH + SHA256 pair.
//!
//! Unset PATH means "no kernel for this run" and callers skip. Anything else
//! that does not resolve (relative path, malformed digest, missing or
//! unreadable sidecar) is an error, so a broken configuration fails the test
//! instead of turning it into a silent skip.
//!
//! The digest pins the bytes the runtime will execute: `runtime.zig` and
//! `project_harness_runtime.zig` hash the checker before and after every call
//! and fail closed on any difference, so a sidecar that disagrees with its
//! binary fails the test rather than vouching for itself.

const std = @import("std");
const paths = @import("platform").paths;
const sync = @import("platform").sync;

pub const Kind = enum {
    formal,
    project,

    pub fn pathVariable(_: Kind) [:0]const u8 {
        return "METACODES_TEST_LEAN_KERNEL_PATH";
    }

    pub fn digestVariable(_: Kind) [:0]const u8 {
        return "METACODES_TEST_LEAN_KERNEL_SHA256";
    }
};

pub const Kernel = struct {
    /// Absolute path; borrowed from the process environment (or the caller's
    /// argument for `resolveFrom`).
    path: []const u8,
    expected_sha256: [64]u8,
};

pub const Error = error{
    /// SHA256 without PATH, a relative PATH, or a malformed SHA256.
    InvalidTestKernelConfig,
    /// PATH without SHA256 and no usable `<PATH>.provenance.json` beside it.
    TestKernelSidecarUnavailable,
};

const sidecar_suffix = ".provenance.json";
const max_sidecar_bytes = 16 * 1024;

var legacy_test_env_warned: std.atomic.Value(bool) = .init(false);

fn warnLegacyTestEnvOnce() void {
    const legacy_vars = [_][]const u8{
        "METACODES_TEST_FORMAL_KERNEL_PATH",
        "METACODES_TEST_FORMAL_KERNEL_SHA256",
        "METACODES_TEST_PROJECT_KERNEL_PATH",
        "METACODES_TEST_PROJECT_KERNEL_SHA256",
    };
    var buf: [256]u8 = undefined;
    inline for (legacy_vars) |name| {
        switch (paths.envRaw(name, &buf)) {
            .unset, .empty => {},
            .value, .too_long => {
                if (legacy_test_env_warned.cmpxchgStrong(false, true, .acq_rel, .acquire) == null) {
                    std.debug.print("warning: ignoring legacy test env {s}; use METACODES_TEST_LEAN_KERNEL_*\n", .{name});
                }
                return;
            },
        }
    }
}

const PathCache = struct {
    mutex: sync.Mutex = .{},
    items: std.ArrayList([]const u8) = .empty,

    fn intern(self: *PathCache, allocator: std.mem.Allocator, value: []const u8) error{OutOfMemory}![]const u8 {
        _ = self.mutex.lock();
        defer self.mutex.unlock();
        for (self.items.items) |cached| {
            if (std.mem.eql(u8, cached, value)) return cached;
        }
        const owned = try allocator.dupe(u8, value);
        errdefer allocator.free(owned);
        try self.items.append(allocator, owned);
        return owned;
    }
};

var path_cache: PathCache = .{};

pub fn resolve(io: std.Io, kind: Kind) Error!?Kernel {
    warnLegacyTestEnvOnce();
    var stack_buf: [std.fs.max_path_bytes]u8 = undefined;
    var digest_buf: [256]u8 = undefined;
    const raw_path: ?[]const u8 = switch (paths.envRaw(kind.pathVariable(), &stack_buf)) {
        .unset => null,
        .empty => "",
        .too_long => return error.InvalidTestKernelConfig,
        .value => |v| path_cache.intern(std.heap.page_allocator, v) catch return error.InvalidTestKernelConfig,
    };
    const raw_digest = switch (paths.envRaw(kind.digestVariable(), &digest_buf)) {
        .unset => null,
        .empty => "",
        .too_long => return error.InvalidTestKernelConfig,
        .value => |v| v,
    };
    return resolveFrom(io, raw_path, raw_digest);
}

/// Same precedence as `resolve`, over explicit values.
pub fn resolveFrom(io: std.Io, path: ?[]const u8, digest: ?[]const u8) Error!?Kernel {
    const checker_path = path orelse {
        if (digest != null) return error.InvalidTestKernelConfig;
        return null;
    };
    if (!std.fs.path.isAbsolute(checker_path)) return error.InvalidTestKernelConfig;
    if (digest) |text| {
        const expected = parseLowerHex64(text) orelse return error.InvalidTestKernelConfig;
        return .{ .path = checker_path, .expected_sha256 = expected };
    }
    return .{ .path = checker_path, .expected_sha256 = try sidecarDigest(io, checker_path) };
}

fn sidecarDigest(io: std.Io, checker_path: []const u8) Error![64]u8 {
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const sidecar_path = std.fmt.bufPrint(&path_buffer, "{s}{s}", .{ checker_path, sidecar_suffix }) catch
        return error.TestKernelSidecarUnavailable;
    var bytes_buffer: [max_sidecar_bytes]u8 = undefined;
    const bytes = std.Io.Dir.cwd().readFile(io, sidecar_path, &bytes_buffer) catch
        return error.TestKernelSidecarUnavailable;
    if (bytes.len == bytes_buffer.len) return error.TestKernelSidecarUnavailable;
    var parse_buffer: [max_sidecar_bytes]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&parse_buffer);
    const Sidecar = struct { binary_sha256: []const u8 };
    const sidecar = std.json.parseFromSliceLeaky(Sidecar, fba.allocator(), bytes, .{
        .ignore_unknown_fields = true,
    }) catch return error.TestKernelSidecarUnavailable;
    return parseLowerHex64(sidecar.binary_sha256) orelse error.TestKernelSidecarUnavailable;
}

fn parseLowerHex64(text: []const u8) ?[64]u8 {
    if (text.len != 64) return null;
    var result: [64]u8 = undefined;
    for (text, 0..) |byte, index| {
        if (!std.ascii.isDigit(byte) and !(byte >= 'a' and byte <= 'f')) return null;
        result[index] = byte;
    }
    return result;
}

const digest_a = "a" ** 64;

fn writeFixture(dir: std.Io.Dir, name: []const u8, bytes: []const u8) !void {
    try dir.writeFile(std.testing.io, .{ .sub_path = name, .data = bytes });
}

fn tmpRoot(tmp: *std.testing.TmpDir, buffer: []u8) ![]const u8 {
    const len = try tmp.dir.realPath(std.testing.io, buffer);
    return buffer[0..len];
}

test "unset path is not configured, digest alone is a config error" {
    try std.testing.expectEqual(@as(?Kernel, null), try resolveFrom(std.testing.io, null, null));
    try std.testing.expectError(error.InvalidTestKernelConfig, resolveFrom(std.testing.io, null, digest_a));
}

test "explicit pair wins over the sidecar and is validated" {
    const kernel = (try resolveFrom(std.testing.io, "/nonexistent/kernel", digest_a)).?;
    try std.testing.expectEqualStrings(digest_a, &kernel.expected_sha256);
    try std.testing.expectError(error.InvalidTestKernelConfig, resolveFrom(std.testing.io, "relative/kernel", digest_a));
    try std.testing.expectError(error.InvalidTestKernelConfig, resolveFrom(std.testing.io, "/k", "A" ** 64));
    try std.testing.expectError(error.InvalidTestKernelConfig, resolveFrom(std.testing.io, "/k", "a" ** 63));
}

test "path alone takes the digest from the provenance sidecar" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFixture(tmp.dir, "kernel", "binary");
    try writeFixture(tmp.dir, "kernel.provenance.json", "{\"schema_version\":\"x\",\"binary_sha256\":\"" ++ "b" ** 64 ++ "\",\"n\":1}");
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root = try tmpRoot(&tmp, &root_buffer);
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buffer, "{s}/kernel", .{root});
    const kernel = (try resolveFrom(std.testing.io, path, null)).?;
    try std.testing.expectEqualStrings("b" ** 64, &kernel.expected_sha256);
    try std.testing.expectEqualStrings(path, kernel.path);
}

test "path alone without a usable sidecar fails instead of skipping" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root = try tmpRoot(&tmp, &root_buffer);
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buffer, "{s}/kernel", .{root});
    try std.testing.expectError(error.TestKernelSidecarUnavailable, resolveFrom(std.testing.io, path, null));
    try writeFixture(tmp.dir, "kernel.provenance.json", "{\"binary_sha256\":\"" ++ "B" ** 64 ++ "\"}");
    try std.testing.expectError(error.TestKernelSidecarUnavailable, resolveFrom(std.testing.io, path, null));
    try writeFixture(tmp.dir, "kernel.provenance.json", "{\"schema_version\":\"x\"}");
    try std.testing.expectError(error.TestKernelSidecarUnavailable, resolveFrom(std.testing.io, path, null));
    try writeFixture(tmp.dir, "kernel.provenance.json", "not json");
    try std.testing.expectError(error.TestKernelSidecarUnavailable, resolveFrom(std.testing.io, path, null));
}

test "resolve warns and ignores legacy test kernel environment variables" {
    const legacy_vars = [_][:0]const u8{
        "METACODES_TEST_FORMAL_KERNEL_PATH",
        "METACODES_TEST_FORMAL_KERNEL_SHA256",
        "METACODES_TEST_PROJECT_KERNEL_PATH",
        "METACODES_TEST_PROJECT_KERNEL_SHA256",
    };
    const saved_path = try paths.envOwnedZ(std.testing.allocator, "METACODES_TEST_LEAN_KERNEL_PATH");
    defer {
        defer if (saved_path) |v| std.testing.allocator.free(v);
        paths.setEnvUtf8("METACODES_TEST_LEAN_KERNEL_PATH", saved_path) catch {};
    }
    const saved_sha = try paths.envOwnedZ(std.testing.allocator, "METACODES_TEST_LEAN_KERNEL_SHA256");
    defer {
        defer if (saved_sha) |v| std.testing.allocator.free(v);
        paths.setEnvUtf8("METACODES_TEST_LEAN_KERNEL_SHA256", saved_sha) catch {};
    }
    defer inline for (legacy_vars) |name| paths.setEnvUtf8(name, null) catch {};
    inline for (legacy_vars) |name| paths.setEnvUtf8(name, null) catch {};
    try paths.setEnvUtf8("METACODES_TEST_LEAN_KERNEL_PATH", null);
    try paths.setEnvUtf8("METACODES_TEST_LEAN_KERNEL_SHA256", null);

    inline for (legacy_vars) |name| {
        legacy_test_env_warned.store(false, .release);
        try paths.setEnvUtf8(name, "/tmp/old-test-kernel");
        try std.testing.expectEqual(@as(?Kernel, null), try resolve(std.testing.io, .formal));
        try paths.setEnvUtf8(name, null);
    }

    try paths.setEnvUtf8("METACODES_TEST_FORMAL_KERNEL_PATH", "/tmp/old-test-kernel");
    try paths.setEnvUtf8("METACODES_TEST_LEAN_KERNEL_PATH", "/nonexistent/merged-kernel");
    try paths.setEnvUtf8("METACODES_TEST_LEAN_KERNEL_SHA256", digest_a);
    const resolved = (try resolve(std.testing.io, .project)).?;
    try std.testing.expectEqualStrings("/nonexistent/merged-kernel", resolved.path);
    try std.testing.expectEqualStrings(digest_a, &resolved.expected_sha256);
}

test "resolve preserves previously returned path slice across env changes and threads" {
    const saved_path = try paths.envOwnedZ(std.testing.allocator, "METACODES_TEST_LEAN_KERNEL_PATH");
    defer {
        defer if (saved_path) |v| std.testing.allocator.free(v);
        paths.setEnvUtf8("METACODES_TEST_LEAN_KERNEL_PATH", saved_path) catch {};
    }
    const saved_sha = try paths.envOwnedZ(std.testing.allocator, "METACODES_TEST_LEAN_KERNEL_SHA256");
    defer {
        defer if (saved_sha) |v| std.testing.allocator.free(v);
        paths.setEnvUtf8("METACODES_TEST_LEAN_KERNEL_SHA256", saved_sha) catch {};
    }
    try paths.setEnvUtf8("METACODES_TEST_LEAN_KERNEL_SHA256", digest_a);
    try paths.setEnvUtf8("METACODES_TEST_LEAN_KERNEL_PATH", "/nonexistent/first-long-kernel-path");
    const first = (try resolve(std.testing.io, .formal)).?;
    try paths.setEnvUtf8("METACODES_TEST_LEAN_KERNEL_PATH", "/nonexistent/second");
    const second = (try resolve(std.testing.io, .formal)).?;
    try std.testing.expectEqualStrings("/nonexistent/first-long-kernel-path", first.path);
    try std.testing.expectEqualStrings("/nonexistent/second", second.path);
    try std.testing.expect(first.path.ptr != second.path.ptr);

    const Worker = struct {
        fn run() void {
            var i: usize = 0;
            while (i < 64) : (i += 1) {
                const k = resolve(std.testing.io, .formal) catch return;
                if (k) |val| {
                    if (val.path.len == 0) unreachable;
                }
            }
        }
    };
    const t1 = try std.Thread.spawn(.{}, Worker.run, .{});
    const t2 = try std.Thread.spawn(.{}, Worker.run, .{});
    t1.join();
    t2.join();
    try std.testing.expectEqualStrings("/nonexistent/first-long-kernel-path", first.path);
    try std.testing.expectEqualStrings("/nonexistent/second", second.path);
}
