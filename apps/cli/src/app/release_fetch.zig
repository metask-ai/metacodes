//! The network half of `metacodes update` for a release install
//! (doc/UPDATE_DESIGN.md §4.2, §5): which tag the base names as the latest
//! (`<base>/latest.txt`, or the `<base>/latest` redirect), the release's
//! SHA256SUMS, and its assets.
//!
//! Every transfer is a `curl` run, as in `scripts/install.sh`, so proxies
//! (`https_proxy`, `all_proxy`, SOCKS, `NO_PROXY`), timeouts and retries
//! behave the same for both. `std.http.Client` (Zig 0.16) does not fit:
//! - it sends HTTPS through an HTTP proxy's CONNECT tunnel without a TLS
//!   handshake (`connectProxied` returns the plain tunnel). That was observed
//!   2026-10-25 as `HttpConnectionClosing` from github.com under
//!   `HTTPS_PROXY`, while the same request without the proxy worked;
//! - its connect has no timeout (`ConnectTcpOptions.timeout` is never
//!   passed on).
//!
//! Policy, all of it in `baseArgs`:
//! - `-q` first, so `~/.curlrc` cannot add options (an `insecure` there would
//!   turn TLS checks off);
//! - `--proto`/`--proto-redir` `=https`, or `=http,https` for a loopback base
//!   (tests, a local mirror), which is also never proxied;
//! - no credential, cookie or netrc;
//! - a 30 s connect timeout, and a transfer that moves no byte for 60 s stops.
//!
//! Downloaded bytes are checked here against the release's sums, never by
//! trusting curl.

const std = @import("std");
const builtin = @import("builtin");
const is_windows = builtin.os.tag == .windows;
const platform = @import("platform");
const curl_download = @import("metacodes-base").util.curl_download;
const file_digest = @import("metacodes-base").util.file_digest;
const base_release_source = @import("metacodes-base").util.release_source;
const release_source = @import("release_source.zig");

pub const max_sums_bytes: u64 = 64 << 10;
pub const max_archive_bytes: u64 = 512 << 20;
pub const idle_limit_s = 60;
const null_device = if (is_windows) "NUL" else "/dev/null";

pub const Error = error{
    /// No `curl` on PATH.
    CurlUnavailable,
    InvalidUrl,
    /// A final status of 400 or more (curl exit 22; curl names the status).
    HttpStatus,
    /// `<base>/latest` did not redirect to `…/tag/<X.Y.Z>`.
    NoLatestTag,
    MalformedLatestManifest,
    MissingOnMirror,
    TooLarge,
    DigestMismatch,
    /// The host could not be reached (`Report.curl_exit`).
    ConnectFailed,
    TlsCertificateFailed,
    /// The transfer stalled or broke off (`Report.curl_exit`).
    TransferFailed,
};

/// What a failed request was about, for the message.
pub const Report = struct {
    url: []const u8 = "",
    curl_exit: i32 = 0,
};

