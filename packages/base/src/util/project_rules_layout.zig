const std = @import("std");

pub const projects_dir = "projects";
pub const rules_dir = "project-rules";

pub fn underRoot(allocator: std.mem.Allocator, root: []const u8, hash: []const u8) error{OutOfMemory}![]u8 {
    return std.fmt.allocPrint(allocator, "{s}/" ++ projects_dir ++ "/{s}/" ++ rules_dir, .{ root, hash });
}

pub fn inProjects(allocator: std.mem.Allocator, projects: []const u8, hash: []const u8) error{OutOfMemory}![]u8 {
    return std.fmt.allocPrint(allocator, "{s}/{s}/" ++ rules_dir, .{ projects, hash });
}

pub fn beside(allocator: std.mem.Allocator, project_dir: []const u8) error{OutOfMemory}![]u8 {
    return std.fmt.allocPrint(allocator, "{s}/" ++ rules_dir, .{project_dir});
}

pub fn projectsOf(allocator: std.mem.Allocator, root: []const u8) error{OutOfMemory}![]u8 {
    return std.fmt.allocPrint(allocator, "{s}/" ++ projects_dir, .{root});
}

test "the project rules of a root are <root>/projects/<hash>/project-rules, and beside a session they are <session parent>/project-rules" {
    const allocator = std.testing.allocator;
    const under = try underRoot(allocator, "/s", "0123456789abcdef");
    defer allocator.free(under);
    try std.testing.expectEqualStrings("/s/projects/0123456789abcdef/project-rules", under);
    const projects = try projectsOf(allocator, "/s");
    defer allocator.free(projects);
    const in = try inProjects(allocator, projects, "0123456789abcdef");
    defer allocator.free(in);
    try std.testing.expectEqualStrings(under, in);
    const near = try beside(allocator, "/s/projects/0123456789abcdef");
    defer allocator.free(near);
    try std.testing.expectEqualStrings(under, near);
}
