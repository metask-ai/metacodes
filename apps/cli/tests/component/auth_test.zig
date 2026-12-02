//! L2 component tests for Metask auth resolution.
//!
//! These tests prove declaration -> resolver -> Client request header wiring.

const std = @import("std");
const builtin = @import("builtin");
const harness = @import("harness");
const cc = @import("cc");
const core = @import("test_core");

// 可移植 env 写入走 platform.paths(POSIX setenv / Windows _putenv_s)。
// 保留 POSIX 调用形状的薄壳,免改下面二十多个调用点。
const ppaths = @import("platform").paths;
/// 每进程唯一的 auth fixture 目录 `<tmpRoot>/cc-zig-auth-l2-<pid>`(建好)。
var auth_dir_buf: [512]u8 = undefined;
fn authDir() [:0]const u8 {
    const d = core.util_fs.testing.perPidDir(&auth_dir_buf, "cc-zig-auth-l2");
    _ = @import("platform").fs.mkdir(d.ptr, 0o755);
    return d;
}

/// `<authDir>/<name>.json`,NUL 结尾写进 buf(可直接 setenv / saveToPath)。
fn authPath(buf: []u8, name: []const u8) [:0]const u8 {
    return std.fmt.bufPrintZ(buf, "{s}/{s}.json", .{ authDir(), name }) catch unreachable;
}

fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int {
    _ = overwrite;
    ppaths.setEnv(name, value);
    return 0;
}
fn unsetenv(name: [*:0]const u8) c_int {
    ppaths.unsetEnv(name);
    return 0;
}

const OK_SSE =
    "data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_1\",\"role\":\"assistant\",\"model\":\"x\",\"usage\":{\"input_tokens\":1,\"output_tokens\":1}}}\n\n" ++
    "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"ok\"}}\n\n" ++
    "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
    "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":1}}\n\n" ++
    "data: {\"type\":\"message_stop\"}\n\n";

test "L2 auth: --auth-precedence parses into Config" {
    const a = std.testing.allocator;
    const argv = [_][*:0]const u8{
        "metacodes",
        "--auth-precedence",
        "oauth-first",
    };
    const config = cc.parseArgsForTest(&argv, a);
    try std.testing.expectEqual(core.types_mod.AuthPrecedence.oauth_first, config.auth_precedence);
}

fn drain(resp: *core.client_mod.StreamResponse) !void {
    while (true) {
        const maybe = try resp.next();
        const ev = maybe orelse break;
        switch (ev) {
            .text => |t| std.testing.allocator.free(t),
            else => {},
        }
        if (resp.done) break;
    }
}

fn rawHasAuth(raw: []const u8, expected: []const u8) bool {
    var buf: [256]u8 = undefined;
    const needle = std.fmt.bufPrint(&buf, "authorization: Bearer {s}", .{expected}) catch return false;
    return std.mem.indexOf(u8, raw, needle) != null;
}

test "L2 auth: stored OAuth resolves into Anthropic Authorization header" {
    const a = std.testing.allocator;
    var auth_path_buf: [512]u8 = undefined;
    const auth_path = authPath(&auth_path_buf, "oauth");
    defer core.util_fs.testing.rmrfBestEffort(authDir());
    _ = unsetenv(core.core_auth.METASK_API_KEY_ENV);
    _ = setenv(core.core_auth.AUTH_FILE_ENV, auth_path.ptr, 1);
    defer _ = unsetenv(core.core_auth.AUTH_FILE_ENV);
    defer {
        if (std.heap.c_allocator.dupeZ(u8, auth_path)) |z| {
            @import("platform").fs.unlinkPath(z.ptr) catch {};
            std.heap.c_allocator.free(z);
        } else |_| {}
    }

    var creds = core.core_auth.StoredCredentials{ .oauth = .{
        .access_token = try a.dupe(u8, "oauth-access-l2"),
        .refresh_token = try a.dupe(u8, "oauth-refresh-l2"),
        .expires_at = nowSeconds() + 3600,
    } };
    defer creds.deinit(a);
    try core.core_auth.saveToPath(a, auth_path, creds);

    var resolved = try core.core_auth.resolveCredential(a, "", null, .api_key_first);
    defer resolved.deinit(a);
    try std.testing.expectEqual(core.core_auth.CredentialSource.stored_oauth, resolved.source);

    var srv = try harness.MockServer.start(OK_SSE, 0);
    defer srv.stop();
    const url = try srv.urlOwned(a);
    defer a.free(url);

    var io_runtime = @import("platform").signal.threadedIo(a, .{});
    defer io_runtime.deinit();
    var client = core.client_mod.Client.initWithBaseUrl(a, io_runtime.io(), resolved.bearer_token, "claude-3-5-haiku-20241022", url);
    defer client.deinit();
    var resp = try client.sendMessageStream(&.{}, null, null);
    try drain(&resp);
    resp.deinit();

    const cap = srv.lastRequest() orelse return error.NoRequestCaptured;
    try std.testing.expect(rawHasAuth(cap.raw, "oauth-access-l2"));
}

