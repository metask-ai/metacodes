//! Deterministic, process-level Zig test sharding for the metacodes core graph.
//!
//! The build compiles the suite once and runs this executable N times. Each
//! process selects tests by a stable hash of the full test name. Reports carry
//! count plus two commutative 64-bit fingerprints so the aggregate gate can
//! reject missing or duplicated coverage rather than trusting exit codes alone.

const builtin = @import("builtin");
const std = @import("std");
const test_id_record = @import("test_id_record.zig");

pub const std_options: std.Options = .{
    .unexpected_error_tracing = builtin.os.tag != .windows and (std.Options{}).unexpected_error_tracing,
};

const shard_count_env = "METACODES_TEST_SHARD_COUNT";
const shard_index_env = "METACODES_TEST_SHARD_INDEX";
const skip_files_env = "METACODES_TEST_SKIP_FILES";
const source_root_env = "METACODES_TEST_SOURCE_ROOT";
const fnv1a_offset_basis: u64 = 14_695_981_039_346_656_037;
const fnv1a_prime: u64 = 1_099_511_628_211;
const partition = "fnv1a64-name-v1";

const ShardConfig = struct {
    count: usize,
    index: usize,
};

const Fingerprint = struct {
    xor: u64 = 0,
    sum: u64 = 0,

    fn add(self: *Fingerprint, hash: u64) void {
        self.xor ^= hash;
        self.sum +%= hash;
    }
};

fn readUnsignedEnvironment(environ: std.process.Environ, key: []const u8) !usize {
    const allocator = std.heap.page_allocator;
    const raw = try environ.getAlloc(allocator, key);
    defer allocator.free(raw);
    return std.fmt.parseUnsigned(usize, raw, 10);
}

fn readShardConfig(environ: std.process.Environ) !ShardConfig {
    const count = try readUnsignedEnvironment(environ, shard_count_env);
    const index = try readUnsignedEnvironment(environ, shard_index_env);
    if (count == 0 or count > 64 or index >= count) return error.InvalidShardConfiguration;
    return .{ .count = count, .index = index };
}

fn optionalEnvironment(environ: std.process.Environ, key: []const u8) ?[]const u8 {
    return environ.getAlloc(std.heap.page_allocator, key) catch |err| switch (err) {
        error.EnvironmentVariableMissing => null,
        else => std.debug.panic("cannot read {s}: {t}", .{ key, err }),
    };
}

fn unaffectedPrefix(allocator: std.mem.Allocator, source_root: []const u8, path: []const u8) !?[]const u8 {
    if (!std.mem.startsWith(u8, path, source_root) or !std.mem.endsWith(u8, path, ".zig")) return null;
    const stem = path[source_root.len .. path.len - ".zig".len];
    if (stem.len == 0) return null;
    const prefix = try std.fmt.allocPrint(allocator, "{s}.", .{stem});
    std.mem.replaceScalar(u8, prefix, '/', '.');
    return prefix;
}

fn unaffectedPrefixes(allocator: std.mem.Allocator, source_root: []const u8, skip_files: []const u8) ![]const []const u8 {
    var prefixes: std.ArrayList([]const u8) = .empty;
    var paths = std.mem.tokenizeScalar(u8, skip_files, ',');
    while (paths.next()) |path| {
        if (try unaffectedPrefix(allocator, source_root, path)) |prefix| try prefixes.append(allocator, prefix);
    }
    return prefixes.toOwnedSlice(allocator);
}

fn isUnaffected(name: []const u8, prefixes: []const []const u8) bool {
    for (prefixes) |prefix| {
        if (std.mem.startsWith(u8, name, prefix)) return true;
    }
    return false;
}

fn hashTestName(name: []const u8) u64 {
    var hash = fnv1a_offset_basis;
    for (name) |byte| {
        hash ^= byte;
        hash *%= fnv1a_prime;
    }
    return hash;
}

fn shardForTest(name: []const u8, shard_count: usize) usize {
    return @intCast(hashTestName(name) % @as(u64, @intCast(shard_count)));
}

/// A private copy of the start-up environment, made before any test runs.
///
/// Every `Io.Threaded` built from `init.environ` — `std.debug`'s, on the first
/// print anywhere in the process, and each test's `std.testing.io` — reads the
/// start-up `envp` array lazily. Tests change the environment with setenv and
/// unsetenv, and libc may free a string that array still points at: on macOS
/// an entry replaced while `environ` was still that array is reallocated, and
/// freed, by a later longer replacement once the array has moved. The scan
/// then read a reused `HOME` slot holding a two-byte string and panicked the
/// first test in its shard to print to stderr — after a test added elsewhere
/// had only changed which tests ran before it.
fn stableEnviron(environ: std.process.Environ) std.process.Environ {
    if (@TypeOf(environ.block) != std.process.Environ.PosixBlock) return environ;
    const allocator = std.heap.page_allocator;
    const source = environ.block.slice;
    const copy = allocator.allocSentinel(?[*:0]const u8, source.len, null) catch
        @panic("cannot copy the start-up environment");
    for (source, copy) |entry, *slot| {
        slot.* = (allocator.dupeZ(u8, std.mem.span(entry.?)) catch
            @panic("cannot copy the start-up environment")).ptr;
    }
    return .{ .block = .{ .slice = copy } };
}

