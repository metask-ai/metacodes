const std = @import("std");
const pfs = @import("platform").fs;
const json = @import("json.zig");

pub const FILE_NAME = "spans.jsonl";
pub const MAX_READ_BYTES: usize = 32 * 1024 * 1024;

pub fn readAsRequest(gpa: std.mem.Allocator, session_dir: []const u8, service_version: []const u8) error{OutOfMemory}![]u8 {
    if (session_dir.len == 0) return emptyRequest(gpa, service_version);
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, "{s}/{s}", .{ std.mem.trimEnd(u8, session_dir, "/\\"), FILE_NAME }) catch
        return emptyRequest(gpa, service_version);
    const bytes = readTail(gpa, path) catch return emptyRequest(gpa, service_version);
    defer gpa.free(bytes);

    var lines: std.ArrayList([]const u8) = .empty;
    defer lines.deinit(gpa);
    var it = std.mem.splitScalar(u8, bytes, '\n');
    while (it.next()) |line| {
        // The last piece has no newline yet: a span being written.
        if (it.peek() == null) break;
        if (line.len < 2 or line[0] != '{' or line[line.len - 1] != '}') continue;
        try lines.append(gpa, line);
    }
    return writeRequest(gpa, service_version, lines.items);
}

fn emptyRequest(gpa: std.mem.Allocator, service_version: []const u8) error{OutOfMemory}![]u8 {
    return writeRequest(gpa, service_version, &.{});
}

fn writeRequest(gpa: std.mem.Allocator, service_version: []const u8, spans: []const []const u8) error{OutOfMemory}![]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    writeRequestJson(&out.writer, service_version, spans) catch return error.OutOfMemory;
    return out.toOwnedSlice() catch return error.OutOfMemory;
}

fn writeRequestJson(w: *std.Io.Writer, service_version: []const u8, spans: []const []const u8) std.Io.Writer.Error!void {
    try w.writeAll("{\"resourceSpans\":[{\"resource\":{\"attributes\":[{\"key\":\"service.name\",\"value\":{\"stringValue\":\"metacodes\"}},{\"key\":\"service.version\",\"value\":{\"stringValue\":\"");
    var end = @min(service_version.len, 4096);
    if (end < service_version.len) while (end > 0 and (service_version[end] & 0xC0) == 0x80) {
        end -= 1;
    };
    try json.writeJsonStringContents(w, service_version[0..end]);
    if (end < service_version.len) try w.writeAll("…[truncated]");
    try w.writeAll("\"}}]},\"scopeSpans\":[{\"scope\":{\"name\":\"metacodes\",\"version\":");
    try json.writeJsonString(w, service_version);
    try w.writeAll("},\"spans\":[");
    for (spans, 0..) |span, index| {
        if (index > 0) try w.writeByte(',');
        try w.writeAll(span);
    }
    try w.writeAll("]}]}]}");
}

/// The whole file, or its last `MAX_READ_BYTES` starting at a line boundary.
fn readTail(gpa: std.mem.Allocator, path: []const u8) ![]u8 {
    const fd = try pfs.openZ(path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    defer pfs.close(fd);
    const size = pfs.lseek(fd, 0, .end);
    if (size < 0) return error.ReadFailed;
    const total: usize = @intCast(size);
    const start = total -| MAX_READ_BYTES;
    if (pfs.lseek(fd, @intCast(start), .set) < 0) return error.ReadFailed;
    const buf = try gpa.alloc(u8, total - start);
    errdefer gpa.free(buf);
    var off: usize = 0;
    while (off < buf.len) {
        const n = try pfs.readZ(fd, buf[off..]);
        if (n == 0) break;
        off += n;
    }
    if (start == 0) return gpa.realloc(buf, off);
    // Skip the partial first line of a cut file.
    const nl = std.mem.indexOfScalar(u8, buf[0..off], '\n') orelse off;
    const kept = off - @min(off, nl + 1);
    std.mem.copyForwards(u8, buf[0..kept], buf[off - kept .. off]);
    return gpa.realloc(buf, kept);
}