test "L2 auth: env API key wins by default, oauth-first is explicit override" {
    const a = std.testing.allocator;
    var auth_path_buf: [512]u8 = undefined;
    const auth_path = authPath(&auth_path_buf, "precedence");
    defer core.util_fs.testing.rmrfBestEffort(authDir());
    _ = setenv(core.core_auth.AUTH_FILE_ENV, auth_path.ptr, 1);
    _ = setenv(core.core_auth.METASK_API_KEY_ENV, "env-key-l2", 1);
    defer _ = unsetenv(core.core_auth.AUTH_FILE_ENV);
    defer _ = unsetenv(core.core_auth.METASK_API_KEY_ENV);
    defer {
        if (std.heap.c_allocator.dupeZ(u8, auth_path)) |z| {
            @import("platform").fs.unlinkPath(z.ptr) catch {};
            std.heap.c_allocator.free(z);
        } else |_| {}
    }

    var creds = core.core_auth.StoredCredentials{ .oauth = .{
        .access_token = try a.dupe(u8, "oauth-precedence-l2"),
        .refresh_token = try a.dupe(u8, "refresh-precedence-l2"),
        .expires_at = nowSeconds() + 3600,
    } };
    defer creds.deinit(a);
    try core.core_auth.saveToPath(a, auth_path, creds);

    var default_resolved = try core.core_auth.resolveCredential(a, "", null, .api_key_first);
    defer default_resolved.deinit(a);
    try std.testing.expectEqual(core.core_auth.CredentialSource.env_api_key, default_resolved.source);
    try std.testing.expectEqualStrings("env-key-l2", default_resolved.bearer_token);

    var oauth_resolved = try core.core_auth.resolveCredential(a, "", null, .oauth_first);
    defer oauth_resolved.deinit(a);
    try std.testing.expectEqual(core.core_auth.CredentialSource.stored_oauth, oauth_resolved.source);
    try std.testing.expectEqualStrings("oauth-precedence-l2", oauth_resolved.bearer_token);
}

