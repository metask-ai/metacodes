const std = @import("std");
const json_depth = @import("metacodes-base").util.json_depth;
const launch = @import("metacodes-base").app.startup;
const pfs = @import("metacodes-internal").platform.fs;
const state_env_mod = @import("app/state_env.zig");
const route_state_mod = @import("app/route_state.zig");
const provider_host = @import("metacodes-internal").provider.host;
const provider_config_store = @import("metacodes-internal").provider.config_store;
const provider_config_doc = @import("metacodes-internal").provider.config_doc;
const openrouter_login = @import("metacodes-internal").api.openrouter_login;
const openrouter_catalog = @import("metacodes-internal").api.openrouter_catalog;
const types = @import("metacodes-internal").types;
const platform_term = @import("metacodes-internal").platform.terminal;
const provider_ids = @import("metacodes-internal").provider.ids;
const provider_credential = @import("metacodes-internal").provider.credential;
const provider_api_key_store = @import("metacodes-internal").provider.api_key_store;
const provider_profile = @import("metacodes-internal").provider.profile;
const provider_oauth_mod = @import("metacodes-internal").provider.oauth;
const oauth_exchange_mod = @import("metacodes-internal").api.oauth_exchange;

const probe = @import("metacodes-base").app.mcp_probe;
const mcp_startup = @import("metacodes-internal").mcp.startup;
const paths = @import("metacodes-internal").platform.paths;

pub fn checkMcp(arena: std.mem.Allocator, io: std.Io, request: probe.Request) error{OutOfMemory}![]const probe.Result {
    var scratch = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer scratch.deinit();
    var status: mcp_startup.Status = .{};
    const startup = mcp_startup.Startup.begin(scratch.allocator(), &status, .{
        .io = io,
        .state_root = request.state_root,
        .home = paths.homeDir() orelse "",
        .cwd = request.cwd,
        .workspace_root = request.workspace_root,
        .codex_home = paths.codexHomeEnv() orelse "",
        .select = switch (request.select) {
            .all => .all,
            .one => |name| .{ .one = name },
        },
        .server_logs = false,
    }) catch return &.{};
    defer startup.cancelAndJoin();
    startup.join();

    var results: std.ArrayList(probe.Result) = .empty;
    for (startup.jobs) |*job| {
        try results.append(arena, .{
            .outcome = switch (job.result) {
                .kept => continue,
                .pending => .not_checked,
                .connected => |connected| .{ .connected = .{
                    .tool_count = countTools(scratch.allocator(), connected.tools_json),
                    .protocol_version = try arena.dupe(u8, connected.client.protocol_version),
                } },
                .failed => |err| if (err == error.McpAuthRequired)
                    if (configuredAuthorization(job)) .credentials_refused else .login_required
                else
                    .{ .failed = try arena.dupe(u8, mcp_startup.failureDetail(err, job)) },
            },
            .name = try arena.dupe(u8, job.server.name),
        });
    }
    return results.items;
}

fn configuredAuthorization(job: *const mcp_startup.Job) bool {
    return switch (job.server.transport) {
        .http => |http| http.bearer_token_env_var != null or namesAuthorization(http.headers) or namesAuthorization(http.env_headers),
        .stdio => false,
    };
}

fn namesAuthorization(headers: anytype) bool {
    for (headers) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, "authorization")) return true;
    }
    return false;
}

fn countTools(arena: std.mem.Allocator, tools_json: []const u8) usize {
    const root = json_depth.parseFromSliceLeaky(std.json.Value, arena, tools_json, .{}) catch return 0;
    if (root != .object) return 0;
    const tools = root.object.get("tools") orelse return 0;
    return if (tools == .array) tools.array.items.len else 0;
}

pub fn installDefaults(arena: std.mem.Allocator) !launch.InstallDefaults {
    return .{
        .models = state_env_mod.bundled_models_toml,
        .known_models = state_env_mod.known_bundled_models_toml,
        .template = try state_env_mod.renderBuiltinExample(arena),
    };
}

pub fn pendingLocalSetup(root: []const u8, buffer: []u8) ?launch.LocalSetup {
    if (root.len == 0) return null;
    const auth = std.fmt.bufPrintZ(buffer, "{s}{c}auth.json", .{ root, std.fs.path.sep }) catch return null;
    if (pfs.exists(auth.ptr)) return null;
    const path = std.fmt.bufPrintZ(buffer, "{s}{c}{s}", .{ root, std.fs.path.sep, state_env_mod.file_name }) catch return null;
    if (pfs.exists(path.ptr)) return null;
    return .{ .path = path, .example = state_env_mod.example_file_name };
}

