const std = @import("std");
const json_depth = @import("metacodes-base").util.json_depth;
const wire = @import("metask_agentcore_types");
const platform = @import("platform");
const state_root = @import("metacodes-base").util.state_root;
const json_text = @import("metacodes-base").util.json;
const core_auth = @import("metacodes-ai").core.auth;
const stored_sign_in = @import("metacodes-ai").api.stored_sign_in;
const metask_sign_in = @import("metacodes-ai").api.metask_sign_in;
const login_worker = @import("metacodes-ai").api.login_worker;
const provider_login = @import("metacodes-ai").api.provider_login;
const metask_oauth = @import("metacodes-ai").api.metask_oauth;
const metask_listing = @import("metacodes-ai").api.metask_listing;
const oauth_revoke = @import("metacodes-ai").api.oauth_revoke;
const openrouter_login = @import("metacodes-ai").api.openrouter_login;
const sign_out = @import("metacodes-ai").api.sign_out;
const provider_host = @import("metacodes-ai").provider.host;
const provider_oauth = @import("metacodes-ai").provider.oauth;
const provider_profile = @import("metacodes-ai").provider.profile;
const api_key_store = @import("metacodes-ai").provider.api_key_store;
const provider_ids = @import("metacodes-ai").provider.ids;
const config_store = @import("metacodes-ai").provider.config_store;
const types = @import("metacodes-ai").types;
const catalog_mod = @import("metacodes-ai").api.catalog;

const offer_catalog = @import("catalog.zig");

const allocator = std.heap.c_allocator;
const Slug = provider_ids.Slug;
const REVOKE_WAIT_MS = stored_sign_in.REVOKE_WAIT_MS;

comptime {
    const protocol = @import("metask_agentcore_protocol");
    const import_errors = @typeInfo(provider_login.ImportError || provider_login.CapabilityError || error{UnknownProvider}).error_set.?;
    if (import_errors.len != std.meta.fields(protocol.AuthImportErrorKind).len)
        @compileError("auth import error kinds must match the SDK");
    for (import_errors) |kind| {
        if (!@hasField(protocol.AuthImportErrorKind, kind.name))
            @compileError("auth import error kind missing from the SDK: " ++ kind.name);
    }
    for (.{ metask_oauth.RevokeOutcome, oauth_revoke.RevokeOutcome }) |Outcome| {
        for (std.meta.fields(Outcome)) |field| {
            if (!@hasField(protocol.AuthRevocation, field.name))
                @compileError("auth revocation missing from the SDK: " ++ field.name);
        }
    }
    if (std.meta.fields(protocol.AuthReplaced).len != std.meta.fields(metask_oauth.ReplacedOutcome).len)
        @compileError("auth replacement outcomes must match the SDK");
    for (std.meta.fields(metask_oauth.ReplacedOutcome)) |field| {
        if (!@hasField(protocol.AuthReplaced, field.name))
            @compileError("auth replacement outcome missing from the SDK: " ++ field.name);
    }
}

pub const Failure = struct {
    status: u32,
    message: []const u8,
    owned_message: ?[]u8 = null,
    result: ?[]u8 = null,
};

pub const Error = error{Refused};

pub const Method = enum { browser, device_code, api_key, token_response, stored_session };

const BeginRequest = struct {
    provider: []const u8 = "metask",
    method: Method = .browser,
    open_browser: bool = true,
    client_id: ?[]const u8 = null,
    key_page: ?[]const u8 = null,
    port: ?u16 = null,
    paste_prompt: bool = false,
    check: bool = true,
    timeout_ms: ?u64 = null,
    progress: bool = true,
    list_models: bool = true,
};

const CompleteRequest = struct {
    action: enum { complete, store, choose, finish, rollback } = .complete,
    model: ?[]const u8 = null,
    effort: ?[]const u8 = null,
};

const ProviderRequest = struct {
    provider: []const u8 = "metask",
};

const ImportRequest = struct {
    provider: []const u8 = "metask",
    client_id: ?[]const u8 = null,
};

var io_mutex: platform.sync.Mutex = .{};
var io_state: ?std.Io.Threaded = null;

pub fn processIo() std.Io {
    _ = io_mutex.lock();
    defer _ = io_mutex.unlock();
    if (io_state == null) io_state = platform.signal.threadedIo(allocator, .{});
    return io_state.?.io();
}

pub fn refuse(failure: *Failure, code: u32, message: []const u8) Error {
    failure.* = .{ .status = code, .message = message };
    return error.Refused;
}

fn refuseWith(failure: *Failure, code: u32, message: []const u8, host: *provider_host.Host, provider: []const u8, kind: []const u8, cause: ?anyerror) Error {
    failure.* = .{ .status = code, .message = message };
    var out = Writer.init();
    defer out.deinit();
    writeRefusal(&out, host, provider, kind, cause) catch return error.Refused;
    failure.result = out.finish() catch null;
    return error.Refused;
}

fn writeRefusal(out: *Writer, host: *provider_host.Host, provider: []const u8, kind: []const u8, cause: ?anyerror) !void {
    try writeHostNotices(out, host);
    try out.raw("\"provider\":");
    try out.string(provider);
    try out.raw(",\"error\":");
    try out.string(kind);
    try out.raw(",\"cause\":");
    try out.optionalString(if (cause) |err| @errorName(err) else null);
    try out.raw("}");
}

pub fn outOfMemory(failure: *Failure) Error {
    return refuse(failure, wire.STATUS_OUT_OF_MEMORY, "out of memory");
}

pub fn resolvedRoot(failure: *Failure) Error![]const u8 {
    const resolved = state_root.resolve() catch |err| return refuse(failure, wire.STATUS_INVALID_STATE, stateRootRefusal(err));
    return resolved.path;
}

pub fn stateRootRefusal(err: state_root.Error) []const u8 {
    return switch (err) {
        error.StateRootVerbatimUnsupported => @import("host_path.zig").refusal("the state root (METACODES_HOME)"),
        else => "no state root: pass RuntimeSettingsV1.state_dir or set METACODES_HOME",
    };
}

pub fn resolvedSessionsRoot(failure: *Failure) Error![]const u8 {
    const resolved = state_root.resolveSessionsRoot() catch |err| return refuse(failure, wire.STATUS_INVALID_STATE, sessionsRootRefusal(err));
    return resolved.path;
}

pub fn sessionsRootRefusal(err: state_root.Error) []const u8 {
    return switch (err) {
        error.StateRootVerbatimUnsupported => blk: {
            if (platform.paths.metacodesSessionsDirEnv()) |env| {
                if (env.len != 0) break :blk @import("host_path.zig").refusal("the sessions root (METACODES_SESSIONS_DIR)");
            }
            if (platform.paths.metaskHomeEnv()) |metask| {
                if (metask.len != 0) break :blk @import("host_path.zig").refusal("the sessions root (METASK_HOME)");
            }
            break :blk @import("host_path.zig").refusal("the state root (METACODES_HOME)");
        },
        else => "no sessions root: pass RuntimeSettingsV1.sessions_dir, set METACODES_SESSIONS_DIR, set METASK_HOME, pass RuntimeSettingsV1.state_dir, or set METACODES_HOME",
    };
}

pub fn parseRequest(comptime T: type, arena: std.mem.Allocator, bytes: []const u8, failure: *Failure) Error!T {
    if (bytes.len == 0) return .{};
    return json_depth.parseFromSliceLeaky(T, arena, bytes, .{}) catch |err| switch (err) {
        error.OutOfMemory => outOfMemory(failure),
        else => refuse(failure, wire.STATUS_INVALID_ARGUMENT, "request_json is not a valid request object for this call"),
    };
}

pub fn createHost(failure: *Failure, root: []const u8) Error!*provider_host.Host {
    const host = provider_host.Host.create(allocator) catch
        return refuse(failure, wire.STATUS_CORE_ERROR, "the provider registry is unavailable");
    openrouter_login.applyOriginOverride(host);
    var store = config_store.Store.initHome(allocator, root) catch return host;
    defer store.deinit();
    host.adoptDurableState(&store);
    return host;
}

