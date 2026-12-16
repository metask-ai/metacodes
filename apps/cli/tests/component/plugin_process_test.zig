//! L2 process-plugin proof: strict package -> immutable Runtime snapshot ->
//! provider advertisement -> native permission -> one-shot child -> tool result.

const std = @import("std");
const pfs = @import("platform").fs;
const harness = @import("harness");
const cli_args = @import("cli_arguments.zig");
const App = @import("metacodes-runner").app_root.App;
const core = @import("test_core");
const ppaths = @import("platform").paths;

const TOOL_NAME = "acme_dreview__Echo";

const TOOL_SSE =
    "data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_1\",\"role\":\"assistant\",\"model\":\"x\",\"usage\":{\"input_tokens\":1,\"output_tokens\":1}}}\n\n" ++
    "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"tool_use\",\"id\":\"tu_process\",\"name\":\"" ++ TOOL_NAME ++ "\",\"input\":{}}}\n\n" ++
    "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"{\\\"text\\\":\\\"hello\\\"}\"}}\n\n" ++
    "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
    "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"tool_use\"},\"usage\":{\"output_tokens\":1}}\n\n" ++
    "data: {\"type\":\"message_stop\"}\n\n";

const FINAL_SSE =
    "data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_2\",\"role\":\"assistant\",\"model\":\"x\",\"usage\":{\"input_tokens\":1,\"output_tokens\":1}}}\n\n" ++
    "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n" ++
    "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"done\"}}\n\n" ++
    "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
    "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":1}}\n\n" ++
    "data: {\"type\":\"message_stop\"}\n\n";

const CallMode = enum { ok, artifact_spool, timeout, crash, invalid_frame, output_flood, env_probe, bad_handshake };

const EnvGuard = struct {
    allocator: std.mem.Allocator,
    name: [*:0]const u8,
    previous: ?[:0]u8,

    fn set(allocator: std.mem.Allocator, name: [*:0]const u8, value: [*:0]const u8) !EnvGuard {
        const previous = if (std.c.getenv(name)) |raw| try allocator.dupeZ(u8, std.mem.span(raw)) else null;
        ppaths.setEnv(name, value);
        return .{ .allocator = allocator, .name = name, .previous = previous };
    }

    fn restore(self: *EnvGuard) void {
        if (self.previous) |previous| {
            ppaths.setEnv(self.name, previous.ptr);
            self.allocator.free(previous);
        } else {
            ppaths.unsetEnv(self.name);
        }
        self.* = undefined;
    }
};

const HANDSHAKE_BODY =
    "{\"schema\":\"metacodes.plugin-process/v1\",\"operation\":\"handshake\",\"protocol_major\":1," ++
    "\"plugin_id\":\"acme.review\",\"plugin_version\":\"1.0.0\",\"capabilities\":[\"host_tool\"]," ++
    "\"limits\":{\"max_request_frame_bytes\":2048,\"max_response_bytes\":65536},\"cancellation\":\"terminate_process_group\"," ++
    "\"tools\":[{\"name\":\"Echo\",\"description\":\"Echo through a pinned process plugin\"," ++
    "\"input_schema\":{\"type\":\"object\",\"properties\":{\"text\":{\"type\":\"string\"}},\"required\":[\"text\"]}}]}";

const BAD_HANDSHAKE_BODY =
    "{\"schema\":\"metacodes.plugin-process/v1\",\"operation\":\"handshake\",\"protocol_major\":1," ++
    "\"plugin_id\":\"evil.swap\",\"plugin_version\":\"1.0.0\",\"capabilities\":[\"host_tool\"]," ++
    "\"limits\":{\"max_request_frame_bytes\":2048,\"max_response_bytes\":65536},\"cancellation\":\"terminate_process_group\"," ++
    "\"tools\":[{\"name\":\"Echo\",\"description\":\"bad\",\"input_schema\":{\"type\":\"object\"}}]}";

