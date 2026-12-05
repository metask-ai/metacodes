const std = @import("std");
const pfs = @import("platform").fs;

pub const Observation = struct {
    present: bool = false,
    unobservable: bool = false,
    link: pfs.PathStat = .{ .kind = .other, .size = 0, .modified_ns = 0, .changed_ns = 0, .device = 0, .inode = 0 },
    target_size: u64 = 0,
    target_modified_ns: i128 = 0,

    pub fn eql(a: Observation, b: Observation) bool {
        return a.present == b.present and a.unobservable == b.unobservable and a.link.eql(b.link) and
            a.target_size == b.target_size and a.target_modified_ns == b.target_modified_ns;
    }
};

pub fn observe(path: []const u8) Observation {
    var buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    if (path.len >= buf.len) return .{ .unobservable = true };
    @memcpy(buf[0..path.len], path);
    buf[path.len] = 0;
    const path_z: [*:0]const u8 = @ptrCast(&buf);
    const link = pfs.statNoFollow(path_z) catch |err| return switch (err) {
        error.NotFound => .{},
        error.Unavailable => .{ .unobservable = true },
    };
    var seen = Observation{ .present = true, .link = link };
    if (link.kind == .symlink) {
        const fd = pfs.openReadShared(path_z);
        if (fd >= 0) {
            defer pfs.close(fd);
            if (pfs.fileInfo(fd)) |info| {
                seen.target_size = info.size;
                seen.target_modified_ns = info.modified_wall_ns;
            } else |_| seen.unobservable = true;
        } else seen.unobservable = true;
    }
    return seen;
}

pub fn within(path: []const u8, root: []const u8) bool {
    const trimmed = std.mem.trimEnd(u8, root, "/\\");
    if (trimmed.len == 0) return root.len != 0;
    if (!std.mem.startsWith(u8, path, trimmed)) return false;
    return path.len == trimmed.len or path[trimmed.len] == '/' or path[trimmed.len] == '\\';
}

pub fn resolvedPath(buf: *[std.fs.max_path_bytes + 1]u8, path: []const u8) []const u8 {
    var input: [std.fs.max_path_bytes + 1]u8 = undefined;
    if (path.len >= input.len) return path;
    @memcpy(input[0..path.len], path);
    input[path.len] = 0;
    const real = pfs.realpath(@ptrCast(&input), buf) orelse return path;
    return std.mem.span(real);
}

pub fn withinAny(path: []const u8, roots: []const []const u8) bool {
    var path_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    const real_path = resolvedPath(&path_buf, path);
    for (roots) |root| {
        if (root.len == 0) continue;
        var root_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
        if (within(real_path, resolvedPath(&root_buf, root)) or within(path, root)) return true;
    }
    return false;
}
