const std = @import("std");
const ppaths = @import("platform").paths;

pub const DomainError = error{ InvalidKgDomainOverride, OutOfMemory };

pub fn domain(allocator: std.mem.Allocator, anchor: []const u8, override: ?[]const u8) DomainError![]u8 {
    if (override) |value| {
        if (value.len == 0 or value.len > 128) return error.InvalidKgDomainOverride;
        for (value) |character| {
            if (!(std.ascii.isAlphanumeric(character) or character == '-' or character == '_' or character == '.')) {
                return error.InvalidKgDomainOverride;
            }
        }
        return allocator.dupe(u8, value);
    }
    const anchor_hash = ppaths.hashCwd(anchor);
    const base = std.fs.path.basename(anchor);
    const safe_base = if (base.len == 0) "root" else base;
    return std.fmt.allocPrint(allocator, "{s}-{s}", .{ safe_base, anchor_hash[0..8] });
}

pub fn projectsDir(allocator: std.mem.Allocator, state_root: []const u8, anchor: []const u8) error{OutOfMemory}![]u8 {
    const anchor_hash = ppaths.hashCwd(anchor);
    return std.fmt.allocPrint(allocator, "{s}/projects/{s}", .{ state_root, anchor_hash[0..] });
}

test "domain names the anchor and its hash unless a valid override binds it" {
    const allocator = std.testing.allocator;
    const anchor_hash = ppaths.hashCwd("/tmp/repo");
    const fallback = try domain(allocator, "/tmp/repo", null);
    defer allocator.free(fallback);
    const expected = try std.fmt.allocPrint(allocator, "repo-{s}", .{anchor_hash[0..8]});
    defer allocator.free(expected);
    try std.testing.expectEqualStrings(expected, fallback);
    const shared = try domain(allocator, "/tmp/worktree-a", "project-deadbeef");
    defer allocator.free(shared);
    try std.testing.expectEqualStrings("project-deadbeef", shared);
    try std.testing.expectError(error.InvalidKgDomainOverride, domain(allocator, "/tmp/worktree-b", "project\nother"));
    try std.testing.expectError(error.InvalidKgDomainOverride, domain(allocator, "/tmp/worktree-b", ""));
}
