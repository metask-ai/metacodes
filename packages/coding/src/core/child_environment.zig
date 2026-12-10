const std = @import("std");

pub const ChildEnvironment = struct {
    sandbox: ?*const @import("metacodes-guard").sandbox.config.SandboxSettings = null,
    cwd_abs: []const u8 = "",
    resolve_relative_paths: bool = false,
    path_aliases: []const @import("metacodes-guard").tools.common.PathAlias = &.{},
    home_dir: []const u8 = "",
    additional_dirs: []const []const u8 = &.{},
    state_root: []const u8 = "",
    artifact_root: []const u8 = "",
    earlier_artifact_root: []const u8 = "",
    tool_result_metrics: ?*@import("tool_result_metrics.zig").Metrics = null,
    file_change_journal: ?*@import("metacodes-guard").core.file_change.Journal = null,
    kg: ?*@import("../kg/client.zig").KgClient = null,
    kg_projects_dir: []const u8 = "",
    model_tiers: ?*const @import("metacodes-ai").api.model_tiers.ProviderTiers = null,

    pub fn from(source: anytype) ChildEnvironment {
        var env: ChildEnvironment = undefined;
        inline for (std.meta.fields(ChildEnvironment)) |field| {
            @field(env, field.name) = @field(source, field.name);
        }
        return env;
    }

    pub fn apply(self: ChildEnvironment, target: anytype) void {
        inline for (std.meta.fields(ChildEnvironment)) |field| {
            @field(target, field.name) = @field(self, field.name);
        }
    }

    pub fn with(self: ChildEnvironment, overrides: anytype) ChildEnvironment {
        var env = self;
        inline for (std.meta.fields(@TypeOf(overrides))) |field| {
            @field(env, field.name) = @field(overrides, field.name);
        }
        return env;
    }

    pub fn clone(self: ChildEnvironment, allocator: std.mem.Allocator) !ChildEnvironment {
        var env: ChildEnvironment = .{};
        errdefer env.deinit(allocator);
        inline for (std.meta.fields(ChildEnvironment)) |field| {
            const value = @field(self, field.name);
            @field(env, field.name) = switch (field.type) {
                []const u8 => try allocator.dupe(u8, value),
                []const []const u8 => blk: {
                    const dirs = try allocator.alloc([]const u8, value.len);
                    errdefer allocator.free(dirs);
                    var count: usize = 0;
                    errdefer for (dirs[0..count]) |dir| allocator.free(dir);
                    for (value, 0..) |dir, i| {
                        dirs[i] = try allocator.dupe(u8, dir);
                        count += 1;
                    }
                    break :blk dirs;
                },
                []const @import("metacodes-guard").tools.common.PathAlias => blk: {
                    const aliases = try allocator.alloc(@import("metacodes-guard").tools.common.PathAlias, value.len);
                    errdefer allocator.free(aliases);
                    var count: usize = 0;
                    errdefer for (aliases[0..count]) |alias| {
                        allocator.free(alias.name);
                        allocator.free(alias.target);
                    };
                    for (value, 0..) |alias, i| {
                        const name = try allocator.dupe(u8, alias.name);
                        errdefer allocator.free(name);
                        aliases[i] = .{ .name = name, .target = try allocator.dupe(u8, alias.target) };
                        count += 1;
                    }
                    break :blk aliases;
                },
                else => switch (@typeInfo(field.type)) {
                    .optional, .bool, .int, .@"enum" => value,
                    else => @compileError("Define background ownership for " ++ field.name),
                },
            };
        }
        return env;
    }

    pub fn deinit(self: *ChildEnvironment, allocator: std.mem.Allocator) void {
        inline for (std.meta.fields(ChildEnvironment)) |field| {
            const value = @field(self, field.name);
            switch (field.type) {
                []const u8 => allocator.free(value),
                []const []const u8 => {
                    for (value) |dir| allocator.free(dir);
                    allocator.free(value);
                },
                []const @import("metacodes-guard").tools.common.PathAlias => {
                    for (value) |alias| {
                        allocator.free(alias.name);
                        allocator.free(alias.target);
                    }
                    allocator.free(value);
                },
                else => {},
            }
        }
        self.* = undefined;
    }
};

test "ChildEnvironment transfers every field through loop options into ToolContext" {
    var expected: ChildEnvironment = .{};
    inline for (std.meta.fields(ChildEnvironment)) |field| {
        @field(expected, field.name) = switch (field.type) {
            []const u8 => "inherited-" ++ field.name,
            []const []const u8 => &.{"inherited-directory"},
            []const @import("metacodes-guard").tools.common.PathAlias => &.{.{ .name = "WORKSPACE", .target = "/inherited" }},
            bool => true,
            else => switch (@typeInfo(field.type)) {
                .optional => @as(field.type, @ptrFromInt(4096)),
                else => @compileError("Add a non-default inheritance fixture for " ++ field.name),
            },
        };
    }
    var options: @import("agent_loop.zig").Options = .{};
    expected.apply(&options);
    var child: @import("../tools/context.zig").ToolContext = .{ .allocator = std.testing.allocator };
    ChildEnvironment.from(options).apply(&child);
    inline for (std.meta.fields(ChildEnvironment)) |field| {
        if (@typeInfo(field.type) == .optional) {
            try std.testing.expectEqual(@field(expected, field.name), @field(child, field.name));
        } else {
            try std.testing.expectEqualDeep(@field(expected, field.name), @field(child, field.name));
        }
    }
    const extracted = child.childEnv();
    inline for (std.meta.fields(ChildEnvironment)) |field| {
        if (@typeInfo(field.type) == .optional) {
            try std.testing.expectEqual(@field(expected, field.name), @field(extracted, field.name));
        } else {
            try std.testing.expectEqualDeep(@field(expected, field.name), @field(extracted, field.name));
        }
    }
}

test "ChildEnvironment owns background paths and preserves borrowed pointers" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn run(allocator: std.mem.Allocator) !void {
            const env: ChildEnvironment = .{
                .cwd_abs = "/cwd",
                .home_dir = "/home",
                .state_root = "/state",
                .artifact_root = "/artifacts",
                .earlier_artifact_root = "/earlier-artifacts",
                .additional_dirs = &.{ "/one", "/two" },
                .path_aliases = &.{.{ .name = "WORKSPACE", .target = "/cwd" }},
                .resolve_relative_paths = true,
                .sandbox = @ptrFromInt(4096),
                .file_change_journal = @ptrFromInt(4096),
                .kg = @ptrFromInt(4096),
                .kg_projects_dir = "/project",
            };
            var owned = try env.clone(allocator);
            defer owned.deinit(allocator);
            inline for (std.meta.fields(ChildEnvironment)) |field| {
                if (@typeInfo(field.type) == .optional) {
                    try std.testing.expectEqual(@field(env, field.name), @field(owned, field.name));
                } else {
                    try std.testing.expectEqualDeep(@field(env, field.name), @field(owned, field.name));
                }
            }
            try std.testing.expect(env.cwd_abs.ptr != owned.cwd_abs.ptr);
            try std.testing.expect(env.kg_projects_dir.ptr != owned.kg_projects_dir.ptr);
            try std.testing.expect(env.additional_dirs[0].ptr != owned.additional_dirs[0].ptr);
            try std.testing.expect(env.path_aliases[0].target.ptr != owned.path_aliases[0].target.ptr);
        }
    }.run, .{});
}