pub const Fetcher = struct {
    curl: []const u8,
    base_is_loopback: bool,
    user_agent: []const u8,
    /// curl draws its progress bar on stderr for an archive download.
    progress: bool,
    echo_errors: bool = true,

    /// `curl` is the override, or the one on PATH. `arena` owns the path.
    pub fn init(arena: std.mem.Allocator, base: []const u8, user_agent: []const u8, curl: ?[]const u8) !Fetcher {
        const base_is_loopback = try isLoopbackUrl(base);
        var path_buf: [std.fs.max_path_bytes]u8 = undefined;
        const found = curl orelse (platform.exe_lookup.lookup(if (is_windows) "curl.exe" else "curl", &path_buf) orelse return error.CurlUnavailable);
        return .{
            .curl = try arena.dupe(u8, found),
            .base_is_loopback = base_is_loopback,
            .user_agent = user_agent,
            .progress = platform.terminal.isatty(2),
        };
    }

    pub fn at(self: *const Fetcher, base: []const u8) error{InvalidUrl}!Fetcher {
        var fetcher = self.*;
        fetcher.base_is_loopback = try isLoopbackUrl(base);
        return fetcher;
    }

    pub fn latest(self: *const Fetcher, arena: std.mem.Allocator, base: []const u8, report: *Report) !Located {
        if (try self.manifestOf(arena, base, report)) |manifest|
            return .{ .tag = manifest.version, .files = .{ .download_root = manifest.root } };
        return .{ .tag = try self.latestTag(arena, base, report), .files = .{ .releases_page = base } };
    }

    pub fn releaseFiles(self: *const Fetcher, arena: std.mem.Allocator, base: []const u8, report: *Report) !Files {
        if (try self.manifestOf(arena, base, report)) |manifest| return .{ .download_root = manifest.root };
        return .{ .releases_page = base };
    }

    fn manifestOf(self: *const Fetcher, arena: std.mem.Allocator, base: []const u8, report: *Report) !?LatestManifest {
        const layout = Layout.of(base);
        if (layout == .releases_page) return null;
        const manifest = self.latestManifest(arena, base, layout == null, report) catch |err| switch (err) {
            error.NoLatestManifest => {
                report.* = .{};
                return null;
            },
            else => |e| return e,
        };
        if (try isLoopbackUrl(manifest.root) and !self.base_is_loopback) return error.MalformedLatestManifest;
        return manifest;
    }

    fn latestManifest(self: *const Fetcher, arena: std.mem.Allocator, base: []const u8, probe: bool, report: *Report) !LatestManifest {
        const url = try std.fmt.allocPrint(arena, "{s}/latest.txt", .{base});
        const echo_mode: EchoErrors = if (!self.echo_errors) .none else if (probe) .non_probe_fallback else .all;
        const bytes = self.getSmallWithEcho(arena, url, max_sums_bytes, echo_mode, report) catch |err| switch (err) {
            error.HttpStatus, error.TooLarge, error.MissingOnMirror => return if (probe) error.NoLatestManifest else err,
            else => |e| return e,
        };
        return parseLatestManifest(arena, bytes) catch |err| switch (err) {
            error.NoLatestManifest => if (probe) err else error.MalformedLatestManifest,
            else => |e| e,
        };
    }

    /// The tag `<base>/latest` redirects to, found the way `install.sh` finds
    /// it: follow the redirects with HEAD requests and read the final URL.
    pub fn latestTag(self: *const Fetcher, arena: std.mem.Allocator, base: []const u8, report: *Report) ![]const u8 {
        const url = try std.fmt.allocPrint(arena, "{s}/latest", .{base});
        var argv = try self.baseArgs(arena);
        try argv.appendSlice(arena, &.{ "-sS", "-L", "-I", "-o", null_device, "-w", "%{http_code}\n%{url_effective}", url });
        const out = try captureCurl(arena, argv.items, url, 4096, if (self.echo_errors) .all else .none, .http_status_head, report);
        const trimmed = std.mem.trim(u8, out, " \r\n");
        const effective = if (std.mem.indexOfScalar(u8, trimmed, '\n')) |nl|
            std.mem.trim(u8, trimmed[nl + 1 ..], " \r\n")
        else
            trimmed;
        return tagFromLocation(effective) orelse error.NoLatestTag;
    }

    /// A small document (SHA256SUMS), whole.
    pub fn getSmall(self: *const Fetcher, arena: std.mem.Allocator, url: []const u8, limit: u64, report: *Report) ![]const u8 {
        return self.getSmallWithEcho(arena, url, limit, if (self.echo_errors) .all else .none, report);
    }

    fn getSmallWithEcho(self: *const Fetcher, arena: std.mem.Allocator, url: []const u8, limit: u64, echo_mode: EchoErrors, report: *Report) ![]const u8 {
        var argv = try self.baseArgs(arena);
        try argv.appendSlice(arena, &.{ "-sS", "-L", "--max-filesize", try std.fmt.allocPrint(arena, "{d}", .{limit}), url });
        const out = try captureCurl(arena, argv.items, url, limit + 1, echo_mode, .non_empty_stdout, report);
        if (out.len > limit) return error.TooLarge;
        if (looksLikePage(out)) return error.MissingOnMirror;
        return out;
    }

    /// Download `url` into a new file at `dest`, and check its SHA-256
    /// against `expected_hex`. A mismatch removes the file.
    pub fn download(self: *const Fetcher, arena: std.mem.Allocator, io: std.Io, url: []const u8, dest: []const u8, limit: u64, expected_hex: []const u8, report: *Report) !u64 {
        report.* = .{ .url = url };
        var argv = try self.baseArgs(arena);
        try argv.appendSlice(arena, &.{ if (self.progress) "--progress-bar" else "-sS", "-L", "--max-filesize", try std.fmt.allocPrint(arena, "{d}", .{limit}), "-o", dest, url });
        if (self.progress) {
            const code = platform.process.runInherit(try zArgv(arena, argv.items), true) catch return error.CurlUnavailable;
            if (code != 0) {
                std.Io.Dir.cwd().deleteFile(io, dest) catch {};
                return curlError(code, report);
            }
        } else {
            _ = try captureCurl(
                arena,
                argv.items,
                url,
                4096,
                if (self.echo_errors) .all else .none,
                .{ .non_empty_file = .{ .io = io, .path = dest } },
                report,
            );
        }
        errdefer std.Io.Dir.cwd().deleteFile(io, dest) catch {};
        const size = (std.Io.Dir.cwd().statFile(io, dest, .{}) catch return error.TransferFailed).size;
        if (size > limit) return error.TooLarge;
        const actual = try file_digest.fileSha256(io, dest);
        if (!std.mem.eql(u8, &actual, expected_hex)) {
            var head_buf: [512]u8 = undefined;
            const head = std.Io.Dir.cwd().readFile(io, dest, &head_buf) catch return error.DigestMismatch;
            return if (looksLikePage(head)) error.MissingOnMirror else error.DigestMismatch;
        }
        return size;
    }

    fn baseArgs(self: *const Fetcher, arena: std.mem.Allocator) !std.ArrayList([]const u8) {
        var argv: std.ArrayList([]const u8) = .empty;
        const protocols = if (self.base_is_loopback) "=http,https" else "=https";
        try argv.appendSlice(arena, &.{
            self.curl,                                     "-q",
            "-f",                                          "--retry",
            "3",                                           "--connect-timeout",
            "30",                                          "--speed-limit",
            "1",                                           "--speed-time",
            std.fmt.comptimePrint("{d}", .{idle_limit_s}), "--proto",
            protocols,                                     "--proto-redir",
            protocols,                                     "-A",
            self.user_agent,
        });
        if (self.base_is_loopback) try argv.appendSlice(arena, &.{ "--noproxy", "*" });
        return argv;
    }
};