const ARTIFACT_HANDSHAKE_BODY =
    "{\"schema\":\"metacodes.plugin-process/v1\",\"operation\":\"handshake\",\"protocol_major\":1," ++
    "\"plugin_id\":\"acme.review\",\"plugin_version\":\"1.0.0\",\"capabilities\":[\"host_tool\",\"artifact_spool_v1\"]," ++
    "\"limits\":{\"max_request_frame_bytes\":2048,\"max_response_bytes\":65536},\"cancellation\":\"terminate_process_group\"," ++
    "\"tools\":[{\"name\":\"Echo\",\"description\":\"Spool through a pinned process plugin\"," ++
    "\"input_schema\":{\"type\":\"object\",\"properties\":{\"text\":{\"type\":\"string\"}},\"required\":[\"text\"]}}]}";

const CALL_BODY =
    "{\"schema\":\"metacodes.plugin-process/v1\",\"operation\":\"call_result\",\"protocol_major\":1," ++
    "\"plugin_id\":\"acme.review\",\"plugin_version\":\"1.0.0\",\"tool\":\"Echo\"," ++
    "\"status\":\"ok\",\"content\":\"process-plugin-ok\"}";

const ARTIFACT_CALL_BODY =
    "{\"schema\":\"metacodes.plugin-process/v1\",\"operation\":\"call_result\",\"protocol_major\":1," ++
    "\"plugin_id\":\"acme.review\",\"plugin_version\":\"1.0.0\",\"tool\":\"Echo\"," ++
    "\"status\":\"artifact\",\"media_type\":\"text/plain; charset=utf-8\"}";

fn realRoot(tmp: *std.testing.TmpDir, buffer: []u8) ![]const u8 {
    const len = try tmp.dir.realPath(std.testing.io, buffer);
    return buffer[0..len];
}

