const std = @import("std");
const wire = @import("metask_agentcore_types");
const auth = @import("auth.zig");
const provider = @import("provider.zig");
const host_path = @import("host_path.zig");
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
    web_search: ?WebSearchRequest = null,
};

pub const WebSearchRequest = struct {
    base_url: []const u8,
    model: ?[]const u8 = null,
    api_key: ?[]const u8 = null,
    auth_scheme: ?[]const u8 = null,
};

const signed_prefix = "signed:";

pub fn parseAuthScheme(text: []const u8) ?AuthScheme {
    if (std.mem.startsWith(u8, text, signed_prefix)) {
        const name = text[signed_prefix.len..];
        return if (name.len == 0) null else .{ .signed_adapter = name };
    }
    return custom_admin.parseAuth(text);
}

pub fn parseRoute(arena: std.mem.Allocator, request_json: []const u8, failure: *Failure) Error!RouteRequest {
    return provider.parse(RouteRequest, arena, request_json, failure);
}

pub const WipingAllocator = struct {
    backing: std.mem.Allocator,

    pub fn init(backing: std.mem.Allocator) WipingAllocator {
        return .{ .backing = backing };
    }

    pub fn allocator(self: *WipingAllocator) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{
            .alloc = alloc,
            .resize = resize,
            .remap = std.mem.Allocator.noRemap,
            .free = free,
        } };
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *WipingAllocator = @ptrCast(@alignCast(ctx));
        return self.backing.rawAlloc(len, alignment, ret_addr);
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *WipingAllocator = @ptrCast(@alignCast(ctx));
        if (new_len < memory.len) return false;
        return self.backing.rawResize(memory, alignment, new_len, ret_addr);
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *WipingAllocator = @ptrCast(@alignCast(ctx));
        std.crypto.secureZero(u8, memory);
        self.backing.rawFree(memory, alignment, ret_addr);
    }
};

pub fn initArena(wiping: *WipingAllocator, backing: std.mem.Allocator) std.heap.ArenaAllocator {
    wiping.* = WipingAllocator.init(backing);
    return std.heap.ArenaAllocator.init(wiping.allocator());
}

pub const EndpointProtocol = enum {
    anthropic_messages,
    openai_chat_completions,
    openai_responses,
    gemini_generate_content,
    bedrock_converse,

    fn title(self: EndpointProtocol) []const u8 {
        return switch (self) {
            .anthropic_messages => "Anthropic Messages",
            .openai_chat_completions => "OpenAI Chat Completions",
            .openai_responses => "OpenAI Responses",
            .gemini_generate_content => "Gemini GenerateContent",
            .bedrock_converse => "Bedrock Converse",
        };
    }

    pub fn selected(kind: types.ProviderKind, openai_protocol: types.OpenAIProtocol) EndpointProtocol {
        return switch (kind) {
            .anthropic => .anthropic_messages,
            .openai => switch (openai_protocol) {
                .chat_completions => .openai_chat_completions,
                .responses => .openai_responses,
            },
            .gemini => .gemini_generate_content,
            .bedrock => .bedrock_converse,
        };
    }

    pub fn ofEndpoint(base_url: []const u8) ?EndpointProtocol {
        const path = endpointPath(base_url);
        for (endpoint_suffixes) |entry| {
            if (path.len >= entry.suffix.len and std.ascii.eqlIgnoreCase(path[path.len - entry.suffix.len ..], entry.suffix))
                return entry.protocol;
        }
        return null;
    }
};

const endpoint_suffixes = [_]struct { suffix: []const u8, protocol: EndpointProtocol }{
    .{ .suffix = "/chat/completions", .protocol = .openai_chat_completions },
    .{ .suffix = "/responses", .protocol = .openai_responses },
    .{ .suffix = "/messages", .protocol = .anthropic_messages },
    .{ .suffix = ":generateContent", .protocol = .gemini_generate_content },
    .{ .suffix = ":streamGenerateContent", .protocol = .gemini_generate_content },
    .{ .suffix = "/converse", .protocol = .bedrock_converse },
    .{ .suffix = "/converse-stream", .protocol = .bedrock_converse },
};

fn endpointPath(base_url: []const u8) []const u8 {
    const end = std.mem.indexOfAny(u8, base_url, "?#") orelse base_url.len;
    var rest = base_url[0..end];
    if (std.mem.indexOf(u8, rest, "://")) |scheme_end| {
        const authority = rest[scheme_end + "://".len ..];
        rest = authority[std.mem.indexOfScalar(u8, authority, '/') orelse authority.len ..];
    }
    return std.mem.trimEnd(u8, rest, "/");
}

pub const ProtocolMismatch = struct {
    endpoint: EndpointProtocol,
    selected: EndpointProtocol,

    pub fn message(self: ProtocolMismatch) []const u8 {
        return switch (self.endpoint) {
            inline else => |endpoint| switch (self.selected) {
                inline else => |chosen| comptime std.fmt.comptimePrint(
                    "base_url ends in the {s} endpoint path, but provider_kind_code and protocol_kind_code select {s}",
                    .{ endpoint.title(), chosen.title() },
                ),
            },
        };
    }
};

pub fn protocolMismatch(kind: types.ProviderKind, openai_protocol: types.OpenAIProtocol, base_url: []const u8) ?ProtocolMismatch {
    const endpoint = EndpointProtocol.ofEndpoint(base_url) orelse return null;
    const chosen = EndpointProtocol.selected(kind, openai_protocol);
    if (endpoint == chosen) return null;
    return .{ .endpoint = endpoint, .selected = chosen };
}