pub fn hasUsableSignIn(allocator: std.mem.Allocator, root: []const u8) bool {
    if (root.len == 0) return false;
    if (provider_oauth_mod.Session.initHome(allocator, root, provider_ids.Slug.lit("metask"))) |s| {
        var session = s;
        defer session.deinit();
        if (session.load() catch false) return true;
    } else |_| {}
    if (@import("metacodes-internal").core.auth.loadDefault(allocator, root)) |s| {
        var stored = s;
        defer stored.deinit(allocator);
        const has_key = if (stored.api_key) |k| std.mem.trim(u8, k, " \t\r\n").len > 0 else false;
        if (has_key or stored.oauth != null) return true;
    } else |_| {}
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    const host = provider_host.Host.create(a) catch return false;
    defer host.destroy();
    var store_opt: ?provider_config_store.Store = provider_config_store.Store.initHome(a, root) catch null;
    defer if (store_opt) |*store| store.deinit();
    if (store_opt) |*store| host.adoptDurableState(store);
    for (host.registry.profiles.items) |*profile| {
        if (providerSignInStored(allocator, root, profile)) return true;
        if (provider_api_key_store.load(allocator, root, profile.id) catch null) |k| {
            var stored = k;
            stored.deinit();
            return true;
        }
    }
    if (state_env_mod.exists(root)) {
        const text: ?[]u8 = if (store_opt) |*store| (store.readText() catch null) else null;
        defer if (text) |bytes| a.free(bytes);
        var document: ?provider_config_doc.Document = if (store_opt) |*store| (store.load() catch null) else null;
        defer if (document) |*doc| doc.deinit();
        const allowlist = state_env_mod.allowlistFrom(
            a,
            host.registry.profiles.items,
            if (document) |*doc| doc else null,
            text,
        ) catch state_env_mod.Allowlist{};
        var loaded = state_env_mod.load(allocator, root, allowlist) catch return false;
        defer loaded.deinit();
        if (loaded.key_providers.len > 0) return true;
        for (allowlist.others) |other| {
            if (loaded.get(other) != null) return true;
        }
    }
    return false;
}

/// Set once the configuration warning has been shown.
var startup_warning_reported: bool = false;

/// Build the provider runtime the way a session does: built-in profiles, the
/// user's `custom_providers`, any configured catalogs, the credential pool, and
/// the disabled set.
///
/// One construction path for startup route resolution, credential scoping, and
/// `--check-providers`, because three of them assembling *different subsets*
/// is how `--provider openrouter` came to fail for a provider the dry run
/// happily listed. The caller destroys it.
pub fn buildProviderHost(allocator: std.mem.Allocator) ?*provider_host.Host {
    const host = provider_host.Host.create(allocator) catch return null;
    // `METACODES_OPENROUTER_URL` (development, tests) moves every OpenRouter
    // address, its requests included.
    openrouter_login.applyOriginOverride(host);
    // OpenRouter's models: the listing the last sign-in or refresh kept,
    // whatever its age (no request here).
    _ = openrouter_catalog.adoptKept(host, allocator, hostRoot());
    var store = provider_config_store.Store.initHome(allocator, hostRoot()) catch return host;
    defer store.deinit();
    host.adoptDurableState(&store);
    var shadowed_buf: [256]u8 = undefined;
    printHostNotices(host.startup_warning, host.shadowedNotice(&shadowed_buf));
    return host;
}

pub fn printHostNotices(warning: ?[]const u8, shadowed: ?[]const u8) void {
    if (warning) |why| {
        // Once per process. Startup builds this runtime more than once — route
        // resolution and credential scoping each need one — and repeating the
        // same warning reads as more than one problem.
        if (!startup_warning_reported) {
            startup_warning_reported = true;
            // Without this, a `custom_providers` section that failed to parse
            // surfaces as `unknown provider 'my-relay'` with nothing connecting
            // the two — which is the report this warning exists to prevent.
            std.debug.print(
                "warning: part of <state root>/config.json did not apply ({s}); " ++
                    "run `metacodes --check-providers` for details\n",
                .{why},
            );
        }
    }
    if (shadowed) |notice| {
        if (!shadowed_notice_reported) {
            shadowed_notice_reported = true;
            std.debug.print("warning: {s}\n", .{notice});
        }
    }
}

/// Set once the notice about a configuration entry that names a built-in
/// provider has been shown.
var shadowed_notice_reported: bool = false;