test "L2 auth: METASK_API_KEY from the layer below the environment is the environment key, behind the process (#486)" {
    const a = std.testing.allocator;
    var auth_path_buf: [512]u8 = undefined;
    const auth_path = authPath(&auth_path_buf, "state-env-layer");
    defer core.util_fs.testing.rmrfBestEffort(authDir());
    _ = unsetenv(core.core_auth.METASK_API_KEY_ENV);
    _ = setenv(core.core_auth.AUTH_FILE_ENV, auth_path.ptr, 1);
    defer _ = unsetenv(core.core_auth.AUTH_FILE_ENV);

    // No stored login: the file's key is what `METASK_API_KEY` would be.
    var from_file = try core.core_auth.resolveCredentialWithEnvFallback(a, "", null, .api_key_first, "file-key-l2");
    defer from_file.deinit(a);
    try std.testing.expectEqual(core.core_auth.CredentialSource.env_api_key, from_file.source);
    try std.testing.expectEqualStrings("file-key-l2", from_file.bearer_token);

    // The process environment wins over the file.
    _ = setenv(core.core_auth.METASK_API_KEY_ENV, "process-key-l2", 1);
    var from_process = try core.core_auth.resolveCredentialWithEnvFallback(a, "", null, .api_key_first, "file-key-l2");
    defer from_process.deinit(a);
    try std.testing.expectEqualStrings("process-key-l2", from_process.bearer_token);
    _ = unsetenv(core.core_auth.METASK_API_KEY_ENV);

    // And it takes the environment key's place in the precedence, no other:
    // oauth-first still prefers a stored login.
    var creds = core.core_auth.StoredCredentials{ .oauth = .{
        .access_token = try a.dupe(u8, "oauth-state-env-l2"),
        .refresh_token = try a.dupe(u8, "refresh-state-env-l2"),
        .expires_at = nowSeconds() + 3600,
    } };
    defer creds.deinit(a);
    try core.core_auth.saveToPath(a, auth_path, creds);
    defer {
        if (std.heap.c_allocator.dupeZ(u8, auth_path)) |z| {
            @import("platform").fs.unlinkPath(z.ptr) catch {};
            std.heap.c_allocator.free(z);
        } else |_| {}
    }
    var default_resolved = try core.core_auth.resolveCredentialWithEnvFallback(a, "", null, .api_key_first, "file-key-l2");
    defer default_resolved.deinit(a);
    try std.testing.expectEqualStrings("file-key-l2", default_resolved.bearer_token);
    var oauth_resolved = try core.core_auth.resolveCredentialWithEnvFallback(a, "", null, .oauth_first, "file-key-l2");
    defer oauth_resolved.deinit(a);
    try std.testing.expectEqual(core.core_auth.CredentialSource.stored_oauth, oauth_resolved.source);
}

test "L2 auth: ordinary environment credential remains compatible with process teammates" {
    const a = std.testing.allocator;
    var auth_path_buf: [512]u8 = undefined;
    const auth_path = authPath(&auth_path_buf, "runtime-scrub-missing");
    defer core.util_fs.testing.rmrfBestEffort(authDir());
    const secret = "runtime-env-secret-l2";
    _ = setenv(core.core_auth.AUTH_FILE_ENV, auth_path.ptr, 1);
    _ = setenv(core.core_auth.METASK_API_KEY_ENV, secret, 1);
    defer _ = unsetenv(core.core_auth.AUTH_FILE_ENV);
    defer _ = unsetenv(core.core_auth.METASK_API_KEY_ENV);

    var resolved = try core.core_auth.resolveRuntimeCredential(a, "", null, .api_key_first);
    defer resolved.deinit(a);
    try std.testing.expectEqual(core.core_auth.CredentialSource.env_api_key, resolved.source);
    try std.testing.expectEqualStrings(secret, resolved.bearer_token);
    const inherited = std.c.getenv(core.core_auth.METASK_API_KEY_ENV) orelse
        return error.EnvironmentCredentialUnexpectedlyScrubbed;
    try std.testing.expectEqualStrings(secret, std.mem.span(inherited));

    // The owned token still authenticates a real provider request after the
    // environment copy has gone away.
    var srv = try harness.MockServer.start(OK_SSE, 0);
    defer srv.stop();
    const url = try srv.urlOwned(a);
    defer a.free(url);
    var io_runtime = @import("platform").signal.threadedIo(a, .{});
    defer io_runtime.deinit();
    var client = core.client_mod.Client.initWithBaseUrl(
        a,
        io_runtime.io(),
        resolved.bearer_token,
        "claude-3-5-haiku-20241022",
        url,
    );
    defer client.deinit();
    var resp = try client.sendMessageStream(&.{}, null, null);
    try drain(&resp);
    resp.deinit();
    const cap = srv.lastRequest() orelse return error.NoRequestCaptured;
    try std.testing.expect(rawHasAuth(cap.raw, secret));
}

