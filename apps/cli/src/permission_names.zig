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
