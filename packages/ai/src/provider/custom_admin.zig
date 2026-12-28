const std = @import("std");
const json_depth = @import("metacodes-base").util.json_depth;
const pfs = @import("platform").fs;
const pdir = @import("platform").dir;
const ids = @import("ids.zig");
const profile_mod = @import("profile.zig");
const custom_provider = @import("custom_provider.zig");
const config_store = @import("config_store.zig");
const config_doc = @import("config_doc.zig");
const provider_host = @import("host.zig");
const api_key_store = @import("api_key_store.zig");
const provider_oauth = @import("oauth.zig");
const model_listing = @import("model_listing.zig");
const selection_mod = @import("selection.zig");
const registry_mod = @import("registry.zig");

pub const Slug = ids.Slug;
pub const Wire = model_listing.Wire;
pub const AuthScheme = profile_mod.AuthScheme;

pub const MAX_BASE_URL_LEN = 512;
pub const MAX_DISPLAY_NAME_LEN = 128;
pub const no_key_placeholder = "none";

pub fn channelIdFor(wire: Wire) []const u8 {
    return switch (wire) {
        .openai_chat => "openai",
        .openai_responses => "responses",
        .anthropic_messages => "anthropic",
        .gemini_generate_content => "gemini",
        .bedrock_converse => "bedrock",
    };
}

pub fn builtinNamed(name: []const u8) ?[]const u8 {
    for (&registry_mod.BUILTIN_PROFILES) |*profile| {
        if (profile.matchesName(name)) return profile.display_name;
    }
    return null;
}

pub fn parseAuth(text: []const u8) ?AuthScheme {
    if (std.mem.eql(u8, text, "bearer")) return .bearer;
    const rest = if (std.mem.startsWith(u8, text, "header:")) text["header:".len..] else return null;
    const split = std.mem.indexOfScalar(u8, rest, ':');
    const name = if (split) |at| rest[0..at] else rest;
    if (!isHeaderName(name)) return null;
    if (split) |at| return .{ .custom_header = .{ .name = name, .value_prefix = rest[at + 1 ..] } };
    return .{ .api_key_header = name };
}

fn isHeaderName(name: []const u8) bool {
    if (name.len == 0 or name.len > 64) return false;
    for (name) |c| {
        const ok = std.ascii.isAlphanumeric(c) or std.mem.indexOfScalar(u8, "!#$%&'*+-.^_`|~", c) != null;
        if (!ok) return false;
    }
    return true;
}

pub fn defaultAuthFor(wires: []const Wire) ?AuthScheme {
    if (wires.len == 0) return null;
    for (wires) |wire| if (wire != .gemini_generate_content) return null;
    return .{ .custom_header = .{ .name = "x-goog-api-key" } };
}

pub fn copyAuth(arena: std.mem.Allocator, auth: AuthScheme) error{OutOfMemory}!AuthScheme {
    return switch (auth) {
        .bearer => .bearer,
        .api_key_header => |name| .{ .api_key_header = try arena.dupe(u8, name) },
        .custom_header => |custom| .{ .custom_header = .{ .name = try arena.dupe(u8, custom.name), .value_prefix = try arena.dupe(u8, custom.value_prefix) } },
        .signed_adapter => |adapter| .{ .signed_adapter = try arena.dupe(u8, adapter) },
    };
}

pub const BaseUrlProblem = enum { too_long, insecure, credential, encoded, malformed, refused };

pub fn baseUrlProblem(url: []const u8) ?BaseUrlProblem {
    if (url.len > MAX_BASE_URL_LEN) return .too_long;
    const policy: profile_mod.EndpointPolicy = .{};
    policy.validate(url) catch |err| return switch (err) {
        error.InsecureEndpoint => .insecure,
        error.CredentialInEndpoint => .credential,
        error.EncodedEndpointComponent => .encoded,
        error.MalformedEndpoint => .malformed,
        else => .refused,
    };
    return null;
}

pub const KeyEnvProblem = union(enum) {
    length,
    characters,
    request_address,
    reserved,
    shared: struct { provider: []const u8, suggestion: []const u8 },
};