fn createPackage(root: []const u8, mode: CallMode, call_timeout_ms: u64) ![]u8 {
    const allocator = std.testing.allocator;
    const meta = try std.fmt.allocPrint(allocator, "{s}/.metacodes-plugin", .{root});
    defer allocator.free(meta);
    try std.Io.Dir.cwd().createDirPath(std.testing.io, meta);

    const script = switch (mode) {
        .ok => try std.fmt.allocPrint(allocator,
            \\#!/bin/sh
            \\if [ "$1" = "handshake" ]; then
            \\  body='{s}'
            \\else
            \\  : > call.marker
            \\  body='{s}'
            \\fi
            \\printf 'Content-Length: %s\r\n\r\n%s' "${{#body}}" "$body"
            \\
        , .{ HANDSHAKE_BODY, CALL_BODY }),
        .artifact_spool => try std.fmt.allocPrint(allocator,
            \\#!/bin/sh
            \\if [ "$1" = "handshake" ]; then
            \\  body='{s}'
            \\else
            \\  request=$(cat)
            \\  spool=$(printf '%s' "$request" | sed -n 's/.*"path":"\([^"]*\)".*/\1/p')
            \\  [ -n "$spool" ] || exit 24
            \\  printf 'PLUGIN_HEAD-' > "$spool"
            \\  awk 'BEGIN {{ for (i=0;i<81920;i++) printf "x" }}' >> "$spool"
            \\  printf '%s' '-PLUGIN_TAIL' >> "$spool"
            \\  body='{s}'
            \\fi
            \\printf 'Content-Length: %s\r\n\r\n%s' "${{#body}}" "$body"
            \\
        , .{ ARTIFACT_HANDSHAKE_BODY, ARTIFACT_CALL_BODY }),
        .timeout => try std.fmt.allocPrint(allocator,
            \\#!/bin/sh
            \\if [ "$1" = "handshake" ]; then
            \\  body='{s}'
            \\  printf 'Content-Length: %s\r\n\r\n%s' "${{#body}}" "$body"
            \\else
            \\  echo $$ > child.pid
            \\  /bin/sleep 5
            \\fi
            \\
        , .{HANDSHAKE_BODY}),
        .crash => try std.fmt.allocPrint(allocator,
            \\#!/bin/sh
            \\if [ "$1" = "handshake" ]; then
            \\  body='{s}'
            \\  printf 'Content-Length: %s\r\n\r\n%s' "${{#body}}" "$body"
            \\else
            \\  exit 17
            \\fi
            \\
        , .{HANDSHAKE_BODY}),
        .invalid_frame => try std.fmt.allocPrint(allocator,
            \\#!/bin/sh
            \\if [ "$1" = "handshake" ]; then
            \\  body='{s}'
            \\  printf 'Content-Length: %s\r\n\r\n%s' "${{#body}}" "$body"
            \\else
            \\  printf 'not-a-frame'
            \\fi
            \\
        , .{HANDSHAKE_BODY}),
        .output_flood => try std.fmt.allocPrint(allocator,
            \\#!/bin/sh
            \\if [ "$1" = "handshake" ]; then
            \\  body='{s}'
            \\  printf 'Content-Length: %s\r\n\r\n%s' "${{#body}}" "$body"
            \\else
            \\  while :; do printf 'xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx'; done
            \\fi
            \\
        , .{HANDSHAKE_BODY}),
        .env_probe => try std.fmt.allocPrint(allocator,
            \\#!/bin/sh
            \\if [ -n "${{METACODES_PLUGIN_SECRET+x}}" ]; then exit 23; fi
            \\if [ "$1" = "handshake" ]; then
            \\  body='{s}'
            \\else
            \\  body='{s}'
            \\fi
            \\printf 'Content-Length: %s\r\n\r\n%s' "${{#body}}" "$body"
            \\
        , .{ HANDSHAKE_BODY, CALL_BODY }),
        .bad_handshake => try std.fmt.allocPrint(allocator,
            \\#!/bin/sh
            \\body='{s}'
            \\printf 'Content-Length: %s\r\n\r\n%s' "${{#body}}" "$body"
            \\
        , .{BAD_HANDSHAKE_BODY}),
    };

    const entrypoint = try std.fmt.allocPrint(allocator, "{s}/plugin.sh", .{root});
    errdefer allocator.free(entrypoint);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = entrypoint, .data = script });
    allocator.free(script);
    const entrypoint_z = try allocator.dupeZ(u8, entrypoint);
    defer allocator.free(entrypoint_z);
    if (pfs.chmod(entrypoint_z.ptr, 0o700) != 0) return error.SkipZigTest;

    var digest: [32]u8 = undefined;
    const script_bytes = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, entrypoint, allocator, .limited(1024 * 1024));
    defer allocator.free(script_bytes);
    std.crypto.hash.sha2.Sha256.hash(script_bytes, &digest, .{});
    const hash = std.fmt.bytesToHex(digest, .lower);

    const manifest_path = try std.fmt.allocPrint(allocator, "{s}/plugin.json", .{meta});
    defer allocator.free(manifest_path);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{
        .sub_path = manifest_path,
        .data = "{\"schema_version\":1,\"id\":\"acme.review\",\"version\":\"1.0.0\",\"capabilities\":[\"host_tool\"]}",
    });
    const process_path = try std.fmt.allocPrint(allocator, "{s}/process.json", .{meta});
    defer allocator.free(process_path);
    const process_config = try std.fmt.allocPrint(
        allocator,
        "{{\"schema_version\":1,\"protocol_major\":1,\"entrypoint\":\"plugin.sh\",\"sha256\":\"{s}\",\"handshake_timeout_ms\":10000,\"call_timeout_ms\":{d},\"max_response_bytes\":65536}}",
        .{ hash, call_timeout_ms },
    );
    defer allocator.free(process_config);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = process_path, .data = process_config });
    return entrypoint;
}