const EchoErrors = enum { none, non_probe_fallback, all };

const ContentCheck = union(enum) {
    non_empty_stdout,
    http_status_head,
    non_empty_file: struct { io: std.Io, path: []const u8 },
};

fn contentObtained(check: ContentCheck, stdout: []const u8) bool {
    return switch (check) {
        .non_empty_stdout => stdout.len > 0,
        .http_status_head => {
            const trimmed = std.mem.trim(u8, stdout, " \t\r\n");
            const first_line = if (std.mem.indexOfScalar(u8, trimmed, '\n')) |nl|
                std.mem.trim(u8, trimmed[0..nl], " \t\r")
            else
                return trimmed.len > 0;
            const status = std.fmt.parseInt(u16, first_line, 10) catch return false;
            return status >= 200 and status < 400;
        },
        .non_empty_file => |f| if (std.Io.Dir.cwd().statFile(f.io, f.path, .{})) |st| st.size > 0 else |_| false,
    };
}

fn curlStderrFailureCode(stderr: []const u8) i32 {
    var recovered: i32 = 0;
    var lines = std.mem.splitScalar(u8, stderr, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (!std.mem.startsWith(u8, line, "curl: (")) continue;
        const rest = line["curl: (".len..];
        const close = std.mem.indexOfScalar(u8, rest, ')') orelse continue;
        const parsed = std.fmt.parseInt(i32, rest[0..close], 10) catch continue;
        if (parsed > 0) recovered = parsed;
    }
    return recovered;
}

fn resolveCurlExitCode(exit_code: i32, has_content: bool, stderr: []const u8) i32 {
    if (exit_code != 0) return exit_code;
    if (has_content) return 0;
    return curlStderrFailureCode(stderr);
}

/// Run curl for its stdout; its stderr (the error message under `-sS`) is
/// passed on.
fn captureCurl(arena: std.mem.Allocator, argv: []const []const u8, url: []const u8, max_bytes: u64, echo_mode: EchoErrors, content_check: ContentCheck, report: *Report) ![]const u8 {
    report.* = .{ .url = url };
    const captured = platform.process.capture(try zArgv(arena, argv), arena, .{
        .max_bytes = @intCast(max_bytes),
        .inherit_env = true,
        .timeout_ms = 10 * 60_000,
    }) catch return error.CurlUnavailable;
    const has_content = contentObtained(content_check, captured.stdout);
    const code = resolveCurlExitCode(captured.exit_code, has_content, captured.stderr);
    const err_opt: ?Error = if (code != 0) curlError(code, report) else null;
    const should_echo = if (err_opt == null)
        false
    else switch (echo_mode) {
        .none => false,
        .all => true,
        .non_probe_fallback => if (err_opt) |e| (e != error.HttpStatus and e != error.TooLarge) else false,
    };
    if (should_echo and captured.stderr.len > 0) std.debug.print("{s}", .{captured.stderr});
    if (err_opt) |e| return e;
    return captured.stdout;
}