pub fn keyEnvProblem(arena: std.mem.Allocator, host: *const provider_host.Host, name: []const u8, id: []const u8) ?KeyEnvProblem {
    if (name.len == 0 or name.len > 64) return .length;
    for (name, 0..) |c, i| {
        const ok = c == '_' or std.ascii.isAlphabetic(c) or (i > 0 and std.ascii.isDigit(c));
        if (!ok) return .characters;
    }
    if (std.ascii.endsWithIgnoreCase(name, "_URL")) return .request_address;
    if (std.ascii.startsWithIgnoreCase(name, "METACODES_") or std.ascii.startsWithIgnoreCase(name, "METASK_")) return .reserved;
    for (host.registry.profiles.items) |profile| {
        if (profile.id.eqlText(id)) continue;
        for (profile.env_aliases) |alias| {
            if (!std.mem.eql(u8, alias.name, name)) continue;
            return .{ .shared = .{ .provider = profile.display_name, .suggestion = suggestedKeyEnv(arena, id) } };
        }
    }
    return null;
}

pub fn suggestedKeyEnv(arena: std.mem.Allocator, id: []const u8) []const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (id) |c| out.append(arena, if (std.ascii.isAlphanumeric(c)) std.ascii.toUpper(c) else '_') catch return "MY_PROVIDER_API_KEY";
    out.appendSlice(arena, "_API_KEY") catch return "MY_PROVIDER_API_KEY";
    return out.items;
}

pub fn customSection(arena: std.mem.Allocator, text: []const u8) error{InvalidDocument}!?std.json.ObjectMap {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    if (trimmed.len == 0) return null;
    const root = json_depth.parseFromSliceLeaky(std.json.Value, arena, trimmed, .{}) catch return error.InvalidDocument;
    if (root != .object) return error.InvalidDocument;
    const section = root.object.get(config_store.CUSTOM_PROVIDERS_KEY) orelse return null;
    if (section != .object) return error.InvalidDocument;
    return section.object;
}

pub fn entryText(arena: std.mem.Allocator, section: std.json.ObjectMap, id: []const u8) ?[]const u8 {
    const value = section.get(id) orelse return null;
    return json_depth.writeAlloc(arena, value, .{}) catch null;
}

pub fn buildHost(gpa: std.mem.Allocator, file: *const config_store.Store) ?*provider_host.Host {
    const host = provider_host.Host.create(gpa) catch return null;
    host.adoptDurableState(file);
    return host;
}

pub fn storedOrigins(arena: std.mem.Allocator, entry_json: []const u8) []const []const u8 {
    const root = json_depth.parseFromSliceLeaky(std.json.Value, arena, entry_json, .{}) catch return &.{};
    if (root != .object) return &.{};
    const channels = root.object.get("channels") orelse return &.{};
    if (channels != .array) return &.{};
    var out: std.ArrayList([]const u8) = .empty;
    for (channels.array.items) |channel| {
        if (channel != .object) continue;
        const base = channel.object.get("base_url") orelse continue;
        if (base != .string) continue;
        out.append(arena, originOf(base.string)) catch break;
    }
    return out.items;
}

pub fn newOrigin(old: []const []const u8, new_urls: []const []const u8) ?[]const u8 {
    for (new_urls) |url| {
        const origin = originOf(url);
        const known = for (old) |existing| {
            if (std.ascii.eqlIgnoreCase(existing, origin)) break true;
        } else false;
        if (!known) return origin;
    }
    return null;
}

pub fn originOf(url: []const u8) []const u8 {
    const after_scheme = (std.mem.indexOf(u8, url, "://") orelse return url) + 3;
    const end = std.mem.indexOfScalarPos(u8, url, after_scheme, '/') orelse url.len;
    return url[0..end];
}