fn findProfile(host: *provider_host.Host, name: []const u8, failure: *Failure) Error!*const provider_profile.ProviderProfile {
    return host.registry.find(name) orelse refuse(failure, wire.STATUS_INVALID_ARGUMENT, "unknown provider");
}

pub const Writer = struct {
    buf: std.Io.Writer.Allocating,

    pub fn init() Writer {
        return .{ .buf = .init(allocator) };
    }

    pub fn deinit(self: *Writer) void {
        self.buf.deinit();
    }

    pub fn raw(self: *Writer, bytes: []const u8) !void {
        try self.buf.writer.writeAll(bytes);
    }

    pub fn string(self: *Writer, value: []const u8) !void {
        try json_text.writeJsonString(&self.buf.writer, value);
    }

    pub fn optionalString(self: *Writer, value: ?[]const u8) !void {
        if (value) |text| try self.string(text) else try self.raw("null");
    }

    pub fn boolean(self: *Writer, value: bool) !void {
        try self.raw(if (value) "true" else "false");
    }

    pub fn number(self: *Writer, value: anytype) !void {
        try self.buf.writer.print("{d}", .{value});
    }

    pub fn optionalNumber(self: *Writer, value: anytype) !void {
        if (value) |n| try self.number(n) else try self.raw("null");
    }

    pub fn finish(self: *Writer) ![]u8 {
        return self.buf.toOwnedSlice();
    }
};

pub fn status(failure: *Failure) Error![]u8 {
    const root = try resolvedRoot(failure);
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const host = try createHost(failure, root);
    defer host.destroy();
    var out = Writer.init();
    defer out.deinit();
    writeStatus(&out, arena, root, host) catch return outOfMemory(failure);
    return out.finish() catch outOfMemory(failure);
}

fn writeStatus(out: *Writer, arena: std.mem.Allocator, root: []const u8, host: *provider_host.Host) !void {
    try writeHostNotices(out, host);
    try out.raw("\"state_root\":");
    try out.string(root);
    try out.raw(",\"metask\":{\"session\":");
    try writeSession(out, arena, root, Slug.lit("metask"), true);
    try out.raw(",\"auth_file\":");
    try writeAuthFile(out, arena, root);
    try out.raw(",\"api_key_env\":");
    try out.boolean(nonEmptyEnv(core_auth.METASK_API_KEY_ENV));
    try out.raw(",\"site\":");
    try out.optionalString(try addressOnly(arena, metask_oauth.siteUrl()));
    try out.raw(",\"gateway_override\":");
    try out.optionalString(if (metask_oauth.gatewayOverride()) |raw| try addressOnly(arena, std.mem.trimEnd(u8, raw, "/")) else null);
    try out.raw("},\"providers\":[");
    for (host.registry.profiles.items, 0..) |*profile, index| {
        if (index > 0) try out.raw(",");
        try writeProvider(out, arena, root, host, profile);
    }
    try out.raw("]}");
}

fn addressOnly(arena: std.mem.Allocator, raw: []const u8) error{OutOfMemory}!?[]const u8 {
    const scheme_end = (std.mem.indexOf(u8, raw, "://") orelse return null) + "://".len;
    var after = raw[scheme_end..];
    const before_path = after[0 .. std.mem.indexOfScalar(u8, after, '/') orelse after.len];
    if (std.mem.lastIndexOfScalar(u8, before_path, '@')) |at| after = after[at + 1 ..];
    const host_end = std.mem.indexOfAny(u8, after, "/?#") orelse after.len;
    const rest = after[host_end..];
    const path = rest[0 .. std.mem.indexOfAny(u8, rest, "?#") orelse rest.len];
    return try std.mem.concat(arena, u8, &.{ raw[0..scheme_end], after[0..host_end], std.mem.trimEnd(u8, path, "/") });
}

fn nonEmptyEnv(name: [*:0]const u8) bool {
    return platform.paths.envIsSet(std.mem.span(name));
}

fn writeSession(out: *Writer, arena: std.mem.Allocator, root: []const u8, id: Slug, with_gateway: bool) !void {
    var session = provider_oauth.Session.initHome(arena, root, id) catch return out.raw("null");
    defer session.deinit();
    const loaded = session.load() catch false;
    const tokens = session.tokens orelse return out.raw("null");
    if (!loaded) return out.raw("null");
    try out.raw("{\"path\":");
    try out.string(session.path);
    if (with_gateway) {
        try out.raw(",\"gateway\":");
        try out.optionalString(tokens.gateway_url);
    }
    try out.raw(",\"expires_at\":");
    try out.buf.writer.print("{d}", .{tokens.expires_at});
    try out.raw("}");
}

fn writeAuthFile(out: *Writer, arena: std.mem.Allocator, root: []const u8) !void {
    const path = core_auth.authFilePath(arena, root) catch return out.raw("null");
    try out.raw("{\"path\":");
    try out.string(path);
    const stored = core_auth.loadFromPath(arena, path) catch |err| {
        if (err == error.NotFound) return out.raw(",\"state\":\"absent\"}");
        try out.raw(",\"state\":\"unreadable\",\"error\":");
        try out.string(@errorName(err));
        return out.raw("}");
    };
    try out.raw(",\"state\":\"stored\",\"model\":");
    try out.optionalString(stored.selected_model);
    try out.raw(",\"effort\":");
    try out.optionalString(if (stored.reasoning_effort) |effort| effort.name() else null);
    try out.raw(",\"api_key\":");
    try out.boolean(stored.api_key != null);
    try out.raw(",\"browser_sign_in\":");
    try out.boolean(stored.oauth != null);
    try out.raw("}");
}

fn writeProvider(out: *Writer, arena: std.mem.Allocator, root: []const u8, host: *provider_host.Host, profile: *const provider_profile.ProviderProfile) !void {
    try out.raw("{\"id\":");
    try out.string(profile.id.slice());
    try out.raw(",\"label\":");
    try out.string(profile.display_name);
    try out.raw(",\"aliases\":[");
    for (profile.aliases, 0..) |alias, index| {
        if (index > 0) try out.raw(",");
        try out.string(alias);
    }
    try out.raw("],\"sign_in\":");
    try writeSession(out, arena, root, profile.id, false);
    try out.raw(",\"key\":");
    try writeStoredKey(out, arena, root, profile);
    try out.raw(",\"oauth\":");
    try out.boolean(if (provider_login.requireOAuthCapable(profile)) |_| true else |_| false);
    try out.raw(",\"oauth_support\":");
    try out.string(@tagName(profile.oauth_support));
    try out.raw(",\"key_grant\":");
    if (profile.key_grant) |grant| {
        try out.raw("{\"origin\":");
        try out.string(openrouter_login.origin(grant));
        try out.raw("}");
    } else try out.raw("null");
    try out.raw(",\"key_setup\":");
    try writeKeySetup(out, profile);
    try out.raw(",\"methods\":[");
    var first = true;
    const configured = host.oauthClientIdFor(profile.id);
    const options: provider_login.Options = .{ .state_root = root };
    if (provider_login.prepareFlow(profile, options, configured)) |_| {
        try out.string("browser");
        first = false;
    } else |_| {}
    if (deviceCodeOffered(profile, root, configured)) {
        if (!first) try out.raw(",");
        try out.string("device_code");
        first = false;
    }
    if (profile.api_key_setup != null) {
        if (!first) try out.raw(",");
        try out.string("api_key");
    }
    try out.raw("]}");
}

fn deviceCodeOffered(profile: *const provider_profile.ProviderProfile, root: []const u8, configured: ?[]const u8) bool {
    if (profile.id.eqlText("metask")) return true;
    if (profile.key_grant != null) return profile.api_key_setup != null;
    _ = provider_login.prepareProfileWith(profile, .{ .method = .device_code, .state_root = root }, configured) catch return false;
    return true;
}

