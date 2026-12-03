const std = @import("std");
const harness = @import("harness");
const core = @import("test_core");
const runner = @import("test_runner");
const ppaths = @import("platform").paths;
const pfs = @import("platform").fs;

const Slug = core.provider_ids.Slug;
const provider_login = core.api_provider_login;
const key_store = core.provider_api_key_store;

const MODELS_OK = "{\"object\":\"list\",\"data\":[{\"id\":\"glm-5.3\"}]}";
const KIMI_MODELS_OK = "{\"object\":\"list\",\"data\":[{\"id\":\"k3.1-pro\",\"context_length\":262144}]}";
const SUBSCRIPTION_KEY = "sk-kimi-test-subscription";

const EnvGuard = struct {
    allocator: std.mem.Allocator,
    name: [*:0]const u8,
    previous: ?[:0]u8,

    fn set(allocator: std.mem.Allocator, name: [*:0]const u8, value: ?[*:0]const u8) !EnvGuard {
        const previous = if (std.c.getenv(name)) |raw| try allocator.dupeZ(u8, std.mem.span(raw)) else null;
        if (value) |v| ppaths.setEnv(name, v) else ppaths.unsetEnv(name);
        return .{ .allocator = allocator, .name = name, .previous = previous };
    }

    fn restore(self: *EnvGuard) void {
        if (self.previous) |previous| {
            ppaths.setEnv(self.name, previous.ptr);
            self.allocator.free(previous);
        } else {
            ppaths.unsetEnv(self.name);
        }
        self.* = undefined;
    }
};

const cleared_variables = [_][*:0]const u8{
    "ZAI_API_KEY",
    "GLM_API_KEY",
    "Z_AI_API_KEY",
    "OPENAI_API_KEY",
    "GEMINI_API_KEY",
    "GOOGLE_API_KEY",
    "DASHSCOPE_API_KEY",
    "MINIMAX_API_KEY",
    "MOONSHOT_API_KEY",
    "KIMI_CODE_API_KEY",
    "KIMI_API_KEY",
    "METASK_API_KEY",
    "METASK_GATEWAY_URL",
    "METACODES_PROVIDER",
    "METACODES_BASE_URL",
    "METACODES_KEY_CHECK_URL",
    "METACODES_CONFIG_FILE",
    "METACODES_OPENAI_PROTOCOL",
};

const Case = struct {
    arena: std.heap.ArenaAllocator,
    tmp: std.testing.TmpDir,
    root_buf: [std.fs.max_path_bytes]u8,
    root: []const u8,
    guards: [cleared_variables.len + 4]EnvGuard,
    guard_count: usize,

    fn init(self: *Case) !void {
        self.arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        self.tmp = std.testing.tmpDir(.{});
        self.guard_count = 0;
        self.root = self.root_buf[0..try self.tmp.dir.realPath(std.testing.io, &self.root_buf)];
        for (cleared_variables) |name| try self.setEnv(name, null);
        try self.setEnv("HOME", (try self.arena.allocator().dupeZ(u8, self.root)).ptr);
        try self.setEnv("METACODES_NO_PROBE", "1");
        try self.setEnv("METACODES_KG_AUTOSTART", "0");
    }

    fn setEnv(self: *Case, name: [*:0]const u8, value: ?[*:0]const u8) !void {
        for (self.guards[0..self.guard_count]) |*guard| {
            if (std.mem.orderZ(u8, guard.name, name) == .eq) {
                if (value) |v| ppaths.setEnv(name, v) else ppaths.unsetEnv(name);
                return;
            }
        }
        self.guards[self.guard_count] = try EnvGuard.set(self.arena.allocator(), name, value);
        self.guard_count += 1;
    }

    fn deinit(self: *Case) void {
        var index = self.guard_count;
        while (index > 0) {
            index -= 1;
            self.guards[index].restore();
        }
        self.tmp.cleanup();
        self.arena.deinit();
    }

    fn originOf(self: *Case, server: *harness.MockServer) ![]const u8 {
        const url = try server.urlOwned(self.arena.allocator());
        return url[0 .. url.len - "/v1/messages".len];
    }

    fn checkAt(self: *Case, server: *harness.MockServer) !void {
        const check = try std.fmt.allocPrintSentinel(self.arena.allocator(), "{s}/api/coding/paas/v4/models", .{try self.originOf(server)}, 0);
        try self.setEnv("METACODES_KEY_CHECK_URL", check.ptr);
    }

    fn codingBase(self: *Case, server: *harness.MockServer) ![]const u8 {
        return std.fmt.allocPrint(self.arena.allocator(), "{s}/coding/v1", .{try self.originOf(server)});
    }

    fn secretFor(self: *Case, name: [:0]const u8) ![]u8 {
        const argv = [_][*:0]const u8{ "metacodes", "--provider", name.ptr };
        var config = runner.startup.parseArgsForTest(&argv, self.arena.allocator(), noHelp);
        try std.testing.expect(config.parse_error == null);
        config.state_root = self.root;
        return (try runner.startup.resolveProviderScopedCredential(std.testing.allocator, config, name)).secret;
    }
};