pub fn hostRoot() []const u8 {
    const resolved = @import("metacodes-internal").util.state_root.resolve() catch return "";
    return resolved.path;
}
pub fn loadLocalConfig(gpa: std.mem.Allocator, arena: std.mem.Allocator, state_root: []const u8) state_env_mod.Loaded {
    const allowlist: state_env_mod.Allowlist = if (state_env_mod.exists(state_root)) localConfigAllowlist(arena) else .{};
    return state_env_mod.load(gpa, state_root, allowlist) catch {
        std.debug.print("error: out of memory while reading {s}{c}{s}\n", .{ state_root, std.fs.path.sep, state_env_mod.file_name });
        platform_term.exitProcess(2);
    };
}

/// The names `<state root>/.env` may set, from the provider runtime a
/// session builds (`buildProviderHost`) and the config.json it read.
pub fn localConfigAllowlist(arena: std.mem.Allocator) state_env_mod.Allowlist {
    const host = buildProviderHost(arena) orelse return .{};
    defer host.destroy();
    var store = provider_config_store.Store.initHome(arena, hostRoot()) catch
        return state_env_mod.allowlistFrom(arena, host.registry.profiles.items, null, null) catch .{};
    defer store.deinit();
    const text: ?[]u8 = store.readText() catch null;
    defer if (text) |bytes| arena.free(bytes);
    var document: ?provider_config_doc.Document = store.load() catch null;
    defer if (document) |*value| value.deinit();
    return state_env_mod.allowlistFrom(arena, host.registry.profiles.items, if (document) |*value| value else null, text) catch .{};
}

/// Says once what of `<state root>/.env` is not read: a file that cannot be,
/// and the names it sets that are ignored (never a value). To the log only
/// while the TUI owns the terminal; `metacodes doctor` shows the same.
pub fn warnLocalConfig(allocator: std.mem.Allocator, local: *const state_env_mod.Loaded, to: enum { stderr, log }) void {
    const log = @import("metacodes-internal").util.log;
    const quiet = to == .log;
    const problem: ?[]const u8 = switch (local.status) {
        .unreadable => "cannot be read",
        .not_a_file => "is not a regular file",
        .too_large => "is larger than " ++ std.fmt.comptimePrint("{d}", .{state_env_mod.max_file_bytes / 1024}) ++ " KiB",
        .absent, .read, .no_state_root => null,
    };
    if (problem) |what| {
        if (quiet)
            log.warn("config", "{s} {s}; nothing in it is read", .{ local.path, what })
        else
            std.debug.print("warning: {s} {s}; nothing in it is read\n", .{ local.path, what });
    }
    const summary = (local.ignoredSummary(allocator) catch null) orelse return;
    defer allocator.free(summary);
    if (quiet) log.warn("config", "{s}", .{summary}) else std.debug.print("warning: {s}\n", .{summary});
}

pub fn warnIgnoredConfig(allocator: std.mem.Allocator, state_root: []const u8, to: enum { stderr, log }) void {
    const notice = (@import("metacodes-internal").core.file_config.ignoredNotice(allocator, state_root) catch null) orelse return;
    defer allocator.free(notice);
    if (to == .log)
        @import("metacodes-internal").util.log.warn("config", "{s}", .{notice})
    else
        std.debug.print("warning: {s}\n", .{notice});
}

/// Level 7's other way in, after the sign-in hint: where this install's
/// `.env` is, the template beside it when an install wrote one, and which
/// providers' keys the file holds when it names none of them.
pub fn printLocalConfigHint(local: *const state_env_mod.Loaded, unchosen: []const []const u8) void {
    if (local.path.len == 0) return;
    var template_buf: [std.fs.max_path_bytes + 16]u8 = undefined;
    std.debug.print(local_config_hint, .{
        .path = local.path,
        .template = localTemplateNote(local.path, &template_buf),
        .guide = state_env_mod.guide_url,
    });
    if (unchosen.len == 0) return;
    std.debug.print("{s} holds keys for several providers (", .{local.path});
    for (unchosen, 0..) |id, index| std.debug.print("{s}{s}", .{ if (index == 0) "" else ", ", id });
    std.debug.print(") and names none: add {s}=<id> to choose one.\n", .{state_env_mod.provider_variable});
}

/// The notices said once under the banner, one per line; null when none
/// is set. In `arena` (a notice alone is returned as it is).
pub fn joinNotices(arena: std.mem.Allocator, notices: []const ?[]const u8) ?[]const u8 {
    var first: ?[]const u8 = null;
    var out: std.Io.Writer.Allocating = .init(arena);
    var count: usize = 0;
    for (notices) |maybe| {
        const notice = maybe orelse continue;
        if (count == 0) first = notice;
        if (count > 0) out.writer.writeByte('\n') catch return first;
        out.writer.writeAll(notice) catch return first;
        count += 1;
    }
    return if (count <= 1) first else out.written();
}