fn writeKeySetup(out: *Writer, profile: *const provider_profile.ProviderProfile) !void {
    const setup = profile.api_key_setup orelse return out.raw("null");
    try out.raw("{\"note\":");
    try out.optionalString(setup.note);
    try out.raw(",\"default_page\":");
    try out.optionalString(if (profile.defaultKeyPage(profile.default_channel)) |page| page.id.slice() else null);
    try out.raw(",\"pages\":[");
    for (setup.pages, 0..) |page, index| {
        if (index > 0) try out.raw(",");
        try out.raw("{\"id\":");
        try out.string(page.id.slice());
        try out.raw(",\"label\":");
        try out.string(page.label);
        try out.raw(",\"url\":");
        try out.optionalString(page.url);
        try out.raw("}");
    }
    try out.raw("]}");
}

fn writeStoredKey(out: *Writer, arena: std.mem.Allocator, root: []const u8, profile: *const provider_profile.ProviderProfile) !void {
    const id = profile.id;
    var stored = (api_key_store.load(arena, root, id) catch |err| {
        try out.raw("{\"state\":\"unreadable\",\"error\":");
        try out.string(@errorName(err));
        return out.raw("}");
    }) orelse return out.raw("null");
    defer stored.deinit();
    const path = api_key_store.pathFor(arena, root, id) catch "";
    try out.raw("{\"state\":\"stored\",\"path\":");
    try out.string(path);
    try out.raw(",\"obtained\":");
    try out.optionalString(if (stored.meta.obtained) |obtained| @tagName(obtained) else null);
    try out.raw(",\"label\":");
    try out.optionalString(stored.meta.label);
    try out.raw(",\"expires_at\":");
    try out.optionalString(stored.meta.expires_at);
    try out.raw(",\"stored_at\":");
    if (stored.stored_at) |at| try out.buf.writer.print("{d}", .{at}) else try out.raw("null");
    try out.raw(",\"described\":");
    try out.boolean(stored.meta.described);
    try out.raw(",\"limit_usd\":");
    try out.optionalNumber(stored.meta.limit_usd);
    try out.raw(",\"free_tier\":");
    if (stored.meta.free_tier) |free| try out.boolean(free) else try out.raw("null");
    try out.raw(",\"manage_url\":");
    const grant = profile.key_grant orelse return out.raw("null}");
    const manage = openrouter_login.manageUrl(arena, openrouter_login.origin(grant), grant, stored.secret) catch null;
    try out.optionalString(manage);
    try out.raw("}");
}

pub const Login = struct {
    mutex: platform.sync.Mutex = .{},
    provider: [provider_ids.MAX_SLUG_LEN]u8 = undefined,
    provider_len: usize = 0,
    method: Method,
    host: ?*provider_host.Host = null,
    port: [1]u16 = .{0},
    root: []u8,
    stage: Stage,
    token_json: ?[]u8 = null,
    pending: ?stored_sign_in.StoredSignIn = null,
    completed: bool = false,
    cancelled: bool = false,

    const Stage = union(enum) {
        metask: *metask_sign_in.Worker,
        flow: *login_worker.LoginWorker,
        key: KeyEntry,
        grant_code: GrantCode,
        metask_input: metask_sign_in.Options,
        refused: Refused,
    };

    const Refused = struct { failure: []const u8, step: ?[]const u8 = null };

    const GrantCode = struct {
        prepared: provider_login.KeyGrantPrepared,
        pending: openrouter_login.Pending,
    };

    const KeyEntry = struct {
        profile: *const provider_profile.ProviderProfile,
        key_page: ?[]u8,
        check: bool,
    };

    fn providerName(self: *const Login) []const u8 {
        return self.provider[0..self.provider_len];
    }
};

pub fn beginLogin(request_json: []const u8, failure: *Failure) Error!*Login {
    const root = try resolvedRoot(failure);
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const request = try parseRequest(BeginRequest, arena_state.allocator(), request_json, failure);
    if (request.port != null and request.method != .browser)
        return refuse(failure, wire.STATUS_INVALID_ARGUMENT, "port applies to the browser method");
    if (request.timeout_ms != null and request.method != .browser)
        return refuse(failure, wire.STATUS_INVALID_ARGUMENT, "timeout_ms applies to the browser method");

    const login = allocator.create(Login) catch return outOfMemory(failure);
    errdefer allocator.destroy(login);
    const owned_root = allocator.dupe(u8, root) catch return outOfMemory(failure);
    errdefer allocator.free(owned_root);
    login.* = .{ .method = request.method, .root = owned_root, .stage = undefined };

    const host = try createHost(failure, root);
    errdefer host.destroy();
    login.host = host;
    const profile = try findProfile(host, request.provider, failure);
    const id = profile.id.slice();
    @memcpy(login.provider[0..id.len], id);
    login.provider_len = id.len;

    if (profile.id.eqlText("metask")) {
        try beginMetask(login, request, failure);
        return login;
    }
    if (request.method == .stored_session)
        return refuse(failure, wire.STATUS_INVALID_ARGUMENT, "stored_session applies to Metask");
    if (request.method == .token_response)
        return refuse(failure, wire.STATUS_INVALID_ARGUMENT, "token_response applies to Metask; use import_token_response");
    if (request.timeout_ms != null)
        return refuse(failure, wire.STATUS_INVALID_ARGUMENT, "timeout_ms applies to Metask's browser sign-in");

    if (request.method == .api_key) {
        if (request.client_id != null) return refuse(failure, wire.STATUS_INVALID_ARGUMENT, "client_id applies to OAuth sign-ins");
        if (profile.api_key_setup == null)
            return refuse(failure, wire.STATUS_INVALID_ARGUMENT, "this provider takes no pasted key");
        if (request.key_page) |page| if (profile.keyPage(page) == null)
            return refuse(failure, wire.STATUS_INVALID_ARGUMENT, "unknown key page");
        const page = if (request.key_page) |text| allocator.dupe(u8, text) catch return outOfMemory(failure) else null;
        login.stage = .{ .key = .{ .profile = profile, .key_page = page, .check = request.check } };
        return login;
    }
    if (request.key_page != null) return refuse(failure, wire.STATUS_INVALID_ARGUMENT, "key_page applies to the api_key method");
    if (!request.check) return refuse(failure, wire.STATUS_INVALID_ARGUMENT, "check applies to the api_key method");

    if (request.port) |port| login.port[0] = port;
    const options: provider_login.Options = .{
        .method = if (request.method == .device_code) .device_code else .loopback,
        .open_browser = request.open_browser,
        .client_id = request.client_id,
        .port = request.port orelse @import("metacodes-ai").api.oauth_login.DEFAULT_CALLBACK_PORT,
        .callback_ports = if (request.port != null) &login.port else &.{},
        .state_root = login.root,
    };
    const flow = provider_login.prepareFlow(profile, options, host.oauthClientIdFor(profile.id)) catch |err| {
        login.stage = .{ .refused = .{ .failure = @errorName(err) } };
        return login;
    };
    if (flow == .key_grant and request.method == .device_code) {
        const pending = openrouter_login.Pending.begin(allocator, flow.key_grant.origin, flow.key_grant.grant) catch
            return refuse(failure, wire.STATUS_INTERNAL_ERROR, "the sign-in could not start");
        login.stage = .{ .grant_code = .{ .prepared = flow.key_grant, .pending = pending } };
        return login;
    }
    login.stage = .{ .flow = try startFlow(flow, pastePrompt(request), failure) };
    return login;
}