test "L2 auth: inherited credential FD authenticates without secret in initial environment" {
    const a = std.testing.allocator;
    const pfs = @import("platform").fs;
    const ppaths_local = @import("platform").paths;
    const secret = "runtime-fd-secret-l2";
    var missing_auth_buf: [512]u8 = undefined;
    const missing_auth = authPath(&missing_auth_buf, "fd-missing");
    defer core.util_fs.testing.rmrfBestEffort(authDir());
    _ = setenv(core.core_auth.AUTH_FILE_ENV, missing_auth.ptr, 1);
    defer _ = unsetenv(core.core_auth.AUTH_FILE_ENV);
    const path = try std.fmt.allocPrint(a, "{s}/metacodes-auth-fd-l2-{d}", .{
        ppaths_local.tempDir(),
        @import("platform").process.currentPid(),
    });
    defer a.free(path);
    const path_z = try a.dupeZ(u8, path);
    defer a.free(path_z);
    defer @import("platform").fs.unlinkPath(path_z.ptr) catch {};
    const fd = pfs.open(path_z.ptr, .{ .ACCMODE = .RDWR, .CREAT = true, .TRUNC = true }, 0o600);
    if (fd < 0) return error.CredentialTestFileOpenFailed;
    errdefer pfs.close(fd);
    try std.testing.expectEqual(@as(isize, secret.len), pfs.write(fd, secret));
    try std.testing.expectEqual(@as(i64, 0), pfs.lseek(fd, 0, .set));

    var fd_buf: [32]u8 = undefined;
    const fd_text = try std.fmt.bufPrintZ(&fd_buf, "{d}", .{fd});
    _ = setenv(core.core_auth.RUNTIME_API_KEY_FD_ENV, fd_text.ptr, 1);
    _ = unsetenv(core.core_auth.METASK_API_KEY_ENV);
    defer _ = unsetenv(core.core_auth.RUNTIME_API_KEY_FD_ENV);

    // The inherited FD is explicit runtime authority and must win even when
    // the general stored-credential policy says oauth_first.
    var resolved = try core.core_auth.resolveRuntimeCredential(a, "", null, .oauth_first);
    errdefer resolved.deinit(a);
    try std.testing.expectEqual(core.core_auth.CredentialSource.fd_api_key, resolved.source);
    try std.testing.expectEqualStrings(secret, resolved.bearer_token);
    try std.testing.expect(std.c.getenv(core.core_auth.RUNTIME_API_KEY_FD_ENV) != null);
    if (builtin.os.tag != .windows) {
        const flags = std.c.fcntl(fd, std.c.F.GETFD);
        try std.testing.expect(flags >= 0);
        try std.testing.expect((flags & std.c.FD_CLOEXEC) != 0);
    }

    var srv = try harness.MockServer.start(OK_SSE, 0);
    defer srv.stop();
    const url = try srv.urlOwned(a);
    defer a.free(url);
    var io_runtime = @import("platform").signal.threadedIo(a, .{});
    defer io_runtime.deinit();
    var client = core.client_mod.Client.initWithBaseUrl(
        a,
        io_runtime.io(),
        resolved.bearer_token,
        "claude-3-5-haiku-20241022",
        url,
    );
    defer client.deinit();
    var resp = try client.sendMessageStream(&.{}, null, null);
    try drain(&resp);
    resp.deinit();
    try std.testing.expect(rawHasAuth((srv.lastRequest() orelse return error.NoRequestCaptured).raw, secret));
    resolved.deinit(a);
    try std.testing.expect(pfs.lseek(fd, 0, .set) < 0);
}

test "L2 auth: runtime FD rejects an ambient second credential channel" {
    const pfs = @import("platform").fs;
    const ppaths_local = @import("platform").paths;
    const path = try std.fmt.allocPrint(std.testing.allocator, "{s}/metacodes-auth-fd-ambiguous-{d}", .{
        ppaths_local.tempDir(),
        @import("platform").process.currentPid(),
    });
    defer std.testing.allocator.free(path);
    const path_z = try std.testing.allocator.dupeZ(u8, path);
    defer std.testing.allocator.free(path_z);
    defer @import("platform").fs.unlinkPath(path_z.ptr) catch {};
    const fd = pfs.open(path_z.ptr, .{ .ACCMODE = .RDWR, .CREAT = true, .TRUNC = true }, 0o600);
    if (fd < 0) return error.CredentialTestFileOpenFailed;
    try std.testing.expectEqual(@as(isize, 10), pfs.write(fd, "fd-secret\n"));
    try std.testing.expectEqual(@as(i64, 0), pfs.lseek(fd, 0, .set));

    var fd_buf: [32]u8 = undefined;
    const fd_text = try std.fmt.bufPrintZ(&fd_buf, "{d}", .{fd});
    _ = setenv(core.core_auth.RUNTIME_API_KEY_FD_ENV, fd_text.ptr, 1);
    _ = setenv(core.core_auth.METASK_API_KEY_ENV, "ambient-secret", 1);
    defer _ = unsetenv(core.core_auth.RUNTIME_API_KEY_FD_ENV);
    defer _ = unsetenv(core.core_auth.METASK_API_KEY_ENV);

    try std.testing.expectError(
        error.AmbiguousRuntimeCredentials,
        core.core_auth.resolveRuntimeCredential(std.testing.allocator, "", null, .api_key_first),
    );
    try std.testing.expect(std.c.getenv(core.core_auth.RUNTIME_API_KEY_FD_ENV) != null);
    try std.testing.expect(std.c.getenv(core.core_auth.METASK_API_KEY_ENV) != null);
    try std.testing.expect(pfs.lseek(fd, 0, .set) < 0);
}