/// curl's exit status as this module names it (curl(1), EXIT CODES).
fn curlError(code: i32, report: *Report) Error {
    report.curl_exit = code;
    return switch (code) {
        22 => error.HttpStatus,
        63 => error.TooLarge,
        // URL malformed, unsupported protocol (refused by --proto-redir)
        1, 3 => error.InvalidUrl,
        51, 58, 60, 77, 83, 90, 91 => error.TlsCertificateFailed,
        5, 6, 7, 35, 53, 54, 59, 97 => error.ConnectFailed,
        else => error.TransferFailed,
    };
}

fn zArgv(arena: std.mem.Allocator, argv: []const []const u8) ![]const ?[*:0]const u8 {
    const out = try arena.alloc(?[*:0]const u8, argv.len + 1);
    for (argv, 0..) |arg, i| out[i] = (try arena.dupeZ(u8, arg)).ptr;
    out[argv.len] = null;
    return out;
}

const isLoopbackUrl = base_release_source.isLoopbackUrl;

// ── release documents ────────────────────────────────────────────────────────

pub const Layout = enum {
    latest_manifest,
    releases_page,

    pub fn of(base: []const u8) ?Layout {
        if (std.mem.eql(u8, base, release_source.cloudbase_release_base)) return .latest_manifest;
        if (std.mem.eql(u8, base, release_source.github_release_base)) return .releases_page;
        return null;
    }
};

pub const Files = union(enum) {
    releases_page: []const u8,
    download_root: []const u8,

    pub fn url(self: Files, arena: std.mem.Allocator, tag: []const u8, name: []const u8) ![]const u8 {
        return switch (self) {
            .releases_page => |base| std.fmt.allocPrint(arena, "{s}/download/{s}/{s}", .{ base, tag, name }),
            .download_root => |root| std.fmt.allocPrint(arena, "{s}/v{s}/{s}", .{ root, tag, name }),
        };
    }

    pub fn origin(self: Files) []const u8 {
        return switch (self) {
            .releases_page, .download_root => |base| base,
        };
    }
};

pub const Located = struct { tag: []const u8, files: Files };

pub const LatestManifest = struct {
    version: []const u8,
    root: []const u8,
};

pub fn parseLatestManifest(arena: std.mem.Allocator, bytes: []const u8) !LatestManifest {
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    const first = while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \r");
        if (line.len > 0) break line;
    } else return error.NoLatestManifest;
    if (!std.mem.startsWith(u8, first, "format=")) return error.NoLatestManifest;
    if (!std.mem.eql(u8, first, "format=1")) return error.MalformedLatestManifest;
    var version: ?[]const u8 = null;
    var urls: std.ArrayList([]const u8) = .empty;
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (line.len == 0) continue;
        if (std.mem.indexOfScalar(u8, line, '\t') == null) {
            const eq = std.mem.indexOfScalar(u8, line, '=') orelse return error.MalformedLatestManifest;
            if (!std.mem.eql(u8, line[0..eq], "version")) continue;
            if (version != null) return error.MalformedLatestManifest;
            version = line[eq + 1 ..];
            continue;
        }
        var fields = std.mem.splitScalar(u8, line, '\t');
        const name = fields.next().?;
        const url = fields.next() orelse return error.MalformedLatestManifest;
        const hex = fields.next() orelse return error.MalformedLatestManifest;
        if (fields.next() != null or name.len == 0 or !isSha256Hex(hex)) return error.MalformedLatestManifest;
        try urls.append(arena, url);
    }
    const tag = version orelse return error.MalformedLatestManifest;
    if (!isStableVersion(tag) or urls.items.len == 0) return error.MalformedLatestManifest;
    const release_dir = try std.fmt.allocPrint(arena, "/v{s}/", .{tag});
    var root: ?[]const u8 = null;
    for (urls.items) |url| {
        const slash = std.mem.lastIndexOfScalar(u8, url, '/') orelse return error.MalformedLatestManifest;
        if (slash + 1 == url.len or !std.mem.endsWith(u8, url[0 .. slash + 1], release_dir)) return error.MalformedLatestManifest;
        const this_root = url[0 .. slash + 1 - release_dir.len];
        if (root) |seen| {
            if (!std.mem.eql(u8, seen, this_root)) return error.MalformedLatestManifest;
        } else root = this_root;
    }
    const checked = release_source.checkBase(root.?) catch return error.MalformedLatestManifest;
    if (checked.len != root.?.len) return error.MalformedLatestManifest;
    return .{ .version = tag, .root = checked };
}

pub const looksLikePage = curl_download.looksLikePage;

fn isSha256Hex(text: []const u8) bool {
    if (text.len != 64) return false;
    for (text) |c| if (!(std.ascii.isDigit(c) or (c >= 'a' and c <= 'f'))) return false;
    return true;
}

