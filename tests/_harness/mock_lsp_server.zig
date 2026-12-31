const std = @import("std");
const builtin = @import("builtin");
const pfs = @import("platform").fs;

const is_windows = builtin.os.tag == .windows;
const win = std.os.windows;
const STD_INPUT_HANDLE: win.DWORD = @bitCast(@as(i32, -10));
const STD_OUTPUT_HANDLE: win.DWORD = @bitCast(@as(i32, -11));

extern "kernel32" fn GetStdHandle(nStdHandle: win.DWORD) callconv(.winapi) ?win.HANDLE;
extern "kernel32" fn ReadFile(hFile: win.HANDLE, lpBuffer: [*]u8, nToRead: win.DWORD, lpRead: *win.DWORD, lpOverlapped: ?*anyopaque) callconv(.winapi) c_int;
extern "kernel32" fn WriteFile(hFile: win.HANDLE, lpBuffer: [*]const u8, nToWrite: win.DWORD, lpWritten: *win.DWORD, lpOverlapped: ?*anyopaque) callconv(.winapi) c_int;

fn readStdin(buf: []u8) isize {
    if (is_windows) {
        const handle = GetStdHandle(STD_INPUT_HANDLE) orelse return -1;
        if (handle == win.INVALID_HANDLE_VALUE) return -1;
        var got: win.DWORD = 0;
        const count: win.DWORD = @intCast(@min(buf.len, std.math.maxInt(win.DWORD)));
        if (ReadFile(handle, buf.ptr, count, &got, null) == 0) return 0;
        return @intCast(got);
    }
    while (true) {
        const n = pfs.read(0, buf);
        if (n < 0 and pfs.lastErrnoIs(.INTR)) continue;
        return n;
    }
}

fn writeStdout(bytes: []const u8) !void {
    if (is_windows) {
        const handle = GetStdHandle(STD_OUTPUT_HANDLE) orelse return error.WriteFailed;
        if (handle == win.INVALID_HANDLE_VALUE) return error.WriteFailed;
        var offset: usize = 0;
        while (offset < bytes.len) {
            var wrote: win.DWORD = 0;
            const chunk: win.DWORD = @intCast(@min(bytes.len - offset, std.math.maxInt(win.DWORD)));
            if (WriteFile(handle, bytes.ptr + offset, chunk, &wrote, null) == 0 or wrote == 0) return error.WriteFailed;
            offset += @intCast(wrote);
        }
        return;
    }
    if (!pfs.writeAll(1, bytes)) return error.WriteFailed;
}

fn sendFramed(body: []const u8) !void {
    var hdr_buf: [64]u8 = undefined;
    const hdr = try std.fmt.bufPrint(&hdr_buf, "Content-Length: {d}\r\n\r\n", .{body.len});
    try writeStdout(hdr);
    try writeStdout(body);
}

fn parseContentLength(header: []const u8) ?usize {
    var it = std.mem.splitSequence(u8, header, "\r\n");
    while (it.next()) |line| {
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const name = std.mem.trim(u8, line[0..colon], " \t");
        if (std.ascii.eqlIgnoreCase(name, "Content-Length")) {
            const val = std.mem.trim(u8, line[colon + 1 ..], " \t");
            return std.fmt.parseInt(usize, val, 10) catch null;
        }
    }
    return null;
}

fn readMessage(allocator: std.mem.Allocator, buf: *std.ArrayList(u8), pos: *usize) !?[]u8 {
    var chunk: [4096]u8 = undefined;
    while (true) {
        if (std.mem.indexOfPos(u8, buf.items, pos.*, "\r\n\r\n")) |hdr_end| {
            const header = buf.items[pos.*..hdr_end];
            const content_len = parseContentLength(header) orelse {
                pos.* = hdr_end + 4;
                continue;
            };
            const body_start = hdr_end + 4;
            if (buf.items.len - body_start >= content_len) {
                const body = try allocator.dupe(u8, buf.items[body_start .. body_start + content_len]);
                pos.* = body_start + content_len;
                if (pos.* >= buf.items.len) {
                    buf.clearRetainingCapacity();
                    pos.* = 0;
                } else if (pos.* > 4096) {
                    std.mem.copyForwards(u8, buf.items, buf.items[pos.*..]);
                    buf.items.len -= pos.*;
                    pos.* = 0;
                }
                return body;
            }
        }
        const n = readStdin(&chunk);
        if (n <= 0) return null;
        try buf.appendSlice(allocator, chunk[0..@intCast(n)]);
    }
}

fn extractDocumentText(params: std.json.ObjectMap) []const u8 {
    if (params.get("contentChanges")) |changes| {
        if (changes == .array and changes.array.items.len > 0) {
            const last = changes.array.items[changes.array.items.len - 1];
            if (last == .object) {
                if (last.object.get("text")) |t| {
                    if (t == .string) return t.string;
                }
            }
        }
    }
    if (params.get("textDocument")) |td| {
        if (td == .object) {
            if (td.object.get("text")) |t| {
                if (t == .string) return t.string;
            }
        }
    }
    return "";
}

