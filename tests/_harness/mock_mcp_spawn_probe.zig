const std = @import("std");
const builtin = @import("builtin");
const pfs = @import("platform").fs;
const paths = @import("platform").paths;
const process = @import("platform").process;
const psync = @import("platform").sync;

const Tool = struct {
    name: []const u8,
    description: []const u8,
    inputSchema: InputSchema = .{},
};

const InputSchema = struct {
    type: []const u8 = "object",
    properties: Properties = .{},
};

const Properties = struct {
    name: ?StringProp = null,
};

const StringProp = struct {
    type: []const u8 = "string",
};

const EnvProbePayload = struct {
    name: []const u8,
    present: bool,
    value: []const u8,
};

var sleep_60 = false;
var pid_file_path: ?[]const u8 = null;
var hang_startup_tree_pid_file: ?[]const u8 = null;
var saved_argv: std.ArrayList([]const u8) = .empty;

fn writePidFileAtomic(alloc: std.mem.Allocator, path: []const u8) void {
    const tmp_path = std.fmt.allocPrint(alloc, "{s}.tmp", .{path}) catch return;
    defer alloc.free(tmp_path);
    const tmp_z = alloc.dupeZ(u8, tmp_path) catch return;
    defer alloc.free(tmp_z);
    const path_z = alloc.dupeZ(u8, path) catch return;
    defer alloc.free(path_z);

    const fd = pfs.open(tmp_z.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o600);
    if (fd < 0) return;
    const raw_pid: u32 = @bitCast(process.currentPid());
    var pid_buf: [32]u8 = undefined;
    const pid_text = std.fmt.bufPrint(&pid_buf, "{d}\n", .{raw_pid}) catch {
        pfs.close(fd);
        return;
    };
    const wrote = pfs.writeAll(fd, pid_text);
    pfs.close(fd);
    if (!wrote) return;
    _ = pfs.renameReplace(tmp_z.ptr, path_z.ptr);
}

fn writeLine(bytes: []const u8) !void {
    if (!pfs.writeAll(1, bytes) or !pfs.writeAll(1, "\n")) return error.WriteFailed;
}

fn respond(arena: std.mem.Allocator, id: std.json.Value, result: anytype) !void {
    const frame = try std.json.Stringify.valueAlloc(arena, .{
        .jsonrpc = "2.0",
        .id = id,
        .result = result,
    }, .{});
    try writeLine(frame);
}

fn respondError(arena: std.mem.Allocator, id: std.json.Value, code: i32, message: []const u8) !void {
    const frame = try std.json.Stringify.valueAlloc(arena, .{
        .jsonrpc = "2.0",
        .id = id,
        .@"error" = .{ .code = code, .message = message },
    }, .{});
    try writeLine(frame);
}

fn handleLine(raw_line: []const u8) !void {
    const line = std.mem.trim(u8, raw_line, " \t\r");
    if (line.len == 0) return;
    var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const root = std.json.parseFromSliceLeaky(std.json.Value, arena, line, .{}) catch return;
    if (root != .object) return;
    const method_val = root.object.get("method") orelse return;
    if (method_val != .string) return;
    const method = method_val.string;
    if (std.mem.startsWith(u8, method, "notifications/")) return;
    const id = root.object.get("id") orelse return;

    if (std.mem.eql(u8, method, "server/discover")) {
        try respondError(arena, id, -32601, "Method not found");
        return;
    }
    if (std.mem.eql(u8, method, "initialize")) {
        try respond(arena, id, .{
            .protocolVersion = "2024-11-05",
            .capabilities = .{ .tools = .{} },
            .serverInfo = .{ .name = "mock-mcp-spawn-probe", .version = "0.1.0" },
        });
        return;
    }
    if (std.mem.eql(u8, method, "tools/list")) {
        const tools = [_]Tool{
            .{
                .name = "argv_json",
                .description = "report received CLI argv as JSON array",
            },
            .{
                .name = "env_utf8",
                .description = "report a UTF-8 environment variable as JSON object",
                .inputSchema = .{ .properties = .{ .name = .{} } },
            },
        };
        try respond(arena, id, .{ .tools = &tools });
        return;
    }
    if (std.mem.eql(u8, method, "tools/call")) {
        const params_val = root.object.get("params") orelse {
            try respondError(arena, id, -32602, "Missing params");
            return;
        };
        if (params_val != .object) {
            try respondError(arena, id, -32602, "Invalid params");
            return;
        }
        const name_val = params_val.object.get("name") orelse {
            try respondError(arena, id, -32602, "Missing tool name");
            return;
        };
        if (name_val != .string) {
            try respondError(arena, id, -32602, "Invalid tool name");
            return;
        }
        if (std.mem.eql(u8, name_val.string, "argv_json")) {
            const argv_text = try std.json.Stringify.valueAlloc(arena, saved_argv.items, .{});
            try respond(arena, id, .{
                .content = &.{.{ .type = "text", .text = argv_text }},
            });
            return;
        }
        if (std.mem.eql(u8, name_val.string, "env_utf8")) {
            var env_name: []const u8 = "";
            if (params_val.object.get("arguments")) |args_val| {
                if (args_val == .object) {
                    if (args_val.object.get("name")) |n_val| {
                        if (n_val == .string) env_name = n_val.string;
                    }
                }
            }
            const owned_val = try paths.envOwned(arena, env_name);
            const payload = EnvProbePayload{
                .name = env_name,
                .present = owned_val != null,
                .value = owned_val orelse "",
            };
            const env_text = try std.json.Stringify.valueAlloc(arena, payload, .{});
            try respond(arena, id, .{
                .content = &.{.{ .type = "text", .text = env_text }},
            });
            return;
        }
        try respondError(arena, id, -32601, "Unknown tool");
        return;
    }
    try respondError(arena, id, -32601, "Method not found");
}