fn beginMetask(login: *Login, request: BeginRequest, failure: *Failure) Error!void {
    if (request.client_id != null) return refuse(failure, wire.STATUS_INVALID_ARGUMENT, "Metask signs in with its own client; drop client_id");
    if (request.key_page != null) return refuse(failure, wire.STATUS_INVALID_ARGUMENT, "key_page applies to a provider's key pages");
    if (!request.check) return refuse(failure, wire.STATUS_INVALID_ARGUMENT, "check applies to a provider's key pages");
    const options: metask_sign_in.Options = .{
        .open_browser = request.open_browser,
        .port = request.port orelse 1455,
        .device_code = request.method == .device_code,
        .timeout_ms = request.timeout_ms,
        .progress = request.progress,
        .list_models = request.list_models,
    };
    switch (request.method) {
        .api_key => {
            var stored = core_auth.loadDefault(allocator, login.root) catch |err| switch (err) {
                error.NotFound, error.NoHome => core_auth.StoredCredentials{},
                else => {
                    login.stage = .{ .refused = .{ .failure = @errorName(err), .step = "credentials" } };
                    return;
                },
            };
            stored.deinit(allocator);
            login.stage = .{ .metask_input = options };
        },
        .token_response => login.stage = .{ .metask_input = options },
        .stored_session => try beginStored(login, failure),
        .browser, .device_code => {
            const worker = metask_sign_in.Worker.create(allocator, processIo(), options) catch return outOfMemory(failure);
            worker.paste_box.prompt = pastePrompt(request);
            worker.startSignIn() catch {
                worker.release();
                return refuse(failure, wire.STATUS_INTERNAL_ERROR, "the sign-in thread could not start");
            };
            login.stage = .{ .metask = worker };
        },
    }
}

const StoredFetchCtx = struct {
    root: []u8,
    session: provider_oauth.Session,

    fn run(raw: *anyopaque, worker: *metask_sign_in.Worker) void {
        const self: *StoredFetchCtx = @ptrCast(@alignCast(raw));
        if (worker.isCancelled()) return worker.settleCancelled();
        switch (offer_catalog.fetchLoadedSession(&self.session, &worker.abort_signal)) {
            .listed => |listed| {
                worker.lockCommit();
                defer worker.unlockCommit();
                if (worker.isCancelled()) {
                    allocator.free(listed.gateway);
                    allocator.free(listed.body);
                    return worker.settleCancelled();
                }
                if (listed.complete) {
                    offer_catalog.keepAndRememberSession(self.root, listed.gateway, listed.body);
                }
                worker.finishStoredLocked(listed.gateway, listed.body);
            },
            .cancelled => worker.settleCancelled(),
            .not_signed_in => worker.failStored(error.NotSignedIn),
            .failed => |fetch_failure| worker.failStored(fetch_failure.err),
        }
    }

    fn deinit(raw: *anyopaque) void {
        const self: *StoredFetchCtx = @ptrCast(@alignCast(raw));
        self.session.deinit();
        allocator.free(self.root);
        allocator.destroy(self);
    }
};

fn beginStored(login: *Login, failure: *Failure) Error!void {
    const unreadable = "the stored Metask sign-in could not be read";
    var session = provider_oauth.Session.initHome(allocator, login.root, provider_ids.Slug.lit("metask")) catch return refuse(failure, wire.STATUS_INTERNAL_ERROR, unreadable);
    var moved = false;
    defer if (!moved) session.deinit();
    const loaded = session.load() catch return refuse(failure, wire.STATUS_INTERNAL_ERROR, unreadable);
    if (!loaded) return refuse(failure, wire.STATUS_INVALID_STATE, "no Metask sign-in is stored; sign in first");
    const tokens = session.tokens orelse return refuse(failure, wire.STATUS_INVALID_STATE, "no Metask sign-in is stored; sign in first");
    const gateway = (metask_oauth.modelGateway(tokens.gateway_url) catch null) orelse return refuse(failure, wire.STATUS_INVALID_STATE, "the stored Metask sign-in names no model gateway");
    if (metask_listing.kept(allocator, login.root, .{ .session = .{ .gateway = gateway, .bearer = "" } })) |models| {
        defer allocator.free(models);
        return adoptStoredWorker(login, gateway, models, failure);
    }
    const ctx = allocator.create(StoredFetchCtx) catch return outOfMemory(failure);
    const root_copy = allocator.dupe(u8, login.root) catch {
        allocator.destroy(ctx);
        return outOfMemory(failure);
    };
    const worker = metask_sign_in.Worker.create(allocator, processIo(), .{ .open_browser = false, .progress = false, .list_models = false }) catch {
        allocator.free(root_copy);
        allocator.destroy(ctx);
        return outOfMemory(failure);
    };
    ctx.* = .{ .root = root_copy, .session = session };
    worker.startStored(.{
        .ctx = ctx,
        .run = StoredFetchCtx.run,
        .deinit = StoredFetchCtx.deinit,
    }) catch {
        worker.release();
        allocator.free(root_copy);
        allocator.destroy(ctx);
        return refuse(failure, wire.STATUS_INTERNAL_ERROR, "the sign-in thread could not start");
    };
    moved = true;
    login.stage = .{ .metask = worker };
}

fn adoptStoredWorker(login: *Login, gateway: []const u8, models: []const u8, failure: *Failure) Error!void {
    const worker = metask_sign_in.Worker.create(allocator, processIo(), .{ .open_browser = false, .progress = false, .list_models = false }) catch return outOfMemory(failure);
    worker.adoptStored(gateway, models) catch {
        worker.release();
        return outOfMemory(failure);
    };
    login.stage = .{ .metask = worker };
}

fn pastePrompt(request: BeginRequest) ?[]const u8 {
    return if (request.paste_prompt) core_auth.PASTE_PROMPT else null;
}

fn startFlow(flow: provider_login.Flow, paste_prompt: ?[]const u8, failure: *Failure) Error!*login_worker.LoginWorker {
    const worker = allocator.create(login_worker.LoginWorker) catch return outOfMemory(failure);
    worker.* = login_worker.LoginWorker.initFlow(allocator, processIo(), flow);
    worker.paste_box.prompt = paste_prompt;
    worker.start() catch {
        worker.owned.deinit();
        allocator.destroy(worker);
        return refuse(failure, wire.STATUS_INTERNAL_ERROR, "the sign-in thread could not start");
    };
    return worker;
}

const State = enum { awaiting_input, running, awaiting_completion, succeeded, failed, cancelled };

fn stateOf(login: *Login) State {
    if (login.completed) return .succeeded;
    return switch (login.stage) {
        .key, .grant_code, .metask_input => if (login.cancelled) .cancelled else .awaiting_input,
        .refused => .failed,
        .metask => |worker| if (login.cancelled) .cancelled else switch (worker.currentState()) {
            .idle, .signing_in => .running,
            .models_ready => .awaiting_completion,
            .failed => .failed,
            .cancelled => .cancelled,
        },
        .flow => |worker| switch (worker.currentState()) {
            .idle, .running => .running,
            .succeeded => .succeeded,
            .failed => .failed,
            .cancelled => .cancelled,
        },
    };
}

pub fn pollLogin(login: *Login, failure: *Failure) Error![]u8 {
    _ = login.mutex.lock();
    defer _ = login.mutex.unlock();
    var out = Writer.init();
    defer out.deinit();
    writePoll(&out, login) catch return outOfMemory(failure);
    return out.finish() catch outOfMemory(failure);
}

