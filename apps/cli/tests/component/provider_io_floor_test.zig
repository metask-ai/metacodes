const std = @import("std");
const builtin = @import("builtin");
const cli_args = @import("cli_arguments.zig");
const app_mod = @import("metacodes-runner").app_root;
const core = @import("test_core");

const App = app_mod.App;
const testing = std.testing;
const ppaths = @import("platform").paths;
const pnet = @import("platform").net;
const silent = core.api_silent_address;

const EnvGuard = struct {
    name: [*:0]const u8,
    previous: ?[:0]u8,

    fn set(name: [*:0]const u8, value: ?[*:0]const u8) !EnvGuard {
        const previous = if (std.c.getenv(name)) |raw| try testing.allocator.dupeZ(u8, std.mem.span(raw)) else null;
        if (value) |v| ppaths.setEnv(name, v) else ppaths.unsetEnv(name);
        return .{ .name = name, .previous = previous };
    }

    fn restore(self: *EnvGuard) void {
        if (self.previous) |previous| {
            ppaths.setEnv(self.name, previous.ptr);
            testing.allocator.free(previous);
        } else ppaths.unsetEnv(self.name);
    }
};

const Config = @TypeOf(cli_args.parse(&.{}, testing.allocator));

const Entry = enum { print_mode, serve_session };

const provider_kinds = [_]core.types_mod.ProviderKind{ .anthropic, .openai, .gemini, .bedrock };

fn modelClientIo(app: *App) std.Io {
    return switch (app.config.provider_kind) {
        .openai => app.openai_client.?.http_client.io,
        .gemini => app.gemini_client.?.http_client.io,
        .bedrock => app.bedrock_client.?.http_client.io,
        .anthropic => app.api_client.http_client.io,
    };
}

fn openApp(entry: Entry, gpa: std.mem.Allocator, io: std.Io, config: Config) !*App {
    return switch (entry) {
        .print_mode => App.initWithOptions(gpa, io, config, "test-key", .{}),
        .serve_session => {
            const factory: app_mod.SessionFactory = .{ .config = config, .api_key = "test-key" };
            const id = core.session_id.gen();
            return factory.open(gpa, io, &id, false);
        },
    };
}

test "L2 a model request from metacodes -p or a serve session starts within 10 s on a 2- or 4-core machine when the first resolved address never answers" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const a = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const aa = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var home_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const home = try aa.dupeZ(u8, home_buffer[0..try tmp.dir.realPath(testing.io, &home_buffer)]);
    var guards = [_]EnvGuard{
        try EnvGuard.set("HOME", home.ptr),
        try EnvGuard.set("METACODES_HOME", null),
        try EnvGuard.set("METACODES_NO_PROBE", "1"),
        try EnvGuard.set("METACODES_KG_AUTOSTART", "0"),
    };
    defer {
        var i = guards.len;
        while (i > 0) {
            i -= 1;
            guards[i].restore();
        }
    }

    const live = try pnet.listenLoopback(0, 128);
    defer pnet.closeSocket(live.sock);
    silent.SilentFirstLookup.install(live.port);
    defer silent.SilentFirstLookup.remove();

    const argv = [_][*:0]const u8{ "metacodes", "--base-url", "http://127.0.0.1:1/v1", "--model", "test-model" };
    var parsed = cli_args.parse(&argv, aa);
    try testing.expect(parsed.parse_error == null);
    parsed.mcp_connect = .disabled;

    for ([_]Entry{ .print_mode, .serve_session }) |entry| {
        for ([_]usize{ 1, 3 }) |cpu_async_limit| {
            for (provider_kinds) |kind| {
                var config = parsed;
                config.provider_kind = kind;
                var io_rt = @import("platform").signal.threadedIo(a, .{ .async_limit = .limited(cpu_async_limit) });
                defer io_rt.deinit();
                const app = try openApp(entry, a, io_rt.io(), config);
                defer app.deinit();
                var request = silent.SilentFirstRequest{ .io = silent.SilentConnect.wrap(modelClientIo(app)), .port = live.port };
                request.run();
                errdefer std.debug.print("{t} async limit {d} {t}: elapsed {d} ms, failure {s}\n", .{ entry, cpu_async_limit, kind, request.elapsed_ms, request.failureName() });
                try testing.expect(request.failure == null);
                try testing.expect(request.elapsed_ms >= 0 and request.elapsed_ms < 10_000);
                try silent.SilentFirstRequest.awaitLookupsSettled(io_rt.io());
            }
        }
    }
}