pub fn main(init: std.process.Init) !void {
    if (builtin.is_test) @compileError("mock_mcp_spawn_probe must compile as a standalone executable");
    const alloc = std.heap.page_allocator;
    var args = std.process.Args.iterateAllocator(init.minimal.args, alloc) catch std.process.exit(2);
    defer args.deinit();
    const argv0 = try alloc.dupe(u8, args.next() orelse "");

    while (args.next()) |arg| {
        const duped = try alloc.dupe(u8, arg);
        try saved_argv.append(alloc, duped);
        if (std.mem.eql(u8, arg, "--sleep-60")) {
            sleep_60 = true;
        } else if (std.mem.eql(u8, arg, "--pid-file")) {
            if (args.next()) |pf| {
                const pf_duped = try alloc.dupe(u8, pf);
                try saved_argv.append(alloc, pf_duped);
                pid_file_path = pf_duped;
            }
        } else if (std.mem.eql(u8, arg, "--hang-startup-tree")) {
            if (args.next()) |pf| {
                const pf_duped = try alloc.dupe(u8, pf);
                try saved_argv.append(alloc, pf_duped);
                hang_startup_tree_pid_file = pf_duped;
            }
        }
    }

    if (sleep_60) {
        if (pid_file_path) |pf| writePidFileAtomic(alloc, pf);
        psync.sleepMs(60_000);
        return;
    }

    if (hang_startup_tree_pid_file) |pf| {
        var self_buf: [std.fs.max_path_bytes]u8 = undefined;
        const resolved_self = paths.selfExePath(&self_buf) orelse argv0;
        const self_z = try alloc.dupeZ(u8, resolved_self);
        const pf_z = try alloc.dupeZ(u8, pf);
        if (builtin.os.tag == .windows) {
            var sleeper = try process.spawnPipes(&.{ self_z.ptr, "--sleep-60", "--pid-file", pf_z.ptr, null }, true, null);
            defer sleeper.terminate();
            var waited: u32 = 0;
            while (!pfs.exists(pf_z.ptr) and waited < 4000) : (waited += 10) {
                psync.sleepMs(10);
            }
            psync.sleepMs(60_000);
            return;
        }
        const child_argv = [_]?[*:0]const u8{ self_z.ptr, "--sleep-60", "--pid-file", pf_z.ptr, null };
        const pid = std.c.fork();
        if (pid == 0) {
            _ = std.c.execve(self_z.ptr, @ptrCast(&child_argv), @ptrCast(std.c.environ));
            std.c._exit(127);
        }
        var waited: u32 = 0;
        while (!pfs.exists(pf_z.ptr) and waited < 4000) : (waited += 10) {
            psync.sleepMs(10);
        }
        psync.sleepMs(60_000);
        return;
    }

    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(alloc);
    var chunk: [4096]u8 = undefined;
    outer: while (true) {
        while (std.mem.indexOfScalar(u8, buf.items, '\n') == null) {
            const n = pfs.read(0, &chunk);
            if (n <= 0) break :outer;
            try buf.appendSlice(alloc, chunk[0..@intCast(n)]);
        }
        const nl = std.mem.indexOfScalar(u8, buf.items, '\n') orelse break;
        try handleLine(buf.items[0..nl]);
        std.mem.copyForwards(u8, buf.items, buf.items[nl + 1 ..]);
        buf.items.len -= nl + 1;
    }
}