/// What the TUI says once under its banner when `.env` holds keys of
/// several providers and names none (#486): which ones, by display name, and
/// that `/model` chooses (`route_state.writeUnchosenLocalNotice`). In `arena`.
pub fn unchosenLocalNotice(arena: std.mem.Allocator, ids: []const []const u8) ?[]const u8 {
    if (ids.len == 0) return null;
    const names = arena.alloc([]const u8, ids.len) catch return null;
    const host = buildProviderHost(arena);
    defer if (host) |built| built.destroy();
    for (ids, names) |id, *name| {
        const profile = if (host) |built| built.registry.find(id) else null;
        name.* = if (profile) |found| (arena.dupe(u8, found.display_name) catch id) else id;
    }
    var out: std.Io.Writer.Allocating = .init(arena);
    route_state_mod.writeUnchosenLocalNotice(&out.writer, names) catch return null;
    return out.written();
}

/// ` (template: <dir>/.env.example)` when that file exists, else "".
fn localTemplateNote(env_path: []const u8, buf: []u8) []const u8 {
    const dir = std.fs.path.dirname(env_path) orelse return "";
    var path_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    const template = std.fmt.bufPrintZ(&path_buf, "{s}{c}{s}", .{ dir, std.fs.path.sep, state_env_mod.example_file_name }) catch return "";
    if (!pfs.exists(template.ptr)) return "";
    return std.fmt.bufPrint(buf, " (template: {s})", .{template}) catch "";
}

/// The other way in after the sign-ins (#486): a provider key in this
/// install's own `<state root>/.env`.
const local_config_hint =
    \\Or use your own provider key: put it in {[path]s}{[template]s}, then start again.
    \\  How to: {[guide]s}
    \\
;

/// True when the selected provider profile is Metask (or none was named).
/// Every other named profile is resolved in its own scope, so a Metask token
/// can never authenticate it.
pub fn selectedProfileIsMetask(config: types.Config) bool {
    // Naming no provider keeps the historical path.
    if (config.provider_profile == null) return true;
    // A named provider always has a resolved id by this point: route
    // resolution runs first and exits on failure. Deliberately not a second
    // registry lookup — a lookup that failed here would silently re-enter the
    // Metask credential path for a non-Metask provider, which is precisely the
    // cross-provider leak this scoping exists to prevent.
    const resolved = config.resolved_provider_id orelse return false;
    return std.mem.eql(u8, resolved, "metask");
}

/// The access token of `profile`'s own OAuth sign-in
/// (`<state root>/oauth/<provider>.json`), refreshed first when it expires
/// within `provider_oauth_mod.REFRESH_MARGIN_SECONDS` (two minutes) or already
/// has, the way a session's turn boundary refreshes it
/// (`App.oauthAccessToken`). Owned; zero it before freeing. Null when the
/// profile declares no OAuth lifecycle, when there is no state root, and
/// when no sign-in is stored. Metask's is its own path
/// (`resolveMetaskBearer`).
pub fn providerSignInToken(
    allocator: std.mem.Allocator,
    state_root: []const u8,
    profile: *const provider_profile.ProviderProfile,
) !?[]u8 {
    if (!signInDeclared(profile)) return null;
    const token_url = profile.oauth_token_url.?;
    var session = provider_oauth_mod.Session.initHome(allocator, state_root, profile.id) catch |err| switch (err) {
        // No state root (no `HOME`, `--state-dir` or `METACODES_HOME`): no
        // sign-in can be stored, so there is none, and the credential help
        // the caller prints for a missing key stands.
        error.NoHome => return null,
        else => return err,
    };
    defer session.deinit();
    if (!(try session.load())) return null;
    var io_runtime = @import("metacodes-internal").platform.signal.threadedIo(allocator, .{});
    defer io_runtime.deinit();
    // The refresh grant presents the client the sign-in recorded.
    var exchange = oauth_exchange_mod.HttpExchange{
        .allocator = allocator,
        .io = io_runtime.io(),
        .endpoint = .{ .token_url = token_url, .client_id = session.clientIdFor(profile.oauth_client_id) },
    };
    return try session.accessToken(@import("metacodes-internal").util.time.nowUnix(), exchange.exchange());
}

/// Whether a start reads `profile`'s own OAuth sign-in at all: it declares a
/// token endpoint and accepts a credential kind an OAuth token serves.
/// Metask's sign-in is its own path (`resolveMetaskBearer`).
fn signInDeclared(profile: *const provider_profile.ProviderProfile) bool {
    if (profile.id.eqlText("metask") or profile.oauth_token_url == null) return false;
    for (profile.accepted_credential_kinds) |kind| {
        if (provider_oauth_mod.servesKind(kind)) return true;
    }
    return false;
}