fn handleMessage(msg: []const u8) !bool {
    var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const root = std.json.parseFromSliceLeaky(std.json.Value, arena, msg, .{}) catch return true;
    if (root != .object) return true;
    const method_v = root.object.get("method") orelse return true;
    if (method_v != .string) return true;
    const method = method_v.string;

    if (std.mem.eql(u8, method, "initialize")) {
        const id = root.object.get("id") orelse return true;
        const resp = try std.json.Stringify.valueAlloc(arena, .{
            .jsonrpc = "2.0",
            .id = id,
            .result = .{ .capabilities = .{ .textDocumentSync = @as(i32, 1), .documentSymbolProvider = true } },
        }, .{});
        try sendFramed(resp);
        return true;
    }

    if (std.mem.eql(u8, method, "textDocument/didOpen") or std.mem.eql(u8, method, "textDocument/didChange")) {
        const params_v = root.object.get("params") orelse return true;
        if (params_v != .object) return true;
        const td_v = params_v.object.get("textDocument") orelse return true;
        if (td_v != .object) return true;
        const uri_v = td_v.object.get("uri") orelse return true;
        if (uri_v != .string) return true;
        const version: i64 = if (td_v.object.get("version")) |v| (if (v == .integer) v.integer else 0) else 0;
        const text = extractDocumentText(params_v.object);
        const has_bad = std.mem.indexOf(u8, text, "MOCK_BAD") != null;
        const notif = if (has_bad)
            try std.json.Stringify.valueAlloc(arena, .{
                .jsonrpc = "2.0",
                .method = "textDocument/publishDiagnostics",
                .params = .{
                    .uri = uri_v.string,
                    .version = version,
                    .diagnostics = &.{.{
                        .range = .{
                            .start = .{ .line = @as(u32, 1), .character = @as(u32, 4) },
                            .end = .{ .line = @as(u32, 1), .character = @as(u32, 12) },
                        },
                        .severity = @as(u32, 1),
                        .code = "E123",
                        .source = "mocklsp",
                        .message = "MOCK_LSP_DIAG undefined name",
                    }},
                },
            }, .{})
        else
            try std.json.Stringify.valueAlloc(arena, .{
                .jsonrpc = "2.0",
                .method = "textDocument/publishDiagnostics",
                .params = .{
                    .uri = uri_v.string,
                    .version = version,
                    .diagnostics = &[0]u32{},
                },
            }, .{});
        try sendFramed(notif);
        return true;
    }

    if (std.mem.eql(u8, method, "textDocument/documentSymbol")) {
        const id = root.object.get("id") orelse return true;
        const resp = try std.json.Stringify.valueAlloc(arena, .{
            .jsonrpc = "2.0",
            .id = id,
            .result = &.{
                .{
                    .name = "Point",
                    .kind = @as(i64, 23),
                    .detail = "struct",
                    .range = .{
                        .start = .{ .line = @as(u32, 0), .character = @as(u32, 0) },
                        .end = .{ .line = @as(u32, 3), .character = @as(u32, 1) },
                    },
                    .selectionRange = .{
                        .start = .{ .line = @as(u32, 0), .character = @as(u32, 10) },
                        .end = .{ .line = @as(u32, 0), .character = @as(u32, 15) },
                    },
                },
                .{
                    .name = "add",
                    .kind = @as(i64, 12),
                    .detail = "fn (i32, i32) i32",
                    .range = .{
                        .start = .{ .line = @as(u32, 5), .character = @as(u32, 0) },
                        .end = .{ .line = @as(u32, 7), .character = @as(u32, 1) },
                    },
                    .selectionRange = .{
                        .start = .{ .line = @as(u32, 5), .character = @as(u32, 7) },
                        .end = .{ .line = @as(u32, 5), .character = @as(u32, 10) },
                    },
                },
            },
        }, .{});
        try sendFramed(resp);
        return true;
    }

    if (std.mem.eql(u8, method, "shutdown")) {
        const id = root.object.get("id") orelse return true;
        const resp = try std.json.Stringify.valueAlloc(arena, .{
            .jsonrpc = "2.0",
            .id = id,
            .result = @as(?u8, null),
        }, .{});
        try sendFramed(resp);
        return true;
    }

    if (std.mem.eql(u8, method, "exit")) return false;
    return true;
}

pub fn main() !void {
    const allocator = std.heap.page_allocator;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(allocator);
    var pos: usize = 0;
    while (try readMessage(allocator, &buf, &pos)) |msg| {
        defer allocator.free(msg);
        if (!try handleMessage(msg)) return;
    }
}
