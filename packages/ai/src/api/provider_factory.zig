//! Provider 工厂(P0.5:"造 LLM 客户端"也走中立化)。
//!
//! 背景/债务:主循环选 provider 已中立(App.provider() switch provider_kind),但**构造** per-call
//! client 的路径(subagent spawn、并发 Task)硬编码 `client_mod.Client.initWithBaseUrl`(只造 Anthropic)。
//! 结果:parent 用 OpenAI/Gemini 时,子 agent 仍被迫用 Anthropic。
//!
//! 本工厂据 provider_kind 造对应具体 client(堆分配)+ 独立 io_runtime,包成 OwnedProvider:
//! `.provider()` 出中立 Provider vtable 给 agent_loop;`.anthropicClient()` 出具体 *Client(仅
//! Anthropic kind 非空)供 ctx.api_client;`.webSearchClient()` 出 WebSearch 子请求用的 Messages client。
//! 用完 `.deinit()` 释放具体 client + io。这样 subagent/并发 Task 的构造路径也 provider-neutral。

const std = @import("std");
const client_mod = @import("../client.zig");
const openai_mod = @import("openai_client.zig");
const gemini_mod = @import("gemini_client.zig");
const bedrock_mod = @import("bedrock_client.zig");
const provider_mod = @import("provider.zig");
const types = @import("../types.zig");
const dialect_mod = @import("dialect.zig");
const auth_header_mod = @import("auth_header.zig");
const limits_mod = @import("model_limits.zig");
const catalog_mod = @import("catalog.zig");
const image_capability = @import("image_capability.zig");
const credential_mod = @import("credential_cell.zig");
const secure = @import("metacodes-base").util.secure;

/// 三选一具体 client。tagged union(ProviderKind)→ "kind 说 X 但字段 null" 的非法态
/// 编译期不可表示(遵 CLAUDE.md "Make Illegal States Unrepresentable")。
const OwnedClient = union(types.ProviderKind) {
    anthropic: *client_mod.Client,
    openai: *openai_mod.OpenAIClient,
    gemini: *gemini_mod.GeminiClient,
    bedrock: *bedrock_mod.BedrockClient,
};

pub const OwnedRoute = struct {
    secret: []u8,
    model: []u8,
    base_url: ?[]u8,
    web_search_url: ?[]u8,
    web_search_model: ?[]u8,
    web_search_source: types.WebSearchRoute.Source = .same_offer,
    web_search_secret: ?[]u8 = null,
    auth_scheme: ?auth_header_mod.AuthScheme = null,

    fn copy(
        a: std.mem.Allocator,
        secret: []const u8,
        model: []const u8,
        base_url: ?[]const u8,
        auth_scheme: ?auth_header_mod.AuthScheme,
        web_search: ?types.WebSearchRoute,
    ) !OwnedRoute {
        const secret_owned = try a.dupe(u8, secret);
        errdefer secure.free(a, secret_owned);
        const model_owned = try a.dupe(u8, model);
        errdefer a.free(model_owned);
        const url_owned: ?[]u8 = if (base_url) |url| try a.dupe(u8, url) else null;
        errdefer if (url_owned) |url| a.free(url);
        const scheme_owned = try dupeAuthScheme(a, auth_scheme);
        errdefer freeAuthScheme(a, scheme_owned);
        const search_url: ?[]u8 = if (web_search) |route| try a.dupe(u8, route.url) else null;
        errdefer if (search_url) |url| a.free(url);
        const search_model: ?[]u8 = if (web_search) |route| try a.dupe(u8, route.model) else null;
        errdefer if (search_model) |name| a.free(name);
        const search_secret: ?[]u8 = if (backendKey(web_search)) |bytes| try a.dupe(u8, bytes) else null;
        errdefer if (search_secret) |bytes| secure.free(a, bytes);
        const search_scheme = try dupeAuthScheme(a, backendAuthScheme(web_search));
        errdefer freeAuthScheme(a, search_scheme);
        const source: types.WebSearchRoute.Source = if (web_search) |route| switch (route.source) {
            .same_offer => .same_offer,
            .backend => |backend| .{ .backend = .{ .api_key = search_secret, .auth_scheme = search_scheme, .follows_model = backend.follows_model } },
        } else .same_offer;
        return .{
            .secret = secret_owned,
            .model = model_owned,
            .base_url = url_owned,
            .web_search_url = search_url,
            .web_search_model = search_model,
            .web_search_source = source,
            .web_search_secret = search_secret,
            .auth_scheme = scheme_owned,
        };
    }

    fn backendKey(web_search: ?types.WebSearchRoute) ?[]const u8 {
        const route = web_search orelse return null;
        return switch (route.source) {
            .same_offer => null,
            .backend => |backend| backend.api_key,
        };
    }

    fn backendAuthScheme(web_search: ?types.WebSearchRoute) ?auth_header_mod.AuthScheme {
        const route = web_search orelse return null;
        return switch (route.source) {
            .same_offer => null,
            .backend => |backend| backend.auth_scheme,
        };
    }

    fn webSearch(self: OwnedRoute) ?types.WebSearchRoute {
        return .{
            .url = self.web_search_url orelse return null,
            .model = self.web_search_model orelse return null,
            .source = self.web_search_source,
        };
    }

    fn deinit(self: OwnedRoute, a: std.mem.Allocator) void {
        secure.free(a, self.secret);
        a.free(self.model);
        if (self.base_url) |url| a.free(url);
        freeAuthScheme(a, self.auth_scheme);
        if (self.web_search_url) |url| a.free(url);
        if (self.web_search_model) |name| a.free(name);
        if (self.web_search_secret) |bytes| secure.free(a, bytes);
        switch (self.web_search_source) {
            .same_offer => {},
            .backend => |backend| freeAuthScheme(a, backend.auth_scheme),
        }
    }
};

fn dupeAuthScheme(a: std.mem.Allocator, scheme: ?auth_header_mod.AuthScheme) error{OutOfMemory}!?auth_header_mod.AuthScheme {
    const value = scheme orelse return null;
    return switch (value) {
        .bearer => .bearer,
        .api_key_header => |name| .{ .api_key_header = try a.dupe(u8, name) },
        .signed_adapter => |name| .{ .signed_adapter = try a.dupe(u8, name) },
        .custom_header => |custom| blk: {
            const name = try a.dupe(u8, custom.name);
            errdefer a.free(name);
            break :blk .{ .custom_header = .{
                .name = name,
                .value_prefix = try a.dupe(u8, custom.value_prefix),
            } };
        },
    };
}

fn freeAuthScheme(a: std.mem.Allocator, scheme: ?auth_header_mod.AuthScheme) void {
    switch (scheme orelse return) {
        .bearer => {},
        .api_key_header, .signed_adapter => |name| a.free(name),
        .custom_header => |custom| {
            a.free(custom.name);
            a.free(custom.value_prefix);
        },
    }
}