fn noHelp() void {}

fn requestLine(captured: harness.CapturedRequest) []const u8 {
    const end = std.mem.indexOf(u8, captured.raw, "\r\n") orelse captured.raw.len;
    return captured.raw[0..end];
}

fn headerValue(captured: harness.CapturedRequest, name: []const u8) ?[]const u8 {
    var lines = std.mem.splitSequence(u8, captured.raw, "\r\n");
    while (lines.next()) |line| {
        if (line.len == 0) break;
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        if (!std.ascii.eqlIgnoreCase(std.mem.trim(u8, line[0..colon], " "), name)) continue;
        return std.mem.trim(u8, line[colon + 1 ..], " ");
    }
    return null;
}

/// A vendor `/login <id>` now guides to a key page, and where its requests
/// (so its key check) carry the key.
const GuidedVendor = struct {
    id: []const u8,
    /// The page the default channel's region leads to.
    page: []const u8,
    header: []const u8,
    prefix: []const u8 = "",
};

const GUIDED_VENDORS = [_]GuidedVendor{
    .{ .id = "openai", .page = "platform", .header = "authorization", .prefix = "Bearer " },
    // Gemini reads `x-goog-api-key`; a bearer token is an OAuth token to it.
    .{ .id = "gemini", .page = "aistudio", .header = "x-goog-api-key" },
    .{ .id = "qwen", .page = "cn", .header = "authorization", .prefix = "Bearer " },
    .{ .id = "minimax", .page = "cn", .header = "authorization", .prefix = "Bearer " },
    .{ .id = "kimi", .page = "cn", .header = "authorization", .prefix = "Bearer " },
};

test "L2 key login (phase 2): OpenAI, Gemini, Qwen, MiniMax and Kimi check a pasted key where their requests carry it, and store it as theirs" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const allocator = case.arena.allocator();
    var io_runtime = @import("platform").signal.threadedIo(allocator, .{});
    defer io_runtime.deinit();
    var registry = try core.provider_registry.ProviderRegistry.initWithBuiltins(std.testing.allocator);
    defer registry.deinit();

    for (GUIDED_VENDORS) |vendor| {
        errdefer std.debug.print("vendor: {s}\n", .{vendor.id});
        var server = try harness.MockServer.start(MODELS_OK, 0);
        defer server.stop();
        try case.checkAt(server);
        const profile = registry.find(vendor.id).?;
        const key = try std.fmt.allocPrint(allocator, "guided-{s}-key", .{vendor.id});
        const prepared = try provider_login.prepareApiKey(profile, null, profile.default_channel, key, .{ .state_root = case.root });
        try std.testing.expectEqualStrings(vendor.page, prepared.page.id.slice());
        _ = try prepared.run(std.testing.allocator, io_runtime.io(), core.api_oauth_login.stderrNotify(), null);

        const captured = server.lastRequest() orelse return error.NoRequestCaptured;
        try std.testing.expectEqualStrings("GET /api/coding/paas/v4/models HTTP/1.1", requestLine(captured));
        const expected = try std.fmt.allocPrint(allocator, "{s}{s}", .{ vendor.prefix, key });
        try std.testing.expectEqualStrings(expected, headerValue(captured, vendor.header) orelse "");
        // The key goes in one place only.
        if (!std.mem.eql(u8, vendor.header, "authorization")) try std.testing.expect(headerValue(captured, "authorization") == null);
        // The check says it is metacodes, as every request does
        // (`http_connection.user_agent`), not std's `zig/<version>`.
        try std.testing.expectEqualStrings("metacodes/" ++ core.VERSION, headerValue(captured, "user-agent") orelse "");

        var stored = (try key_store.load(std.testing.allocator, case.root, try Slug.parse(vendor.id))).?;
        defer stored.deinit();
        try std.testing.expectEqualStrings(key, stored.secret);
        try std.testing.expectEqual(core.provider_credential.CredentialKind.api_key, stored.kind);
        try std.testing.expectEqualStrings(vendor.page, stored.page.?);
    }
}

