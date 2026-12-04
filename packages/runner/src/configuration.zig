const std = @import("std");
const pfs = @import("metacodes-internal").platform.fs;
const state_env_mod = @import("app/state_env.zig");
const route_state_mod = @import("app/route_state.zig");
const provider_host = @import("metacodes-internal").provider.host;
const provider_config_store = @import("metacodes-internal").provider.config_store;
const provider_config_doc = @import("metacodes-internal").provider.config_doc;
const openrouter_login = @import("metacodes-internal").api.openrouter_login;
const openrouter_catalog = @import("metacodes-internal").api.openrouter_catalog;
const types = @import("metacodes-internal").types;
const provider_profile = @import("metacodes-internal").provider.profile;
const provider_oauth_mod = @import("metacodes-internal").provider.oauth;
const oauth_exchange_mod = @import("metacodes-internal").api.oauth_exchange;

pub const resolvePreview = @import("metacodes-internal").core.file_config.resolvePreview;

/// Set once the configuration warning has been shown.
pub var startup_warning_reported: bool = false;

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
    if (host.startup_warning) |why| {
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
    var shadowed_buf: [256]u8 = undefined;
    if (host.shadowedNotice(&shadowed_buf)) |notice| {
        if (!shadowed_notice_reported) {
            shadowed_notice_reported = true;
            std.debug.print("warning: {s}\n", .{notice});
        }
    }
    return host;
}

/// Set once the notice about a configuration entry that names a built-in
/// provider has been shown.
pub var shadowed_notice_reported: bool = false;

pub fn hostRoot() []const u8 {
    const resolved = @import("metacodes-internal").util.state_root.resolve() catch return "";
    return resolved.path;
}
pub fn loadLocalConfig(gpa: std.mem.Allocator, arena: std.mem.Allocator, state_root: []const u8) state_env_mod.Loaded {
    const allowlist: state_env_mod.Allowlist = if (state_env_mod.exists(state_root)) localConfigAllowlist(arena) else .{};
    return state_env_mod.load(gpa, state_root, allowlist) catch {
        std.debug.print("error: out of memory while reading {s}{c}{s}\n", .{ state_root, std.fs.path.sep, state_env_mod.file_name });
        std.process.exit(2);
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