pub const OwnedProvider = struct {
    io: *std.Io.Threaded,
    allocator: std.mem.Allocator,
    client: OwnedClient,
    web_search: ?*client_mod.Client = null,
    route: ?OwnedRoute = null,

    /// 造出的 provider_kind(= client 的 active tag)。
    pub fn kind(self: *const OwnedProvider) types.ProviderKind {
        return std.meta.activeTag(self.client);
    }

    /// 中立 Provider vtable(agent_loop 用)。
    pub fn provider(self: *OwnedProvider) provider_mod.Provider {
        return switch (self.client) {
            .anthropic => |c| c.provider(),
            .openai => |c| c.provider(),
            .gemini => |c| c.provider(),
            .bedrock => |c| c.provider(),
        };
    }

    /// Anthropic 具体 client(供 ctx.api_client);非 Anthropic kind → null。
    pub fn anthropicClient(self: *OwnedProvider) ?*client_mod.Client {
        return switch (self.client) {
            .anthropic => |c| c,
            else => null,
        };
    }

    pub fn webSearchClient(self: *OwnedProvider) ?*client_mod.Client {
        return self.web_search orelse switch (self.client) {
            .anthropic => |c| c,
            else => null,
        };
    }

    pub fn replaceCatalog(self: *OwnedProvider, catalog: ?*const catalog_mod.Catalog) error{OutOfMemory}!void {
        switch (self.client) {
            .anthropic => |c| {
                const next = if (catalog) |cat| try cat.clone(self.allocator) else catalog_mod.Catalog.init(self.allocator);
                c.catalog.deinit();
                c.catalog = next;
            },
            .openai => |c| {
                const next: ?catalog_mod.Catalog = if (catalog) |cat| try cat.clone(self.allocator) else null;
                if (c.catalog) |*old| old.deinit();
                c.catalog = next;
            },
            .gemini => |c| {
                const next: ?catalog_mod.Catalog = if (catalog) |cat| try cat.clone(self.allocator) else null;
                if (c.catalog) |*old| old.deinit();
                c.catalog = next;
            },
            .bedrock => |c| {
                const next: ?catalog_mod.Catalog = if (catalog) |cat| try cat.clone(self.allocator) else null;
                if (c.catalog) |*old| old.deinit();
                c.catalog = next;
            },
        }
    }

    pub fn deinit(self: OwnedProvider) void {
        const a = self.allocator;
        if (self.web_search) |c| {
            c.deinit();
            a.destroy(c);
        }
        switch (self.client) {
            .anthropic => |c| {
                c.deinit();
                a.destroy(c);
            },
            .openai => |c| {
                c.deinit();
                a.destroy(c);
            },
            .gemini => |c| {
                c.deinit();
                a.destroy(c);
            },
            .bedrock => |c| {
                c.deinit();
                a.destroy(c);
            },
        }
        self.io.deinit();
        a.destroy(self.io);
        if (self.route) |route| route.deinit(a);
    }
};

const max_parallel_requests = 8;
const request_tasks = 2;
const connect_tasks = 2;
const connected_addresses = 8;
const async_floor: usize = max_parallel_requests * (request_tasks + connect_tasks + connected_addresses);

fn providerIo(gpa: std.mem.Allocator, options: std.Io.Threaded.InitOptions) std.Io.Threaded {
    var threaded = @import("platform").signal.threadedIo(gpa, options);
    threaded.async_limit = threaded.async_limit.max(.limited(async_floor));
    return threaded;
}

/// Opaque capability for creating a per-call provider. ToolContext carries this
/// instead of API keys/base URLs, so concurrent tools can ask their owner for an
/// isolated client without leaking provider configuration across the tool API.
pub const Factory = struct {
    ctx: *anyopaque,
    makeFn: *const fn (ctx: *anyopaque) anyerror!OwnedProvider,

    pub fn make(self: Factory) anyerror!OwnedProvider {
        return self.makeFn(self.ctx);
    }
};

/// 据 provider_kind 造 OwnedProvider(独立 io_runtime + 对应具体 client,堆分配)。
/// openai_protocol 走默认 chat/completions(需要 Responses 的调用方走带 resolver 的全参入口)。
pub fn makeProvider(
    a: std.mem.Allocator,
    kind: types.ProviderKind,
    api_key: []const u8,
    model: []const u8,
    base_url: ?[]const u8,
) !OwnedProvider {
    return makeProviderWithDialectResolver(a, kind, api_key, model, base_url, .chat_completions, .builtin());
}

/// Optional per-route knobs. Defaulted so existing call sites keep their exact
/// behaviour; a call site that owns a resolved offer passes its auth scheme so
/// child agents authenticate the same way the parent does.
pub const Options = struct {
    auth_scheme: ?auth_header_mod.AuthScheme = null,
    /// The vendor dialect the route declares, for the model the provider is
    /// built for; empty infers it from the model name. Travels with
    /// `auth_scheme`: both are properties of the route.
    dialect: dialect_mod.DialectDeclaration = .{},
    limits: ?limits_mod.ModelLimitsSource = null,
    /// 收头阶段流空闲上限(毫秒;见 client.zig DEFAULT_STREAM_IDLE_TIMEOUT_MS)。null = 各 client 自己
    /// 从 env/默认取;测试用小值让"对端沉默"在秒级可复现。
    stream_idle_timeout_ms: ?u64 = null,
    /// 正文阶段流空闲上限的平覆盖(毫秒;见 client.zig bodyIdleLimitMs)。null = 各 client 自己
    /// 从 env 取,未设则按 max_tokens 自动;测试用小值让正文阶段 stall 秒级可复现。
    stream_body_idle_timeout_ms: ?u64 = null,
    /// Host declarations about models' image input (issue #273), already
    /// validated and borrowed; each client keeps its own copy. They outrank
    /// the catalog and the family table.
    capability_declarations: image_capability.Declarations = .{},
    token_renewal: client_mod.TokenRenewal = .{},
    web_search: ?types.WebSearchRoute = null,
};

/// Runtime-scoped provider construction. The resolver is a borrowed immutable
/// view owned by the Runtime Snapshot and therefore remains stable for the
/// complete Provider/Session lifetime.
/// openai_protocol 仅 OpenAI arm 消费(anthropic/gemini 忽略):子 provider 继承父的
/// wire 协议选择(chat/completions 或 Responses),协议绝不从 base_url/model 推断。
pub fn makeProviderWithDialectResolver(
    a: std.mem.Allocator,
    kind: types.ProviderKind,
    api_key: []const u8,
    model: []const u8,
    base_url: ?[]const u8,
    openai_protocol: types.OpenAIProtocol,
    dialect_resolver: dialect_mod.Resolver,
) !OwnedProvider {
    return makeProviderWithOptions(a, kind, .{ .fixed = api_key }, model, base_url, openai_protocol, dialect_resolver, .{});
}

