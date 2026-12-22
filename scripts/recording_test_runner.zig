const builtin = @import("builtin");
const std = @import("std");
const test_id_record = @import("test_id_record.zig");
const testing = std.testing;

pub const std_options: std.Options = .{
    .logFn = log,
    .unexpected_error_tracing = builtin.os.tag != .windows and (std.Options{}).unexpected_error_tracing,
};

comptime {
    if (builtin.fuzz) @compileError("scripts/recording_test_runner.zig does not run fuzz tests");
}

const runner_io = std.Io.Threaded.global_single_threaded.io();
var log_err_count: usize = 0;
var stdin_buffer: [4096]u8 = undefined;
var stdout_buffer: [4096]u8 = undefined;
var stdin_reader: std.Io.File.Reader = undefined;
var stdout_writer: std.Io.File.Writer = undefined;
var test_ids: test_id_record.Record = undefined;
var test_ids_buffer: [4096]u8 = undefined;
var recording = false;
var selected_tests: []const std.builtin.TestFn = &.{};
var trace_writer: ?std.Io.File.Writer = null;
var trace_buffer: [1024]u8 = undefined;

const trace_dir_env = "METACODES_TEST_RUNNER_TRACE";
const trace_dir_arg = "--trace-dir=";

fn traceDirFromEnviron(environ: std.process.Environ) ?[]const u8 {
    const dir_path = environ.getAlloc(std.heap.page_allocator, trace_dir_env) catch |err| switch (err) {
        error.EnvironmentVariableMissing => return null,
        else => std.debug.panic("cannot read {s}: {t}", .{ trace_dir_env, err }),
    };
    return if (dir_path.len == 0) null else dir_path;
}

fn openTrace(dir_path: []const u8, argv0: []const u8) !void {
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(runner_io, dir_path);
    var dir = try cwd.openDir(runner_io, dir_path, .{});
    defer dir.close(runner_io);
    const stem = std.fs.path.stem(argv0);
    var name_buffer: [std.fs.max_name_bytes]u8 = undefined;
    var run: usize = 1;
    const file = while (true) : (run += 1) {
        const name = if (run == 1)
            try std.fmt.bufPrint(&name_buffer, "{s}.log", .{stem})
        else
            try std.fmt.bufPrint(&name_buffer, "{s}.{d}.log", .{ stem, run });
        break dir.createFile(runner_io, name, .{ .exclusive = true }) catch |err| switch (err) {
            error.PathAlreadyExists => continue,
            else => return err,
        };
    };
    trace_writer = file.writer(runner_io, &trace_buffer);
    try trace("server starting", "");
}

fn trace(phase: []const u8, name: []const u8) !void {
    if (trace_writer) |*writer| {
        try writer.interface.print("{s}\t{s}\n", .{ phase, name });
        try writer.interface.flush();
    }
}

pub fn main(init: std.process.Init.Minimal) void {
    @disableInstrumentation();
    const allocator = std.heap.page_allocator;
    const args = init.args.toSlice(allocator) catch |err| std.debug.panic("unable to parse command line args: {t}", .{err});
    var listen = false;
    var dir_path = test_id_record.dirFromEnviron(init.environ);
    var trace_dir = traceDirFromEnviron(init.environ);
    for (args[1..]) |arg| {
        if (std.mem.eql(u8, arg, "--listen=-")) {
            listen = true;
        } else if (std.mem.startsWith(u8, arg, "--seed=")) {
            testing.random_seed = std.fmt.parseUnsigned(u32, arg["--seed=".len..], 0) catch
                @panic("unable to parse --seed command line argument");
        } else if (std.mem.startsWith(u8, arg, test_id_record.dir_arg)) {
            dir_path = arg[test_id_record.dir_arg.len..];
        } else if (std.mem.startsWith(u8, arg, trace_dir_arg)) {
            trace_dir = arg[trace_dir_arg.len..];
        } else if (!std.mem.startsWith(u8, arg, "--cache-dir=")) {
            std.debug.panic("unrecognized command line argument: {s}", .{arg});
        }
    }
    selected_tests = selectTests(init.environ);
    if (listen) if (trace_dir) |path| openTrace(path, args[0]) catch |err|
        std.debug.panic("cannot open a trace file in {s}: {t}", .{ path, err });
    if (dir_path) |path| {
        test_id_record.open(&test_ids, &test_ids_buffer, runner_io, init.environ, path, args[0], "");
        recording = true;
    }

    if (listen) {
        mainServer(init) catch |err| std.debug.panic("internal test runner failure: {t}", .{err});
    } else {
        mainTerminal(init);
    }
}

fn selectTests(environ: std.process.Environ) []const std.builtin.TestFn {
    const allocator = std.heap.page_allocator;
    const namespaces = environ.getAlloc(allocator, "METACODES_TEST_NAMESPACES") catch |err| switch (err) {
        error.EnvironmentVariableMissing => return builtin.test_functions,
        else => std.debug.panic("cannot read METACODES_TEST_NAMESPACES: {t}", .{err}),
    };
    var chosen: std.ArrayList(std.builtin.TestFn) = .empty;
    for (builtin.test_functions) |test_fn| {
        if (inNamespaces(namespaces, test_fn.name)) chosen.append(allocator, test_fn) catch @panic("OOM");
    }
    return chosen.items;
}

fn inNamespaces(namespaces: []const u8, name: []const u8) bool {
    var it = std.mem.tokenizeScalar(u8, namespaces, ',');
    while (it.next()) |namespace| {
        if (name.len > namespace.len and std.mem.startsWith(u8, name, namespace) and name[namespace.len] == '.') return true;
    }
    return false;
}