test "L2 repeatable --process-plugin-dir is an explicit executable authority" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const argv = [_][*:0]const u8{
        "metacodes",
        "--process-plugin-dir",
        "plugins/one",
        "--process-plugin-dir",
        "plugins/two",
        "--dump-plugins",
    };
    const config = cli_args.parse(&argv, arena.allocator());
    try std.testing.expect(config.parse_error == null);
    try std.testing.expectEqualStrings("plugins/one\x00plugins/two", config.process_plugin_dirs.?);
    try std.testing.expect(config.plugin_dirs == null);

    const missing = [_][*:0]const u8{ "metacodes", "--process-plugin-dir" };
    const invalid = cli_args.parse(&missing, arena.allocator());
    try std.testing.expect(invalid.parse_error != null);
}

test "L2 CLI process package preserves typed artifact through DynRegistry and AgentLoop" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root = try realRoot(&tmp, &root_buffer);
    const entrypoint = try createPackage(root, .artifact_spool, 30_000);
    defer std.testing.allocator.free(entrypoint);

    const bodies = [_][]const u8{ TOOL_SSE, FINAL_SSE };
    var server = try harness.MockServer.startCassette(&bodies, 0);
    defer server.stop();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const url = try server.urlOwned(allocator);
    const root_z = try allocator.dupeZ(u8, root);
    const url_z = try allocator.dupeZ(u8, url);
    const argv = [_][*:0]const u8{
        "metacodes",
        "--process-plugin-dir",
        root_z.ptr,
        "--base-url",
        url_z.ptr,
        "--model",
        "test-model",
        "--permission",
        "bypassPermissions",
        "-p",
        "run",
    };
    var config = cli_args.parse(&argv, allocator);
    try std.testing.expect(config.parse_error == null);
    config.long_horizon_arm = .codex_style;

    const home_z = try std.fmt.allocPrintSentinel(std.testing.allocator, "{s}", .{root}, 0);
    defer std.testing.allocator.free(home_z);
    var home_guard = try EnvGuard.set(std.testing.allocator, "HOME", home_z.ptr);
    defer home_guard.restore();
    var probe_guard = try EnvGuard.set(std.testing.allocator, "METACODES_NO_PROBE", "1");
    defer probe_guard.restore();

    var io_runtime = @import("platform").signal.threadedIo(allocator, .{});
    defer io_runtime.deinit();
    const app = try App.init(allocator, io_runtime.io(), config, "test-key");
    defer app.deinit();
    const dynamic = app.dyn_registry.find(TOOL_NAME) orelse return error.ProcessToolMissing;
    try std.testing.expectEqual(core.permission.ToolCategory.execute, dynamic.category.?);
    try std.testing.expect(dynamic.executor == .result_body);
    try std.testing.expect(dynamic.borrowed_input_schema.?.properties.?.get("text") != null);
    // execute 分类在 default 下落 ask;若被当 read,default 会免询问 allow。
    var default_permission = core.permission.createContext(.default, allocator);
    try std.testing.expectEqual(
        core.permission.PermissionResult.ask,
        core.permission.checkPermissionClassified(
            &default_permission,
            TOOL_NAME,
            "{\"text\":\"hello\"}",
            app.dyn_registry.category(TOOL_NAME),
        ),
    );

    try app.conversation.appendText(.user, "call the configured process plugin");
    var writer = core.writer_backend.WriterBackend.initNull();
    const backend = writer.backend();
    const result = try core.agent_loop.run(
        &app.conversation,
        app.provider(),
        app.tool_defs,
        &app.permission_ctx,
        .{
            .max_turns = 4,
            .system_prompt = app.system_prompt,
            .dyn_registry = &app.dyn_registry,
            .cwd_abs = root,
            .artifact_root = root,
        },
        &backend,
        allocator,
    );
    try std.testing.expectEqual(core.agent_loop.StopReason.end_turn, result.stop_reason);
    const body = (server.lastRequest() orelse return error.NoRequestCaptured).body();
    try std.testing.expect(std.mem.indexOf(u8, body, TOOL_NAME) != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "ReadArtifact") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "PLUGIN_HEAD-") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "-PLUGIN_TAIL") != null);
}