/// The `<tag>` of a `…/tag/<tag>` location, when it is a bare stable
/// `X.Y.Z` (the only form `release.yml` publishes).
pub fn tagFromLocation(location: []const u8) ?[]const u8 {
    const at = std.mem.lastIndexOf(u8, location, "/tag/") orelse return null;
    var rest = location[at + "/tag/".len ..];
    if (std.mem.indexOfAny(u8, rest, "?#")) |end| rest = rest[0..end];
    rest = std.mem.trimEnd(u8, rest, "/");
    if (!isStableVersion(rest)) return null;
    return rest;
}

/// `X.Y.Z`, three decimal numbers without leading zeros.
pub fn isStableVersion(text: []const u8) bool {
    var parts = std.mem.splitScalar(u8, text, '.');
    var count: usize = 0;
    while (parts.next()) |part| {
        count += 1;
        if (count > 3 or part.len == 0 or part.len > 19) return false;
        if (part.len > 1 and part[0] == '0') return false;
        for (part) |c| if (!std.ascii.isDigit(c)) return false;
    }
    return count == 3;
}

pub const Sums = struct {
    entries: std.StringArrayHashMapUnmanaged([]const u8) = .empty,

    pub fn get(self: Sums, name: []const u8) ?[]const u8 {
        return self.entries.get(name);
    }
};

pub const SumsError = error{ MalformedSums, DuplicateSum };

/// `sha256sum` output: `<64 lowercase hex>  <name>` (or ` *<name>`) per line.
pub fn parseSums(arena: std.mem.Allocator, bytes: []const u8) !Sums {
    var sums: Sums = .{};
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (line.len == 0) continue;
        if (line.len < 67) return error.MalformedSums;
        const hex = line[0..64];
        if (!isSha256Hex(hex)) return error.MalformedSums;
        if (line[64] != ' ' or (line[65] != ' ' and line[65] != '*')) return error.MalformedSums;
        const name = line[66..];
        if (name.len == 0 or std.mem.indexOfAny(u8, name, "/\\ \t") != null) return error.MalformedSums;
        const gop = try sums.entries.getOrPut(arena, name);
        if (gop.found_existing) return error.DuplicateSum;
        gop.value_ptr.* = hex;
    }
    return sums;
}

pub const Asset = struct { name: []const u8, sha256: []const u8 };

pub const Assets = struct {
    cli: Asset,
    /// Null when no SDK was asked for, or the release carries none for the
    /// target (`sdk_missing`).
    sdk: ?Asset,
    sdk_missing: bool = false,
};

pub const AssetError = error{ NoCliAsset, AmbiguousSdk };

/// The archive extension a target's release assets use.
pub fn archiveExtension(target_id: []const u8) []const u8 {
    return if (std.mem.indexOf(u8, target_id, "windows") != null) ".zip" else ".tar.gz";
}

pub fn selectAssets(arena: std.mem.Allocator, sums: Sums, tag: []const u8, target_id: []const u8, want_sdk: bool) !Assets {
    const ext = archiveExtension(target_id);
    const cli: Asset = blk: {
        if (std.mem.eql(u8, ext, ".tar.gz")) {
            const xz_name = try std.fmt.allocPrint(arena, "metacodes-{s}-{s}.tar.xz", .{ tag, target_id });
            if (sums.get(xz_name)) |sum| break :blk .{ .name = xz_name, .sha256 = sum };
        }
        const name = try std.fmt.allocPrint(arena, "metacodes-{s}-{s}{s}", .{ tag, target_id, ext });
        break :blk .{ .name = name, .sha256 = sums.get(name) orelse return error.NoCliAsset };
    };
    var assets: Assets = .{ .cli = cli, .sdk = null };
    if (!want_sdk) return assets;
    const suffix = try std.fmt.allocPrint(arena, "-{s}{s}", .{ target_id, ext });
    var it = sums.entries.iterator();
    while (it.next()) |entry| {
        const name = entry.key_ptr.*;
        if (!std.mem.startsWith(u8, name, "metask-agentcore-") or !std.mem.endsWith(u8, name, suffix)) continue;
        if (assets.sdk != null) return error.AmbiguousSdk;
        assets.sdk = .{ .name = name, .sha256 = entry.value_ptr.* };
    }
    assets.sdk_missing = assets.sdk == null;
    return assets;
}

// ── tests ────────────────────────────────────────────────────────────────────

const testing = std.testing;