fn writePoll(out: *Writer, login: *Login) !void {
    const state = stateOf(login);
    try out.raw("{\"provider\":");
    try out.string(login.providerName());
    try out.raw(",\"method\":");
    try out.string(@tagName(login.method));
    try out.raw(",\"state\":");
    try out.string(@tagName(state));
    var transcript_buf: [metask_sign_in.TRANSCRIPT_CAPACITY]u8 = undefined;
    var transcript: []const u8 = "";
    var accepts_paste = false;
    var paste_refusal: ?core_auth.PasteRefusal = null;
    var failure_name: ?[]const u8 = null;
    var failure_cause: ?[]const u8 = null;
    var account: ?[]const u8 = null;
    var gateway: ?[]const u8 = null;
    var models: ?[]const u8 = null;
    var verification_uri: ?[]const u8 = null;
    var user_code: ?[]const u8 = null;
    var failure_step: ?[]const u8 = null;
    var listed: ?*metask_sign_in.Worker = null;
    var uri_buf: [1024]u8 = undefined;
    var code_buf: [128]u8 = undefined;
    switch (login.stage) {
        .key, .metask_input => {},
        .grant_code => |entry| verification_uri = entry.pending.url,
        .refused => |refused| {
            failure_name = refused.failure;
            failure_step = refused.step;
        },
        .metask => |worker| {
            transcript = worker.copyTranscript(&transcript_buf);
            accepts_paste = login.method == .browser and state == .running;
            paste_refusal = worker.pasteRefusal();
            if (worker.copyDeviceCode(&uri_buf, &code_buf)) |device| {
                verification_uri = device.uri;
                user_code = device.user_code;
            }
            if (state == .failed) {
                failure_name = worker.failureName();
                failure_step = if (worker.failure_step) |step| @tagName(step) else null;
            }
            if (state == .awaiting_completion or state == .succeeded) {
                account = worker.accountName();
                gateway = worker.gateway;
                models = worker.models_json;
                listed = worker;
            }
        },
        .flow => |worker| {
            transcript = worker.copyTranscript(&transcript_buf);
            accepts_paste = worker.takesPastedAddress() and state == .running;
            paste_refusal = worker.pasteRefusal();
            if (state == .failed) {
                failure_name = worker.failureName();
                failure_cause = worker.failureCause();
            }
        },
    }
    try out.raw(",\"transcript\":");
    try out.string(transcript);
    try out.raw(",\"accepts_pasted_address\":");
    try out.boolean(accepts_paste);
    try out.raw(",\"paste_refusal\":");
    try out.optionalString(if (paste_refusal) |why| @tagName(why) else null);
    try out.raw(",\"failure\":");
    try out.optionalString(failure_name);
    try out.raw(",\"failure_cause\":");
    try out.optionalString(failure_cause);
    try out.raw(",\"failure_step\":");
    try out.optionalString(failure_step);
    try out.raw(",\"account\":");
    try out.optionalString(account);
    try out.raw(",\"gateway\":");
    try out.optionalString(gateway);
    try out.raw(",\"models_json\":");
    try out.optionalString(models);
    try out.raw(",\"verification_uri\":");
    try out.optionalString(verification_uri);
    try out.raw(",\"user_code\":");
    try out.optionalString(user_code);
    try out.raw(",\"models\":");
    if (listed) |worker| try writeModels(out, worker) else try out.raw("null");
    try out.raw("}");
}

fn loadOffered(catalog: *catalog_mod.Catalog, worker: *const metask_sign_in.Worker) void {
    catalog.loadFromModelsListJson(worker.models_json orelse "") catch {};
    if (worker.api_key == null) catalog.dropUnserved();
}

fn writeModels(out: *Writer, worker: *const metask_sign_in.Worker) !void {
    if (worker.models_json == null) return out.raw("null");
    var catalog = catalog_mod.Catalog.init(allocator);
    defer catalog.deinit();
    loadOffered(&catalog, worker);
    try out.raw("[");
    for (catalog.entries.items, 0..) |entry, index| {
        if (index > 0) try out.raw(",");
        try out.raw("{\"id\":");
        try out.string(entry.model_id);
        try out.raw(",\"max_input_tokens\":");
        try out.optionalNumber(entry.max_input_tokens);
        try out.raw(",\"max_output_tokens\":");
        try out.optionalNumber(entry.max_tokens);
        try out.raw(",\"efforts\":[");
        var options_buf: catalog_mod.ReasoningOptions = undefined;
        for (catalog_mod.reasoningOptions(entry.reasoning_mask, &options_buf), 0..) |effort, effort_index| {
            if (effort_index > 0) try out.raw(",");
            try out.string(effort.name());
        }
        try out.raw("],\"effort_vocabulary\":");
        try out.string(@tagName(entry.effort_vocabulary));
        try out.raw("}");
    }
    try out.raw("]");
}

pub fn submitLoginInput(login: *Login, input: []const u8, failure: *Failure) Error!void {
    _ = login.mutex.lock();
    defer _ = login.mutex.unlock();
    const state = stateOf(login);
    switch (login.stage) {
        .key => |entry| {
            if (state != .awaiting_input) return refuse(failure, wire.STATUS_INVALID_STATE, "the sign-in takes no input now");
            const options: provider_login.Options = .{ .state_root = login.root };
            var prepared = provider_login.prepareApiKey(entry.profile, entry.key_page, null, input, options) catch |err| switch (err) {
                error.EmptyKey => return refuse(failure, wire.STATUS_INVALID_ARGUMENT, "the key is empty"),
                error.NoKeySetup, error.UnknownKeyPage => return refuse(failure, wire.STATUS_INVALID_ARGUMENT, "this provider takes no pasted key on that page"),
            };
            if (prepared.secret.len > provider_login.MAX_KEY_LEN) return refuse(failure, wire.STATUS_INVALID_ARGUMENT, "the key is longer than any provider issues");
            prepared.check = entry.check;
            const worker = try startFlow(.{ .api_key = prepared }, null, failure);
            if (entry.key_page) |page| allocator.free(page);
            login.stage = .{ .flow = worker };
        },
        .metask => |worker| {
            if (login.method != .browser or state != .running) return refuse(failure, wire.STATUS_INVALID_STATE, "the sign-in takes no pasted address now");
            worker.pasteAddress(input);
        },
        .flow => |worker| {
            if (!worker.takesPastedAddress() or state != .running) return refuse(failure, wire.STATUS_INVALID_STATE, "the sign-in takes no pasted address now");
            worker.pasteAddress(input);
        },
        .grant_code => |*entry| {
            if (state != .awaiting_input) return refuse(failure, wire.STATUS_INVALID_STATE, "the sign-in takes no input now");
            if (std.mem.trim(u8, input, " \t\r\n").len == 0) return refuse(failure, wire.STATUS_INVALID_ARGUMENT, "the code is empty");
            var prepared = entry.prepared;
            prepared.pasted = .{ .code = input, .verifier = entry.pending.verifier() };
            const worker = try startFlow(.{ .key_grant = prepared }, null, failure);
            entry.pending.deinit();
            login.stage = .{ .flow = worker };
        },
        .metask_input => |options| {
            if (state != .awaiting_input) return refuse(failure, wire.STATUS_INVALID_STATE, "the sign-in takes no input now");
            const given: metask_sign_in.Given = if (login.method == .api_key) given: {
                const key = std.mem.trim(u8, input, " \t\r\n");
                if (key.len == 0) return refuse(failure, wire.STATUS_INVALID_ARGUMENT, "the key is empty");
                break :given .{ .api_key = key };
            } else .{ .token_response = input };
            const worker = metask_sign_in.Worker.create(allocator, processIo(), options) catch return outOfMemory(failure);
            worker.startWith(given) catch |err| {
                worker.release();
                return switch (err) {
                    error.OutOfMemory => outOfMemory(failure),
                    else => refuse(failure, wire.STATUS_INTERNAL_ERROR, "the sign-in thread could not start"),
                };
            };
            login.stage = .{ .metask = worker };
        },
        .refused => return refuse(failure, wire.STATUS_INVALID_STATE, "the sign-in takes no input now"),
    }
}