test "L2 auth: runtime FD rejects a METASK_API_KEY in the layer below the environment (#486)" {
    const pfs = @import("platform").fs;
    const ppaths_local = @import("platform").paths;
    const path = try std.fmt.allocPrint(std.testing.allocator, "{s}/metacodes-auth-fd-state-env-{d}", .{
        ppaths_local.tempDir(),
        @import("platform").process.currentPid(),
    });
    defer std.testing.allocator.free(path);
    const path_z = try std.testing.allocator.dupeZ(u8, path);
    defer std.testing.allocator.free(path_z);
    defer @import("platform").fs.unlinkPath(path_z.ptr) catch {};
    const fd = pfs.open(path_z.ptr, .{ .ACCMODE = .RDWR, .CREAT = true, .TRUNC = true }, 0o600);
    if (fd < 0) return error.CredentialTestFileOpenFailed;
    try std.testing.expectEqual(@as(isize, 10), pfs.write(fd, "fd-secret\n"));
    try std.testing.expectEqual(@as(i64, 0), pfs.lseek(fd, 0, .set));

    var fd_buf: [32]u8 = undefined;
    const fd_text = try std.fmt.bufPrintZ(&fd_buf, "{d}", .{fd});
    _ = setenv(core.core_auth.RUNTIME_API_KEY_FD_ENV, fd_text.ptr, 1);
    _ = unsetenv(core.core_auth.METASK_API_KEY_ENV);
    defer _ = unsetenv(core.core_auth.RUNTIME_API_KEY_FD_ENV);

    try std.testing.expectError(
        error.AmbiguousRuntimeCredentials,
        core.core_auth.resolveRuntimeCredentialWithEnvFallback(std.testing.allocator, "", null, .api_key_first, "file-secret"),
    );
    try std.testing.expect(pfs.lseek(fd, 0, .set) < 0);
}

test "L2 auth: oversized runtime credential fails closed and closes inherited FD" {
    const a = std.testing.allocator;
    const pfs = @import("platform").fs;
    const ppaths_local = @import("platform").paths;
    const path = try std.fmt.allocPrint(a, "{s}/metacodes-auth-fd-oversize-{d}", .{
        ppaths_local.tempDir(),
        @import("platform").process.currentPid(),
    });
    defer a.free(path);
    const path_z = try a.dupeZ(u8, path);
    defer a.free(path_z);
    defer @import("platform").fs.unlinkPath(path_z.ptr) catch {};

    const fd = pfs.open(path_z.ptr, .{ .ACCMODE = .RDWR, .CREAT = true, .TRUNC = true }, 0o600);
    if (fd < 0) return error.CredentialTestFileOpenFailed;
    var test_owns_fd = true;
    defer if (test_owns_fd) pfs.close(fd);
    const payload = try a.alloc(u8, 16 * 1024 + 1);
    defer a.free(payload);
    @memset(payload, 'x');
    try std.testing.expectEqual(@as(isize, @intCast(payload.len)), pfs.write(fd, payload));
    try std.testing.expectEqual(@as(i64, 0), pfs.lseek(fd, 0, .set));

    var fd_buf: [32]u8 = undefined;
    const fd_text = try std.fmt.bufPrintZ(&fd_buf, "{d}", .{fd});
    _ = setenv(core.core_auth.RUNTIME_API_KEY_FD_ENV, fd_text.ptr, 1);
    _ = unsetenv(core.core_auth.METASK_API_KEY_ENV);
    defer _ = unsetenv(core.core_auth.RUNTIME_API_KEY_FD_ENV);
    test_owns_fd = false; // resolveRuntimeCredential consumes the descriptor.

    try std.testing.expectError(
        error.CredentialFdTooLarge,
        core.core_auth.resolveRuntimeCredential(a, "", null, .api_key_first),
    );
    try std.testing.expect(std.c.getenv(core.core_auth.RUNTIME_API_KEY_FD_ENV) != null);
    try std.testing.expect(pfs.lseek(fd, 0, .set) < 0);
}