pub fn makeProviderOwningRoute(
    a: std.mem.Allocator,
    kind: types.ProviderKind,
    secret: []const u8,
    model: []const u8,
    base_url: ?[]const u8,
    openai_protocol: types.OpenAIProtocol,
    dialect_resolver: dialect_mod.Resolver,
    options: Options,
) !OwnedProvider {
    return makeProviderOwningRouteFor(a, kind, .{ .fixed = secret }, model, base_url, openai_protocol, dialect_resolver, options);
}

pub fn makeProviderOwningRouteFor(
    a: std.mem.Allocator,
    kind: types.ProviderKind,
    credential: credential_mod.Credential,
    model: []const u8,
    base_url: ?[]const u8,
    openai_protocol: types.OpenAIProtocol,
    dialect_resolver: dialect_mod.Resolver,
    options: Options,
) !OwnedProvider {
    const secret: []const u8 = switch (credential) {
        .fixed => |bytes| bytes,
        .replaceable => "",
    };
    const route = try OwnedRoute.copy(a, secret, model, base_url, options.auth_scheme, options.web_search);
    errdefer route.deinit(a);
    const routed: credential_mod.Credential = switch (credential) {
        .fixed => .{ .fixed = route.secret },
        .replaceable => |cell| .{ .replaceable = cell },
    };
    var routed_options = options;
    routed_options.auth_scheme = route.auth_scheme;
    routed_options.web_search = route.webSearch();
    var owned = try makeProviderWithOptions(a, kind, routed, route.model, route.base_url, openai_protocol, dialect_resolver, routed_options);
    owned.route = route;
    return owned;
}

/// `credential` is borrowed: fixed bytes or a replaceable cell must outlive
/// the returned provider.
pub fn makeProviderWithOptions(
    a: std.mem.Allocator,
    kind: types.ProviderKind,
    credential: credential_mod.Credential,
    model: []const u8,
    base_url: ?[]const u8,
    openai_protocol: types.OpenAIProtocol,
    dialect_resolver: dialect_mod.Resolver,
    options: Options,
) !OwnedProvider {
    @import("metacodes-base").util.log.info("mp", "makeProvider kind={s} base_url={s}", .{ @tagName(kind), base_url orelse "<null>" });
    const io_rt = try a.create(std.Io.Threaded);
    errdefer a.destroy(io_rt);
    @import("metacodes-base").util.log.info("mp", "io_rt created, calling Threaded.init", .{});
    io_rt.* = providerIo(a, .{});
    errdefer io_rt.deinit();
    @import("metacodes-base").util.log.info("mp", "Threaded.init done, creating client", .{});

    const web_search: ?*client_mod.Client = if (servedWebSearch(kind, model, options.web_search)) |route|
        try makeWebSearchClient(a, io_rt.io(), credential, route, dialect_resolver, options)
    else
        null;
    errdefer if (web_search) |c| {
        c.deinit();
        a.destroy(c);
    };

    const owned: OwnedClient = switch (kind) {
        .anthropic => blk: {
            const c = try a.create(client_mod.Client);
            errdefer {
                c.deinit();
                a.destroy(c);
            }
            c.* = client_mod.Client.initWithBaseUrl(a, io_rt.io(), "", model, base_url);
            c.credential = credential;
            c.dialect_resolver = dialect_resolver;
            c.declared_dialect = options.dialect;
            c.auth_scheme = options.auth_scheme;
            installTokenRenewal(c, options.token_renewal);
            if (options.stream_idle_timeout_ms) |idle| c.stream_idle_timeout_ms = idle;
            if (options.stream_body_idle_timeout_ms) |idle| c.stream_body_idle_timeout_ms = idle;
            if (options.limits) |limits| {
                if (limits.catalog) |catalog| c.catalog = try catalog.clone(a);
                c.model_context = limits.model_context;
                c.max_tokens_override = limits.max_tokens_override;
            }
            c.host_capabilities = try options.capability_declarations.clone(a);
            break :blk .{ .anthropic = c };
        },
        .openai => blk: {
            const c = try a.create(openai_mod.OpenAIClient);
            errdefer a.destroy(c);
            c.* = openai_mod.OpenAIClient.init(a, io_rt.io(), "", model, base_url);
            c.credential = credential;
            errdefer c.deinit();
            c.protocol = openai_protocol;
            c.dialect_resolver = dialect_resolver;
            c.declared_dialect = options.dialect;
            c.auth_scheme = options.auth_scheme;
            installTokenRenewal(c, options.token_renewal);
            if (options.stream_idle_timeout_ms) |idle| c.stream_idle_timeout_ms = idle;
            if (options.stream_body_idle_timeout_ms) |idle| c.stream_body_idle_timeout_ms = idle;
            if (options.limits) |limits| {
                if (limits.catalog) |catalog| c.catalog = try catalog.clone(a);
                c.model_context = limits.model_context;
                c.max_tokens_override = limits.max_tokens_override;
            }
            c.host_capabilities = try options.capability_declarations.clone(a);
            c.web_search = options.web_search;
            break :blk .{ .openai = c };
        },
        .gemini => blk: {
            const c = try a.create(gemini_mod.GeminiClient);
            errdefer a.destroy(c);
            c.* = gemini_mod.GeminiClient.init(a, io_rt.io(), "", model, base_url);
            c.credential = credential;
            errdefer c.deinit();
            c.dialect_resolver = dialect_resolver;
            c.declared_dialect = options.dialect;
            if (options.stream_idle_timeout_ms) |idle| c.stream_idle_timeout_ms = idle;
            if (options.stream_body_idle_timeout_ms) |idle| c.stream_body_idle_timeout_ms = idle;
            if (options.limits) |limits| {
                if (limits.catalog) |catalog| c.catalog = try catalog.clone(a);
                c.model_context = limits.model_context;
                c.max_tokens_override = limits.max_tokens_override;
            }
            c.host_capabilities = try options.capability_declarations.clone(a);
            c.web_search = options.web_search;
            break :blk .{ .gemini = c };
        },
        .bedrock => blk: {
            const c = try a.create(bedrock_mod.BedrockClient);
            errdefer a.destroy(c);
            c.* = bedrock_mod.BedrockClient.init(a, io_rt.io(), "", model, base_url);
            c.credential = credential;
            errdefer c.deinit();
            c.dialect_resolver = dialect_resolver;
            c.declared_dialect = options.dialect;
            c.auth_scheme = options.auth_scheme;
            if (options.stream_idle_timeout_ms) |idle| c.stream_idle_timeout_ms = idle;
            if (options.stream_body_idle_timeout_ms) |idle| c.stream_body_idle_timeout_ms = idle;
            if (options.limits) |limits| {
                if (limits.catalog) |catalog| c.catalog = try catalog.clone(a);
                c.model_context = limits.model_context;
                c.max_tokens_override = limits.max_tokens_override;
            }
            c.host_capabilities = try options.capability_declarations.clone(a);
            c.web_search = options.web_search;
            break :blk .{ .bedrock = c };
        },
    };
    return .{ .io = io_rt, .allocator = a, .client = owned, .web_search = web_search };
}