fn openTestIds(record: *test_id_record.Record, buffer: []u8, io: std.Io, environ: std.process.Environ, args: std.process.Args, shard: ShardConfig) bool {
    const dir_path = test_id_record.dirFromEnviron(environ) orelse return false;
    const allocator = std.heap.page_allocator;
    const argv = args.toSlice(allocator) catch @panic("cannot read the test binary path");
    const suffix = std.fmt.allocPrint(allocator, "-{}of{}", .{ shard.index, shard.count }) catch @panic("OOM");
    test_id_record.open(record, buffer, io, environ, dir_path, argv[0], suffix);
    return true;
}

fn elapsedMs(elapsed_ns: u64) f64 {
    return @as(f64, @floatFromInt(elapsed_ns)) / std.time.ns_per_ms;
}

pub fn main(init: std.process.Init.Minimal) void {
    @disableInstrumentation();

    const environ = stableEnviron(init.environ);
    if (std.Options.debug_threaded_io) |threaded| {
        threaded.environ = .{ .process_environ = environ };
    }

    const shard = readShardConfig(environ) catch |err|
        std.debug.panic("invalid {s}/{s}: {t}", .{ shard_count_env, shard_index_env, err });
    const test_fns = builtin.test_functions;
    const unaffected: []const []const u8 = if (optionalEnvironment(environ, source_root_env)) |source_root|
        if (optionalEnvironment(environ, skip_files_env)) |skip_files|
            unaffectedPrefixes(std.heap.page_allocator, source_root, skip_files) catch @panic("OOM")
        else
            &.{}
    else
        &.{};
    const runner_io = std.Io.Threaded.global_single_threaded.io();
    var stdout_buffer: [4096]u8 = undefined;
    var stdout_file_writer: std.Io.File.Writer = .init(.stdout(), runner_io, &stdout_buffer);
    const stdout = &stdout_file_writer.interface;
    var test_ids: test_id_record.Record = undefined;
    var test_ids_buffer: [4096]u8 = undefined;
    const recording = openTestIds(&test_ids, &test_ids_buffer, runner_io, environ, init.args, shard);

    var selected_total: usize = 0;
    var all_fingerprint: Fingerprint = .{};
    var selected_fingerprint: Fingerprint = .{};
    for (test_fns) |test_fn| {
        const hash = hashTestName(test_fn.name);
        all_fingerprint.add(hash);
        if (shardForTest(test_fn.name, shard.count) == shard.index) {
            selected_total = std.math.add(usize, selected_total, 1) catch
                @panic("selected test count overflow");
            selected_fingerprint.add(hash);
        }
    }

    stdout.print(
        "test_shard index={} count={} selected={} total={} partition={s} all_xor={x} all_sum={x}\n",
        .{ shard.index, shard.count, selected_total, test_fns.len, partition, all_fingerprint.xor, all_fingerprint.sum },
    ) catch @panic("failed to write test shard header");

    var selected_index: usize = 0;
    var passed: usize = 0;
    var skipped: usize = 0;
    var failed: usize = 0;
    var leaked: usize = 0;
    var total_ns: u64 = 0;

    for (test_fns, 0..) |test_fn, global_index| {
        if (shardForTest(test_fn.name, shard.count) != shard.index) continue;
        selected_index = std.math.add(usize, selected_index, 1) catch
            @panic("selected test index overflow");

        if (isUnaffected(test_fn.name, unaffected)) {
            skipped = std.math.add(usize, skipped, 1) catch
                @panic("skipped test count overflow");
            stdout.print(
                "test_time_ms=0.000 status=skip reason=unaffected shard={}/{} shard_index={}/{} global_index={}/{} name=\"{s}\"\n",
                .{ shard.index, shard.count, selected_index, selected_total, global_index + 1, test_fns.len, test_fn.name },
            ) catch @panic("failed to write skipped test result");
            continue;
        }

        std.testing.allocator_instance = .{};
        std.testing.io_instance = @import("platform").signal.threadedIo(std.testing.allocator, .{
            .argv0 = .init(init.args),
            .environ = environ,
        });
        // The fast gate stays terse: tests that intentionally exercise warning
        // paths should assert behavior, not make a successful build look like
        // a failed command. The timing diagnostic keeps .warn for investigation.
        std.testing.log_level = .err;
        std.testing.environ = environ;

        // The error return trace lives in this frame and is only appended to: every
        // `return error.X` that unwinds into this loop (a skip is one) leaves its frames
        // behind, so a later failure would print them ahead of its own. Start each test
        // from an empty trace so what is dumped belongs to the test that failed.
        if (@errorReturnTrace()) |trace| trace.index = 0;
        const start_ns = std.Io.Clock.awake.now(std.testing.io).nanoseconds;
        const result = test_fn.func();
        const end_ns = std.Io.Clock.awake.now(std.testing.io).nanoseconds;
        const elapsed_ns: u64 = @intCast(end_ns - start_ns);
        total_ns = std.math.add(u64, total_ns, elapsed_ns) catch
            @panic("aggregate test duration overflow");

        std.testing.io_instance.deinit();
        if (std.testing.allocator_instance.deinit() == .leak) {
            leaked = std.math.add(usize, leaked, 1) catch
                @panic("leaked test count overflow");
            std.debug.print(
                "test_time_ms={d:.3} status=leak shard={}/{} global_index={}/{} name=\"{s}\"\n",
                .{ elapsedMs(elapsed_ns), shard.index, shard.count, global_index + 1, test_fns.len, test_fn.name },
            );
        }

        if (recording) test_ids.write(if (result) |_| .pass else |err| switch (err) {
            error.SkipZigTest => .skip,
            else => .fail,
        }, test_fn.name);

        if (result) |_| {
            passed = std.math.add(usize, passed, 1) catch
                @panic("passed test count overflow");
        } else |err| switch (err) {
            error.SkipZigTest => {
                skipped = std.math.add(usize, skipped, 1) catch
                    @panic("skipped test count overflow");
                stdout.print(
                    "test_time_ms={d:.3} status=skip shard={}/{} shard_index={}/{} global_index={}/{} name=\"{s}\"\n",
                    .{ elapsedMs(elapsed_ns), shard.index, shard.count, selected_index, selected_total, global_index + 1, test_fns.len, test_fn.name },
                ) catch @panic("failed to write skipped test result");
            },
            else => {
                failed = std.math.add(usize, failed, 1) catch
                    @panic("failed test count overflow");
                std.debug.print(
                    "test_time_ms={d:.3} status=fail error={t} shard={}/{} shard_index={}/{} global_index={}/{} name=\"{s}\"\n",
                    .{ elapsedMs(elapsed_ns), err, shard.index, shard.count, selected_index, selected_total, global_index + 1, test_fns.len, test_fn.name },
                );
                if (@errorReturnTrace()) |trace| std.debug.dumpErrorReturnTrace(trace);
            },
        }
    }

    stdout.print(
        "test_shard_summary index={} count={} selected={} passed={} skipped={} failed={} leaked={} test_total_ms={d:.3} partition={s} selected_xor={x} selected_sum={x}\n",
        .{ shard.index, shard.count, selected_total, passed, skipped, failed, leaked, elapsedMs(total_ns), partition, selected_fingerprint.xor, selected_fingerprint.sum },
    ) catch @panic("failed to write test shard summary");
    stdout.flush() catch @panic("failed to flush test shard summary");
    if (recording) test_ids.close(runner_io);
    if (failed != 0 or leaked != 0) std.process.exit(1);
}