const Outcome = struct {
    status: std.zig.Server.Message.TestResults.Status,
    leak_count: usize,
};

fn runTest(init: std.process.Init.Minimal, test_fn: std.builtin.TestFn) Outcome {
    testing.environ = init.environ;
    testing.allocator_instance = .{};
    testing.io_instance = @import("platform").signal.threadedIo(testing.allocator, .{
        .argv0 = .init(init.args),
        .environ = init.environ,
    });
    log_err_count = 0;
    const status: std.zig.Server.Message.TestResults.Status = if (test_fn.func()) |_| .pass else |err| switch (err) {
        error.SkipZigTest => .skip,
        else => s: {
            if (@errorReturnTrace()) |stack_trace| std.debug.dumpErrorReturnTrace(stack_trace);
            break :s .fail;
        },
    };
    testing.io_instance.deinit();
    const leak_count = testing.allocator_instance.detectLeaks();
    testing.allocator_instance.deinitWithoutLeakChecks();
    if (recording) test_ids.write(switch (status) {
        .pass => .pass,
        .skip => .skip,
        .fail => .fail,
    }, test_fn.name);
    return .{ .status = status, .leak_count = leak_count };
}

fn mainServer(init: std.process.Init.Minimal) !void {
    @disableInstrumentation();
    stdin_reader = .initStreaming(.stdin(), runner_io, &stdin_buffer);
    stdout_writer = .initStreaming(.stdout(), runner_io, &stdout_buffer);
    var server = try std.zig.Server.init(.{
        .in = &stdin_reader.interface,
        .out = &stdout_writer.interface,
        .zig_version = builtin.zig_version_string,
    });

    while (true) {
        try trace("waiting for command", "");
        const hdr = try server.receiveMessage();
        switch (hdr.tag) {
            .exit => {
                try trace("exit requested", "");
                if (recording) test_ids.close(runner_io);
                try trace("exiting", "");
                if (trace_writer) |writer| writer.file.close(runner_io);
                return std.process.exit(0);
            },
            .query_test_metadata => {
                try trace("sending metadata", "");
                const allocator = std.heap.page_allocator;
                const test_fns = selected_tests;
                var string_bytes: std.ArrayList(u8) = .empty;
                defer string_bytes.deinit(allocator);
                try string_bytes.append(allocator, 0);
                const names = try allocator.alloc(u32, test_fns.len);
                defer allocator.free(names);
                const expected_panic_msgs = try allocator.alloc(u32, test_fns.len);
                defer allocator.free(expected_panic_msgs);
                for (test_fns, names, expected_panic_msgs) |test_fn, *name, *expected_panic_msg| {
                    name.* = @intCast(string_bytes.items.len);
                    try string_bytes.appendSlice(allocator, test_fn.name);
                    try string_bytes.append(allocator, 0);
                    expected_panic_msg.* = 0;
                }
                try server.serveTestMetadata(.{
                    .names = names,
                    .expected_panic_msgs = expected_panic_msgs,
                    .string_bytes = string_bytes.items,
                });
            },
            .run_test => {
                try trace("reading test index", "");
                const index = try server.receiveBody_u32();
                const test_fn = selected_tests[index];
                try trace("sending test_started", test_fn.name);
                try server.serveStringMessage(.test_started, &.{});
                try trace("started", test_fn.name);
                const outcome = runTest(init, test_fn);
                try trace(@tagName(outcome.status), test_fn.name);
                const Flags = std.zig.Server.Message.TestResults.Flags;
                try server.serveTestResults(.{
                    .index = index,
                    .flags = .{
                        .status = outcome.status,
                        .fuzz = false,
                        .log_err_count = std.math.lossyCast(@FieldType(Flags, "log_err_count"), log_err_count),
                        .leak_count = std.math.lossyCast(@FieldType(Flags, "leak_count"), outcome.leak_count),
                    },
                });
            },
            else => {
                std.debug.print("unsupported message: {x}\n", .{@intFromEnum(hdr.tag)});
                std.process.exit(1);
            },
        }
    }
}

fn mainTerminal(init: std.process.Init.Minimal) void {
    var passed: usize = 0;
    var skipped: usize = 0;
    var failed: usize = 0;
    var leaked: usize = 0;
    var logged_errors: usize = 0;
    for (selected_tests) |test_fn| {
        testing.log_level = .warn;
        const outcome = runTest(init, test_fn);
        logged_errors += log_err_count;
        if (outcome.leak_count != 0) leaked += 1;
        switch (outcome.status) {
            .pass => passed += 1,
            .skip => skipped += 1,
            .fail => {
                failed += 1;
                std.debug.print("FAIL {s}\n", .{test_fn.name});
            },
        }
    }
    if (recording) test_ids.close(runner_io);
    std.debug.print("{d} passed; {d} skipped; {d} failed; {d} leaked; {d} errors logged.\n", .{ passed, skipped, failed, leaked, logged_errors });
    if (failed != 0 or leaked != 0 or logged_errors != 0) std.process.exit(1);
}

pub fn log(
    comptime message_level: std.log.Level,
    comptime scope: @EnumLiteral(),
    comptime format: []const u8,
    args: anytype,
) void {
    @disableInstrumentation();
    if (@intFromEnum(message_level) <= @intFromEnum(std.log.Level.err)) {
        log_err_count +|= 1;
    }
    if (@intFromEnum(message_level) <= @intFromEnum(testing.log_level)) {
        std.debug.print(
            "[" ++ @tagName(scope) ++ "] (" ++ @tagName(message_level) ++ "): " ++ format ++ "\n",
            args,
        );
    }
}