pub const Check = struct {
    gpa: std.mem.Allocator,
    rule: Rule,
    before: Stages,
    failed: ?Failure = null,

    pub const Rule = enum { must_load, may_go };
    pub const Failure = struct { stage: []const u8, err: anyerror };

    pub fn init(gpa: std.mem.Allocator, before_text: []const u8, rule: Rule) Check {
        return .{ .gpa = gpa, .rule = rule, .before = stagesOf(gpa, before_text) };
    }

    pub fn validator(self: *Check) config_store.Validator {
        return .{ .ctx = @ptrCast(self), .validateFn = judge };
    }

    fn judge(ctx: *anyopaque, text: []const u8) anyerror!void {
        const self: *Check = @ptrCast(@alignCast(ctx));
        const after = stagesOf(self.gpa, text);
        if (after.custom) |err| if (self.rule == .must_load or self.before.custom == null) {
            self.failed = .{ .stage = "custom_providers", .err = err };
            return err;
        };
        if (after.catalogs) |err| if (self.before.catalogs == null) {
            self.failed = .{ .stage = "provider_catalogs", .err = err };
            return err;
        };
        if (after.providers) |err| if (self.before.providers == null) {
            self.failed = .{ .stage = "providers", .err = err };
            return err;
        };
    }
};

const Stages = struct {
    custom: ?anyerror = null,
    catalogs: ?anyerror = null,
    providers: ?anyerror = null,
};

fn stagesOf(gpa: std.mem.Allocator, text: []const u8) Stages {
    const host = provider_host.Host.create(gpa) catch return .{ .custom = error.OutOfMemory };
    defer host.destroy();
    var out: Stages = .{};
    host.adoptCustomProviders(text) catch |err| {
        out.custom = err;
    };
    host.ingestConfiguredCatalogs(text) catch |err| {
        out.catalogs = err;
    };
    var document = config_doc.parse(gpa, text) catch |err| {
        out.providers = err;
        return out;
    };
    defer document.deinit();
    host.applyProviderConfiguration(&document) catch |err| {
        out.providers = err;
    };
    return out;
}

pub fn keyPath(arena: std.mem.Allocator, state_root: []const u8, id: Slug) error{OutOfMemory}!?[]const u8 {
    return api_key_store.pathFor(arena, state_root, id) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.NoHome => null,
    };
}

pub fn loginPath(arena: std.mem.Allocator, state_root: []const u8, id: Slug) error{OutOfMemory}!?[]const u8 {
    const session = provider_oauth.Session.initHome(arena, state_root, id) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    return session.path;
}

pub fn fileExists(arena: std.mem.Allocator, path: ?[]const u8) error{OutOfMemory}!bool {
    const value = path orelse return false;
    return pfs.exists(try arena.dupeZ(u8, value));
}

pub const Removal = struct {
    definition: bool = false,
    settings: bool = false,
    default_forgotten: bool = false,
    key: bool = false,
    key_left: bool = false,
    login: bool = false,
    login_left: bool = false,
    revision: ?config_store.ConfigRevision = null,
};

pub const RemoveError = error{
    NotConfigured,
    Rejected,
    RevisionConflict,
    LockBusy,
    ConfigUnavailable,
    OutOfMemory,
};

pub fn removeProvider(gpa: std.mem.Allocator, state_root: []const u8, id: Slug, expected: ?config_store.ConfigRevision) RemoveError!Removal {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var file = config_store.Store.initHome(gpa, state_root) catch return error.ConfigUnavailable;
    defer file.deinit();
    const text = file.readText() catch return error.ConfigUnavailable;
    defer gpa.free(text);
    const section = customSection(arena, text) catch return error.ConfigUnavailable;
    const defined = if (section) |object| object.get(id.slice()) != null else false;
    var document = file.load() catch return error.ConfigUnavailable;
    defer document.deinit();
    const settings = document.provider(id) != null;
    const stored_key = try fileExists(arena, try keyPath(arena, state_root, id));
    const stored_login = try fileExists(arena, try loginPath(arena, state_root, id));
    if (!defined and !settings and !stored_key and !stored_login) return error.NotConfigured;

    var forget: ?config_doc.RuntimeSelection = null;
    if (document.global_selection) |chosen| if (buildHost(gpa, &file)) |host| {
        defer host.destroy();
        if (selection_mod.resolve(host.kernel.catalogSnapshot(), chosen)) |resolution| {
            if (resolution.primary().provider_id.eql(id)) forget = chosen;
        } else |_| {}
    };

    var out: Removal = .{ .definition = defined };
    if (defined or settings or forget != null) {
        var check = Check.init(gpa, text, .may_go);
        const removed = config_store.removeCustomProviderExpecting(&file, id, forget, check.validator(), expected) catch |err| return switch (err) {
            error.Rejected => error.Rejected,
            error.RevisionConflict => error.RevisionConflict,
            error.LockBusy => error.LockBusy,
            error.OutOfMemory => error.OutOfMemory,
            else => error.ConfigUnavailable,
        };
        out.settings = removed.settings;
        out.default_forgotten = removed.default_forgotten;
        out.revision = removed.result.config_revision;
    } else if (expected) |wanted| {
        if (wanted.value() != document.config_revision.value()) return error.RevisionConflict;
    }
    const credentials = forgetCredentials(gpa, state_root, id, stored_key);
    out.key = credentials.key;
    out.key_left = credentials.key_left;
    out.login = credentials.login;
    out.login_left = credentials.login_left;
    return out;
}