/// Whether `profile`'s own OAuth sign-in is stored, judged from the file
/// alone: nothing is refreshed and nothing sent, so one at or past its expiry
/// counts too (a start refreshes it, `providerSignInToken`). False wherever
/// that finds none: no sign-in declared, none stored, one that does not
/// parse, no state root.
pub fn providerSignInStored(
    allocator: std.mem.Allocator,
    state_root: []const u8,
    profile: *const provider_profile.ProviderProfile,
) bool {
    if (!signInDeclared(profile)) return false;
    var session = provider_oauth_mod.Session.initHome(allocator, state_root, profile.id) catch return false;
    defer session.deinit();
    return session.load() catch false;
}

pub fn refreshSignedInModels(allocator: std.mem.Allocator, io: std.Io, state_root: []const u8, provider_id: []const u8) !?usize {
    const openrouter = provider_ids.Slug.lit("openrouter");
    if (!openrouter.eqlText(provider_id)) return null;
    var stored = (provider_api_key_store.load(allocator, state_root, openrouter) catch return null) orelse return null;
    defer stored.deinit();
    return try openrouter_catalog.refresh(allocator, io, state_root, stored.secret, null);
}

const startup_view = @import("metacodes-base").app.startup_view;
const KeyEnv = startup_view.KeyEnv;

const keys = @import("metacodes-base").app.provider_keys;

fn keySource(aliases: []const KeyEnv, fallback: ?provider_credential.EnvLookup, kind: enum { any, api_key }) ?startup_view.KeySource {
    for (aliases) |alias| {
        if (kind == .api_key and !std.mem.eql(u8, alias.kind, "api_key")) continue;
        if (alias.set) return .{ .name = alias.name, .local = false };
    }
    const local = fallback orelse return null;
    for (aliases) |alias| {
        if (kind == .api_key and !std.mem.eql(u8, alias.kind, "api_key")) continue;
        if (local.get(alias.name) != null) return .{ .name = alias.name, .local = true };
    }
    return null;
}

pub fn providerKeys(arena: std.mem.Allocator, root: []const u8) keys.Reader {
    return .{ .root = root, .path = localConfigPath(arena, root), .list = listKeys, .probe = probeKey };
}

fn listKeys(arena: std.mem.Allocator, root: []const u8, aliases: []const KeyEnv) error{OutOfMemory}!keys.Listing {
    var file = localKeys(arena, root, aliases);
    defer if (file) |*local| local.deinit();
    const fallback = if (file) |*local| local.lookup() else null;
    const source = keySource(aliases, fallback, .any);
    const entries = try arena.alloc(keys.Listing.Alias, aliases.len);
    for (aliases, entries) |alias, *entry| {
        entry.* = .{
            .name = alias.name,
            .origin = if (alias.set) .shell else if (fallback != null and fallback.?.get(alias.name) != null) .local else .unset,
            .used = source != null and std.mem.eql(u8, source.?.name, alias.name),
        };
    }
    return .{ .aliases = entries, .variable_used = source != null };
}

fn probeKey(arena: std.mem.Allocator, root: []const u8, request: keys.Request) ?keys.Probe {
    switch (request) {
        .variable => |name| {
            if (shellKey(arena, name)) |key| return key;
            var file = localVariable(arena, root, name) orelse return null;
            defer file.deinit();
            return localProbe(arena, &file, name);
        },
        .profile => |profile| {
            const aliases = profile.aliases;
            if (keySource(aliases, null, .api_key)) |source| return shellKey(arena, source.name);
            var local = localKeys(arena, root, aliases);
            if (local) |*file| {
                defer file.deinit();
                if (keySource(aliases, file.lookup(), .api_key)) |source| return localProbe(arena, file, source.name);
            }
            return .{ .stored = profile.stored_path orelse return null };
        },
    }
}

fn shellKey(arena: std.mem.Allocator, name: []const u8) ?keys.Probe {
    const value = (@import("metacodes-internal").platform.paths.envOwnedZ(arena, name) catch return null) orelse return null;
    return .{ .variable = .{ .source = .{ .name = name, .local = false }, .secret = value } };
}

fn localProbe(arena: std.mem.Allocator, file: *const state_env_mod.Loaded, name: []const u8) ?keys.Probe {
    const secret = arena.dupe(u8, file.get(name) orelse return null) catch return null;
    return .{ .variable = .{ .source = .{ .name = name, .local = true }, .secret = secret } };
}

