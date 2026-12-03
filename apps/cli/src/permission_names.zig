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

test "shared permission names match the kernel parsers and canonical names" {
    const kernel = @import("metacodes-internal").permission.mode;
    const a = std.testing.allocator;
    const bytes = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, "tests/contract/abi/permission_modes.tsv", a, .limited(64 * 1024));
    defer a.free(bytes);
    var lines = std.mem.tokenizeAny(u8, bytes, "\r\n");
    _ = lines.next().?;
    while (lines.next()) |line| {
        var columns = std.mem.splitScalar(u8, line, '\t');
        const name = columns.next().?;
        _ = columns.next().?;
        _ = columns.next().?;
        _ = columns.next().?;
        const canonical_name = columns.next().?;
        try std.testing.expectEqual(kernel.parseName(name), parseName(name));
        try std.testing.expectEqual(kernel.parseStrict(name), parseStrict(name));
        try std.testing.expectEqual(kernel.parse(name), parse(name));
        if (kernel.parseName(name)) |mode| {
            try std.testing.expectEqualStrings(canonical_name, canonicalName(mode));
            try std.testing.expectEqual(mode, kernel.parseName(canonicalName(mode)).?);
        }
    }
    inline for (std.meta.fields(types.PermissionMode)) |field| {
        const mode: types.PermissionMode = @enumFromInt(field.value);
        try std.testing.expectEqual(kernel.canonical(mode), kernel.parseName(canonicalName(mode)).?);
    }
}