pub const Credentials = struct {
    key: bool = false,
    key_left: bool = false,
    login: bool = false,
    login_left: bool = false,
};

pub fn forgetCredentials(gpa: std.mem.Allocator, state_root: []const u8, id: Slug, stored_key: bool) Credentials {
    var out: Credentials = .{};
    if (stored_key) {
        if (api_key_store.remove(gpa, state_root, id)) |gone| {
            out.key = gone;
        } else |_| out.key_left = true;
    }
    if (provider_oauth.Session.removeStored(gpa, state_root, id)) |gone| {
        out.login = gone;
    } else |_| out.login_left = true;
    return out;
}

pub const Leftover = struct {
    id: []const u8,
    key: ?[]const u8,
    login: ?[]const u8,
};

pub fn leftovers(arena: std.mem.Allocator, state_root: []const u8, defined: []const profile_mod.ProviderProfile) error{OutOfMemory}![]const Leftover {
    const placeholder = Slug.lit("leftover");
    var dirs: [2]?[]const u8 = .{ null, null };
    if (try keyPath(arena, state_root, placeholder)) |path| dirs[0] = std.fs.path.dirname(path);
    if (try loginPath(arena, state_root, placeholder)) |path| dirs[1] = std.fs.path.dirname(path);
    var names: std.ArrayList([]const u8) = .empty;
    for (dirs) |maybe_dir| {
        const dir = maybe_dir orelse continue;
        var it = pdir.open((try arena.dupeZ(u8, dir)).ptr) orelse continue;
        defer pdir.close(&it);
        while (pdir.next(&it)) |entry| {
            if (!std.mem.endsWith(u8, entry.name, ".json")) continue;
            const name = entry.name[0 .. entry.name.len - ".json".len];
            _ = Slug.parse(name) catch continue;
            if (builtinNamed(name) != null) continue;
            for (defined) |*profile| {
                if (profile.id.eqlText(name)) break;
            } else {
                for (names.items) |seen| {
                    if (std.mem.eql(u8, seen, name)) break;
                } else try names.append(arena, try arena.dupe(u8, name));
            }
        }
    }
    std.mem.sort([]const u8, names.items, {}, lessThan);
    var found: std.ArrayList(Leftover) = .empty;
    for (names.items) |name| {
        const id = Slug.parse(name) catch continue;
        const login_at = try loginPath(arena, state_root, id);
        const key_at = try keyPath(arena, state_root, id);
        const login: ?[]const u8 = if (try fileExists(arena, login_at)) login_at else null;
        const key: ?[]const u8 = if (try fileExists(arena, key_at)) key_at else null;
        if (key == null and login == null) continue;
        try found.append(arena, .{ .id = name, .key = key, .login = login });
    }
    return found.items;
}

fn lessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

const testing = std.testing;

test "auth arguments parse to what the schema stores" {
    try testing.expect(parseAuth("bearer").? == .bearer);
    try testing.expectEqualStrings("x-api-key", parseAuth("header:x-api-key").?.api_key_header);
    const prefixed = parseAuth("header:X-Relay-Token:Token ").?;
    try testing.expectEqualStrings("X-Relay-Token", prefixed.custom_header.name);
    try testing.expectEqualStrings("Token ", prefixed.custom_header.value_prefix);
    try testing.expect(parseAuth("header:") == null);
    try testing.expect(parseAuth("header:bad name") == null);
    try testing.expect(parseAuth("query:key") == null);
    try testing.expect(defaultAuthFor(&.{.gemini_generate_content}) != null);
    try testing.expect(defaultAuthFor(&.{ .gemini_generate_content, .openai_chat }) == null);
}