pub fn localOverrides(local: *const state_env_mod.Loaded) keys.Overrides {
    return .{ .ctx = local, .find = localOverride };
}

fn localOverride(ctx: *const anyopaque, _: std.mem.Allocator, aliases: []const KeyEnv) ?keys.Override {
    const local: *const state_env_mod.Loaded = @ptrCast(@alignCast(ctx));
    const source = keySource(aliases, local.lookup(), .any) orelse return null;
    return .{ .name = source.name, .path = if (source.local) local.path else null };
}

pub fn sessionOverride(arena: std.mem.Allocator, root: []const u8, fallback: ?provider_credential.EnvLookup, aliases: []const KeyEnv) ?keys.Override {
    const source = keySource(aliases, fallback, .any) orelse return null;
    return .{ .name = source.name, .path = if (source.local) localConfigPath(arena, root) else null };
}

pub fn localVariable(allocator: std.mem.Allocator, root: []const u8, name: []const u8) ?state_env_mod.Loaded {
    return state_env_mod.load(allocator, root, .{ .others = &.{name} }) catch null;
}

fn localKeys(allocator: std.mem.Allocator, root: []const u8, aliases: []const KeyEnv) ?state_env_mod.Loaded {
    if (aliases.len == 0) return null;
    const names = allocator.alloc([]const u8, aliases.len) catch return null;
    defer allocator.free(names);
    for (aliases, names) |alias, *name| name.* = alias.name;
    return state_env_mod.load(allocator, root, .{ .others = names }) catch null;
}

fn localConfigPath(arena: std.mem.Allocator, root: []const u8) []const u8 {
    if (root.len == 0) return state_env_mod.file_name;
    return std.fs.path.join(arena, &.{ root, state_env_mod.file_name }) catch state_env_mod.file_name;
}

/// What a provider whose server needs no key (Ollama, vLLM started without
/// `--api-key`) stores as its key. A request is bound only with a credential,
/// so a provider without one does not start and `/model` does not list it;
/// such a server ignores the `Authorization` header this is sent in.
const no_key_placeholder = keys.no_key_placeholder;

pub const CommandName = *const fn (std.mem.Allocator) []const u8;

/// A provider-scoped credential and where it came from (the banner says it).
pub const ScopedCredential = struct {
    /// Owned by the caller's allocator; zero it before freeing.
    secret: []u8,
    origin: route_state_mod.CredentialOrigin,
};

/// `resolveProviderScopedSecret`, with the credential's origin.
pub fn resolveProviderScopedCredential(
    allocator: std.mem.Allocator,
    config: types.Config,
    profile_name: []const u8,
    command_name: CommandName,
) !ScopedCredential {
    return resolveProviderScopedCredentialReporting(allocator, config, profile_name, .print_help, command_name);
}

/// What a provider-scoped resolution says when it fails, and how far it goes.
/// `print_help` (`-p`, the CLI) prints the provider's credential help;
/// `quiet` (the TUI's reminder) leaves saying it to the caller. Both end
/// with the provider's own sign-in, refreshed when it is due. `keys_only` (a
/// dry check: the startup order, `login status`) is quiet and stops at the
/// keys, so it never refreshes a sign-in and sends nothing.
pub const CredentialReport = enum { print_help, quiet, keys_only };

pub fn resolveProviderScopedCredentialReporting(
    allocator: std.mem.Allocator,
    config: types.Config,
    profile_name: []const u8,
    report: CredentialReport,
    command_name: CommandName,
) !ScopedCredential {
    const host = buildProviderHost(allocator) orelse return error.UnknownProviderProfile;
    defer host.destroy();
    const profile = host.registry.find(profile_name) orelse return error.UnknownProviderProfile;
    return resolveProfileCredential(allocator, config, profile, report, command_name);
}