test "L2 key login (phase 2): Gemini's 400 API_KEY_INVALID refuses the key; that 400 from a bearer vendor, or a 400 for another reason, only fails the check" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    var io_runtime = @import("platform").signal.threadedIo(case.arena.allocator(), .{});
    defer io_runtime.deinit();
    var registry = try core.provider_registry.ProviderRegistry.initWithBuiltins(std.testing.allocator);
    defer registry.deinit();
    const run = struct {
        fn key(root: []const u8, io: std.Io, profile: *const core.provider_profile.ProviderProfile) !void {
            const prepared = try provider_login.prepareApiKey(profile, null, profile.default_channel, "guided-wrong-key", .{ .state_root = root });
            _ = try prepared.run(std.testing.allocator, io, core.api_oauth_login.stderrNotify(), null);
        }
    };

    // Google's answer to a made-up key on the model listing (2026-11-17).
    var refused = try harness.MockServer.startRepeatingStatus(
        "{\"error\":{\"code\":400,\"message\":\"API key not valid. Please pass a valid API key.\",\"status\":\"INVALID_ARGUMENT\"," ++
            "\"details\":[{\"@type\":\"type.googleapis.com/google.rpc.ErrorInfo\",\"reason\":\"API_KEY_INVALID\",\"domain\":\"googleapis.com\"}]}}",
        "HTTP/1.1 400 Bad Request",
        "",
    );
    defer refused.stop();
    try case.checkAt(refused);
    try std.testing.expectError(error.KeyRefused, run.key(case.root, io_runtime.io(), registry.find("gemini").?));
    try std.testing.expect(try key_store.load(std.testing.allocator, case.root, Slug.lit("gemini")) == null);
    // The same 400 from a vendor that does not word refusals that way says
    // nothing about the key.
    try std.testing.expectError(error.KeyCheckFailed, run.key(case.root, io_runtime.io(), registry.find("qwen").?));
    try std.testing.expect(try key_store.load(std.testing.allocator, case.root, Slug.lit("qwen")) == null);

    // Gemini's 400 for an unsupported location is not about the key either.
    var located = try harness.MockServer.startRepeatingStatus(
        "{\"error\":{\"code\":400,\"message\":\"User location is not supported for the API use.\",\"status\":\"FAILED_PRECONDITION\"}}",
        "HTTP/1.1 400 Bad Request",
        "",
    );
    defer located.stop();
    try case.checkAt(located);
    try std.testing.expectError(error.KeyCheckFailed, run.key(case.root, io_runtime.io(), registry.find("gemini").?));
    try std.testing.expect(try key_store.load(std.testing.allocator, case.root, Slug.lit("gemini")) == null);

    // A key in its own header follows no redirect either: the host the 302
    // names never sees it.
    var target = try harness.MockServer.start(MODELS_OK, 0);
    defer target.stop();
    const location = try std.fmt.allocPrint(case.arena.allocator(), "location: http://localhost:{d}/api/coding/paas/v4/models\r\n", .{target.port});
    var redirect = try harness.MockServer.startRepeatingStatus("", "HTTP/1.1 302 Found", location);
    defer redirect.stop();
    try case.checkAt(redirect);
    try std.testing.expectError(error.KeyCheckFailed, run.key(case.root, io_runtime.io(), registry.find("gemini").?));
    try std.testing.expectEqualStrings("guided-wrong-key", headerValue(redirect.lastRequest().?, "x-goog-api-key").?);
    try std.testing.expectEqual(@as(usize, 0), target.requestCount());
}