test "tagFromLocation takes a bare stable tag and nothing else" {
    try testing.expectEqualStrings("0.6.0", tagFromLocation("https://github.com/metask-ai/metacodes/releases/tag/0.6.0").?);
    try testing.expectEqualStrings("10.20.30", tagFromLocation("/releases/tag/10.20.30/").?);
    try testing.expectEqualStrings("1.2.3", tagFromLocation("https://m.example/r/tag/1.2.3?x=1").?);
    try testing.expect(tagFromLocation("https://github.com/metask-ai/metacodes/releases") == null);
    try testing.expect(tagFromLocation("https://x/releases/tag/v1.2.3") == null);
    try testing.expect(tagFromLocation("https://x/releases/tag/1.2.3-dev") == null);
    try testing.expect(tagFromLocation("https://x/releases/tag/01.2.3") == null);
    try testing.expect(tagFromLocation("https://x/releases/tag/1.2") == null);
    try testing.expect(tagFromLocation("https://x/releases/tag/1.2.3.4") == null);
    try testing.expect(tagFromLocation("https://x/releases/tag/../../1.2.3x") == null);
}

test "parseSums reads sha256sum output strictly" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const a = "a" ** 64;
    const b = "0123456789abcdef" ** 4;
    const sums = try parseSums(arena, a ++ "  metacodes-1.0.0-aarch64-macos.tar.gz\n" ++ b ++ " *metacodes-1.0.0-SHA256SUMS\r\n\n");
    try testing.expectEqualStrings(a, sums.get("metacodes-1.0.0-aarch64-macos.tar.gz").?);
    try testing.expectEqualStrings(b, sums.get("metacodes-1.0.0-SHA256SUMS").?);
    try testing.expectError(error.DuplicateSum, parseSums(arena, a ++ "  x\n" ++ b ++ "  x\n"));
    try testing.expectError(error.MalformedSums, parseSums(arena, "A" ** 64 ++ "  x\n"));
    try testing.expectError(error.MalformedSums, parseSums(arena, a ++ " x\n"));
    try testing.expectError(error.MalformedSums, parseSums(arena, a ++ "  ../x\n"));
    try testing.expectError(error.MalformedSums, parseSums(arena, a[0..63] ++ "  x\n"));
    try testing.expectError(error.MalformedSums, parseSums(arena, a ++ "  \n"));
}

test "selectAssets: the target's archive, the one SDK, a missing or ambiguous SDK" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const h = "c" ** 64;
    const sums = try parseSums(arena, h ++ "  metacodes-1.0.0-aarch64-macos.tar.gz\n" ++
        h ++ "  metacodes-1.0.0-x86_64-windows-gnu.zip\n" ++
        h ++ "  metacodes-1.0.0-x86_64-linux-gnu.tar.gz\n" ++
        h ++ "  metask-agentcore-0.11.0-dev+9c2f68671198-aarch64-macos.tar.gz\n" ++
        h ++ "  metask-agentcore-0.11.0-dev+9c2f68671198-x86_64-windows-gnu.zip\n" ++
        h ++ "  metask-agentcore-0.11.0-x86_64-linux-gnu.tar.gz\n" ++
        h ++ "  metask-agentcore-0.12.0-x86_64-linux-gnu.tar.gz\n");
    const mac = try selectAssets(arena, sums, "1.0.0", "aarch64-macos", true);
    try testing.expectEqualStrings("metacodes-1.0.0-aarch64-macos.tar.gz", mac.cli.name);
    try testing.expectEqualStrings("metask-agentcore-0.11.0-dev+9c2f68671198-aarch64-macos.tar.gz", mac.sdk.?.name);
    const win = try selectAssets(arena, sums, "1.0.0", "x86_64-windows-gnu", true);
    try testing.expectEqualStrings("metacodes-1.0.0-x86_64-windows-gnu.zip", win.cli.name);
    try testing.expectEqualStrings("metask-agentcore-0.11.0-dev+9c2f68671198-x86_64-windows-gnu.zip", win.sdk.?.name);
    try testing.expect((try selectAssets(arena, sums, "1.0.0", "aarch64-macos", false)).sdk == null);
    try testing.expectError(error.AmbiguousSdk, selectAssets(arena, sums, "1.0.0", "x86_64-linux-gnu", true));
    try testing.expectError(error.NoCliAsset, selectAssets(arena, sums, "1.0.1", "aarch64-macos", true));

    const no_sdk = try parseSums(arena, h ++ "  metacodes-2.0.0-aarch64-macos.tar.gz\n");
    const without = try selectAssets(arena, no_sdk, "2.0.0", "aarch64-macos", true);
    try testing.expect(without.sdk == null and without.sdk_missing);
}