test "L2 auth: malformed runtime credential descriptor fails without mutating environment" {
    _ = setenv(core.core_auth.RUNTIME_API_KEY_FD_ENV, "not-a-descriptor", 1);
    defer _ = unsetenv(core.core_auth.RUNTIME_API_KEY_FD_ENV);
    try std.testing.expectError(
        error.InvalidCredentialFd,
        core.core_auth.resolveRuntimeCredential(std.testing.allocator, "", null, .api_key_first),
    );
    try std.testing.expect(std.c.getenv(core.core_auth.RUNTIME_API_KEY_FD_ENV) != null);
}

test "L2 auth: stored API key wins over OAuth unless oauth-first is explicit" {
    const a = std.testing.allocator;
    var auth_path_buf: [512]u8 = undefined;
    const auth_path = authPath(&auth_path_buf, "stored-api-key-precedence");
    defer core.util_fs.testing.rmrfBestEffort(authDir());
    _ = unsetenv(core.core_auth.METASK_API_KEY_ENV);
    _ = setenv(core.core_auth.AUTH_FILE_ENV, auth_path.ptr, 1);
    defer _ = unsetenv(core.core_auth.AUTH_FILE_ENV);
    defer {
        if (std.heap.c_allocator.dupeZ(u8, auth_path)) |z| {
            @import("platform").fs.unlinkPath(z.ptr) catch {};
            std.heap.c_allocator.free(z);
        } else |_| {}
    }

    var creds = core.core_auth.StoredCredentials{
        .api_key = try a.dupe(u8, "stored-api-key-l2"),
        .oauth = .{
            .access_token = try a.dupe(u8, "oauth-stored-precedence-l2"),
            .refresh_token = try a.dupe(u8, "refresh-stored-precedence-l2"),
            .expires_at = nowSeconds() + 3600,
        },
    };
    defer creds.deinit(a);
    try core.core_auth.saveToPath(a, auth_path, creds);

    var default_resolved = try core.core_auth.resolveCredential(a, "", null, .api_key_first);
    defer default_resolved.deinit(a);
    try std.testing.expectEqual(core.core_auth.CredentialSource.stored_api_key, default_resolved.source);
    try std.testing.expectEqualStrings("stored-api-key-l2", default_resolved.bearer_token);

    var oauth_resolved = try core.core_auth.resolveCredential(a, "", null, .oauth_first);
    defer oauth_resolved.deinit(a);
    try std.testing.expectEqual(core.core_auth.CredentialSource.stored_oauth, oauth_resolved.source);
    try std.testing.expectEqualStrings("oauth-stored-precedence-l2", oauth_resolved.bearer_token);
}