test "L2 Kimi Code key login: checked on the subscription's model list, stored 0600 for Kimi Code only" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    var check = try harness.MockServer.start(KIMI_MODELS_OK, 0);
    defer check.stop();
    const check_url = try std.fmt.allocPrintSentinel(case.arena.allocator(), "{s}/models", .{try case.codingBase(check)}, 0);
    try case.setEnv("METACODES_KEY_CHECK_URL", check_url.ptr);

    var registry = try core.provider_registry.ProviderRegistry.initWithBuiltins(std.testing.allocator);
    defer registry.deinit();
    const profile = registry.find("kimi-code") orelse return error.KimiCodeNotRegistered;
    // The page the dialog offers first for the default channel.
    try std.testing.expectEqualStrings("cn", profile.defaultKeyPage(profile.default_channel).?.id.slice());
    try std.testing.expectEqualStrings("https://api.kimi.com/coding/v1/models", profile.keyPage("cn").?.check_url.?);

    var io_runtime = @import("platform").signal.threadedIo(case.arena.allocator(), .{});
    defer io_runtime.deinit();
    const prepared = try provider_login.prepareApiKey(profile, "cn", null, " " ++ SUBSCRIPTION_KEY ++ "\n", .{ .state_root = case.root });
    _ = try prepared.run(std.testing.allocator, io_runtime.io(), core.api_oauth_login.stderrNotify(), null);

    const captured = check.lastRequest() orelse return error.NoRequestCaptured;
    try std.testing.expectEqualStrings("GET /coding/v1/models HTTP/1.1", requestLine(captured));
    try std.testing.expectEqualStrings("Bearer " ++ SUBSCRIPTION_KEY, (headerValue(captured, "authorization") orelse return error.NoAuthorizationHeader));

    const kimi_code = Slug.lit("kimi-code");
    var stored = (try key_store.load(std.testing.allocator, case.root, kimi_code)) orelse return error.KeyNotStored;
    defer stored.deinit();
    try std.testing.expectEqualStrings(SUBSCRIPTION_KEY, stored.secret);
    try std.testing.expectEqual(core.provider_credential.CredentialKind.kimi_code_api_key, stored.kind);
    try std.testing.expectEqualStrings("cn", stored.page.?);

    const path = try key_store.pathFor(case.arena.allocator(), case.root, kimi_code);
    try std.testing.expect(std.mem.endsWith(u8, path, "/keys/kimi-code.json"));
    if (@import("builtin").os.tag != .windows) {
        const path_z = try case.arena.allocator().dupeZ(u8, path);
        const fd = try pfs.openZ(path_z, .{ .ACCMODE = .RDONLY }, 0);
        defer pfs.close(fd);
        try std.testing.expectEqual(@as(u32, 0o600), (try pfs.fileInfo(fd)).mode & 0o777);
    }

    // The stored key starts Kimi Code with no variable set, and only Kimi Code.
    const secret = try case.secretFor("kimi-code");
    defer std.testing.allocator.free(secret);
    try std.testing.expectEqualStrings(SUBSCRIPTION_KEY, secret);
    try std.testing.expectError(error.MissingCredentials, case.secretFor("kimi"));
    try std.testing.expect(try key_store.load(std.testing.allocator, case.root, Slug.lit("kimi")) == null);
}