pub fn routeEndpoint(kind: types.ProviderKind, openai_protocol: types.OpenAIProtocol, base_url: ?[]const u8) []const u8 {
    if (base_url) |url| if (url.len > 0) return url;
    return switch (kind) {
        .anthropic => client_mod.ANTHROPIC_API_URL,
        .openai => switch (openai_protocol) {
            .chat_completions => openai_mod.DEFAULT_OPENAI_URL,
            .responses => openai_mod.DEFAULT_OPENAI_RESPONSES_URL,
        },
        .gemini => gemini_mod.DEFAULT_GEMINI_BASE,
        .bedrock => bedrock_mod.DEFAULT_BEDROCK_BASE,
    };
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

    pub fn message(self: ProtocolMismatch, comptime selectors: []const u8) []const u8 {
        return switch (self.endpoint) {
            inline else => |endpoint| switch (self.selected) {
                inline else => |chosen| comptime std.fmt.comptimePrint(
                    "base_url ends in the {s} endpoint path, but " ++ selectors ++ " select {s}",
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

fn servedWebSearch(kind: types.ProviderKind, model: []const u8, route: ?types.WebSearchRoute) ?types.WebSearchRoute {
    const search = route orelse return null;
    return switch (search.source) {
        .backend => search,
        .same_offer => if (kind == .openai and std.mem.eql(u8, search.model, model)) search else null,
    };
}

fn makeWebSearchClient(
    a: std.mem.Allocator,
    io: std.Io,
    route_credential: credential_mod.Credential,
    route: types.WebSearchRoute,
    dialect_resolver: dialect_mod.Resolver,
    options: Options,
) !*client_mod.Client {
    const c = try a.create(client_mod.Client);
    errdefer a.destroy(c);
    c.* = client_mod.Client.initWithBaseUrl(a, io, "", route.model, route.url);
    c.dialect_resolver = dialect_resolver;
    switch (route.source) {
        .same_offer => {
            c.credential = route_credential;
            c.declared_dialect = options.dialect;
            c.auth_scheme = options.auth_scheme;
            installTokenRenewal(c, options.token_renewal);
        },
        .backend => |backend| if (backend.api_key) |key| {
            c.credential = .{ .fixed = key };
            c.auth_scheme = backend.auth_scheme;
        } else {
            c.credential = route_credential;
            c.auth_scheme = backend.auth_scheme orelse options.auth_scheme;
            installTokenRenewal(c, options.token_renewal);
        },
    }
    if (options.stream_idle_timeout_ms) |idle| c.stream_idle_timeout_ms = idle;
    if (options.stream_body_idle_timeout_ms) |idle| c.stream_body_idle_timeout_ms = idle;
    return c;
}

fn installTokenRenewal(client: anytype, renewal: client_mod.TokenRenewal) void {
    client.token_refresh.setRenewal(renewal.before_send);
    if (renewal.after_token_expired) |refresh| client.setRefreshCallback(refresh.ctx, refresh.run);
}

test "makeProvider:三 kind 各造对应 client + provider() 出中立 vtable" {
    const a = std.testing.allocator;
    inline for (.{ types.ProviderKind.anthropic, .openai, .gemini, .bedrock }) |k| {
        var op = try makeProvider(a, k, "test-key", "some-model", null);
        defer op.deinit();
        try std.testing.expectEqual(k, op.kind());
        // provider() 不 crash + model 透传(经具体 client)。
        const p = op.provider();
        try std.testing.expectEqualStrings("some-model", p.model());
        // anthropicClient 仅 anthropic 非空。
        if (k == .anthropic) {
            try std.testing.expect(op.anthropicClient() != null);
        } else {
            try std.testing.expect(op.anthropicClient() == null);
        }
    }
}

test "provider factory limits inherit and defaults remain provider specific" {
    const a = std.testing.allocator;
    var catalog = @import("catalog.zig").Catalog.init(a);
    defer catalog.deinit();
    try catalog.loadFromModelsListJson("{\"data\":[{\"id\":\"GLM-5.2\",\"max_tokens\":64000,\"max_input_tokens\":1048576}]} ");
    var context = @import("model_context.zig").ModelContext.init(a);
    defer context.deinit();
    context.parse("[models]\n\"gpt-5\" = 400000\n");

    const limits = limits_mod.ModelLimitsSource{ .catalog = &catalog, .model_context = &context };
    var anthropic = try makeProviderWithOptions(a, .anthropic, .{ .fixed = "test-key" }, "GLM-5.2", null, .chat_completions, .builtin(), .{ .limits = limits });
    defer anthropic.deinit();
    try std.testing.expectEqual(@as(u32, 64000), anthropic.provider().maxTokensFor("glm-5.2"));
    try std.testing.expectEqual(@as(u32, 1048576), anthropic.provider().maxInputTokensFor("GLM-5.2"));

    var openai = try makeProviderWithOptions(a, .openai, .{ .fixed = "test-key" }, "gpt-5", null, .chat_completions, .builtin(), .{ .limits = limits });
    defer openai.deinit();
    try std.testing.expectEqual(@as(u32, 400000), openai.provider().maxInputTokensFor("GPT-5-mini"));
    try std.testing.expectEqual(@as(u32, 4096), openai.provider().maxTokensFor("gpt-5"));

    var overridden = try makeProviderWithOptions(a, .anthropic, .{ .fixed = "test-key" }, "GLM-5.2", null, .chat_completions, .builtin(), .{ .limits = .{ .catalog = &catalog, .max_tokens_override = 1234 } });
    defer overridden.deinit();
    try std.testing.expectEqual(@as(u32, 1234), overridden.provider().maxTokensFor("GLM-5.2"));

    var anthropic_default = try makeProvider(a, .anthropic, "test-key", "unknown", null);
    defer anthropic_default.deinit();
    try std.testing.expectEqual(@as(u32, 200000), anthropic_default.provider().maxInputTokensFor("unknown"));
    try std.testing.expectEqual(@as(u32, 32000), anthropic_default.provider().maxTokensFor("unknown"));
    var openai_default = try makeProvider(a, .openai, "test-key", "unknown", null);
    defer openai_default.deinit();
    try std.testing.expectEqual(@as(u32, 128000), openai_default.provider().maxInputTokensFor("unknown"));
    try std.testing.expectEqual(@as(u32, 4096), openai_default.provider().maxTokensFor("unknown"));
}

test "Host token limits outrank models.toml (and the catalog on the Messages route), the run policy's max_tokens outranks them only on routes that send it, and an undeclared model keeps each route's default" {
    const a = std.testing.allocator;
    var catalog = @import("catalog.zig").Catalog.init(a);
    defer catalog.deinit();
    try catalog.loadFromModelsListJson("{\"data\":[{\"id\":\"shared\",\"max_tokens\":64000,\"max_input_tokens\":1048576}]} ");
    var context = @import("model_context.zig").ModelContext.init(a);
    defer context.deinit();
    context.parse("[models]\n\"shared\" = 400000\n\"listed\" = 400000\n");
    var declarations = try image_capability.Declarations.init(a, &.{
        .{ .model = "SHARED", .max_input_tokens = 300_000, .max_tokens = 52_000 },
        .{ .model = "vision", .image_input = true },
    });
    defer declarations.deinit();

    inline for (.{ types.ProviderKind.anthropic, .openai, .gemini, .bedrock }) |kind| {
        var owned = try makeProviderWithOptions(a, kind, .{ .fixed = "test-key" }, "shared", null, .chat_completions, .builtin(), .{
            .limits = .{ .catalog = &catalog, .model_context = &context },
            .capability_declarations = declarations,
        });
        defer owned.deinit();
        const provider = owned.provider();
        try std.testing.expectEqual(@as(u32, 300_000), provider.maxInputTokensFor("shared"));
        try std.testing.expectEqual(@as(u32, 52_000), provider.maxTokensFor("Shared"));
        try std.testing.expectEqual(@as(u32, 400_000), provider.maxInputTokensFor("listed"));
        try std.testing.expect(provider.maxInputTokensFor("vision") != 300_000);
        try std.testing.expect(provider.host_capabilities != null);
    }

    inline for (.{ types.ProviderKind.anthropic, .bedrock }) |kind| {
        var owned = try makeProviderWithOptions(a, kind, .{ .fixed = "test-key" }, "shared", null, .chat_completions, .builtin(), .{
            .limits = .{ .catalog = &catalog, .model_context = &context, .max_tokens_override = 1234 },
            .capability_declarations = declarations,
        });
        defer owned.deinit();
        try std.testing.expectEqual(@as(u32, 1234), owned.provider().maxTokensFor("shared"));
        try std.testing.expectEqual(@as(u32, 300_000), owned.provider().maxInputTokensFor("shared"));
    }

    inline for (.{ types.ProviderKind.openai, .gemini }) |kind| {
        var owned = try makeProviderWithOptions(a, kind, .{ .fixed = "test-key" }, "shared", null, .chat_completions, .builtin(), .{
            .limits = .{ .catalog = &catalog, .model_context = &context, .max_tokens_override = 1234 },
            .capability_declarations = declarations,
        });
        defer owned.deinit();
        try std.testing.expectEqual(@as(u32, 52_000), owned.provider().maxTokensFor("shared"));
    }

    const Default = struct { kind: types.ProviderKind, window: u32, output: u32 };
    inline for (.{
        Default{ .kind = .anthropic, .window = 200_000, .output = 32_000 },
        Default{ .kind = .openai, .window = 128_000, .output = 4096 },
        Default{ .kind = .gemini, .window = 1_048_576, .output = 8192 },
    }) |expected| {
        var owned = try makeProviderWithOptions(a, expected.kind, .{ .fixed = "test-key" }, "unlisted", null, .chat_completions, .builtin(), .{
            .capability_declarations = declarations,
        });
        defer owned.deinit();
        try std.testing.expectEqual(expected.window, owned.provider().maxInputTokensFor("unlisted"));
        try std.testing.expectEqual(expected.output, owned.provider().maxTokensFor("unlisted"));
    }
}

test "a provider owning its route keeps its credential, model and endpoint after the caller's copies are erased" {
    const a = std.testing.allocator;
    inline for (.{ types.ProviderKind.anthropic, .openai }) |kind| {
        const secret = try a.dupe(u8, "sk-child-route");
        const model = try a.dupe(u8, "child-model");
        const url = try a.dupe(u8, "http://127.0.0.1:9/v1/route");
        var owned = try makeProviderOwningRoute(a, kind, secret, model, url, .chat_completions, .builtin(), .{});
        defer owned.deinit();
        for ([_][]u8{ secret, model, url }) |bytes| {
            @memset(bytes, 'x');
            a.free(bytes);
        }

        const credential, const base_url = switch (owned.client) {
            .anthropic => |c| .{ c.credential, c.base_url },
            .openai => |c| .{ c.credential, c.base_url.? },
            else => unreachable,
        };
        const header = try credential.header(a, null);
        defer a.free(header.value);
        try std.testing.expectEqualStrings("Bearer sk-child-route", header.value);
        try std.testing.expectEqualStrings("http://127.0.0.1:9/v1/route", base_url);
        try std.testing.expectEqualStrings("child-model", owned.provider().model());
    }
}

const FakeRenewal = struct {
    fn renew(_: *anyopaque, _: std.mem.Allocator, _: []const u8) anyerror!?[]u8 {
        return null;
    }

    fn refresh(_: *anyopaque, _: std.mem.Allocator, _: []const u8) anyerror![]u8 {
        return error.NoTokens;
    }
};

test "the token renewal a provider is built with reaches its Messages and Chat Completions clients" {
    const a = std.testing.allocator;
    var marker: u8 = 0;
    const renewal = client_mod.TokenRenewal{
        .before_send = .{ .ctx = @ptrCast(&marker), .run = FakeRenewal.renew },
        .after_token_expired = .{ .ctx = @ptrCast(&marker), .run = FakeRenewal.refresh },
    };
    inline for (.{ types.ProviderKind.anthropic, .openai }) |kind| {
        var renewed = try makeProviderOwningRoute(a, kind, "sk-child", "child-model", null, .chat_completions, .builtin(), .{ .token_renewal = renewal });
        defer renewed.deinit();
        var plain = try makeProviderOwningRoute(a, kind, "sk-child", "child-model", null, .chat_completions, .builtin(), .{});
        defer plain.deinit();
        switch (renewed.client) {
            inline .anthropic, .openai => |c| {
                try std.testing.expect(c.token_refresh.pre_send_renewal.?.ctx == @as(*anyopaque, @ptrCast(&marker)));
                try std.testing.expect(c.token_refresh.pre_send_renewal.?.run == &FakeRenewal.renew);
                try std.testing.expect(c.token_refresh.refresh_ctx.? == @as(*anyopaque, @ptrCast(&marker)));
                try std.testing.expect(c.token_refresh.refresh_fn.? == &FakeRenewal.refresh);
            },
            else => unreachable,
        }
        switch (plain.client) {
            inline .anthropic, .openai => |c| {
                try std.testing.expect(c.token_refresh.pre_send_renewal == null);
                try std.testing.expect(c.token_refresh.refresh_fn == null);
            },
            else => unreachable,
        }
    }
}

test "a search backend builds its own Messages client on every provider kind, with its own model, endpoint and credential" {
    const a = std.testing.allocator;
    const backend = types.WebSearchRoute{
        .url = "http://127.0.0.1:9/v1/messages",
        .model = "search-model",
        .source = .{ .backend = .{ .api_key = "sk-search" } },
    };
    inline for (.{ types.ProviderKind.anthropic, .openai, .gemini, .bedrock }) |kind| {
        var owned = try makeProviderWithOptions(a, kind, .{ .fixed = "sk-route" }, "route-model", null, .chat_completions, .builtin(), .{
            .auth_scheme = .{ .api_key_header = "x-route-key" },
            .web_search = backend,
        });
        defer owned.deinit();
        const search = owned.webSearchClient() orelse return error.NoSearchClient;
        try std.testing.expect(search == owned.web_search.?);
        try std.testing.expectEqualStrings("search-model", search.model);
        try std.testing.expectEqualStrings("http://127.0.0.1:9/v1/messages", search.base_url);
        try std.testing.expect(search.auth_scheme == null);
        const header = try search.credential.header(a, search.auth_scheme);
        defer a.free(header.value);
        try std.testing.expectEqualStrings("Bearer sk-search", header.value);
        try std.testing.expect(owned.provider().supportsForModel(.web_search, "route-model"));
        try std.testing.expect(owned.provider().supportsForModel(.web_search, "another-model"));
    }
}

test "a search backend without a credential of its own reuses the route's credential and, unless it names one, the route's scheme" {
    const a = std.testing.allocator;
    var inherited = try makeProviderWithOptions(a, .openai, .{ .fixed = "sk-route" }, "route-model", null, .chat_completions, .builtin(), .{
        .auth_scheme = .{ .api_key_header = "x-route-key" },
        .web_search = .{ .url = "http://127.0.0.1:9/v1/messages", .model = "route-model", .source = .{ .backend = .{} } },
    });
    defer inherited.deinit();
    const reused = inherited.webSearchClient().?;
    const header = try reused.credential.header(a, reused.auth_scheme);
    defer a.free(header.value);
    try std.testing.expectEqualStrings("x-route-key", header.name);
    try std.testing.expectEqualStrings("sk-route", header.value);

    var named = try makeProviderWithOptions(a, .openai, .{ .fixed = "sk-route" }, "route-model", null, .chat_completions, .builtin(), .{
        .auth_scheme = .{ .api_key_header = "x-route-key" },
        .web_search = .{ .url = "http://127.0.0.1:9/v1/messages", .model = "route-model", .source = .{ .backend = .{ .auth_scheme = .bearer } } },
    });
    defer named.deinit();
    const bearer = try named.webSearchClient().?.credential.header(a, named.webSearchClient().?.auth_scheme);
    defer a.free(bearer.value);
    try std.testing.expectEqualStrings("Bearer sk-route", bearer.value);
}

test "a same-offer search route still serves only an OpenAI route whose model it names" {
    const a = std.testing.allocator;
    const same_offer = types.WebSearchRoute{ .url = "http://127.0.0.1:9/v1/messages", .model = "route-model" };
    inline for (.{ types.ProviderKind.gemini, .bedrock }) |kind| {
        var owned = try makeProviderWithOptions(a, kind, .{ .fixed = "sk-route" }, "route-model", null, .chat_completions, .builtin(), .{ .web_search = same_offer });
        defer owned.deinit();
        try std.testing.expect(owned.webSearchClient() == null);
        try std.testing.expect(!owned.provider().supportsForModel(.web_search, "route-model"));
    }
    var other = try makeProviderWithOptions(a, .openai, .{ .fixed = "sk-route" }, "other-model", null, .chat_completions, .builtin(), .{ .web_search = same_offer });
    defer other.deinit();
    try std.testing.expect(other.webSearchClient() == null);
    var anthropic = try makeProviderWithOptions(a, .anthropic, .{ .fixed = "sk-route" }, "route-model", null, .chat_completions, .builtin(), .{ .web_search = same_offer });
    defer anthropic.deinit();
    try std.testing.expect(anthropic.webSearchClient().? == anthropic.anthropicClient().?);
}

test "a provider owning its route keeps its own copy of the search backend's key" {
    const a = std.testing.allocator;
    const key = try a.dupe(u8, "sk-search-owned");
    const url = try a.dupe(u8, "http://127.0.0.1:9/v1/messages");
    var owned = try makeProviderOwningRoute(a, .openai, "sk-route", "route-model", null, .chat_completions, .builtin(), .{
        .web_search = .{ .url = url, .model = "search-model", .source = .{ .backend = .{ .api_key = key } } },
    });
    defer owned.deinit();
    @memset(key, 'x');
    a.free(key);
    @memset(url, 'x');
    a.free(url);
    const search = owned.webSearchClient().?;
    const header = try search.credential.header(a, search.auth_scheme);
    defer a.free(header.value);
    try std.testing.expectEqualStrings("Bearer sk-search-owned", header.value);
    try std.testing.expectEqualStrings("http://127.0.0.1:9/v1/messages", search.base_url);
}

test "a provider owning its route keeps its own copies of main and search backend auth schemes" {
    const a = std.testing.allocator;
    inline for (.{ types.ProviderKind.anthropic, types.ProviderKind.openai, types.ProviderKind.bedrock }) |kind| {
        const header_name = try a.dupe(u8, "x-route-key");
        const search_name = try a.dupe(u8, "x-search-key");
        const search_prefix = try a.dupe(u8, "Token ");
        var owned = try makeProviderOwningRoute(a, kind, "sk-route", "route-model", null, .chat_completions, .builtin(), .{
            .auth_scheme = .{ .api_key_header = header_name },
            .web_search = .{
                .url = "http://127.0.0.1:9/v1/messages",
                .model = "search-model",
                .source = .{ .backend = .{
                    .api_key = "sk-search",
                    .auth_scheme = .{ .custom_header = .{ .name = search_name, .value_prefix = search_prefix } },
                } },
            },
        });
        defer owned.deinit();
        for ([_][]u8{ header_name, search_name, search_prefix }) |bytes| {
            @memset(bytes, 'x');
            a.free(bytes);
        }

        const credential, const scheme = switch (owned.client) {
            .anthropic => |c| .{ c.credential, c.auth_scheme },
            .openai => |c| .{ c.credential, c.auth_scheme },
            .bedrock => |c| .{ c.credential, c.auth_scheme },
            else => unreachable,
        };
        const main_header = try credential.header(a, scheme);
        defer a.free(main_header.value);
        try std.testing.expectEqualStrings("x-route-key", main_header.name);
        try std.testing.expectEqualStrings("sk-route", main_header.value);

        const search = owned.webSearchClient().?;
        const search_header = try search.credential.header(a, search.auth_scheme);
        defer a.free(search_header.value);
        try std.testing.expectEqualStrings("x-search-key", search_header.name);
        try std.testing.expectEqualStrings("Token sk-search", search_header.value);
    }

    const custom_name = try a.dupe(u8, "x-custom-route");
    const custom_prefix = try a.dupe(u8, "Key ");
    const search_api_header = try a.dupe(u8, "x-search-api");
    var inherited = try makeProviderOwningRoute(a, .openai, "sk-route", "route-model", null, .chat_completions, .builtin(), .{
        .auth_scheme = .{ .custom_header = .{ .name = custom_name, .value_prefix = custom_prefix } },
        .web_search = .{
            .url = "http://127.0.0.1:9/v1/messages",
            .model = "search-model",
            .source = .{ .backend = .{ .auth_scheme = .{ .api_key_header = search_api_header } } },
        },
    });
    defer inherited.deinit();
    for ([_][]u8{ custom_name, custom_prefix, search_api_header }) |bytes| {
        @memset(bytes, 'x');
        a.free(bytes);
    }
    const inherited_main = try inherited.client.openai.credential.header(a, inherited.client.openai.auth_scheme);
    defer a.free(inherited_main.value);
    try std.testing.expectEqualStrings("x-custom-route", inherited_main.name);
    try std.testing.expectEqualStrings("Key sk-route", inherited_main.value);
    const inherited_search = try inherited.webSearchClient().?.credential.header(a, inherited.webSearchClient().?.auth_scheme);
    defer a.free(inherited_search.value);
    try std.testing.expectEqualStrings("x-search-api", inherited_search.name);
    try std.testing.expectEqualStrings("sk-route", inherited_search.value);

    const adapter_name = try a.dupe(u8, "sigv4");
    const search_adapter = try a.dupe(u8, "search-sig");
    var signed = try makeProviderOwningRoute(a, .bedrock, "sk-route", "route-model", null, .chat_completions, .builtin(), .{
        .auth_scheme = .{ .signed_adapter = adapter_name },
        .web_search = .{
            .url = "http://127.0.0.1:9/v1/messages",
            .model = "search-model",
            .source = .{ .backend = .{ .auth_scheme = .{ .signed_adapter = search_adapter } } },
        },
    });
    defer signed.deinit();
    @memset(adapter_name, 'x');
    a.free(adapter_name);
    @memset(search_adapter, 'x');
    a.free(search_adapter);
    try std.testing.expectEqualStrings("sigv4", signed.client.bedrock.auth_scheme.?.signed_adapter);
    try std.testing.expectEqualStrings("search-sig", signed.webSearchClient().?.auth_scheme.?.signed_adapter);
}

test "a search backend's origin is compared with the route's base URL, or with its protocol's default endpoint" {
    try std.testing.expectEqualStrings("http://127.0.0.1:9/v1", routeEndpoint(.openai, .responses, "http://127.0.0.1:9/v1"));
    try std.testing.expectEqualStrings(openai_mod.DEFAULT_OPENAI_RESPONSES_URL, routeEndpoint(.openai, .responses, null));
    try std.testing.expectEqualStrings(openai_mod.DEFAULT_OPENAI_URL, routeEndpoint(.openai, .chat_completions, ""));
    try std.testing.expectEqualStrings(client_mod.ANTHROPIC_API_URL, routeEndpoint(.anthropic, .chat_completions, null));
    try std.testing.expectEqualStrings(gemini_mod.DEFAULT_GEMINI_BASE, routeEndpoint(.gemini, .chat_completions, null));
    try std.testing.expectEqualStrings(bedrock_mod.DEFAULT_BEDROCK_BASE, routeEndpoint(.bedrock, .chat_completions, null));
}

test "base_url protocol: a base_url names a protocol only by the end of its path, without query, fragment or trailing slashes" {
    const Endpoint = EndpointProtocol;
    for ([_]struct { url: []const u8, want: ?Endpoint }{
        .{ .url = "", .want = null },
        .{ .url = "http://messages", .want = null },
        .{ .url = "https://api.example.com", .want = null },
        .{ .url = "https://api.example.com/v1", .want = null },
        .{ .url = "https://api.example.com/v1?next=/chat/completions", .want = null },
        .{ .url = "https://api.example.com/v1#/responses", .want = null },
        .{ .url = "https://api.example.com/v1/chat/completions-preview", .want = null },
        .{ .url = "https://api.example.com/v1/chat/completions//?api-version=1#top", .want = .openai_chat_completions },
        .{ .url = "https://api.example.com/v1/RESPONSES", .want = .openai_responses },
        .{ .url = "/v1/messages", .want = .anthropic_messages },
        .{ .url = "https://g.example/v1beta/models/m:streamGenerateContent?alt=sse", .want = .gemini_generate_content },
        .{ .url = "https://g.example/v1beta/models/m:generateContent", .want = .gemini_generate_content },
        .{ .url = "https://b.example/model/m/converse-stream", .want = .bedrock_converse },
        .{ .url = "https://b.example/model/m/converse", .want = .bedrock_converse },
    }) |case| try std.testing.expectEqual(case.want, Endpoint.ofEndpoint(case.url));

    try std.testing.expect(protocolMismatch(.openai, .responses, "https://api.example.com/v1/responses") == null);
    try std.testing.expect(protocolMismatch(.openai, .chat_completions, "https://api.example.com/v1") == null);
    try std.testing.expect(protocolMismatch(.bedrock, .chat_completions, "https://b.example") == null);
    const mismatch = protocolMismatch(.openai, .responses, "https://api.example.com/v1/chat/completions").?;
    try std.testing.expectEqualStrings(
        "base_url ends in the OpenAI Chat Completions endpoint path, but provider_kind and openai_protocol select OpenAI Responses",
        mismatch.message("provider_kind and openai_protocol"),
    );
}

const silent_port: u16 = 9;

const SilentFirstLookup = struct {
    const platform = @import("platform");
    const HostName = std.Io.net.HostName;

    var live_port: std.atomic.Value(u16) = .init(0);

    fn install(live: u16) void {
        live_port.store(live, .release);
        platform.name_lookup.replaceSystemLookupForTest(resolve);
    }

    fn remove() void {
        platform.name_lookup.replaceSystemLookupForTest(null);
    }

    fn resolve(_: HostName, io: std.Io, answers: *platform.name_lookup.Answers, _: HostName.LookupOptions) HostName.LookupError!void {
        defer answers.close(io);
        answers.putOne(io, .{ .address = loopbackAt(silent_port) }) catch return;
        const live = live_port.load(.acquire);
        if (live != 0) answers.putOne(io, .{ .address = loopbackAt(live) }) catch return;
    }

    fn loopbackAt(port: u16) std.Io.net.IpAddress {
        return .{ .ip4 = .{ .bytes = .{ 127, 0, 0, 1 }, .port = port } };
    }
};

const SilentConnect = struct {
    const give_up_ms = 30_000;

    var base_vtable: *const std.Io.VTable = undefined;
    var table: std.Io.VTable = undefined;

    fn wrap(base: std.Io) std.Io {
        base_vtable = base.vtable;
        table = base.vtable.*;
        table.netConnectIp = connect;
        return .{ .userdata = base.userdata, .vtable = &table };
    }

    fn connect(
        userdata: ?*anyopaque,
        address: *const std.Io.net.IpAddress,
        options: std.Io.net.IpAddress.ConnectOptions,
    ) std.Io.net.IpAddress.ConnectError!std.Io.net.Socket {
        if (address.getPort() != silent_port) return base_vtable.netConnectIp(userdata, address, options);
        const base: std.Io = .{ .userdata = userdata, .vtable = base_vtable };
        try base.sleep(.fromMilliseconds(give_up_ms), .awake);
        return error.Timeout;
    }
};

const SilentFirstRequest = struct {
    const platform = @import("platform");
    const http_connection = @import("http_connection.zig");
    const AbortSignal = @import("metacodes-base").util.abort.AbortSignal;
    const util_time = @import("metacodes-base").util.time;

    io: std.Io,
    port: u16,
    abort: AbortSignal = AbortSignal.init(),
    elapsed_ms: i64 = -1,
    failure: ?anyerror = null,

    fn run(self: *SilentFirstRequest) void {
        self.elapsed_ms = self.open() catch |err| {
            self.failure = err;
            return;
        };
    }

    fn open(self: *SilentFirstRequest) !i64 {
        var client: std.http.Client = .{ .allocator = std.testing.allocator, .io = self.io };
        defer client.deinit();
        var url_buffer: [64]u8 = undefined;
        const uri = try std.Uri.parse(try std.fmt.bufPrint(&url_buffer, "http://silent-first.localhost:{d}/v1/messages", .{self.port}));
        const started = util_time.nowMs();
        var request = try http_connection.openRequest(&client, .GET, uri, .{}, &self.abort);
        const elapsed = util_time.nowMs() - started;
        request.deinit();
        return elapsed;
    }

    fn failureName(self: *const SilentFirstRequest) []const u8 {
        return if (self.failure) |failure| @errorName(failure) else "none";
    }

    fn awaitLookupsSettled(io: std.Io) !void {
        var waited_ms: u32 = 0;
        while (platform.name_lookup.inFlight() != 0) : (waited_ms += 5) {
            if (waited_ms >= 10_000) return error.TestUnexpectedResult;
            try io.sleep(.fromMilliseconds(5), .awake);
        }
    }
};

fn providerTestIo(threaded: *std.Io.Threaded) std.Io {
    return SilentConnect.wrap(@import("platform").name_lookup.cancelable(threaded.io()));
}

test "a provider Io whose default async limit is 1 or 3 starts a request within 10 s when the first resolved address never answers" {
    const platform = @import("platform");
    const live = try platform.net.listenLoopback(0, 128);
    defer platform.net.closeSocket(live.sock);
    SilentFirstLookup.install(live.port);
    defer SilentFirstLookup.remove();

    for ([_]usize{ 1, 3 }) |default_limit| {
        var io_rt = providerIo(std.testing.allocator, .{ .async_limit = .limited(default_limit) });
        defer io_rt.deinit();
        try std.testing.expect(@intFromEnum(io_rt.async_limit) >= async_floor);
        var request = SilentFirstRequest{ .io = providerTestIo(&io_rt), .port = live.port };
        request.run();
        errdefer std.debug.print("default limit {d}: elapsed {d} ms, failure {s}\n", .{ default_limit, request.elapsed_ms, request.failureName() });
        try std.testing.expect(request.failure == null);
        try std.testing.expect(request.elapsed_ms >= 0 and request.elapsed_ms < 10_000);
        try SilentFirstRequest.awaitLookupsSettled(io_rt.io());
    }
}

test "eight requests at once on one provider Io each start within 10 s when the first resolved address never answers" {
    const platform = @import("platform");
    const live = try platform.net.listenLoopback(0, 128);
    defer platform.net.closeSocket(live.sock);
    SilentFirstLookup.install(live.port);
    defer SilentFirstLookup.remove();

    var io_rt = providerIo(std.testing.allocator, .{ .async_limit = .limited(1) });
    defer io_rt.deinit();
    const io = providerTestIo(&io_rt);
    var requests: [8]SilentFirstRequest = undefined;
    var threads: [8]std.Thread = undefined;
    for (&requests, &threads) |*request, *thread| {
        request.* = .{ .io = io, .port = live.port };
        thread.* = try std.Thread.spawn(.{}, SilentFirstRequest.run, .{request});
    }
    for (threads) |thread| thread.join();
    for (&requests, 0..) |*request, index| {
        errdefer std.debug.print("request {d}: elapsed {d} ms, failure {s}\n", .{ index, request.elapsed_ms, request.failureName() });
        try std.testing.expect(request.failure == null);
        try std.testing.expect(request.elapsed_ms >= 0 and request.elapsed_ms < 10_000);
    }
    try SilentFirstRequest.awaitLookupsSettled(io_rt.io());
}

test "aborting a provider request whose only address never answers returns at once" {
    const util_time = @import("metacodes-base").util.time;
    SilentFirstLookup.install(0);
    defer SilentFirstLookup.remove();

    var io_rt = providerIo(std.testing.allocator, .{ .async_limit = .limited(1) });
    defer io_rt.deinit();
    var request = SilentFirstRequest{ .io = providerTestIo(&io_rt), .port = silent_port };
    const thread = try std.Thread.spawn(.{}, SilentFirstRequest.run, .{&request});
    try io_rt.io().sleep(.fromMilliseconds(200), .awake);
    const aborted_at = util_time.nowMs();
    request.abort.abort(.user_interrupt);
    thread.join();
    const returned_ms = util_time.nowMs() - aborted_at;
    errdefer std.debug.print("returned {d} ms after the abort, failure {s}\n", .{ returned_ms, request.failureName() });
    try std.testing.expectEqual(@as(?anyerror, error.Aborted), request.failure);
    try std.testing.expect(returned_ms < 5_000);
    try SilentFirstRequest.awaitLookupsSettled(io_rt.io());
}
