const std = @import("std");
const wire = @import("metask_agentcore_types");
const auth = @import("auth.zig");
const provider = @import("provider.zig");
const agent_session = @import("metacodes-session").core.agent_session;
const types = @import("metacodes-ai").types;
const custom_admin = @import("metacodes-ai").provider.custom_admin;
const AuthScheme = @import("metacodes-ai").provider.credential.AuthScheme;
pub const Dialect = @import("metacodes-ai").provider.vendor.Declaration;

const allocator = std.heap.c_allocator;
const Failure = auth.Failure;
const Error = auth.Error;
const Writer = auth.Writer;
const AgentSession = agent_session.AgentSession;

const EffortRequest = struct {
    reasoning_effort: ?types.ReasoningEffort = null,
};

pub fn setReasoningEffort(session: *AgentSession, request_json: []const u8, failure: *Failure) Error![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const request = try provider.parse(EffortRequest, arena_state.allocator(), request_json, failure);
    session.setReasoningEffort(request.reasoning_effort) catch |err| return switch (err) {
        error.SessionBusy => auth.refuse(failure, wire.STATUS_BUSY, "the reasoning effort changes only while the session is idle"),
        error.InvalidSessionState => auth.refuse(failure, wire.STATUS_INVALID_STATE, "the session can no longer be used"),
        error.AgentEffortUnsupportedProvider => provider.reject(failure, wire.STATUS_INVALID_ARGUMENT, "the session's provider takes no reasoning effort", "effort_unsupported", &.{}),
    };
    return writeEffort(failure, request.reasoning_effort);
}

fn writeEffort(failure: *Failure, effort: ?types.ReasoningEffort) Error![]u8 {
    var out = Writer.init();
    defer out.deinit();
    out.raw("{\"reasoning_effort\":") catch return auth.outOfMemory(failure);
    out.optionalString(if (effort) |value| @tagName(value) else null) catch return auth.outOfMemory(failure);
    out.raw("}") catch return auth.outOfMemory(failure);
    return out.finish() catch auth.outOfMemory(failure);
}

pub const RouteRequest = struct {
    provider_kind_code: u32,
    protocol_kind_code: u32 = wire.PROTOCOL_DEFAULT,
    base_url: ?[]const u8 = null,
    api_key: []const u8,
    model: []const u8,
    auth_scheme: ?[]const u8 = null,
    dialect: ?Dialect = null,
};

const signed_prefix = "signed:";

pub fn parseAuthScheme(text: []const u8) ?AuthScheme {
    if (std.mem.startsWith(u8, text, signed_prefix)) {
        const name = text[signed_prefix.len..];
        return if (name.len == 0) null else .{ .signed_adapter = name };
    }
    return custom_admin.parseAuth(text);
}

pub fn formatAuthScheme(arena: std.mem.Allocator, scheme: AuthScheme) error{OutOfMemory}![]const u8 {
    return switch (scheme) {
        .bearer => "bearer",
        .api_key_header => |name| std.fmt.allocPrint(arena, "header:{s}", .{name}),
        .custom_header => |custom| std.fmt.allocPrint(arena, "header:{s}:{s}", .{ custom.name, custom.value_prefix }),
        .signed_adapter => |name| std.fmt.allocPrint(arena, signed_prefix ++ "{s}", .{name}),
    };
}

pub fn parseRoute(arena: std.mem.Allocator, request_json: []const u8, failure: *Failure) Error!RouteRequest {
    return provider.parse(RouteRequest, arena, request_json, failure);
}

pub fn applyRoute(session: *AgentSession, route: agent_session.Route, failure: *Failure) Error!void {
    session.setRoute(route) catch |err| return switch (err) {
        error.OutOfMemory => auth.outOfMemory(failure),
        error.SessionBusy => auth.refuse(failure, wire.STATUS_BUSY, "the route changes only while the session is idle"),
        error.InvalidSessionState => auth.refuse(failure, wire.STATUS_INVALID_STATE, "the session can no longer be used"),
        error.InvalidModel => provider.invalid(failure, "invalid_model", &.{}),
        error.AgentEffortUnsupportedProvider => provider.reject(failure, wire.STATUS_INVALID_ARGUMENT, "the new provider takes no reasoning effort; clear it with set_reasoning_effort first", "effort_unsupported", &.{}),
        else => provider.reject(failure, wire.STATUS_INVALID_ARGUMENT, "the credential is not valid", "invalid_credential", &.{.{ .key = "cause", .value = @errorName(err) }}),
    };
}

pub fn writeRoute(failure: *Failure, request: RouteRequest) Error![]u8 {
    var out = Writer.init();
    defer out.deinit();
    writeRouteFields(&out, request, .without_key) catch return auth.outOfMemory(failure);
    return out.finish() catch auth.outOfMemory(failure);
}

pub fn writeRouteWithKey(out: *Writer, request: RouteRequest) !void {
    return writeRouteFields(out, request, .with_key);
}

fn writeRouteFields(out: *Writer, request: RouteRequest, key: enum { with_key, without_key }) !void {
    try out.raw("{\"provider_kind_code\":");
    try out.number(request.provider_kind_code);
    try out.raw(",\"protocol_kind_code\":");
    try out.number(request.protocol_kind_code);
    try out.raw(",\"base_url\":");
    try out.optionalString(request.base_url);
    if (key == .with_key) {
        try out.raw(",\"api_key\":");
        try out.string(request.api_key);
    }
    try out.raw(",\"model\":");
    try out.string(request.model);
    try out.raw(",\"auth_scheme\":");
    try out.optionalString(request.auth_scheme);
    try out.raw(",\"dialect\":");
    if (request.dialect) |dialect| {
        try out.raw("{\"route\":");
        try out.optionalString(if (dialect.route) |vendor| @tagName(vendor) else null);
        try out.raw(",\"model\":");
        try out.optionalString(if (dialect.model) |vendor| @tagName(vendor) else null);
        try out.raw(",\"request_profile\":");
        try out.optionalString(if (dialect.request_profile) |profile| @tagName(profile) else null);
        try out.raw("}");
    } else try out.raw("null");
    try out.raw("}");
}

const DirectoriesRequest = struct {
    directories: []const []const u8,
};

pub fn setAdditionalDirectories(session: *AgentSession, request_json: []const u8, failure: *Failure) Error![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const request = try provider.parse(DirectoriesRequest, arena_state.allocator(), request_json, failure);
    session.setAdditionalDirectories(request.directories) catch |err| return switch (err) {
        error.OutOfMemory => auth.outOfMemory(failure),
        error.SessionBusy => auth.refuse(failure, wire.STATUS_BUSY, "additional directories change only while the session is idle"),
        error.InvalidSessionState => auth.refuse(failure, wire.STATUS_INVALID_STATE, "the session can no longer be used"),
        error.InvalidAdditionalDirectory => provider.invalid(failure, "invalid_directory", &.{}),
        error.PermissionsInherited => provider.reject(failure, wire.STATUS_INVALID_STATE, "the session decides with another session's permissions", "permissions_inherited", &.{}),
    };
    var out = Writer.init();
    defer out.deinit();
    writeDirectories(&out, session.workspace.additional_dirs) catch return auth.outOfMemory(failure);
    return out.finish() catch auth.outOfMemory(failure);
}

fn writeDirectories(out: *Writer, directories: []const []const u8) !void {
    try out.raw("{\"directories\":[");
    for (directories, 0..) |directory, index| {
        if (index > 0) try out.raw(",");
        try out.string(directory);
    }
    try out.raw("]}");
}