pub fn completeLogin(login: *Login, request_json: []const u8, failure: *Failure) Error![]u8 {
    _ = login.mutex.lock();
    defer _ = login.mutex.unlock();
    if (stateOf(login) != .awaiting_completion)
        return refuse(failure, wire.STATUS_INVALID_STATE, "only a Metask sign-in whose models are listed is completed");
    const worker = login.stage.metask;
    var request_buffer: [16 * 1024]u8 = undefined;
    var request_allocator = std.heap.FixedBufferAllocator.init(&request_buffer);
    const request = std.json.parseFromSliceLeaky(CompleteRequest, request_allocator.allocator(), request_json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return outOfMemory(failure),
        else => return refuse(failure, wire.STATUS_INVALID_ARGUMENT, "request_json must be {\"model\":\"<id>\",\"effort\":\"<level>\"|null}"),
    };
    if (request.action == .choose) return chooseStored(login, worker, request, failure);
    if (request.action == .finish or request.action == .rollback) {
        if (request.model != null or request.effort != null)
            return refuse(failure, wire.STATUS_INVALID_ARGUMENT, "finish and rollback take no model or effort");
        const pending = if (login.pending) |*value| value else return refuse(failure, wire.STATUS_INVALID_STATE, "no stored sign-in awaits finish or rollback");
        if (request.action == .rollback) {
            const restore_error = pending.rollback();
            pending.deinit();
            login.pending = null;
            if (restore_error) |err| return refuseStep(failure, importMessage(err), err, "session");
            return finishCompletion(.nothing_replaced, .none, failure);
        }
        const completion = pending.finish(login.token_json.?) catch |err| {
            pending.deinit();
            login.pending = null;
            return refuseStep(failure, importMessage(err), err, "session");
        };
        pending.deinit();
        login.pending = null;
        rememberLoginModels(login);
        login.completed = true;
        return finishCompletion(completion.replaced, completion.default, failure);
    }
    if (login.pending != null)
        return refuse(failure, wire.STATUS_INVALID_STATE, "the stored sign-in must be finished or rolled back first");
    if (request.action == .store and (request.model == null or worker.api_key != null))
        return refuse(failure, wire.STATUS_INVALID_ARGUMENT, "store requires a Metask session and a model");
    const effort: ?types.ReasoningEffort = if (request.effort) |name|
        types.ReasoningEffort.parse(name) orelse return refuse(failure, wire.STATUS_INVALID_ARGUMENT, "unknown reasoning effort")
    else
        null;
    if (request.model) |model| {
        if (model.len == 0) return refuse(failure, wire.STATUS_INVALID_ARGUMENT, "model is required");
        try requireOffered(worker, model, effort, failure);
    }
    if (worker.api_key) |key| {
        const model = request.model orelse return refuse(failure, wire.STATUS_INVALID_ARGUMENT, "a key is stored with its model; model is required");
        try recordKey(login.root, key, model, effort, failure);
        login.completed = true;
        return finishCompletion(.nothing_replaced, .none, failure);
    }
    if (login.token_json == null) login.token_json = worker.takeTokenJson();
    const token_json = login.token_json orelse return refuse(failure, wire.STATUS_INVALID_STATE, "the sign-in holds no token response");

    var storage_failure: stored_sign_in.Failure = .{};
    var transaction = stored_sign_in.StoredSignIn.prepare(allocator, login.root, request.model, effort, &storage_failure) catch |err|
        return refuseStorage(failure, err, storage_failure);
    var transferred = false;
    defer if (!transferred) transaction.deinit();
    var diagnostic: provider_login.ImportDiagnostic = .{};
    transaction.commit(token_json, &diagnostic, &storage_failure) catch |err|
        return refuseStorage(failure, diagnostic.cause orelse err, storage_failure);
    if (request.action == .store) {
        const response = finishCompletion(.nothing_replaced, .none, failure) catch |err| {
            if (transaction.rollback()) |restore_err| return refuseStep(failure, importMessage(restore_err), restore_err, "session");
            return err;
        };
        login.pending = transaction;
        transferred = true;
        return response;
    }
    const completion = transaction.finish(token_json) catch |err| return refuseStep(failure, importMessage(err), err, "session");
    const outcome = completion.replaced;
    const forgotten = completion.default;
    rememberLoginModels(login);
    login.completed = true;
    return finishCompletion(outcome, forgotten, failure);
}

fn chooseStored(login: *Login, worker: *const metask_sign_in.Worker, request: CompleteRequest, failure: *Failure) Error![]u8 {
    if (login.method != .stored_session) return refuse(failure, wire.STATUS_INVALID_STATE, "choose applies to a stored Metask sign-in");
    const model = request.model orelse return refuse(failure, wire.STATUS_INVALID_ARGUMENT, "choose requires a model");
    if (model.len == 0) return refuse(failure, wire.STATUS_INVALID_ARGUMENT, "choose requires a model");
    const effort: ?types.ReasoningEffort = if (request.effort) |name|
        types.ReasoningEffort.parse(name) orelse return refuse(failure, wire.STATUS_INVALID_ARGUMENT, "unknown reasoning effort")
    else
        null;
    try requireOffered(worker, model, effort, failure);
    const path = core_auth.authFilePath(allocator, login.root) catch |err| return refuseStep(failure, auth_file_message, err, "auth_file_write");
    defer allocator.free(path);
    stored_sign_in.setSessionChoice(allocator, path, model, effort) catch |err| return refuseStep(failure, auth_file_message, err, "auth_file_write");
    login.completed = true;
    return finishCompletion(.nothing_replaced, .none, failure);
}

fn rememberLoginModels(login: *Login) void {
    const worker = login.stage.metask;
    if (worker.gateway) |gateway| if (worker.models_json) |models| {
        offer_catalog.rememberMetask(login.root, gateway, models);
        offer_catalog.keepSessionListing(login.root, gateway, models);
    };
}

fn finishCompletion(outcome: metask_oauth.ReplacedOutcome, forgotten: DefaultForgotten, failure: *Failure) Error![]u8 {
    var out = Writer.init();
    defer out.deinit();
    writeCompletion(&out, outcome, forgotten) catch return outOfMemory(failure);
    return out.finish() catch outOfMemory(failure);
}

fn refuseStep(failure: *Failure, message: []const u8, err: anyerror, step: []const u8) Error {
    failure.* = .{ .status = if (err == error.OutOfMemory) wire.STATUS_OUT_OF_MEMORY else wire.STATUS_CORE_ERROR, .message = message };
    var out = Writer.init();
    defer out.deinit();
    writeStepRefusal(&out, err, step) catch return error.Refused;
    failure.result = out.finish() catch null;
    return error.Refused;
}

fn writeStepRefusal(out: *Writer, err: anyerror, step: []const u8) !void {
    try out.raw("{\"error\":");
    try out.string(@errorName(err));
    try out.raw(",\"step\":");
    try out.string(step);
    try out.raw("}");
}

fn requireOffered(worker: *const metask_sign_in.Worker, model: []const u8, effort: ?types.ReasoningEffort, failure: *Failure) Error!void {
    var catalog = catalog_mod.Catalog.init(allocator);
    defer catalog.deinit();
    loadOffered(&catalog, worker);
    const entry = for (catalog.entries.items) |candidate| {
        if (std.mem.eql(u8, candidate.model_id, model)) break candidate;
    } else return refuse(failure, wire.STATUS_INVALID_ARGUMENT, "model is not one the sign-in's model list offers");
    const chosen = effort orelse return;
    var options_buf: catalog_mod.ReasoningOptions = undefined;
    for (catalog_mod.reasoningOptions(entry.reasoning_mask, &options_buf)) |offered| {
        if (offered == chosen) return;
    }
    return refuse(failure, wire.STATUS_INVALID_ARGUMENT, "effort is not one this model offers");
}

const auth_file_message = "signed in, but the model choice could not be stored in auth.json";
const auth_file_unreadable_message = "the sign-in was not stored: auth.json cannot be read, so it was left as it was";
const auth_file_dangling_message = "the sign-in was not stored: auth.json is a link to a file that does not exist, so it was left as it was";
const auth_file_not_regular_message = "the sign-in was not stored: auth.json is not a regular file or a link to one, so it was left as it was";
const auth_file_unsafe_message = "the Metask sign-in was not revoked and nothing was removed: auth.json is not a regular file or a link to one, or its target cannot be reached";

fn loadStored(root: []const u8, failure: *Failure) Error!core_auth.StoredCredentials {
    return core_auth.loadDefault(allocator, root) catch |err| switch (err) {
        error.NotFound, error.NoHome => core_auth.StoredCredentials{},
        else => refuseStep(failure, auth_file_message, err, "auth_file_read"),
    };
}

fn saveStored(root: []const u8, stored: core_auth.StoredCredentials, failure: *Failure) Error!void {
    core_auth.saveDefault(allocator, root, stored) catch |err| return refuseStep(failure, auth_file_message, err, "auth_file_write");
}

fn recordKey(root: []const u8, key: []const u8, model: []const u8, effort: ?types.ReasoningEffort, failure: *Failure) Error!void {
    var stored = try loadStored(root, failure);
    defer stored.deinit(allocator);
    const key_copy = allocator.dupe(u8, key) catch return outOfMemory(failure);
    if (stored.api_key) |old| core_auth.secureFree(allocator, old);
    stored.api_key = key_copy;
    const model_copy = allocator.dupe(u8, model) catch return outOfMemory(failure);
    if (stored.selected_model) |old| allocator.free(old);
    stored.selected_model = model_copy;
    stored.reasoning_effort = effort;
    try saveStored(root, stored, failure);
}