/// `resolveProviderScopedCredentialReporting` for a profile already found.
pub fn resolveProfileCredential(
    allocator: std.mem.Allocator,
    config: types.Config,
    profile: *const provider_profile.ProviderProfile,
    report: CredentialReport,
    command_name: CommandName,
) !ScopedCredential {
    const credential_mod = provider_credential;
    const provider_ids_local = provider_ids;

    // The key `login --provider` stored for this provider, in its own file.
    var stored_key = provider_api_key_store.load(allocator, config.state_root, profile.id) catch |err| blk: {
        if (report == .print_help) std.debug.print("warning: the stored key for '{s}' cannot be used ({s}); run `{s} login --provider {s}` again\n", .{ profile.id.slice(), @errorName(err), command_name(allocator), profile.id.slice() });
        break :blk null;
    };
    defer if (stored_key) |*key| key.deinit();

    var process_env = credential_mod.ProcessEnv.init(allocator);
    defer process_env.deinit();

    var reference_buffer: [provider_ids_local.MAX_SLUG_LEN]u8 = undefined;
    const resolved = credential_mod.resolve(.{
        .provider_id = profile.id,
        .accepted_kinds = profile.accepted_credential_kinds,
        .env_aliases = profile.env_aliases,
        .cli_api_key = config.api_key,
        .stored_api_key = if (stored_key) |*key| key.entry() else null,
        .env = process_env.lookup(),
        // `<state root>/.env` (#486), below the process environment.
        .env_fallback = config.credential_env_fallback orelse credential_mod.EnvLookup.empty(),
    }, &reference_buffer) catch |err| {
        // Below every key in the credential order: the provider's own OAuth
        // sign-in (`login --provider`, `/login <provider>`), refreshed first
        // when it expires within two minutes or already has.
        if (err == error.MissingCredentials and report != .keys_only) {
            if (providerSignInToken(allocator, config.state_root, profile)) |found| {
                if (found) |token| return .{ .secret = token, .origin = .sign_in };
            } else |sign_in_err| {
                if (report == .print_help) std.debug.print(
                    "error: the {s} sign-in could not be used ({s}); sign in again: {s} login --provider {s}\n",
                    .{ profile.display_name, @errorName(sign_in_err), command_name(allocator), profile.id.slice() },
                );
                return error.MissingCredentials;
            }
        }
        if (report != .print_help) return err;
        var path_buf: [std.fs.max_path_bytes]u8 = undefined;
        const local_path: []const u8 = if (config.state_root.len == 0) "" else std.fmt.bufPrint(&path_buf, "{s}{c}{s}", .{
            config.state_root, std.fs.path.sep, state_env_mod.file_name,
        }) catch "";
        printProviderCredentialHelp(profile.*, err, command_name(allocator), local_path);
        return err;
    };
    const origin: route_state_mod.CredentialOrigin = switch (resolved.ref.source) {
        .cli, .runtime_fd => .flag,
        .stored => .saved_key,
        // The process environment wins over `.env` (#486): an alias it does
        // not set came from the file.
        .env => if (resolved.alias_used) |name| (if (paths.envIsSet(name)) .environment else .local_config) else .unknown,
        .interactive, .unknown => .unknown,
    };
    return .{ .secret = try allocator.dupe(u8, resolved.secret), .origin = origin };
}

pub fn storedKeyRegion(
    allocator: std.mem.Allocator,
    config: types.Config,
    profile: *const provider_profile.ProviderProfile,
) ?[]const u8 {
    var stored_key = (provider_api_key_store.load(allocator, config.state_root, profile.id) catch return null) orelse return null;
    defer stored_key.deinit();
    const region = profile.keyRegion(stored_key.page) orelse return null;
    var process_env = provider_credential.ProcessEnv.init(allocator);
    defer process_env.deinit();
    var reference_buffer: [provider_ids.MAX_SLUG_LEN]u8 = undefined;
    const resolved = provider_credential.resolve(.{
        .provider_id = profile.id,
        .accepted_kinds = profile.accepted_credential_kinds,
        .env_aliases = profile.env_aliases,
        .cli_api_key = config.api_key,
        .stored_api_key = stored_key.entry(),
        .env = process_env.lookup(),
        .env_fallback = config.credential_env_fallback orelse provider_credential.EnvLookup.empty(),
    }, &reference_buffer) catch return null;
    return if (resolved.ref.source == .stored) region else null;
}