test "L2 auth: expiring OAuth refreshes before request and persists replacement" {
    const a = std.testing.allocator;
    var auth_path_buf: [512]u8 = undefined;
    const auth_path = authPath(&auth_path_buf, "refresh");
    defer core.util_fs.testing.rmrfBestEffort(authDir());
    _ = unsetenv(core.core_auth.METASK_API_KEY_ENV);
    _ = setenv(core.core_auth.AUTH_FILE_ENV, auth_path.ptr, 1);
    defer _ = unsetenv(core.core_auth.AUTH_FILE_ENV);
    defer {
        if (std.heap.c_allocator.dupeZ(u8, auth_path)) |z| {
            @import("platform").fs.unlinkPath(z.ptr) catch {};
            std.heap.c_allocator.free(z);
        } else |_| {}
    }

    var creds = core.core_auth.StoredCredentials{ .oauth = .{
        .access_token = try a.dupe(u8, "old-access-l2"),
        .refresh_token = try a.dupe(u8, "old refresh/l2"),
        .expires_at = nowSeconds() + 30,
    } };
    defer creds.deinit(a);
    try core.core_auth.saveToPath(a, auth_path, creds);

    var token_srv = try harness.MockServer.start(
        \\{"access_token":"new-access-l2","refresh_token":"new-refresh-l2","token_type":"Bearer","expires_in":3600,"account_id":"acct-refresh"}
    , 0);
    defer token_srv.stop();
    const token_url = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/oauth/token", .{token_srv.port});
    defer a.free(token_url);
    const token_url_z = try a.dupeZ(u8, token_url);
    defer a.free(token_url_z);
    _ = setenv(core.core_auth.OAUTH_TOKEN_URL_ENV, token_url_z.ptr, 1);
    defer _ = unsetenv(core.core_auth.OAUTH_TOKEN_URL_ENV);

    var resolved = try core.core_auth.resolveCredential(a, "", null, .oauth_first);
    defer resolved.deinit(a);
    try std.testing.expectEqual(core.core_auth.CredentialSource.stored_oauth, resolved.source);
    try std.testing.expectEqualStrings("new-access-l2", resolved.bearer_token);

    const token_req = token_srv.lastRequest() orelse return error.NoRefreshRequestCaptured;
    try std.testing.expect(std.mem.indexOf(u8, token_req.body(), "grant_type=refresh_token") != null);
    // An `auth.json` sign-in is an earlier version's: napi issued it to
    // `metacode-cli`, and it is refreshed as that client (#527).
    try std.testing.expect(std.mem.indexOf(u8, token_req.body(), "client_id=metacode-cli&") != null);
    try std.testing.expect(std.mem.indexOf(u8, token_req.body(), "refresh_token=old%20refresh%2Fl2") != null);

    var loaded = try core.core_auth.loadFromPath(a, auth_path);
    defer loaded.deinit(a);
    try std.testing.expectEqualStrings("new-access-l2", loaded.oauth.?.access_token);
    try std.testing.expectEqualStrings("new-refresh-l2", loaded.oauth.?.refresh_token);

    var srv = try harness.MockServer.start(OK_SSE, 0);
    defer srv.stop();
    const url = try srv.urlOwned(a);
    defer a.free(url);

    var io_runtime = @import("platform").signal.threadedIo(a, .{});
    defer io_runtime.deinit();
    var client = core.client_mod.Client.initWithBaseUrl(a, io_runtime.io(), resolved.bearer_token, "claude-3-5-haiku-20241022", url);
    defer client.deinit();
    var resp = try client.sendMessageStream(&.{}, null, null);
    try drain(&resp);
    resp.deinit();

    const cap = srv.lastRequest() orelse return error.NoRequestCaptured;
    try std.testing.expect(rawHasAuth(cap.raw, "new-access-l2"));
}

test "L2 auth: invalid refresh grant surfaces login required without fallback" {
    const a = std.testing.allocator;
    var auth_path_buf: [512]u8 = undefined;
    const auth_path = authPath(&auth_path_buf, "invalid-grant");
    defer core.util_fs.testing.rmrfBestEffort(authDir());
    _ = setenv(core.core_auth.AUTH_FILE_ENV, auth_path.ptr, 1);
    _ = setenv(core.core_auth.METASK_API_KEY_ENV, "env-fallback-must-not-win", 1);
    defer _ = unsetenv(core.core_auth.AUTH_FILE_ENV);
    defer _ = unsetenv(core.core_auth.METASK_API_KEY_ENV);
    defer {
        if (std.heap.c_allocator.dupeZ(u8, auth_path)) |z| {
            @import("platform").fs.unlinkPath(z.ptr) catch {};
            std.heap.c_allocator.free(z);
        } else |_| {}
    }

    var creds = core.core_auth.StoredCredentials{ .oauth = .{
        .access_token = try a.dupe(u8, "expired-access-l2"),
        .refresh_token = try a.dupe(u8, "revoked-refresh-l2"),
        .expires_at = nowSeconds() - 1,
    } };
    defer creds.deinit(a);
    try core.core_auth.saveToPath(a, auth_path, creds);

    var token_srv = try harness.MockServer.startWithStatus(
        \\{"error":"invalid_grant","error_description":"revoked"}
    , 0, "HTTP/1.1 400 Bad Request");
    defer token_srv.stop();
    const token_url = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/oauth/token", .{token_srv.port});
    defer a.free(token_url);
    const token_url_z = try a.dupeZ(u8, token_url);
    defer a.free(token_url_z);
    _ = setenv(core.core_auth.OAUTH_TOKEN_URL_ENV, token_url_z.ptr, 1);
    defer _ = unsetenv(core.core_auth.OAUTH_TOKEN_URL_ENV);

    try std.testing.expectError(error.OAuthLoginRequired, core.core_auth.resolveCredential(a, "", null, .oauth_first));
}