const DefaultForgotten = stored_sign_in.DefaultForgotten;

fn refuseStorage(failure: *Failure, err: anyerror, storage: stored_sign_in.Failure) Error {
    if (storage.rollback_error) |restore_err|
        return refuseStep(failure, importMessage(restore_err), restore_err, "session");
    const message = switch (storage.step) {
        .session => importMessage(err),
        .auth_file_read => switch (err) {
            error.OutOfMemory => importMessage(err),
            error.DanglingAuthLink => auth_file_dangling_message,
            error.UnsafeAuthPath => auth_file_not_regular_message,
            else => auth_file_unreadable_message,
        },
        .auth_file_write => auth_file_message,
    };
    return refuseStep(failure, message, err, @tagName(storage.step));
}

fn writeCompletion(out: *Writer, outcome: metask_oauth.ReplacedOutcome, forgotten: DefaultForgotten) !void {
    try out.raw("{\"provider\":\"metask\",\"replaced\":");
    try out.string(@tagName(outcome));
    try out.raw(",\"default_forgotten\":");
    try out.boolean(forgotten == .forgotten);
    try out.raw(",\"default_error\":");
    try out.optionalString(switch (forgotten) {
        .failed, .unreadable => |err| @errorName(err),
        else => null,
    });
    try out.raw(",\"default_unreadable\":");
    try out.boolean(forgotten == .unreadable);
    try out.raw("}");
}

fn importMessage(err: anyerror) []const u8 {
    return switch (err) {
        error.InvalidTokenResponse => "the token response is not usable",
        error.MissingRefreshToken => "the token response carries no refresh token, so the login could not be kept",
        error.MetaskGatewayMissing => "the Metask token response names no gateway",
        error.MetaskGatewayNotOrigin => "the Metask token response names a gateway that is not an origin",
        error.OutOfMemory => "out of memory",
        else => "the login could not be stored",
    };
}

pub fn cancelLogin(login: *Login) void {
    _ = login.mutex.lock();
    defer _ = login.mutex.unlock();
    if (login.pending) |*pending| {
        pending.deinit();
        login.pending = null;
    }
    switch (login.stage) {
        .key, .grant_code, .metask_input => login.cancelled = true,
        .metask => |worker| {
            worker.cancel();
            login.cancelled = true;
        },
        .flow => |worker| worker.cancel(),
        .refused => {},
    }
}

pub fn waitLoginForTest(login: *Login) void {
    switch (login.stage) {
        .metask => |worker| worker.waitForThread(),
        else => {},
    }
}

pub fn releaseLogin(login: *Login) void {
    if (login.pending) |*pending| pending.deinit();
    switch (login.stage) {
        .key => |entry| if (entry.key_page) |page| allocator.free(page),
        .grant_code => |*entry| entry.pending.deinit(),
        .metask_input => {},
        .metask => |worker| worker.release(),
        .flow => |worker| {
            worker.cancel();
            worker.join();
            worker.owned.deinit();
            allocator.destroy(worker);
        },
        .refused => {},
    }
    if (login.token_json) |body| {
        std.crypto.secureZero(u8, body);
        allocator.free(body);
    }
    if (login.host) |host| host.destroy();
    allocator.free(login.root);
    allocator.destroy(login);
}

pub fn logout(request_json: []const u8, failure: *Failure) Error![]u8 {
    const root = try resolvedRoot(failure);
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const request = try parseRequest(ProviderRequest, arena, request_json, failure);
    const host = (try offer_catalog.build(failure, root, .{ .remembered = false })).host;
    defer host.destroy();
    var out = Writer.init();
    defer out.deinit();
    writeHostNotices(&out, host) catch return outOfMemory(failure);
    const profile = host.registry.find(request.provider) orelse {
        writeUnknownLogout(&out, request.provider) catch return outOfMemory(failure);
        return out.finish() catch outOfMemory(failure);
    };
    if (profile.id.eqlText("metask")) {
        try logoutMetask(&out, arena, root, host, failure);
    } else {
        try logoutProvider(&out, arena, root, profile, failure);
    }
    return out.finish() catch outOfMemory(failure);
}

pub fn writeHostNotices(out: *Writer, host: *provider_host.Host) !void {
    var notice_buf: [256]u8 = undefined;
    try out.raw("{\"config_warning\":");
    try out.optionalString(host.startup_warning);
    try out.raw(",\"shadowed_notice\":");
    try out.optionalString(host.shadowedNotice(&notice_buf));
    try out.raw(",");
}

fn writeUnknownLogout(out: *Writer, name: []const u8) !void {
    try out.raw("\"provider\":");
    try out.string(name);
    try out.raw(",\"known\":false}");
}

fn logoutMetask(out: *Writer, arena: std.mem.Allocator, root: []const u8, host: *provider_host.Host, failure: *Failure) Error!void {
    sign_out.checkMetaskSignIns(allocator, root) catch |err| return switch (err) {
        error.OutOfMemory => outOfMemory(failure),
        error.UnsafeAuthPath => refuse(failure, wire.STATUS_CORE_ERROR, auth_file_unsafe_message),
    };
    const paths = metaskPaths(arena, root);
    const revocation = metask_oauth.revokeStoredSession(root, metask_oauth.siteUrl(), REVOKE_WAIT_MS);
    offer_catalog.forgetMetask();
    const removed = sign_out.removeMetaskSignIns(allocator, root) catch |err| return switch (err) {
        error.OutOfMemory => outOfMemory(failure),
        error.RemoveFailed => refuse(failure, wire.STATUS_CORE_ERROR, "the Metask sign-in could not be removed"),
        error.UnsafeAuthPath => refuse(failure, wire.STATUS_CORE_ERROR, auth_file_unsafe_message),
    };
    const key_removed = api_key_store.remove(allocator, root, Slug.lit("metask")) catch |err| return switch (err) {
        error.OutOfMemory => outOfMemory(failure),
        else => refuse(failure, wire.STATUS_CORE_ERROR, "the stored Metask key could not be removed"),
    };
    var default_error: ?[]const u8 = null;
    const cleared = sign_out.clearMetaskDefault(allocator, root, host.kernel.catalogSnapshot()) catch |err| blk: {
        default_error = @errorName(err);
        break :blk null;
    };
    writeMetaskLogout(out, paths, removed, key_removed, revocation, cleared != null, default_error) catch return outOfMemory(failure);
}

const MetaskPaths = struct { session: []const u8, auth_file: []const u8 };

fn metaskPaths(arena: std.mem.Allocator, root: []const u8) MetaskPaths {
    const auth_file = core_auth.authFilePath(arena, root) catch "auth.json";
    var session = provider_oauth.Session.initHome(arena, root, Slug.lit("metask")) catch
        return .{ .session = "oauth/metask.json", .auth_file = auth_file };
    defer session.deinit();
    return .{ .session = arena.dupe(u8, session.path) catch "oauth/metask.json", .auth_file = auth_file };
}

fn writeMetaskLogout(out: *Writer, paths: MetaskPaths, removed: sign_out.Removed, key_removed: bool, revocation: metask_oauth.RevokeOutcome, default_cleared: bool, default_error: ?[]const u8) !void {
    try out.raw("\"provider\":\"metask\",\"known\":true,\"session_path\":");
    try out.string(paths.session);
    try out.raw(",\"auth_file_path\":");
    try out.string(paths.auth_file);
    try out.raw(",\"removed\":{\"session\":");
    try out.boolean(removed.device);
    try out.raw(",\"auth_file\":");
    try out.boolean(removed.browser);
    try out.raw(",\"key\":");
    try out.boolean(key_removed);
    try out.raw("},\"revocation\":");
    try out.string(@tagName(revocation));
    try out.raw(",\"default_cleared\":");
    try out.boolean(default_cleared);
    try out.raw(",\"default_error\":");
    try out.optionalString(default_error);
    try out.raw(",\"api_key_env\":");
    try out.boolean(nonEmptyEnv(core_auth.METASK_API_KEY_ENV));
    try out.raw("}");
}

