const std = @import("std");
const internal = @import("metacodes-internal");
const model_error = internal.api.model_error;
const util_fs = internal.util.fs;
const feedback = @import("feedback.zig");

pub const session_files = [_][]const u8{ "transcript.jsonl", "meta.json", "spans.jsonl" };
pub const max_file_bytes: usize = 128 * 1024 * 1024;
const max_listed_lines = 8;

pub const File = struct {
    name: []const u8,
    redacted: model_error.Redacted,
};

pub const Bundle = struct {
    files: []File,

    pub fn deinit(self: *Bundle, gpa: std.mem.Allocator) void {
        for (self.files) |*file| file.redacted.deinit(gpa);
        gpa.free(self.files);
        self.* = undefined;
    }

    pub fn attachments(self: *const Bundle, gpa: std.mem.Allocator) error{OutOfMemory}![]feedback.Attachment {
        const out = try gpa.alloc(feedback.Attachment, self.files.len);
        for (self.files, out) |file, *attachment| attachment.* = .{ .name = file.name, .bytes = file.redacted.text };
        return out;
    }

    pub fn totalBytes(self: *const Bundle) usize {
        var total: usize = 0;
        for (self.files) |file| total += file.redacted.text.len;
        return total;
    }
};

pub fn collect(gpa: std.mem.Allocator, io: std.Io, session_dir: []const u8) !Bundle {
    var files: std.ArrayList(File) = .empty;
    errdefer {
        for (files.items) |*file| file.redacted.deinit(gpa);
        files.deinit(gpa);
    }
    for (session_files) |name| {
        const path = try std.fs.path.join(gpa, &.{ session_dir, name });
        defer gpa.free(path);
        const raw = std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(max_file_bytes)) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        defer gpa.free(raw);
        var redacted = try model_error.redactAlloc(gpa, raw);
        errdefer redacted.deinit(gpa);
        try files.append(gpa, .{ .name = name, .redacted = redacted });
    }
    return .{ .files = try files.toOwnedSlice(gpa) };
}

pub fn writePreview(w: *std.Io.Writer, bundle: *const Bundle) std.Io.Writer.Error!void {
    for (bundle.files) |file| {
        var size_buf: [32]u8 = undefined;
        try w.print("  {s}  {s}", .{ file.name, sizeText(&size_buf, file.redacted.text.len) });
        const lines = file.redacted.hit_lines;
        if (lines.len == 0) {
            try w.writeAll("  no secrets found\n");
            continue;
        }
        try w.print("  secrets masked on {d} line{s}: ", .{ lines.len, if (lines.len == 1) "" else "s" });
        for (lines[0..@min(lines.len, max_listed_lines)], 0..) |line, index| {
            try w.print("{s}{d}", .{ if (index == 0) "" else ", ", line });
        }
        if (lines.len > max_listed_lines) try w.writeAll(", …");
        try w.writeAll("\n");
    }
    var size_buf: [32]u8 = undefined;
    try w.print("  total {s}\n", .{sizeText(&size_buf, bundle.totalBytes())});
}

pub fn sizeText(buf: []u8, bytes: usize) []const u8 {
    const value: f64 = @floatFromInt(bytes);
    if (bytes < 1024) return std.fmt.bufPrint(buf, "{d} B", .{bytes}) catch "";
    if (bytes < 1024 * 1024) return std.fmt.bufPrint(buf, "{d:.1} KiB", .{value / 1024}) catch "";
    return std.fmt.bufPrint(buf, "{d:.1} MiB", .{value / (1024 * 1024)}) catch "";
}

pub const ZipEntry = struct {
    name: []const u8,
    bytes: []const u8,
};

pub fn zipStore(gpa: std.mem.Allocator, entries: []const ZipEntry) error{ OutOfMemory, TooLarge }![]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    const w = &out.writer;
    var offsets = try gpa.alloc(u32, entries.len);
    defer gpa.free(offsets);
    const version_needed: u16 = 20;
    const dos_date: u16 = (0 << 9) | (1 << 5) | 1;
    for (entries, 0..) |entry, index| {
        if (entry.bytes.len > std.math.maxInt(u32) or out.written().len > std.math.maxInt(u32)) return error.TooLarge;
        offsets[index] = @intCast(out.written().len);
        const crc = std.hash.Crc32.hash(entry.bytes);
        writeZip(w, &.{
            .{ .u32 = 0x04034b50 },                .{ .u16 = version_needed },           .{ .u16 = 0 },   .{ .u16 = 0 },
            .{ .u16 = 0 },                         .{ .u16 = dos_date },                 .{ .u32 = crc }, .{ .u32 = @intCast(entry.bytes.len) },
            .{ .u32 = @intCast(entry.bytes.len) }, .{ .u16 = @intCast(entry.name.len) }, .{ .u16 = 0 },   .{ .bytes = entry.name },
            .{ .bytes = entry.bytes },
        }) catch return error.OutOfMemory;
    }
    const directory_at = out.written().len;
    for (entries, offsets) |entry, offset| {
        const crc = std.hash.Crc32.hash(entry.bytes);
        writeZip(w, &.{
            .{ .u32 = 0x02014b50 },                .{ .u16 = version_needed },            .{ .u16 = version_needed },           .{ .u16 = 0 },
            .{ .u16 = 0 },                         .{ .u16 = 0 },                         .{ .u16 = dos_date },                 .{ .u32 = crc },
            .{ .u32 = @intCast(entry.bytes.len) }, .{ .u32 = @intCast(entry.bytes.len) }, .{ .u16 = @intCast(entry.name.len) }, .{ .u16 = 0 },
            .{ .u16 = 0 },                         .{ .u16 = 0 },                         .{ .u16 = 0 },                        .{ .u32 = 0 },
            .{ .u32 = offset },                    .{ .bytes = entry.name },
        }) catch return error.OutOfMemory;
    }
    const directory_size = out.written().len - directory_at;
    if (out.written().len > std.math.maxInt(u32) or entries.len > std.math.maxInt(u16)) return error.TooLarge;
    writeZip(w, &.{
        .{ .u32 = 0x06054b50 },             .{ .u16 = 0 },                     .{ .u16 = 0 },
        .{ .u16 = @intCast(entries.len) },  .{ .u16 = @intCast(entries.len) }, .{ .u32 = @intCast(directory_size) },
        .{ .u32 = @intCast(directory_at) }, .{ .u16 = 0 },
    }) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