test "selectAssets: a .tar.xz the release lists is taken over its .tar.gz on macOS and Linux; Windows keeps the zip, the SDK its .tar.gz" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const gz = "1" ** 64;
    const xz = "2" ** 64;
    const sums = try parseSums(arena, gz ++ "  metacodes-1.0.0-aarch64-macos.tar.gz\n" ++
        xz ++ "  metacodes-1.0.0-aarch64-macos.tar.xz\n" ++
        gz ++ "  metacodes-1.0.0-x86_64-linux-gnu.tar.gz\n" ++
        xz ++ "  metacodes-1.0.0-x86_64-linux-gnu.tar.xz\n" ++
        gz ++ "  metacodes-1.0.0-x86_64-windows-gnu.zip\n" ++
        gz ++ "  metacodes-1.0.0-x86_64-macos.tar.gz\n" ++
        gz ++ "  metask-agentcore-0.11.0-aarch64-macos.tar.gz\n");
    const mac = try selectAssets(arena, sums, "1.0.0", "aarch64-macos", true);
    try testing.expectEqualStrings("metacodes-1.0.0-aarch64-macos.tar.xz", mac.cli.name);
    try testing.expectEqualStrings(xz, mac.cli.sha256);
    try testing.expectEqualStrings("metask-agentcore-0.11.0-aarch64-macos.tar.gz", mac.sdk.?.name);
    const linux = try selectAssets(arena, sums, "1.0.0", "x86_64-linux-gnu", false);
    try testing.expectEqualStrings("metacodes-1.0.0-x86_64-linux-gnu.tar.xz", linux.cli.name);
    const win = try selectAssets(arena, sums, "1.0.0", "x86_64-windows-gnu", false);
    try testing.expectEqualStrings("metacodes-1.0.0-x86_64-windows-gnu.zip", win.cli.name);
    const gz_only = try selectAssets(arena, sums, "1.0.0", "x86_64-macos", false);
    try testing.expectEqualStrings("metacodes-1.0.0-x86_64-macos.tar.gz", gz_only.cli.name);
    try testing.expectEqualStrings(gz, gz_only.cli.sha256);
}

test "curl exit codes map to what the update reports" {
    var report: Report = .{};
    try testing.expectEqual(Error.HttpStatus, curlError(22, &report));
    try testing.expectEqual(@as(i32, 22), report.curl_exit);
    try testing.expectEqual(Error.ConnectFailed, curlError(6, &report));
    try testing.expectEqual(Error.TlsCertificateFailed, curlError(60, &report));
    try testing.expectEqual(Error.TlsCertificateFailed, curlError(51, &report));
    try testing.expectEqual(Error.TooLarge, curlError(63, &report));
    try testing.expectEqual(Error.InvalidUrl, curlError(1, &report));
    try testing.expectEqual(Error.TransferFailed, curlError(28, &report));
    try testing.expectEqual(Error.TransferFailed, curlError(56, &report));
    try testing.expectEqual(@as(i32, 0), resolveCurlExitCode(0, true, "curl: (7) Failed to connect to 127.0.0.1 port 9: Connection refused\n"));
    try testing.expectEqual(@as(i32, 0), resolveCurlExitCode(0, true, "curl: (22) The requested URL returned error: 503\n"));
    try testing.expectEqual(@as(i32, 60), resolveCurlExitCode(0, false, "curl: (60) SSL certificate problem: certificate has expired\n"));
    try testing.expectEqual(@as(i32, 22), resolveCurlExitCode(0, false, "curl: (22) The requested URL returned error: 404\n"));
    try testing.expectEqual(@as(i32, 0), resolveCurlExitCode(0, false, ""));
    try testing.expectEqual(@as(i32, 7), resolveCurlExitCode(7, false, ""));
    try testing.expect(contentObtained(.http_status_head, "200\nhttps://example.com/tag/v1.0.0\n"));
    try testing.expect(!contentObtained(.http_status_head, "000\nhttps://example.com/latest\n"));
}

