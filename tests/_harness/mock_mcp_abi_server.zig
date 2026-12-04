const std = @import("std");
const pfs = @import("platform").fs;

const Tool = struct {
    name: []const u8,
    description: []const u8 = "ABI MCP fixture tool",
    inputSchema: struct {
        type: []const u8 = "object",
        properties: struct { message: struct { type: []const u8 = "string" } = .{} } = .{},
    } = .{},
};

const Server = struct {
    extra_tools: usize = 0,
    call_marker: ?[]const u8 = null,
    silent_discover: bool = false,

    fn handle(self: *const Server, line: []const u8) !void {
        var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const root = try std.json.parseFromSliceLeaky(std.json.Value, arena, line, .{});
        const method = root.object.get("method") orelse return;
        const id = root.object.get("id") orelse return;
        if (std.mem.eql(u8, method.string, "server/discover")) {
            if (!self.silent_discover) {
                const response = try std.json.Stringify.valueAlloc(arena, .{
                    .jsonrpc = "2.0",
                    .id = id,
                    .@"error" = .{ .code = @as(i32, -32601), .message = "Method not found" },
                }, .{});
                try writeLine(response);
            }
        } else if (std.mem.eql(u8, method.string, "initialize")) {
            try respond(arena, id, .{
                .protocolVersion = "2024-11-05",
                .capabilities = .{ .tools = .{} },
                .serverInfo = .{ .name = "mock-mcp-abi", .version = "1" },
            });
        } else if (std.mem.eql(u8, method.string, "tools/list")) {
            var tools: std.ArrayList(Tool) = .empty;
            for ([_][]const u8{ "echo", "slow_echo", "elicit", "large", "env", "cwd", "hang", "cancelled", "mrtr" }) |name|
                try tools.append(arena, .{ .name = name });
            for (0..self.extra_tools) |index| try tools.append(arena, .{
                .name = try std.fmt.allocPrint(arena, "extra_{d:0>2}", .{index}),
            });
            try respond(arena, id, .{ .tools = tools.items });
        } else if (std.mem.eql(u8, method.string, "tools/call")) {
            const params = root.object.get("params").?.object;
            const name = params.get("name").?.string;
            if (self.call_marker) |path| {
                const path_z = try arena.dupeZ(u8, path);
                const fd = pfs.open(path_z.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .APPEND = true }, 0o600);
                if (fd < 0) return error.MarkerOpenFailed;
                defer _ = pfs.close(fd);
                if (!pfs.writeAll(fd, name) or !pfs.writeAll(fd, "\n")) return error.MarkerWriteFailed;
            }
            if (std.mem.eql(u8, name, "hang")) return;
            const message = if (params.get("arguments")) |arguments|
                if (arguments.object.get("message")) |value| value.string else "done"
            else
                "done";
            try respond(arena, id, .{ .content = &.{.{ .type = "text", .text = message }} });
        } else {
            try respond(arena, id, .{});
        }
    }
};

fn respond(arena: std.mem.Allocator, id: std.json.Value, result: anytype) !void {
    try writeLine(try std.json.Stringify.valueAlloc(arena, .{ .jsonrpc = "2.0", .id = id, .result = result }, .{}));
}

fn writeLine(bytes: []const u8) !void {
    if (!pfs.writeAll(1, bytes) or !pfs.writeAll(1, "\n")) return error.WriteFailed;
}

pub fn main(init: std.process.Init) !void {
    const allocator = std.heap.page_allocator;
    var args = try std.process.Args.iterateAllocator(init.minimal.args, allocator);
    defer args.deinit();
    _ = args.next();
    var server: Server = .{};
    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--extra-tools")) server.extra_tools = try std.fmt.parseInt(usize, args.next() orelse "0", 10);
        if (std.mem.eql(u8, arg, "--call-marker")) server.call_marker = args.next();
        if (std.mem.eql(u8, arg, "--silent-discover")) server.silent_discover = true;
    }
    var input: std.ArrayList(u8) = .empty;
    defer input.deinit(allocator);
    var chunk: [4096]u8 = undefined;
    while (true) {
        if (std.mem.indexOfScalar(u8, input.items, '\n')) |end| {
            try server.handle(input.items[0..end]);
            std.mem.copyForwards(u8, input.items[0 .. input.items.len - end - 1], input.items[end + 1 ..]);
            input.items.len -= end + 1;
            continue;
        }
        const count = pfs.read(0, &chunk);
        if (count == 0) return;
        if (count < 0) {
            if (pfs.lastErrnoIs(.INTR)) continue;
            return error.ReadFailed;
        }
        try input.appendSlice(allocator, chunk[0..@intCast(count)]);
    }
}