const ZipField = union(enum) { u16: u16, u32: u32, bytes: []const u8 };

fn writeZip(w: *std.Io.Writer, fields: []const ZipField) std.Io.Writer.Error!void {
    for (fields) |field| switch (field) {
        .u16 => |value| try w.writeInt(u16, value, .little),
        .u32 => |value| try w.writeInt(u32, value, .little),
        .bytes => |bytes| try w.writeAll(bytes),
    };
}

pub fn exportZip(gpa: std.mem.Allocator, state_root: []const u8, key: feedback.IdempotencyKey, report_json: []const u8, attachments: []const feedback.Attachment) ![]u8 {
    var entries: std.ArrayList(ZipEntry) = .empty;
    defer entries.deinit(gpa);
    var names: std.ArrayList([]u8) = .empty;
    defer {
        for (names.items) |name| gpa.free(name);
        names.deinit(gpa);
    }
    try entries.append(gpa, .{ .name = "report.json", .bytes = report_json });
    for (attachments) |attachment| {
        const name = try std.fmt.allocPrint(gpa, "files/{s}", .{attachment.name});
        try names.append(gpa, name);
        try entries.append(gpa, .{ .name = name, .bytes = attachment.bytes });
    }
    const zip = try zipStore(gpa, entries.items);
    defer gpa.free(zip);
    const file_name = try std.fmt.allocPrint(gpa, "metacodes-feedback-{s}.zip", .{key[0..12]});
    defer gpa.free(file_name);
    const path = try std.fs.path.join(gpa, &.{ state_root, "feedback", file_name });
    errdefer gpa.free(path);
    try util_fs.writeAtomicPrivate(gpa, path, zip);
    return path;
}

const testing = std.testing;

test "the preview lists each file, its size and the lines that had secrets" {
    var files = [_]File{
        .{ .name = "transcript.jsonl", .redacted = try model_error.redactAlloc(testing.allocator, "a\nkey: sk-abcdefgh1234\nb\n") },
        .{ .name = "meta.json", .redacted = try model_error.redactAlloc(testing.allocator, "{}") },
    };
    defer for (&files) |*file| file.redacted.deinit(testing.allocator);
    const bundle: Bundle = .{ .files = &files };
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try writePreview(&out.writer, &bundle);
    try testing.expectEqualStrings(
        "  transcript.jsonl  20 B  secrets masked on 1 line: 2\n" ++
            "  meta.json  2 B  no secrets found\n" ++
            "  total 22 B\n",
        out.written(),
    );
}

test "a stored zip reads back through std.zip with every entry intact" {
    const zip = try zipStore(testing.allocator, &.{
        .{ .name = "report.json", .bytes = "{\"kind\":\"bug\"}" },
        .{ .name = "files/transcript.jsonl", .bytes = "{\"role\":\"user\",\"blocks\":[]}\n" },
        .{ .name = "files/empty", .bytes = "" },
    });
    defer testing.allocator.free(zip);
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "bundle.zip", .data = zip });
    const file = try tmp.dir.openFile(testing.io, "bundle.zip", .{});
    defer file.close(testing.io);
    var buffer: [4096]u8 = undefined;
    var reader = file.reader(testing.io, &buffer);
    try tmp.dir.createDirPath(testing.io, "out");
    const out = try tmp.dir.openDir(testing.io, "out", .{});
    defer out.close(testing.io);
    try std.zip.extract(out, &reader, .{});
    const transcript = try out.readFileAlloc(testing.io, "files/transcript.jsonl", testing.allocator, .limited(1024));
    defer testing.allocator.free(transcript);
    try testing.expectEqualStrings("{\"role\":\"user\",\"blocks\":[]}\n", transcript);
    const report = try out.readFileAlloc(testing.io, "report.json", testing.allocator, .limited(1024));
    defer testing.allocator.free(report);
    try testing.expectEqualStrings("{\"kind\":\"bug\"}", report);
}