fn logoutProvider(out: *Writer, arena: std.mem.Allocator, root: []const u8, profile: *const provider_profile.ProviderProfile, failure: *Failure) Error!void {
    const manage = if (profile.key_grant) |grant|
        openrouter_login.storedKeyManageUrl(arena, root, profile.id, openrouter_login.origin(grant), grant)
    else
        null;
    const key_removed = api_key_store.remove(allocator, root, profile.id) catch |err| return switch (err) {
        error.OutOfMemory => outOfMemory(failure),
        else => refuse(failure, wire.STATUS_CORE_ERROR, "the stored key could not be removed"),
    };
    const sign_in = oauth_revoke.forgetStoredLogin(allocator, root, profile, oauth_revoke.DEFAULT_WAIT_MS) catch |err| return switch (err) {
        error.OutOfMemory => outOfMemory(failure),
        error.RemoveFailed => refuse(failure, wire.STATUS_CORE_ERROR, "the stored sign-in could not be removed"),
    };
    writeProviderLogout(out, profile, key_removed, sign_in, if (key_removed) manage else null) catch return outOfMemory(failure);
}

const Accepted = enum { key, sign_in };

fn accepts(profile: *const provider_profile.ProviderProfile, what: Accepted) bool {
    for (profile.accepted_credential_kinds) |kind| {
        const sign_in = provider_oauth.servesKind(kind);
        if (sign_in == (what == .sign_in)) return true;
    }
    return false;
}

fn writeProviderLogout(out: *Writer, profile: *const provider_profile.ProviderProfile, key_removed: bool, sign_in: oauth_revoke.Forgotten, manage: ?[]const u8) !void {
    try out.raw("\"provider\":");
    try out.string(profile.id.slice());
    try out.raw(",\"known\":true,\"label\":");
    try out.string(profile.display_name);
    try out.raw(",\"key_grant\":");
    try out.boolean(profile.key_grant != null);
    try out.raw(",\"accepts\":{\"key\":");
    try out.boolean(accepts(profile, .key));
    try out.raw(",\"sign_in\":");
    try out.boolean(accepts(profile, .sign_in));
    try out.raw("},\"removed\":{\"key\":");
    try out.boolean(key_removed);
    try out.raw(",\"sign_in\":");
    try out.boolean(sign_in.removed);
    try out.raw("},\"revocation\":");
    try out.string(@tagName(sign_in.revoke));
    try out.raw(",\"key_manage_url\":");
    try out.optionalString(manage);
    try out.raw("}");
}

pub fn importTokenResponse(request_json: []const u8, token_response: []const u8, failure: *Failure) Error![]u8 {
    const root = try resolvedRoot(failure);
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const request = try parseRequest(ImportRequest, arena_state.allocator(), request_json, failure);
    const host = try createHost(failure, root);
    defer host.destroy();
    const profile = host.registry.find(request.provider) orelse
        return refuseWith(failure, wire.STATUS_INVALID_ARGUMENT, "unknown provider", host, request.provider, "UnknownProvider", null);
    const metask = profile.id.eqlText("metask");
    var replaced = if (metask) metask_oauth.Replaced.capture(allocator, root) else metask_oauth.Replaced.none;
    defer replaced.deinit();
    var diagnostic: provider_login.ImportDiagnostic = .{};
    provider_login.importForProfile(allocator, root, profile, token_response, request.client_id, host.oauthClientIdFor(profile.id), &diagnostic) catch |err| switch (err) {
        error.ProviderHasNoTokenEndpoint, error.ProviderAcceptsNoOAuthKind => return refuseWith(failure, wire.STATUS_INVALID_ARGUMENT, "this provider takes no OAuth login", host, profile.id.slice(), @errorName(err), null),
        error.InvalidTokenResponse, error.MissingRefreshToken, error.MetaskGatewayMissing, error.MetaskGatewayNotOrigin => return refuseWith(failure, wire.STATUS_INVALID_ARGUMENT, importMessage(err), host, profile.id.slice(), @errorName(err), diagnostic.cause),
        error.StoreOpenFailed, error.ClientRecordFailed, error.TokenStoreFailed => return refuseWith(failure, wire.STATUS_CORE_ERROR, importMessage(err), host, profile.id.slice(), @errorName(err), diagnostic.cause),
    };
    const outcome = replaced.revoke(token_response, metask_oauth.siteUrl(), REVOKE_WAIT_MS);
    var out = Writer.init();
    defer out.deinit();
    writeImport(&out, host, profile.id.slice(), outcome) catch return outOfMemory(failure);
    return out.finish() catch outOfMemory(failure);
}

fn writeImport(out: *Writer, host: *provider_host.Host, provider: []const u8, outcome: metask_oauth.ReplacedOutcome) !void {
    try writeHostNotices(out, host);
    try out.raw("\"provider\":");
    try out.string(provider);
    try out.raw(",\"replaced\":");
    try out.string(@tagName(outcome));
    try out.raw("}");
}

test "addressOnly drops user info, query and fragment and keeps scheme, host, port and path" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expectEqualStrings("http://127.0.0.1:8080", (try addressOnly(arena, "http://user:pass@127.0.0.1:8080?token=abc")).?);
    try std.testing.expectEqualStrings("https://site.example/base", (try addressOnly(arena, "https://u:p@site.example/base?x=1#frag")).?);
    try std.testing.expectEqualStrings("https://site.example", (try addressOnly(arena, "https://u:p?x@site.example?q")).?);
    try std.testing.expectEqualStrings("http://127.0.0.1:9/a@b", (try addressOnly(arena, "http://127.0.0.1:9/a@b?k=v")).?);
    try std.testing.expectEqualStrings("http://127.0.0.1:41011", (try addressOnly(arena, "http://user:secret@127.0.0.1:41011/?token=abc#frag")).?);
    try std.testing.expectEqualStrings("https://www.metask-ai.com", (try addressOnly(arena, core_auth.METASK_SITE_URL)).?);
    try std.testing.expect((try addressOnly(arena, "not a url")) == null);
}

test "auth status sees a runtime wide-char METASK_API_KEY" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buf);
    const root = root_buf[0..root_len];

    const saved_home = try platform.paths.envUtf8(a, state_root.env_variable);
    defer {
        defer if (saved_home) |v| a.free(v);
        platform.paths.setEnvUtf8(state_root.env_variable, saved_home) catch {};
        if (saved_home == null) platform.paths.unsetEnv(state_root.env_variable);
    }
    const saved_key = try platform.paths.envUtf8(a, core_auth.METASK_API_KEY_ENV);
    defer {
        defer if (saved_key) |v| {
            std.crypto.secureZero(u8, v[0..v.len]);
            a.free(v);
        };
        platform.paths.setEnvUtf8(core_auth.METASK_API_KEY_ENV, saved_key) catch {};
        if (saved_key == null) platform.paths.unsetEnv(core_auth.METASK_API_KEY_ENV);
    }

    state_root.resetForTest();
    defer state_root.resetForTest();
    try platform.paths.setEnvUtf8(state_root.env_variable, root);
    platform.paths.unsetEnv(core_auth.METASK_API_KEY_ENV);
    try platform.paths.setEnvUtf8(core_auth.METASK_API_KEY_ENV, "sk-test-runtime-metask-key");

    var failure: Failure = .{ .status = 0, .message = "" };
    const json_bytes = try status(&failure);
    defer allocator.free(json_bytes);

    var parsed = try std.json.parseFromSlice(std.json.Value, a, json_bytes, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return error.TestUnexpectedResult;
    const metask_val = parsed.value.object.get("metask") orelse return error.TestUnexpectedResult;
    if (metask_val != .object) return error.TestUnexpectedResult;
    const api_key_env_val = metask_val.object.get("api_key_env") orelse return error.TestUnexpectedResult;
    if (api_key_env_val != .bool) return error.TestUnexpectedResult;
    try std.testing.expect(api_key_env_val.bool);
}