test "an endpoint and a key variable are refused by kind" {
    try testing.expect(baseUrlProblem("https://relay.example.com/v1") == null);
    try testing.expect(baseUrlProblem("http://127.0.0.1:11434/v1") == null);
    try testing.expectEqual(BaseUrlProblem.insecure, baseUrlProblem("http://relay.example.com/v1").?);
    try testing.expectEqual(BaseUrlProblem.credential, baseUrlProblem("https://user:pw@relay.example.com/v1").?);
    try testing.expectEqual(BaseUrlProblem.encoded, baseUrlProblem("https://relay.example.com/a%2fb").?);
    try testing.expect(baseUrlProblem("relay.example.com/v1") != null);

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqualStrings("MY_RELAY_API_KEY", suggestedKeyEnv(arena, "my-relay"));
    const host = try provider_host.Host.create(testing.allocator);
    defer host.destroy();
    try testing.expect(keyEnvProblem(arena, host, "MY_RELAY_API_KEY", "my-relay") == null);
    try testing.expect(keyEnvProblem(arena, host, "1KEY", "my-relay").? == .characters);
    try testing.expect(keyEnvProblem(arena, host, "RELAY_URL", "my-relay").? == .request_address);
    try testing.expect(keyEnvProblem(arena, host, "METACODES_KEY", "my-relay").? == .reserved);
    try testing.expect(keyEnvProblem(arena, host, "DEEPSEEK_API_KEY", "my-relay").? == .shared);
}

test "a stored key never meets an address it was not stored for" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const old = storedOrigins(arena,
        \\{"channels":[{"id":"openai","base_url":"https://relay.example.com/v1","protocol":"openai_chat"},
        \\ {"id":"bad"},{"id":"also-bad","base_url":7}]}
    );
    try testing.expectEqual(@as(usize, 1), old.len);
    try testing.expectEqualStrings("https://relay.example.com", old[0]);
    try testing.expect(newOrigin(old, &.{ "https://relay.example.com/v2", "https://RELAY.example.com" }) == null);
    try testing.expectEqualStrings("https://other.example.com", newOrigin(old, &.{"https://other.example.com/v1"}).?);
    for ([_][]const u8{ "{oops", "[1]", "{\"channels\":\"oops\"}", "{}" }) |text| {
        try testing.expectEqual(@as(usize, 0), storedOrigins(arena, text).len);
    }
}

test "the ids and aliases metacodes ships are not a custom provider's" {
    try testing.expect(builtinNamed("openai") != null);
    try testing.expect(builtinNamed("google") != null);
    try testing.expect(builtinNamed("my-relay") == null);
}

test "storedOrigins ignores a document nested 300 levels deep" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const deep = try json_depth.nested(arena, "{\"channels\":[{\"id\":\"openai\",\"base_url\":\"https://relay.example.com/v1\"}],\"x\":", 300, "}");
    try testing.expectEqual(@as(usize, 0), storedOrigins(arena, deep).len);
}

test "Check rejects colliding custom provider aliases" {
    const colliding =
        \\{"custom_providers": {
        \\  "alpha": {"aliases": ["shared"],
        \\            "channels": [{"id":"c","base_url":"https://a.example.com/v1","protocol":"openai_chat"}],
        \\            "models": [{"request_model_id":"m-a"}]},
        \\  "beta": {"aliases": ["shared"],
        \\           "channels": [{"id":"c","base_url":"https://b.example.com/v1","protocol":"openai_chat"}],
        \\           "models": [{"request_model_id":"m-b"}]}}}
    ;
    var check = Check.init(testing.allocator, "{}", .must_load);
    const v = check.validator();
    try testing.expectError(error.InvalidDocument, v.validateFn(v.ctx, colliding));
    try testing.expectEqualStrings("custom_providers", check.failed.?.stage);
}
