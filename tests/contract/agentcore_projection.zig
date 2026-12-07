const std = @import("std");
const c = @import("agentcore_h");
const sdk = @import("agentcore-sdk").types;

const constant_prefix = "METASK_AGENTCORE_";
const struct_prefix = "metask_agentcore_";

const constant_aliases = .{
    .{
        .sdk_name = "ABI_VERSION_V1",
        .c_name = "METASK_AGENTCORE_ABI_V1",
        .reason = "The C projection abbreviates ABI_VERSION_V1 to ABI_V1.",
    },
};

const derived_constants = .{
    .{
        .c_name = "METASK_AGENTCORE_ASK_CHAT_SENTINEL_BYTES",
        .expected = sdk.ASK_CHAT_SENTINEL.len,
        .reason = "C needs an explicit length for the leading-NUL sentinel; Zig uses ASK_CHAT_SENTINEL.len.",
    },
};

const field_aliases = .{
    .{
        .c_struct = "metask_agentcore_mcp_server_v1",
        .sdk_name = "namespace",
        .c_name = "namespace_",
        .reason = "namespace is a C++ keyword; the C/C++ header appends an underscore.",
    },
};

fn cFieldName(comptime name: []const u8, comptime field: []const u8) []const u8 {
    for (field_aliases) |alias| {
        if (std.mem.eql(u8, name, alias.c_struct) and std.mem.eql(u8, field, alias.sdk_name)) return alias.c_name;
    }
    return field;
}

fn sdkFieldName(comptime name: []const u8, comptime field: []const u8) []const u8 {
    for (field_aliases) |alias| {
        if (std.mem.eql(u8, name, alias.c_struct) and std.mem.eql(u8, field, alias.c_name)) return alias.sdk_name;
    }
    return field;
}

fn integer(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .int, .comptime_int => true,
        else => false,
    };
}

fn constantName(comptime name: []const u8) []const u8 {
    for (constant_aliases) |alias| {
        if (std.mem.eql(u8, name, alias.sdk_name)) return alias.c_name;
    }
    return constant_prefix ++ name;
}

fn structName(comptime name: []const u8) []const u8 {
    var result: []const u8 = struct_prefix;
    for (name, 0..) |ch, index| {
        if (index != 0 and std.ascii.isUpper(ch)) result = result ++ "_";
        result = result ++ .{std.ascii.toLower(ch)};
    }
    return result;
}

fn versionedStruct(comptime T: type, comptime name: []const u8, comptime suffix: []const u8) bool {
    return @typeInfo(T) == .@"struct" and std.mem.endsWith(u8, name, suffix);
}

fn checkLayout(comptime name: []const u8, comptime C: type, comptime Z: type) void {
    if (@sizeOf(C) != @sizeOf(Z)) @compileError(name ++ ": size differs from sdk.types");
    if (@alignOf(C) != @alignOf(Z)) @compileError(name ++ ": alignment differs from sdk.types");
    for (@typeInfo(Z).@"struct".fields) |field| {
        const c_name = cFieldName(name, field.name);
        const label = name ++ "." ++ c_name;
        if (!@hasField(C, c_name)) @compileError(label ++ ": missing C field");
        if (@offsetOf(C, c_name) != @offsetOf(Z, field.name)) @compileError(label ++ ": offset differs from sdk.types");
        const CField = @FieldType(C, c_name);
        if (@sizeOf(CField) != @sizeOf(field.type)) @compileError(label ++ ": field size differs from sdk.types");
        if (@alignOf(CField) != @alignOf(field.type)) @compileError(label ++ ": field alignment differs from sdk.types");
    }
    for (@typeInfo(C).@"struct".fields) |field| {
        if (!@hasField(Z, sdkFieldName(name, field.name))) @compileError(name ++ "." ++ field.name ++ ": missing sdk.types field");
    }
}

test "AgentCore C projection matches sdk.types constants and layouts in both directions" {
    comptime {
        @setEvalBranchQuota(2_000_000);
        for (constant_aliases) |alias| {
            if (alias.reason.len == 0) @compileError(alias.sdk_name ++ ": alias needs a reason");
            if (!@hasDecl(sdk, alias.sdk_name) or !@hasDecl(c, alias.c_name)) @compileError(alias.c_name ++ ": stale constant alias");
        }
        for (derived_constants) |derived| {
            if (derived.reason.len == 0) @compileError(derived.c_name ++ ": derived constant needs a reason");
            if (!@hasDecl(c, derived.c_name)) @compileError(derived.c_name ++ ": missing derived C constant");
            const value = @field(c, derived.c_name);
            if (!integer(@TypeOf(value))) @compileError(derived.c_name ++ ": derived C constant is not an integer");
            if (value != derived.expected) @compileError(derived.c_name ++ ": value differs from sdk.types derivation");
        }
        for (field_aliases) |alias| {
            if (alias.reason.len == 0) @compileError(alias.c_struct ++ ": field alias needs a reason");
            if (!@hasDecl(c, alias.c_struct) or !@hasField(@field(c, alias.c_struct), alias.c_name)) @compileError(alias.c_struct ++ "." ++ alias.c_name ++ ": stale field alias");
        }
        for (@typeInfo(sdk).@"struct".decls) |decl| {
            const value = @field(sdk, decl.name);
            if (integer(@TypeOf(value))) {
                const name = constantName(decl.name);
                if (!@hasDecl(c, name)) @compileError(name ++ ": missing C constant");
                if (!integer(@TypeOf(@field(c, name)))) @compileError(name ++ ": C constant is not an integer");
                if (@field(c, name) != value) @compileError(name ++ ": value differs from sdk.types." ++ decl.name);
            } else if (@TypeOf(value) == type and versionedStruct(value, decl.name, "V1")) {
                const name = structName(decl.name);
                if (!@hasDecl(c, name)) @compileError(name ++ ": missing C struct");
                const C = @field(c, name);
                if (@TypeOf(C) != type or @typeInfo(C) != .@"struct") @compileError(name ++ ": C declaration is not a struct");
                checkLayout(name, C, value);
            }
        }
        for (@typeInfo(c).@"struct".decls) |decl| {
            if (!std.mem.startsWith(u8, decl.name, constant_prefix) and !std.mem.startsWith(u8, decl.name, struct_prefix)) continue;
            const value = @field(c, decl.name);
            if (std.mem.startsWith(u8, decl.name, constant_prefix) and integer(@TypeOf(value))) {
                var matched = false;
                for (@typeInfo(sdk).@"struct".decls) |z| {
                    if (integer(@TypeOf(@field(sdk, z.name))) and std.mem.eql(u8, decl.name, constantName(z.name))) matched = true;
                }
                for (derived_constants) |derived| {
                    if (std.mem.eql(u8, decl.name, derived.c_name)) matched = true;
                }
                if (!matched) @compileError(decl.name ++ ": missing sdk.types constant");
            } else if (@TypeOf(value) == type and std.mem.startsWith(u8, decl.name, struct_prefix) and versionedStruct(value, decl.name, "_v1")) {
                var matched = false;
                for (@typeInfo(sdk).@"struct".decls) |z| {
                    const Z = @field(sdk, z.name);
                    if (@TypeOf(Z) == type and versionedStruct(Z, z.name, "V1") and std.mem.eql(u8, decl.name, structName(z.name))) matched = true;
                }
                if (!matched) @compileError(decl.name ++ ": missing sdk.types struct");
            }
        }
    }
}