test "a skipped file names only its own tests under its own suite root" {
    const allocator = std.testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const prefixes = try unaffectedPrefixes(arena, "tests/", "tests/component/a_test.zig,apps/cli/tests/component/b_test.zig,tests/component/,tests/x.py");
    try std.testing.expectEqual(@as(usize, 1), prefixes.len);
    try std.testing.expectEqualStrings("component.a_test.", prefixes[0]);
    try std.testing.expect(isUnaffected("component.a_test.test.runs", prefixes));
    try std.testing.expect(isUnaffected("component.a_test.Fixture.test.nested", prefixes));
    try std.testing.expect(!isUnaffected("component.a_test_more.test.other file", prefixes));
    try std.testing.expect(!isUnaffected("component.b_test.test.other suite", prefixes));
    try std.testing.expectEqual(@as(usize, 0), (try unaffectedPrefixes(arena, "tests/", "")).len);
}

test "stable FNV partition does not drift" {
    try std.testing.expectEqual(@as(usize, 1), shardForTest("cli.test.example", 4));
}

test "each test name belongs to exactly one shard" {
    const names = [_][]const u8{ "suite.test.alpha", "suite.test.beta", "suite.test.gamma", "suite.test.delta" };
    for (1..9) |count| {
        for (names) |name| {
            var matches: usize = 0;
            for (0..count) |index| {
                if (shardForTest(name, count) == index) matches += 1;
            }
            try std.testing.expectEqual(@as(usize, 1), matches);
        }
    }
}