const CallbackInput = struct {
    port: u16,
    state: []const u8,
    code: []const u8,
};

fn sendCallback(input: CallbackInput) void {
    core.util_time.sleepMs(150);
    var buf: [1024]u8 = undefined;
    const req = std.fmt.bufPrint(
        &buf,
        "GET /auth/metask/callback?code={s}&state={s} HTTP/1.1\r\nHost: localhost:{d}\r\nConnection: close\r\n\r\n",
        .{ input.code, input.state, input.port },
    ) catch return;
    // fire-and-forget:响应内容不重要,只要请求送达回调 server。
    const resp = harness.clientRoundtrip(std.heap.page_allocator, input.port, req, null) catch return;
    std.heap.page_allocator.free(resp);
}

test "L2 auth: browser OAuth callback exchanges code for stored OAuth credentials" {
    const a = std.testing.allocator;
    const port: u16 = 19455;
    const forced_state = "state-l2-browser";
    const callback_code = "code-l2-browser";

    var token_srv = try harness.MockServer.start(
        \\{"access_token":"browser-access-l2","refresh_token":"browser-refresh-l2","token_type":"Bearer","expires_in":3600,"scope":"metask"}
    , 0);
    defer token_srv.stop();
    const token_url = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/oauth/token", .{token_srv.port});
    defer a.free(token_url);
    const token_url_z = try a.dupeZ(u8, token_url);
    defer a.free(token_url_z);
    _ = setenv(core.core_auth.OAUTH_TOKEN_URL_ENV, token_url_z.ptr, 1);
    defer _ = unsetenv(core.core_auth.OAUTH_TOKEN_URL_ENV);
    _ = setenv(core.core_auth.OAUTH_AUTHORIZE_URL_ENV, "http://127.0.0.1/authorize", 1);
    defer _ = unsetenv(core.core_auth.OAUTH_AUTHORIZE_URL_ENV);

    const input = CallbackInput{ .port = port, .state = forced_state, .code = callback_code };
    const th = try std.Thread.spawn(.{}, sendCallback, .{input});
    var creds = try core.core_auth.loginWithBrowser(a, .{
        .open_browser = false,
        .port = port,
        .force_state = forced_state,
    });
    th.join();
    defer creds.deinit(a);

    try std.testing.expect(creds.oauth != null);
    try std.testing.expectEqualStrings("browser-access-l2", creds.oauth.?.access_token);
    try std.testing.expectEqualStrings("browser-refresh-l2", creds.oauth.?.refresh_token);

    const token_req = token_srv.lastRequest() orelse return error.NoTokenExchangeCaptured;
    try std.testing.expect(std.mem.indexOf(u8, token_req.body(), "grant_type=authorization_code") != null);
    try std.testing.expect(std.mem.indexOf(u8, token_req.body(), "code=code-l2-browser") != null);
    try std.testing.expect(std.mem.indexOf(u8, token_req.body(), "redirect_uri=http%3A%2F%2Flocalhost%3A19455%2Fauth%2Fmetask%2Fcallback") != null);
    try std.testing.expect(std.mem.indexOf(u8, token_req.body(), "code_verifier=") != null);
}

fn nowSeconds() i64 {
    return core.util_time.nowUnix();
}
