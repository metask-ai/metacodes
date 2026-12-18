const std = @import("std");
const sdk = @import("agentcore-sdk");
pub const NativeMode = @import("metacodes-base").util.permission_mode.PermissionMode;

pub fn parseName(name: []const u8) ?NativeMode {
    return toKernel(sdk.types.PermissionMode.parseName(name) orelse return null);
}

pub fn parseStrict(name: []const u8) ?NativeMode {
    if (std.mem.eql(u8, name, "full-access")) return .bypass_permissions;
    if (std.mem.indexOfScalar(u8, name, '-') != null) return null;
    return parseName(name);
}

pub fn parse(name: []const u8) NativeMode {
    return parseStrict(name) orelse .default;
}

pub fn canonicalName(mode: NativeMode) []const u8 {
    return fromKernel(mode).canonicalName();
}

pub fn toKernel(mode: sdk.types.PermissionMode) NativeMode {
    return switch (mode) {
        .default => .default,
        .accept_edits => .accept_edits,
        .auto => .auto,
        .dont_ask => .dont_ask,
        .full_access => .bypass_permissions,
    };
}

fn fromKernel(mode: NativeMode) sdk.types.PermissionMode {
    return switch (mode) {
        .default, .prompt => .default,
        .accept_edits => .accept_edits,
        .auto => .auto,
        .dont_ask => .dont_ask,
        .bypass_permissions, .bypass => .full_access,
    };
}