test "parseLatestManifest reads CloudBase's latest.txt and its download root" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const h = "d" ** 64;
    const cloudbase = "format=1\nversion=0.15.0\npublished=2026-12-02\n" ++
        "installer-sh\thttps://downloads.metask-ai.com/metacodes/v0.15.0/install.sh\t" ++ h ++ "\n" ++
        "aarch64-macos\thttps://downloads.metask-ai.com/metacodes/v0.15.0/metacodes-0.15.0-aarch64-macos.tar.gz\t" ++ h ++ "\r\n";
    const latest = try parseLatestManifest(arena, cloudbase);
    try testing.expectEqualStrings("0.15.0", latest.version);
    try testing.expectEqualStrings("https://downloads.metask-ai.com/metacodes", latest.root);
    const loopback = try parseLatestManifest(arena, "format=1\nversion=2.0.0\nx\thttp://127.0.0.1:9/files/v2.0.0/a\t" ++ h ++ "\n");
    const with_xz = try parseLatestManifest(arena, cloudbase ++
        "aarch64-macos-xz\thttps://downloads.metask-ai.com/metacodes/v0.15.0/metacodes-0.15.0-aarch64-macos.tar.xz\t" ++ h ++ "\n");
    try testing.expectEqualStrings("0.15.0", with_xz.version);
    try testing.expectEqualStrings("https://downloads.metask-ai.com/metacodes", with_xz.root);
    try testing.expectEqualStrings("http://127.0.0.1:9/files", loopback.root);

    try testing.expectError(error.NoLatestManifest, parseLatestManifest(arena, "<html>not found</html>"));
    try testing.expectError(error.NoLatestManifest, parseLatestManifest(arena, ""));
    try testing.expectError(error.MalformedLatestManifest, parseLatestManifest(arena, "format=2\nversion=1.0.0\n"));
    for ([_][]const u8{
        "format=1\nx\thttps://d.example/v1.0.0/a\t" ++ h ++ "\n",
        "format=1\nversion=1.0.0-dev\nx\thttps://d.example/v1.0.0-dev/a\t" ++ h ++ "\n",
        "format=1\nversion=1.0.0\n",
        "format=1\nversion=1.0.0\nversion=1.0.1\nx\thttps://d.example/v1.0.0/a\t" ++ h ++ "\n",
        "format=1\nversion=1.0.0\nx\thttps://d.example/v1.0.1/a\t" ++ h ++ "\n",
        "format=1\nversion=1.0.0\nx\thttps://d.example/v1.0.0/\t" ++ h ++ "\n",
        "format=1\nversion=1.0.0\nx\thttps://d.example/v1.0.0/a\t" ++ "D" ** 64 ++ "\n",
        "format=1\nversion=1.0.0\nx\thttps://d.example/v1.0.0/a\n",
        "format=1\nversion=1.0.0\nx\thttps://d.example/v1.0.0/a\ty.example/v1.0.0/b\t" ++ h ++ "\n",
        "format=1\nversion=1.0.0\nx\thttps://d.example/v1.0.0/a\t" ++ h ++ "\ny\thttps://e.example/v1.0.0/b\t" ++ h ++ "\n",
        "format=1\nversion=1.0.0\nx\thttp://d.example/v1.0.0/a\t" ++ h ++ "\n",
        "format=1\nversion=1.0.0\nx\thttps://u:p@d.example/v1.0.0/a\t" ++ h ++ "\n",
        "format=1\nversion=1.0.0\nx\thttps://d.example//v1.0.0/a\t" ++ h ++ "\n",
        "format=1\nversion=1.0.0\njunk\n",
    }) |bytes| {
        _ = parseLatestManifest(arena, bytes) catch |err| {
            try testing.expectEqual(error.MalformedLatestManifest, err);
            continue;
        };
        std.debug.print("accepted: {s}\n", .{bytes});
        return error.TestExpectedError;
    }
}

test "Files: where each layout keeps a release's files" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const page: Files = .{ .releases_page = release_source.github_release_base };
    try testing.expectEqualStrings(release_source.github_release_base ++ "/download/1.2.3/metacodes-1.2.3-SHA256SUMS", try page.url(arena, "1.2.3", "metacodes-1.2.3-SHA256SUMS"));
    const root: Files = .{ .download_root = "https://downloads.metask-ai.com/metacodes" };
    try testing.expectEqualStrings("https://downloads.metask-ai.com/metacodes/v1.2.3/metacodes-1.2.3-SHA256SUMS", try root.url(arena, "1.2.3", "metacodes-1.2.3-SHA256SUMS"));
    try testing.expectEqual(Layout.latest_manifest, Layout.of(release_source.cloudbase_release_base).?);
    try testing.expectEqual(Layout.releases_page, Layout.of(release_source.github_release_base).?);
    try testing.expect(Layout.of("https://mirror.example/r") == null);
}

test "looksLikePage: a mirror's fallback page is not a document" {
    try testing.expect(looksLikePage("<!DOCTYPE html><html><head><meta name=\"tcb-spa-fallback\"></head><body>Not found</body></html>"));
    try testing.expect(looksLikePage("\xef\xbb\xbf\r\n  <html>"));
    try testing.expect(!looksLikePage("format=1\nversion=1.0.0\n"));
    try testing.expect(!looksLikePage("a" ** 64 ++ "  metacodes-1.0.0-aarch64-macos.tar.gz\n"));
    try testing.expect(!looksLikePage(""));
}