/// `command` is the command the user ran (`invokedCommand`); `local_path`
/// this install's `<state root>/.env` ("" when it has no state root).
fn printProviderCredentialHelp(
    profile: @import("metacodes-internal").provider.profile.ProviderProfile,
    err: anyerror,
    command: []const u8,
    local_path: []const u8,
) void {
    switch (err) {
        error.AmbiguousCredentialAliases => {
            std.debug.print(
                "Conflicting credentials for provider '{s}'.\n" ++
                    "Several accepted environment variables hold different values; unset all but one.\n",
                .{profile.id.slice()},
            );
            if (local_path.len > 0) std.debug.print(
                "When the environment sets none of them, the ones in {s} are read instead and must agree too.\n",
                .{local_path},
            );
            std.debug.print("No token value was printed.\n", .{});
        },
        else => {
            std.debug.print(
                "Authentication required for provider '{s}'.\n",
                .{profile.id.slice()},
            );
            if (profile.api_key_setup) |setup| {
                // A provider the user defined has no page: its key comes from
                // whoever runs it (`KeyPage.url`).
                const opens_page = for (setup.pages) |page| {
                    if (page.url != null) break true;
                } else false;
                if (opens_page) {
                    std.debug.print("  {s} login --provider {s}   (opens the page the key is created on, then stores it)\n", .{ command, profile.id.slice() });
                } else {
                    std.debug.print("  {s} login --provider {s}   (stores a key you paste; for a server that needs none, paste `{s}`)\n", .{ command, profile.id.slice(), no_key_placeholder });
                }
                if (setup.note) |note| std.debug.print("  {s}\n", .{note});
            } else if (profile.declaresInteractiveOAuth() and profile.oauth_client_id != null) {
                std.debug.print("  {s} login --provider {s}   (signs in in the browser, then stores the sign-in)\n", .{ command, profile.id.slice() });
            }
            for (profile.accepted_credential_kinds) |kind| {
                if (profile.canonicalEnvAlias(kind)) |canonical| {
                    std.debug.print("  export {s}=...\n", .{canonical});
                    if (local_path.len > 0) std.debug.print("    or {s}=... in {s} (read when metacodes starts)\n", .{ canonical, local_path });
                }
            }
            // A provider that signs in only (`chatgpt-codex`) takes no key.
            if (profile.takesApiKey()) std.debug.print("  {s} --api-key <key> --provider {s} ...\n", .{ command, profile.id.slice() });
            std.debug.print("No token value was printed.\n", .{});
        },
    }
}

test "countTools ignores a tools document nested 300 levels deep" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const deep = try json_depth.nested(arena, "{\"tools\":[{\"name\":\"t\"}],\"x\":", 300, "}");
    try std.testing.expectEqual(@as(usize, 0), countTools(arena, deep));
}

test "hasUsableSignIn detects auth.json, oauth, keys, and .env without reading empty files as signed in" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(io, &root_buf)];
    const cwd = std.Io.Dir.cwd();

    try std.testing.expect(!hasUsableSignIn(a, ""));
    try std.testing.expect(!hasUsableSignIn(a, root));

    const auth_path = try std.fs.path.join(a, &.{ root, "auth.json" });
    try cwd.writeFile(io, .{ .sub_path = auth_path, .data = "{}" });
    if (@import("builtin").os.tag != .windows) _ = pfs.chmod((try a.dupeZ(u8, auth_path)).ptr, 0o600);
    try std.testing.expect(!hasUsableSignIn(a, root));

    try cwd.writeFile(io, .{ .sub_path = auth_path, .data = "{\"api_key\":\"sk-test-123\"}" });
    if (@import("builtin").os.tag != .windows) _ = pfs.chmod((try a.dupeZ(u8, auth_path)).ptr, 0o600);
    try std.testing.expect(hasUsableSignIn(a, root));
    try cwd.deleteFile(io, auth_path);

    const oauth_dir = try std.fs.path.join(a, &.{ root, "oauth" });
    try cwd.createDirPath(io, oauth_dir);
    const metask_oauth = try std.fs.path.join(a, &.{ oauth_dir, "metask.json" });
    try cwd.writeFile(io, .{
        .sub_path = metask_oauth,
        .data = "{\"access_token\":\"at-1\",\"refresh_token\":\"rt-1\",\"expires_at\":2000000000,\"token_type\":\"Bearer\"}",
    });
    if (@import("builtin").os.tag != .windows) _ = pfs.chmod((try a.dupeZ(u8, metask_oauth)).ptr, 0o600);
    try std.testing.expect(hasUsableSignIn(a, root));
    try cwd.deleteFile(io, metask_oauth);

    const keys_dir = try std.fs.path.join(a, &.{ root, "keys" });
    try cwd.createDirPath(io, keys_dir);
    const or_key = try std.fs.path.join(a, &.{ keys_dir, "openrouter.json" });
    try cwd.writeFile(io, .{
        .sub_path = or_key,
        .data = "{\"schema_version\":1,\"kind\":\"api_key\",\"key\":\"sk-or-test\"}",
    });
    if (@import("builtin").os.tag != .windows) _ = pfs.chmod((try a.dupeZ(u8, or_key)).ptr, 0o600);
    try std.testing.expect(hasUsableSignIn(a, root));
    try cwd.deleteFile(io, or_key);

    const env_path = try std.fs.path.join(a, &.{ root, ".env" });
    try cwd.writeFile(io, .{ .sub_path = env_path, .data = "# comment only\n" });
    try std.testing.expect(!hasUsableSignIn(a, root));
    try cwd.writeFile(io, .{ .sub_path = env_path, .data = "OPENAI_API_KEY=sk-test\n" });
    try std.testing.expect(hasUsableSignIn(a, root));
}