pub fn refuseProtocolMismatch(failure: *Failure, mismatch: ProtocolMismatch, base_url: []const u8) Error {
    return provider.reject(failure, wire.STATUS_INVALID_ARGUMENT, mismatch.message(), "invalid_base_url", &.{
        .{ .key = "base_url", .value = base_url },
        .{ .key = "problem", .value = "protocol_mismatch" },
    });
}

pub fn webSearchBackend(
    request: RouteRequest,
    kind: types.ProviderKind,
    openai_protocol: types.OpenAIProtocol,
    base_url: ?[]const u8,
    failure: *Failure,
) Error!?agent_session.WebSearchBackend {
    const search = request.web_search orelse return null;
    if (search.api_key) |key| if (key.len > wire.MAX_CREDENTIAL_BYTES_V1)
        return auth.refuse(failure, wire.STATUS_RESOURCE_LIMIT, "the web_search backend's api_key exceeds an AgentCore ABI v1 limit");
    if (search.model) |model| if (model.len > wire.MAX_METADATA_STRING_BYTES_V1)
        return auth.refuse(failure, wire.STATUS_RESOURCE_LIMIT, "the web_search backend's model exceeds an AgentCore ABI v1 limit");
    const auth_scheme = if (search.auth_scheme) |scheme_text| parseAuthScheme(scheme_text) orelse
        return provider.invalid(failure, "invalid_auth_scheme", &.{.{ .key = "auth_scheme", .value = scheme_text }}) else null;
    const backend = agent_session.WebSearchBackend{
        .base_url = search.base_url,
        .model = search.model,
        .api_key = search.api_key,
        .auth_scheme = auth_scheme,
    };
    agent_session.checkWebSearchBackend(kind, openai_protocol, base_url, backend) catch |err| return webSearchRefusal(failure, err);
    return backend;
}

fn webSearchRefusal(failure: *Failure, err: agent_session.WebSearchBackendError) Error {
    return switch (err) {
        error.InvalidWebSearchEndpoint => provider.invalid(failure, "invalid_web_search", &.{.{ .key = "field", .value = "base_url" }}),
        error.InvalidWebSearchModel => provider.invalid(failure, "invalid_web_search", &.{.{ .key = "field", .value = "model" }}),
        error.InvalidWebSearchCredential => provider.invalid(failure, "invalid_web_search", &.{.{ .key = "field", .value = "api_key" }}),
        error.WebSearchCredentialRequired => provider.invalid(failure, "web_search_credential_required", &.{}),
        error.WebSearchModelRequired => provider.invalid(failure, "web_search_model_required", &.{}),
    };
}

pub fn applyRoute(session: *AgentSession, route: agent_session.Route, failure: *Failure) Error!void {
    session.setRoute(route) catch |err| return switch (err) {
        error.OutOfMemory => auth.outOfMemory(failure),
        error.InvalidWebSearchEndpoint,
        error.InvalidWebSearchModel,
        error.InvalidWebSearchCredential,
        error.WebSearchCredentialRequired,
        error.WebSearchModelRequired,
        => |search_err| webSearchRefusal(failure, @errorCast(search_err)),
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
    writeRouteFields(&out, request) catch return auth.outOfMemory(failure);
    return out.finish() catch auth.outOfMemory(failure);
}

fn writeRouteFields(out: *Writer, request: RouteRequest) !void {
    try out.raw("{\"provider_kind_code\":");
    try out.number(request.provider_kind_code);
    try out.raw(",\"protocol_kind_code\":");
    try out.number(request.protocol_kind_code);
    try out.raw(",\"base_url\":");
    try out.optionalString(request.base_url);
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
    try out.raw(",\"web_search\":");
    if (request.web_search) |search| {
        try writeWebSearch(out, .{ .base_url = search.base_url, .model = search.model, .api_key = search.api_key }, search.auth_scheme);
    } else try out.raw("null");
    try out.raw("}");
}

pub fn writeWebSearch(out: *Writer, backend: agent_session.WebSearchBackend, auth_scheme: ?[]const u8) !void {
    try out.raw("{\"base_url\":");
    try out.string(backend.base_url);
    try out.raw(",\"model\":");
    try out.optionalString(backend.model);
    try out.raw(",\"auth_scheme\":");
    try out.optionalString(auth_scheme);
    try out.raw(",\"credential\":");
    try out.string(if (backend.api_key == null) "route" else "own");
    try out.raw("}");
}

pub fn authSchemeText(arena: std.mem.Allocator, scheme: ?AuthScheme) error{OutOfMemory}!?[]const u8 {
    return switch (scheme orelse return null) {
        .bearer => "bearer",
        .api_key_header => |name| try std.fmt.allocPrint(arena, "header:{s}", .{name}),
        .custom_header => |custom| try std.fmt.allocPrint(arena, "header:{s}:{s}", .{ custom.name, custom.value_prefix }),
        .signed_adapter => |name| try std.fmt.allocPrint(arena, "{s}{s}", .{ signed_prefix, name }),
    };
}

const DirectoriesRequest = struct {
    directories: []const []const u8,
};

pub fn setAdditionalDirectories(session: *AgentSession, request_json: []const u8, failure: *Failure) Error![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const request = try provider.parse(DirectoriesRequest, arena_state.allocator(), request_json, failure);
    const directories = try host_path.allFromJson(arena_state.allocator(), failure, "directories", request.directories);
    session.setAdditionalDirectories(directories) catch |err| return switch (err) {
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
