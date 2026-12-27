const std = @import("std");
const AbortSignal = @import("metacodes-base").util.abort.AbortSignal;
const git_confinement = @import("git_confinement.zig");
const GitConfinement = git_confinement.GitConfinement;
const Error = git_confinement.Error;

pub fn matchesName(name: []const u8, kind: []const u8, content: []const u8) bool {
    return switch (name.len) {
        40 => hashesTo(std.crypto.hash.Sha1, name, kind, content),
        64 => hashesTo(std.crypto.hash.sha2.Sha256, name, kind, content),
        else => false,
    };
}

fn hashesTo(comptime Hash: type, name: []const u8, kind: []const u8, content: []const u8) bool {
    var header: [48]u8 = undefined;
    const text = std.fmt.bufPrint(&header, "{s} {d}\x00", .{ kind, content.len }) catch return false;
    var hash = Hash.init(.{});
    hash.update(text);
    hash.update(content);
    var digest: [Hash.digest_length]u8 = undefined;
    hash.final(&digest);
    const hex = std.fmt.bytesToHex(digest, .lower);
    return std.mem.eql(u8, &hex, name);
}

pub const Files = std.StringHashMapUnmanaged([]const u8);

pub fn filesOf(arena: std.mem.Allocator, confinement: GitConfinement, repo: []const u8, commit: []const u8, abort: ?*const AbortSignal) Error!?Files {
    const Tree = struct { name: []const u8, path: []const u8 };
    var files: Files = .empty;
    const root = root: {
        const objects = (try read(arena, confinement, repo, &.{commit}, abort)) orelse return null;
        if (!std.mem.eql(u8, objects[0].kind, "commit") or !matchesName(commit, "commit", objects[0].content)) return null;
        const line = std.mem.sliceTo(objects[0].content, '\n');
        if (!std.mem.startsWith(u8, line, "tree ")) return null;
        break :root line["tree ".len..];
    };
    var level: []const Tree = &.{.{ .name = root, .path = "" }};
    while (level.len > 0) {
        const names = try arena.alloc([]const u8, level.len);
        for (names, level) |*name, tree| name.* = tree.name;
        const objects = (try read(arena, confinement, repo, names, abort)) orelse return null;
        var next: std.ArrayList(Tree) = .empty;
        for (level, objects) |tree, object| {
            if (!std.mem.eql(u8, object.kind, "tree") or !matchesName(tree.name, "tree", object.content)) return null;
            var rest = object.content;
            while (rest.len > 0) {
                const space = std.mem.indexOfScalar(u8, rest, ' ') orelse return null;
                const end = std.mem.indexOfScalarPos(u8, rest, space, 0) orelse return null;
                const raw_len = root.len / 2;
                if (rest.len < end + 1 + raw_len) return null;
                const mode = rest[0..space];
                const path = try std.mem.concat(arena, u8, &.{ tree.path, if (tree.path.len > 0) "/" else "", rest[space + 1 .. end] });
                const name = try std.fmt.allocPrint(arena, "{x}", .{rest[end + 1 ..][0..raw_len]});
                rest = rest[end + 1 + raw_len ..];
                if (std.mem.eql(u8, mode, "40000")) {
                    try next.append(arena, .{ .name = name, .path = path });
                } else if (!std.mem.eql(u8, mode, "160000")) try files.put(arena, path, name);
            }
        }
        level = next.items;
    }
    return files;
}

const Object = struct { kind: []const u8, content: []const u8 };

fn read(arena: std.mem.Allocator, confinement: GitConfinement, repo: []const u8, names: []const []const u8, abort: ?*const AbortSignal) Error!?[]const Object {
    const wanted = try std.mem.concat(arena, u8, &.{ try std.mem.join(arena, "\n", names), "\n" });
    const out = try confinement.run(arena, .{ .repo = repo, .args = &.{ "cat-file", "--batch" }, .stdin = wanted, .max_bytes = 256 * 1024 * 1024, .abort = abort });
    if (out.exit_code != 0) return null;
    const objects = try arena.alloc(Object, names.len);
    var rest: []const u8 = out.stdout;
    for (objects, names) |*object, name| {
        const end = std.mem.indexOfScalar(u8, rest, '\n') orelse return null;
        var fields = std.mem.splitScalar(u8, rest[0..end], ' ');
        if (!std.mem.eql(u8, fields.next() orelse return null, name)) return null;
        const kind = fields.next() orelse return null;
        const size = std.fmt.parseInt(usize, fields.next() orelse return null, 10) catch return null;
        rest = rest[end + 1 ..];
        if (rest.len < size + 1) return null;
        object.* = .{ .kind = kind, .content = rest[0..size] };
        rest = rest[size + 1 ..];
    }
    return objects;
}

test "an object's name is the hash of its kind, size and content" {
    try std.testing.expect(matchesName("e69de29bb2d1d6434b8b29ae775ad8c2e48c5391", "blob", ""));
    try std.testing.expect(matchesName("4b825dc642cb6eb9a060e54bf8d69288fbee4904", "tree", ""));
    try std.testing.expect(matchesName("ce013625030ba8dba906f756967f9e9ca394464a", "blob", "hello\n"));
    try std.testing.expect(!matchesName("ce013625030ba8dba906f756967f9e9ca394464a", "blob", "other\n"));
    try std.testing.expect(!matchesName("ce013625030ba8dba906f756967f9e9ca394464a", "tree", "hello\n"));
    try std.testing.expect(matchesName("473a0f4c3be8a93681a267e3b1e9a7dcda1185436fe141f7749120a303721813", "blob", ""));
}
