const std = @import("std");
const sdk = @import("agentcore-sdk");
const types = @import("metacodes-internal").types;

pub fn parseName(name: []const u8) ?types.PermissionMode {
    return toKernel(sdk.types.PermissionMode.parseName(name) orelse return null);
}

pub fn parseStrict(name: []const u8) ?types.PermissionMode {
    if (std.mem.indexOfScalar(u8, name, '-') != null) return null;
    return parseName(name);
}

pub fn parse(name: []const u8) types.PermissionMode {
    return parseStrict(name) orelse .default;
}

pub fn canonicalName(mode: types.PermissionMode) []const u8 {
    return fromKernel(mode).canonicalName();
}

fn toKernel(mode: sdk.types.PermissionMode) types.PermissionMode {
    return switch (mode) {
        .default => .default,
        .accept_edits => .accept_edits,
        .auto => .auto,
        .dont_ask => .dont_ask,
        .full_access => .bypass_permissions,
    };
}

fn fromKernel(mode: types.PermissionMode) sdk.types.PermissionMode {
    return switch (mode) {
        .default, .prompt => .default,
        .accept_edits => .accept_edits,
        .auto => .auto,
        .dont_ask => .dont_ask,
        .bypass_permissions, .bypass => .full_access,
    };
}

test "names parse as the kernel's parseName, parseStrict and parse do" {
    const Case = struct { name: []const u8, named: ?types.PermissionMode, strict: ?types.PermissionMode };
    const cases = [_]Case{
        .{ .name = "default", .named = .default, .strict = .default },
        .{ .name = "acceptEdits", .named = .accept_edits, .strict = .accept_edits },
        .{ .name = "auto", .named = .auto, .strict = .auto },
        .{ .name = "dontAsk", .named = .dont_ask, .strict = .dont_ask },
        .{ .name = "bypassPermissions", .named = .bypass_permissions, .strict = .bypass_permissions },
        .{ .name = "accept_edits", .named = .accept_edits, .strict = .accept_edits },
        .{ .name = "dont_ask", .named = .dont_ask, .strict = .dont_ask },
        .{ .name = "bypass_permissions", .named = .bypass_permissions, .strict = .bypass_permissions },
        .{ .name = "prompt", .named = .default, .strict = .default },
        .{ .name = "bypass", .named = .bypass_permissions, .strict = .bypass_permissions },
        .{ .name = "accept-edits", .named = .accept_edits, .strict = null },
        .{ .name = "dont-ask", .named = .dont_ask, .strict = null },
        .{ .name = "bypass-permissions", .named = .bypass_permissions, .strict = null },
        .{ .name = "plan", .named = null, .strict = null },
        .{ .name = "", .named = null, .strict = null },
        .{ .name = "-", .named = null, .strict = null },
        .{ .name = "accept edits", .named = null, .strict = null },
        .{ .name = "accept-Edits", .named = null, .strict = null },
        .{ .name = "Default", .named = null, .strict = null },
        .{ .name = "full_access", .named = null, .strict = null },
        .{ .name = "a" ** 33, .named = null, .strict = null },
    };
    for (cases) |case| {
        try std.testing.expectEqual(case.named, parseName(case.name));
        try std.testing.expectEqual(case.strict, parseStrict(case.name));
        try std.testing.expectEqual(case.strict orelse .default, parse(case.name));
    }
    try std.testing.expectEqualStrings("default", canonicalName(.prompt));
    try std.testing.expectEqualStrings("bypassPermissions", canonicalName(.bypass));
    try std.testing.expectEqualStrings("acceptEdits", canonicalName(.accept_edits));
    try std.testing.expectEqualStrings("dontAsk", canonicalName(.dont_ask));
    try std.testing.expectEqualStrings("auto", canonicalName(.auto));
    try std.testing.expectEqualStrings("bypassPermissions", canonicalName(.bypass_permissions));
}
