//! L2: `metacodes update` end to end against a loopback release mirror
//! (doc/UPDATE_DESIGN.md §11).
//!
//! A fixture release is a real unit directory — manifest v2, file digests —
//! whose `bin/metacodes` is `zig-out/bin/update_unit_probe`: its `install`
//! runs the real installer (apps/cli/src/app/install.zig, no doctor), every other call
//! is only recorded. The mirror serves `latest` as a 302 to `…/tag/<v>`, the
//! release's SHA256SUMS and its archive (`.tar.gz` or `.tar.xz`, `.zip` on
//! Windows), and records every request. Under `/cb` it stands in for CloudBase instead:
//! `latest.txt` names the version, and `/files/v<v>/` holds the release's
//! files. So each test sees what update sent over the wire, what it ran, and
//! what the install looks like afterwards.
const std = @import("std");
const builtin = @import("builtin");
const cc = @import("cc");
const state_env = @import("metacodes-runner").app.state_env;
const harness = @import("harness");
const platform = @import("platform");
const rules_layout = @import("metacodes-base").util.project_rules_layout;
const net = platform.net;
const update = cc.app_update;
const uninstall = cc.app_uninstall;
const install = cc.app_install;
const release_source = cc.app_release_source;
const archive_fixture = cc.app_archive_fixture;

const testing = std.testing;
const is_windows = builtin.os.tag == .windows;
const EXE = if (is_windows) "metacodes.exe" else "metacodes";
const TINYKGD = if (is_windows) "tinykgd.exe" else "tinykgd";
const PROBE = if (is_windows) "zig-out/bin/update_unit_probe.exe" else "zig-out/bin/update_unit_probe";
const EXT = if (is_windows) ".zip" else ".tar.gz";
const LOG_ENV = "METACODES_UPDATE_PROBE_LOG";
const EXIT_ENV = "METACODES_UPDATE_PROBE_EXIT";
const HELP_ENV = "METACODES_UPDATE_PROBE_HELP";
const CURL_EXIT_ENV = "METACODES_UPDATE_PROBE_CURL_EXIT";
const KG_EXIT_ENV = "METACODES_UPDATE_PROBE_KG_EXIT";
const LEAN_PIN_ENV = "METACODES_UPDATE_PROBE_LEAN_SHA256";
const LEAN_AUTO_ENV = "METACODES_UPDATE_PROBE_LEAN_AUTO";
const LEAN_ACTIVE_ENV = "METACODES_UPDATE_PROBE_LEAN_ACTIVE_RULES";
const LEAN_BASE_ENV = "METACODES_LEAN_KERNEL_BASE";
const PROBE_HOME_ENV = "METACODES_UPDATE_PROBE_HOME";
const LEAN_KERNEL = if (is_windows) "metacodes-lean-kernel.exe" else "metacodes-lean-kernel";
const LEGACY_KERNEL_SUFFIX = if (is_windows) ".exe" else "";

// ── the mirror ───────────────────────────────────────────────────────────────

const Route = struct {
    path: []const u8,
    status: []const u8 = "200 OK",
    location: ?[]const u8 = null,
    body: []const u8 = "",
};

const Mirror = struct {
    gpa: std.mem.Allocator,
    listener: net.Listener,
    routes: std.ArrayList(Route) = .empty,
    fallback_page: ?[]const u8 = null,
    fail_first_per_path: bool = false,
    requests: std.ArrayList([]u8) = .empty,
    mutex: platform.sync.Mutex = .{},
    stopping: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,

    fn start(gpa: std.mem.Allocator) !*Mirror {
        const self = try gpa.create(Mirror);
        self.* = .{ .gpa = gpa, .listener = try net.listenLoopback(0, 16) };
        self.thread = try std.Thread.spawn(.{}, serve, .{self});
        return self;
    }

    fn stop(self: *Mirror) void {
        self.stopping.store(true, .release);
        if (harness.clientRoundtrip(self.gpa, self.listener.port, "GET /__stop HTTP/1.1\r\n\r\n", null)) |bytes| self.gpa.free(bytes) else |_| {}
        if (self.thread) |thread| thread.join();
        net.closeSocket(self.listener.sock);
        for (self.requests.items) |request| self.gpa.free(request);
        self.requests.deinit(self.gpa);
        self.routes.deinit(self.gpa);
        self.gpa.destroy(self);
    }

    /// Routes are matched on the path after `/r`.
    fn route(self: *Mirror, r: Route) !void {
        _ = self.mutex.lock();
        defer _ = self.mutex.unlock();
        for (self.routes.items) |*existing| if (std.mem.eql(u8, existing.path, r.path)) {
            existing.* = r;
            return;
        };
        try self.routes.append(self.gpa, r);
    }

    fn base(self: *Mirror, arena: std.mem.Allocator) ![]const u8 {
        return std.fmt.allocPrint(arena, "http://127.0.0.1:{d}/r", .{self.listener.port});
    }

    fn requestCount(self: *Mirror) usize {
        _ = self.mutex.lock();
        defer _ = self.mutex.unlock();
        return self.requests.items.len;
    }

    /// Whether a request for a path ending in `suffix` was made.
    fn requested(self: *Mirror, suffix: []const u8) bool {
        _ = self.mutex.lock();
        defer _ = self.mutex.unlock();
        for (self.requests.items) |path| if (std.mem.endsWith(u8, path, suffix)) return true;
        return false;
    }

    fn clearRequests(self: *Mirror) void {
        _ = self.mutex.lock();
        defer _ = self.mutex.unlock();
        for (self.requests.items) |request| self.gpa.free(request);
        self.requests.clearRetainingCapacity();
    }

    fn serve(self: *Mirror) void {
        while (true) {
            const conn = net.acceptConn(self.listener.sock) orelse {
                if (self.stopping.load(.acquire)) return;
                continue;
            };
            defer net.closeSocket(conn);
            if (self.stopping.load(.acquire)) return;
            net.setRecvTimeoutMs(conn, 5000);
            var buf: [8192]u8 = undefined;
            var got: usize = 0;
            while (got < buf.len and std.mem.indexOf(u8, buf[0..got], "\r\n\r\n") == null) {
                const n = net.recv(conn, buf[got..]);
                if (n <= 0) break;
                got += @intCast(n);
            }
            const line_end = std.mem.indexOf(u8, buf[0..got], "\r\n") orelse continue;
            var parts = std.mem.splitScalar(u8, buf[0..line_end], ' ');
            const method = parts.next() orelse continue;
            const target = parts.next() orelse continue;
            const path = if (std.mem.startsWith(u8, target, "/r")) target[2..] else target;
            var response: std.ArrayList(u8) = .empty;
            defer response.deinit(self.gpa);
            {
                _ = self.mutex.lock();
                defer _ = self.mutex.unlock();
                var seen_before = false;
                if (self.fail_first_per_path) {
                    for (self.requests.items) |prev| {
                        if (std.mem.eql(u8, prev, path)) {
                            seen_before = true;
                            break;
                        }
                    }
                }
                const copy = self.gpa.dupe(u8, path) catch continue;
                self.requests.append(self.gpa, copy) catch self.gpa.free(copy);
                const found: Route = if (self.fail_first_per_path and !seen_before)
                    .{ .path = path, .status = "503 Service Unavailable", .body = "busy" }
                else for (self.routes.items) |r| {
                    if (std.mem.eql(u8, r.path, path)) break r;
                } else if (self.fallback_page) |page|
                    .{ .path = path, .body = page }
                else
                    .{ .path = path, .status = "404 Not Found", .body = "not here" };
                response.print(self.gpa, "HTTP/1.1 {s}\r\nContent-Length: {d}\r\nConnection: close\r\n", .{ found.status, found.body.len }) catch continue;
                if (found.location) |location| response.print(self.gpa, "Location: {s}\r\n", .{location}) catch continue;
                response.appendSlice(self.gpa, "\r\n") catch continue;
                if (!std.mem.eql(u8, method, "HEAD")) response.appendSlice(self.gpa, found.body) catch continue;
            }
            var sent: usize = 0;
            while (sent < response.items.len) {
                const n = net.send(conn, response.items[sent..]);
                if (n <= 0) break;
                sent += @intCast(n);
            }
        }
    }
};

// ── fixture releases ─────────────────────────────────────────────────────────

const Content = union(enum) { text: []const u8, probe };

const ExtraFile = struct {
    rel: []const u8,
    data: []const u8,
    exec: bool = false,
};

const Release = struct {
    version: []const u8,
    tinykgd: Content = .{ .text = "tinykgd-1" },
    /// What the manifest says, when it is not `version` (a mislabelled release).
    manifest_version: ?[]const u8 = null,
    target: []const u8 = update.hostTargetId(),
    extra_files: []const ExtraFile = &.{},
    lean_pin: ?[]const u8 = null,
};

const Env = struct {
    arena_state: std.heap.ArenaAllocator,
    tmp: testing.TmpDir,
    root: []const u8,
    probe: []const u8,
    log_path: []const u8,
    prefix: []const u8,
    mirror: *Mirror,
    units: usize = 0,
    log: std.Io.Writer.Allocating,
    default_base: ?[]const u8 = null,

    fn init(self: *Env) !void {
        self.arena_state = .init(testing.allocator);
        const a = self.arena_state.allocator();
        self.tmp = testing.tmpDir(.{});
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        self.root = try a.dupe(u8, buf[0..try self.tmp.dir.realPath(testing.io, &buf)]);
        self.probe = std.Io.Dir.cwd().readFileAlloc(testing.io, PROBE, a, .limited(64 << 20)) catch |err| {
            std.debug.print("update_test: {s} is missing (zig build test:harness): {s}\n", .{ PROBE, @errorName(err) });
            return err;
        };
        self.log_path = try std.fs.path.join(a, &.{ self.root, "probe.log" });
        self.prefix = try std.fs.path.join(a, &.{ self.root, "opt", "mc" });
        self.mirror = try Mirror.start(testing.allocator);
        self.log = .init(a);
        self.default_base = null;
        platform.paths.setEnv(LOG_ENV, try a.dupeZ(u8, self.log_path));
        platform.paths.unsetEnv(EXIT_ENV);
        platform.paths.unsetEnv(HELP_ENV);
        platform.paths.unsetEnv(CURL_EXIT_ENV);
        platform.paths.unsetEnv(KG_EXIT_ENV);
        platform.paths.unsetEnv(LEAN_PIN_ENV);
        platform.paths.unsetEnv(LEAN_AUTO_ENV);
        platform.paths.unsetEnv(LEAN_ACTIVE_ENV);
        platform.paths.unsetEnv(LEAN_BASE_ENV);
        platform.paths.unsetEnv(PROBE_HOME_ENV);
    }

    fn deinit(self: *Env) void {
        platform.paths.unsetEnv(PROBE_HOME_ENV);
        platform.paths.unsetEnv(LEAN_PIN_ENV);
        platform.paths.unsetEnv(LEAN_AUTO_ENV);
        platform.paths.unsetEnv(LEAN_ACTIVE_ENV);
        platform.paths.unsetEnv(LEAN_BASE_ENV);
        platform.paths.unsetEnv(LOG_ENV);
        platform.paths.unsetEnv(EXIT_ENV);
        platform.paths.unsetEnv(HELP_ENV);
        platform.paths.unsetEnv(CURL_EXIT_ENV);
        platform.paths.unsetEnv(KG_EXIT_ENV);
        self.mirror.stop();
        self.tmp.cleanup();
        self.arena_state.deinit();
    }

    fn arena(self: *Env) std.mem.Allocator {
        return self.arena_state.allocator();
    }

    const Staged = struct { dir: []const u8, members: []const archive_fixture.Member, root_name: []const u8 };

    /// A release unit directory, and the archive members that hold it.
    fn stage(self: *Env, release: Release) !Staged {
        const a = self.arena();
        self.units += 1;
        const root_name = try std.fmt.allocPrint(a, "metacodes-{s}-{s}", .{ release.version, release.target });
        const dir = try std.fs.path.join(a, &.{ self.root, "units", try std.fmt.allocPrint(a, "{d}", .{self.units}), root_name });
        const Item = struct { rel: []const u8, data: []const u8, exec: bool };
        const tinykgd: Item = switch (release.tinykgd) {
            .text => |t| .{ .rel = "vendor/tinykg/" ++ TINYKGD, .data = t, .exec = false },
            .probe => .{ .rel = "vendor/tinykg/" ++ TINYKGD, .data = self.probe, .exec = true },
        };
        var items: std.ArrayList(Item) = .empty;
        try items.appendSlice(a, &.{
            .{ .rel = "bin/" ++ EXE, .data = self.probe, .exec = true },
            .{ .rel = "vendor/tinykg/" ++ (if (is_windows) "tinykg.exe" else "tinykg"), .data = "tinykg-1", .exec = false },
            tinykgd,
            .{ .rel = "share/doc/README.md", .data = try std.fmt.allocPrint(a, "metacodes {s}\n", .{release.version}), .exec = false },
        });
        for (release.extra_files) |extra| {
            try items.append(a, .{ .rel = extra.rel, .data = extra.data, .exec = extra.exec });
        }
        var files: std.ArrayList(install.FileEntry) = .empty;
        var members: std.ArrayList(archive_fixture.Member) = .empty;
        for (items.items) |item| {
            const path = try std.fs.path.join(a, &.{ dir, item.rel });
            try std.Io.Dir.cwd().createDirPath(testing.io, std.fs.path.dirname(path).?);
            try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = path, .data = item.data, .flags = .{ .permissions = if (item.exec) .executable_file else .default_file } });
            var digest: [32]u8 = undefined;
            std.crypto.hash.sha2.Sha256.hash(item.data, &digest, .{});
            try files.append(a, .{ .path = item.rel, .sha256 = try a.dupe(u8, &std.fmt.bytesToHex(digest, .lower)) });
            try members.append(a, .{ .name = try std.fmt.allocPrint(a, "{s}/{s}", .{ root_name, item.rel }), .kind = if (item.exec) .executable else .file, .data = item.data });
        }
        const Component = struct { role: []const u8, name: []const u8, path: []const u8, sha256: []const u8, delivery: []const u8 };
        const components: []const Component = if (release.lean_pin) |pin| &.{.{
            .role = "runtime_asset",
            .name = "lean_kernel",
            .path = "libexec/metacodes/" ++ LEAN_KERNEL,
            .sha256 = pin,
            .delivery = "on_demand",
        }} else &.{};
        const manifest = try std.json.Stringify.valueAlloc(a, .{
            .schema_version = 2,
            .name = "metacodes-cli",
            .release = .{ .version = release.manifest_version orelse release.version, .channel = "stable" },
            .source = .{ .commit = "0123456789ab", .dirty = false },
            .target = .{ .id = release.target },
            .build = .{ .tui = "embedded" },
            .components = components,
            .files = files.items,
        }, .{ .whitespace = .indent_2 });
        try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = try std.fs.path.join(a, &.{ dir, "manifest.json" }), .data = manifest });
        try members.append(a, .{ .name = try std.fmt.allocPrint(a, "{s}/manifest.json", .{root_name}), .data = manifest });
        return .{ .dir = dir, .members = members.items, .root_name = root_name };
    }

    /// Install `release` at the prefix directly, recording `source`.
    fn installDirect(self: *Env, release: Release, source: ?release_source.UpdateSource) !void {
        const staged = try self.stage(release);
        _ = try install.run(self.arena(), testing.io, staged.dir, .{
            .prefix = self.prefix,
            .upgrade = true,
            .allow_downgrade = true,
            .update_source = if (source) |s| .{ .set = s } else .keep,
            .self_check = false,
        }, &self.log.writer);
        self.clearProbeLog();
    }

    /// Publish `release` on the mirror: SUMS and its archive. `bad_sum`
    /// publishes a sum the archive does not match.
    fn publish(self: *Env, release: Release, bad_sum: bool) !void {
        const a = self.arena();
        const staged = try self.stage(release);
        const bytes = if (is_windows) try archive_fixture.zip(a, staged.members) else try archive_fixture.tarGz(a, staged.members);
        const asset = try std.fmt.allocPrint(a, "metacodes-{s}-{s}{s}", .{ release.version, update.hostTargetId(), EXT });
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
        var hex = std.fmt.bytesToHex(digest, .lower);
        if (bad_sum) hex[0] = if (hex[0] == '0') '1' else '0';
        const sums = try std.fmt.allocPrint(a, "{s}  {s}\n", .{ &hex, asset });
        try self.mirror.route(.{ .path = try std.fmt.allocPrint(a, "/download/{s}/{s}", .{ release.version, asset }), .body = bytes });
        try self.mirror.route(.{ .path = try std.fmt.allocPrint(a, "/download/{s}/metacodes-{s}-SHA256SUMS", .{ release.version, release.version }), .body = sums });
    }

    /// `latest` redirects to the tag's page, which answers 200 as GitHub's
    /// does (update, like install.sh, follows to it with HEAD requests).
    fn setLatest(self: *Env, version: []const u8) !void {
        const a = self.arena();
        const tag = try std.fmt.allocPrint(a, "/tag/{s}", .{version});
        try self.mirror.route(.{
            .path = "/latest",
            .status = "302 Found",
            .location = try std.fmt.allocPrint(a, "{s}{s}", .{ try self.mirror.base(a), tag }),
        });
        try self.mirror.route(.{ .path = tag, .body = "release page" });
    }

    fn base(self: *Env) ![]const u8 {
        return self.mirror.base(self.arena());
    }

    fn mirrorSource(self: *Env) !release_source.UpdateSource {
        return release_source.parseBase(self.arena(), try self.base());
    }

    fn cloudBase(self: *Env) ![]const u8 {
        return std.fmt.allocPrint(self.arena(), "{s}/cb", .{try self.base()});
    }

    fn defaultBase(self: *Env) ![]const u8 {
        return self.default_base orelse self.base();
    }

    fn recordText(self: *Env) ![]const u8 {
        const path = try std.fs.path.join(self.arena(), &.{ self.prefix, "etc", "metacodes", "install.json" });
        return std.Io.Dir.cwd().readFileAlloc(testing.io, path, self.arena(), .limited(64 << 10));
    }

    fn setRecordSource(self: *Env, member: []const u8) !void {
        const a = self.arena();
        const path = try std.fs.path.join(a, &.{ self.prefix, "etc", "metacodes", "install.json" });
        const text = try std.Io.Dir.cwd().readFileAlloc(testing.io, path, a, .limited(64 << 10));
        const close = std.mem.lastIndexOfScalar(u8, text, '}') orelse return error.TestExpectedEqual;
        const edited = try std.fmt.allocPrint(a, "{s},\n  \"update_source\": {s}\n}}\n", .{ std.mem.trimEnd(u8, text[0..close], " \r\n"), member });
        try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = path, .data = edited });
    }

    fn cloudBaseSource(self: *Env) !release_source.UpdateSource {
        return release_source.parseBase(self.arena(), try self.cloudBase());
    }

    fn publishCloudBase(self: *Env, release: Release) !void {
        const a = self.arena();
        const staged = try self.stage(release);
        const bytes = if (is_windows) try archive_fixture.zip(a, staged.members) else try archive_fixture.tarGz(a, staged.members);
        const asset = try std.fmt.allocPrint(a, "metacodes-{s}-{s}{s}", .{ release.version, update.hostTargetId(), EXT });
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
        const sums = try std.fmt.allocPrint(a, "{s}  {s}\n", .{ &std.fmt.bytesToHex(digest, .lower), asset });
        try self.mirror.route(.{ .path = try std.fmt.allocPrint(a, "/files/v{s}/{s}", .{ release.version, asset }), .body = bytes });
        try self.mirror.route(.{ .path = try std.fmt.allocPrint(a, "/files/v{s}/metacodes-{s}-SHA256SUMS", .{ release.version, release.version }), .body = sums });
    }

    fn publishCloudBaseWithXz(self: *Env, release: Release) !void {
        const a = self.arena();
        const staged = try self.stage(release);
        const archives: []const struct { ext: []const u8, bytes: []const u8 } = if (is_windows)
            &.{.{ .ext = ".zip", .bytes = try archive_fixture.zip(a, staged.members) }}
        else
            &.{
                .{ .ext = ".tar.gz", .bytes = try archive_fixture.tarGz(a, staged.members) },
                .{ .ext = ".tar.xz", .bytes = try archive_fixture.tarXz(a, staged.members) },
            };
        var sums: std.ArrayList(u8) = .empty;
        for (archives) |archive| {
            const asset = try std.fmt.allocPrint(a, "metacodes-{s}-{s}{s}", .{ release.version, update.hostTargetId(), archive.ext });
            var digest: [32]u8 = undefined;
            std.crypto.hash.sha2.Sha256.hash(archive.bytes, &digest, .{});
            try sums.print(a, "{s}  {s}\n", .{ &std.fmt.bytesToHex(digest, .lower), asset });
            try self.mirror.route(.{ .path = try std.fmt.allocPrint(a, "/files/v{s}/{s}", .{ release.version, asset }), .body = archive.bytes });
        }
        try self.mirror.route(.{ .path = try std.fmt.allocPrint(a, "/files/v{s}/metacodes-{s}-SHA256SUMS", .{ release.version, release.version }), .body = sums.items });
    }

    fn setLatestManifest(self: *Env, version: []const u8) !void {
        const a = self.arena();
        const files = try std.fmt.allocPrint(a, "{s}/files/v{s}", .{ try self.base(), version });
        const h = "e" ** 64;
        try self.mirror.route(.{ .path = "/cb/latest.txt", .body = try std.fmt.allocPrint(a, "format=1\nversion={s}\npublished=2026-12-02\n" ++
            "installer-sh\t{s}/install.sh\t" ++ h ++ "\n" ++
            "{s}\t{s}/metacodes-{s}-{s}{s}\t" ++ h ++ "\n", .{ version, files, update.hostTargetId(), files, version, update.hostTargetId(), EXT }) });
    }

    fn sideSession(self: *Env) ![]const u8 {
        const path = try std.fs.path.join(self.arena(), &.{ self.prefix, "sessions", EXE });
        try std.Io.Dir.cwd().createDirPath(testing.io, std.fs.path.dirname(path).?);
        try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = path, .data = self.probe, .flags = .{ .permissions = .executable_file } });
        return path;
    }

    fn curlStandIn(self: *Env) ![]const u8 {
        const path = try std.fs.path.join(self.arena(), &.{ self.root, if (is_windows) "curl.exe" else "curl" });
        try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = path, .data = self.probe, .flags = .{ .permissions = .executable_file } });
        return path;
    }

    /// `update.Options` without the prefix, which is always the env's.
    const RunOptions = struct {
        check: bool = false,
        version: ?[]const u8 = null,
        release_base: ?[]const u8 = null,
        allow_downgrade: bool = false,
        no_sdk: bool = false,
        ignore_running: bool = false,
        verbose: bool = false,
        curl: ?[]const u8 = null,
        skip_lean: bool = false,
    };

    fn run(self: *Env, options: RunOptions) !update.Outcome {
        self.log.clearRetainingCapacity();
        return update.run(self.arena(), testing.io, .{
            .prefix = self.prefix,
            .check = options.check,
            .version = options.version,
            .release_base = options.release_base,
            .allow_downgrade = options.allow_downgrade,
            .no_sdk = options.no_sdk,
            .ignore_running = options.ignore_running,
            .skip_lean = options.skip_lean,
            .verbose = options.verbose,
            .hooks = .{ .curl = options.curl, .release_base = try self.defaultBase() },
        }, &self.log.writer);
    }

    fn probeLog(self: *Env) []const u8 {
        return std.Io.Dir.cwd().readFileAlloc(testing.io, self.log_path, self.arena(), .limited(1 << 20)) catch "";
    }

    fn clearProbeLog(self: *Env) void {
        std.Io.Dir.cwd().deleteFile(testing.io, self.log_path) catch {};
    }

    fn leaveSdk(self: *Env) !void {
        const a = self.arena();
        const lib = try std.fs.path.join(a, &.{ self.prefix, "sdk", "agentcore", "lib", "libagentcore.a" });
        try std.Io.Dir.cwd().createDirPath(testing.io, std.fs.path.dirname(lib).?);
        try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = lib, .data = "library" });
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash("library", &digest, .{});
        const manifest = try std.fmt.allocPrint(a, "{{\"name\": \"agentcore\", \"files\": [{{\"path\": \"lib/libagentcore.a\", \"sha256\": \"{s}\"}}]}}\n", .{&std.fmt.bytesToHex(digest, .lower)});
        try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = try std.fs.path.join(a, &.{ self.prefix, "sdk", "agentcore", "manifest.json" }), .data = manifest });
    }

    fn sdkLeft(self: *Env) bool {
        const manifest = std.fs.path.join(self.arena(), &.{ self.prefix, "sdk", "agentcore", "manifest.json" }) catch return true;
        std.Io.Dir.cwd().access(testing.io, manifest, .{}) catch return false;
        return true;
    }

    fn noStaging(self: *Env) !void {
        var dir = std.Io.Dir.cwd().openDir(testing.io, try std.fs.path.join(self.arena(), &.{ self.prefix, ".update" }), .{ .iterate = true }) catch return;
        defer dir.close(testing.io);
        var it = dir.iterate();
        while (try it.next(testing.io)) |entry| try testing.expect(!std.mem.startsWith(u8, entry.name, "run-"));
    }
};

fn expectLine(log: []const u8, expected: []const []const u8) !void {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(testing.allocator);
    for (expected, 0..) |part, i| {
        if (i > 0) try buf.append(testing.allocator, '\t');
        try buf.appendSlice(testing.allocator, part);
    }
    var lines = std.mem.splitScalar(u8, log, '\n');
    while (lines.next()) |line| if (std.mem.eql(u8, std.mem.trimEnd(u8, line, "\r"), buf.items)) return;
    std.debug.print("expected probe line:\n  {s}\nprobe log:\n{s}\n", .{ buf.items, log });
    return error.TestExpectedEqual;
}

// ── release installs ─────────────────────────────────────────────────────────

test "update: a release install moves to the latest release from the default base; a recorded mirror is ignored and not kept" {
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    try env.installDirect(.{ .version = "1.0.0" }, null);
    try env.setRecordSource("{\"kind\": \"release\", \"base\": \"https://github.com/metask-ai/metacodes/releases\"}");
    try env.publish(.{ .version = "1.1.0", .tinykgd = .{ .text = "tinykgd-1" } }, false);
    try env.setLatest("1.1.0");

    const outcome = try env.run(.{});
    try testing.expectEqual(update.Action.upgrade, outcome.action);
    try testing.expectEqualStrings("1.0.0", outcome.from);
    try testing.expectEqualStrings("1.1.0", outcome.to);
    try testing.expectEqualStrings(try env.base(), outcome.origin);
    try testing.expect(env.mirror.requested("/latest.txt"));
    try testing.expect(env.mirror.requested("/latest"));

    // Exactly the installer contract, run from the staged unit.
    try expectLine(env.probeLog(), &.{ "install", "--help" });
    try expectLine(env.probeLog(), &.{ "install", "--prefix", env.prefix, "--upgrade" });

    const measured = try install.measure(env.arena(), testing.io, env.prefix);
    try testing.expect(measured.intact());
    try testing.expectEqualStrings("1.1.0", measured.manifest.?.release.version);
    try testing.expect(measured.record.update_source == .default_release);
    try testing.expect(std.mem.indexOf(u8, try env.recordText(), "update_source") == null);
    try env.noStaging();
    // Same TinyKG digests and no service provisioned: no repin.
    try testing.expect(std.mem.indexOf(u8, env.probeLog(), "kg\tinstall") == null);
}

test "update: an install that is up to date, or newer than the latest, downloads nothing" {
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    try env.installDirect(.{ .version = "1.1.0" }, try env.mirrorSource());
    try env.publish(.{ .version = "1.1.0" }, false);
    try env.setLatest("1.1.0");

    const same = try env.run(.{});
    try testing.expectEqual(update.Action.up_to_date, same.action);
    try testing.expect(env.mirror.requested("/latest"));
    try testing.expect(!env.mirror.requested("SHA256SUMS"));
    try testing.expect(!env.mirror.requested(EXT));

    // GitHub's Latest label behind the install.
    env.mirror.clearRequests();
    try env.installDirect(.{ .version = "1.2.0" }, null);
    const newer = try env.run(.{});
    try testing.expectEqual(update.Action.newer_installed, newer.action);
    try testing.expect(env.mirror.requested("/latest"));
    try testing.expect(!env.mirror.requested("SHA256SUMS"));
    try testing.expect(!env.mirror.requested(EXT));
    try testing.expectEqualStrings("", env.probeLog());
}

test "update: a damaged install is repaired from the same release" {
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    try env.installDirect(.{ .version = "1.1.0" }, try env.mirrorSource());
    try env.publish(.{ .version = "1.1.0" }, false);
    try env.setLatest("1.1.0");
    const daemon = try std.fs.path.join(env.arena(), &.{ env.prefix, "vendor", "tinykg", TINYKGD });
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = daemon, .data = "damaged" });

    const outcome = try env.run(.{});
    try testing.expectEqual(update.Action.repair, outcome.action);
    try testing.expect((try install.measure(env.arena(), testing.io, env.prefix)).intact());
}

test "update: a download that does not match the sums, or a mislabelled unit, never runs and changes nothing" {
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    try env.installDirect(.{ .version = "1.0.0" }, try env.mirrorSource());
    try env.publish(.{ .version = "1.1.0" }, true);
    try env.setLatest("1.1.0");
    try testing.expectError(error.DigestMismatch, env.run(.{}));
    try testing.expectEqualStrings("", env.probeLog());
    try testing.expectEqualStrings("1.0.0", (try install.measure(env.arena(), testing.io, env.prefix)).record.version);
    try env.noStaging();

    // The archive says 1.1.1 inside while it is published as 1.1.0.
    try env.publish(.{ .version = "1.1.0", .manifest_version = "1.1.1" }, false);
    try testing.expectError(error.StagedUnitMismatch, env.run(.{}));
    try testing.expectEqualStrings("", env.probeLog());
    try testing.expect((try install.measure(env.arena(), testing.io, env.prefix)).intact());
    try env.noStaging();
}

test "update: --check reports an update and fetches no archive; --version older needs --allow-downgrade" {
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    try env.installDirect(.{ .version = "1.1.0" }, try env.mirrorSource());
    try env.publish(.{ .version = "1.2.0" }, false);
    try env.publish(.{ .version = "1.0.0" }, false);
    try env.setLatest("1.2.0");

    const checked = try env.run(.{ .check = true });
    try testing.expectEqual(update.Action.upgrade, checked.action);
    try testing.expect(checked.checked_only and checked.changes());
    try testing.expectEqual(@as(usize, 0), checked.sessions.len);
    try testing.expectEqual(@as(usize, 0), checked.services.len);
    try testing.expect(std.mem.indexOf(u8, env.log.written(), "run from") == null);
    try testing.expect(std.mem.indexOf(u8, try jsonOf(&env, checked), "\"checked_only\":true,\"stopped_services\":[],\"running_sessions\":[],\"sessions\":[],\"services\":[]") != null);
    try testing.expect(!env.mirror.requested("SHA256SUMS"));
    try testing.expectEqualStrings("", env.probeLog());

    try testing.expectError(error.DowngradeRefused, env.run(.{ .version = "1.0.0" }));
    try testing.expectEqualStrings("", env.probeLog());
    const down = try env.run(.{ .version = "1.0.0", .allow_downgrade = true });
    try testing.expectEqual(update.Action.downgrade, down.action);
    try expectLine(env.probeLog(), &.{ "install", "--prefix", env.prefix, "--upgrade", "--allow-downgrade" });
    try testing.expectEqualStrings("1.0.0", (try install.measure(env.arena(), testing.io, env.prefix)).record.version);
}

test "update: --release-base serves one run and is not recorded; the next update reads the default base again" {
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    try env.installDirect(.{ .version = "1.0.0" }, null);
    env.default_base = try env.cloudBase();
    try env.publishCloudBase(.{ .version = "1.1.0" });
    try env.setLatestManifest("1.1.0");

    const outcome = try env.run(.{ .release_base = try env.cloudBase() });
    try testing.expectEqual(update.Action.upgrade, outcome.action);
    try testing.expectEqualStrings(try env.cloudBase(), outcome.origin);
    try testing.expect(env.mirror.requested("/cb/latest.txt"));
    try testing.expect(std.mem.indexOf(u8, try env.recordText(), "update_source") == null);

    env.mirror.clearRequests();
    env.default_base = null;
    try env.setLatest("1.1.0");
    const again = try env.run(.{});
    try testing.expectEqual(update.Action.up_to_date, again.action);
    try testing.expect(env.mirror.requested("/latest"));
    try testing.expect(!env.mirror.requested("/cb/latest.txt"));
}

test "update: a unit older than 0.18.2 is handed CloudBase as its base; a newer one, or one whose installer does not name the option, is not" {
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    try env.installDirect(.{ .version = "0.18.0" }, null);
    try env.publish(.{ .version = "0.18.1" }, false);
    try env.setLatest("0.18.1");
    _ = try env.run(.{});
    try expectLine(env.probeLog(), &.{ "install", "--prefix", env.prefix, "--upgrade", "--release-base", release_source.cloudbase_release_base });

    env.clearProbeLog();
    try env.publish(.{ .version = "0.18.2" }, false);
    try env.setLatest("0.18.2");
    _ = try env.run(.{});
    try expectLine(env.probeLog(), &.{ "install", "--prefix", env.prefix, "--upgrade" });

    env.clearProbeLog();
    try env.installDirect(.{ .version = "0.18.0" }, null);
    try env.publish(.{ .version = "0.18.1" }, false);
    try env.setLatest("0.18.1");
    platform.paths.setEnv(HELP_ENV, "usage: metacodes install --prefix <dir> [--upgrade] [--allow-downgrade]\n");
    defer platform.paths.unsetEnv(HELP_ENV);
    _ = try env.run(.{});
    try expectLine(env.probeLog(), &.{ "install", "--prefix", env.prefix, "--upgrade" });
}

test "update: a failed installer is reported, and the next update converges" {
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    try env.installDirect(.{ .version = "1.0.0" }, try env.mirrorSource());
    try env.publish(.{ .version = "1.1.0" }, false);
    try env.setLatest("1.1.0");

    platform.paths.setEnv(EXIT_ENV, "1");
    try testing.expectError(error.InstallFailed, env.run(.{}));
    platform.paths.unsetEnv(EXIT_ENV);
    // The executable is in place (on Windows: renamed back) and unchanged.
    const exe = try std.fs.path.join(env.arena(), &.{ env.prefix, "bin", EXE });
    try std.Io.Dir.cwd().access(testing.io, exe, .{});
    try testing.expectEqualStrings("1.0.0", (try install.measure(env.arena(), testing.io, env.prefix)).record.version);

    // A half-written install: the record already names 1.1.0.
    const record = try std.fs.path.join(env.arena(), &.{ env.prefix, "etc", "metacodes", "install.json" });
    const text = try std.Io.Dir.cwd().readFileAlloc(testing.io, record, env.arena(), .limited(64 << 10));
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = record, .data = try std.mem.replaceOwned(u8, env.arena(), text, "\"1.0.0\"", "\"1.1.0\"") });
    const outcome = try env.run(.{});
    try testing.expectEqual(update.Action.repair, outcome.action);
    try testing.expect((try install.measure(env.arena(), testing.io, env.prefix)).intact());
    if (is_windows) {
        // The executable renamed aside by the successful run is removed by the next.
        _ = try env.run(.{});
        var bin = try std.Io.Dir.cwd().openDir(testing.io, try std.fs.path.join(env.arena(), &.{ env.prefix, "bin" }), .{ .iterate = true });
        defer bin.close(testing.io);
        var it = bin.iterate();
        var old: usize = 0;
        while (try it.next(testing.io)) |entry| if (std.mem.endsWith(u8, entry.name, ".old")) {
            old += 1;
        };
        try testing.expect(old <= 1); // the last run's own
    }
}

test "update: changed TinyKG binaries repin a provisioned TinyKG service" {
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    try env.installDirect(.{ .version = "1.0.0" }, try env.mirrorSource());
    try env.publish(.{ .version = "1.1.0", .tinykgd = .{ .text = "tinykgd-2" } }, false);
    try env.setLatest("1.1.0");

    // Not provisioned: nothing to repin.
    _ = try env.run(.{});
    try testing.expect(std.mem.indexOf(u8, env.probeLog(), "kg\tinstall") == null);

    try env.installDirect(.{ .version = "1.0.0" }, null);
    const kg_dir = try std.fs.path.join(env.arena(), &.{ env.prefix, "state", "kg" });
    try std.Io.Dir.cwd().createDirPath(testing.io, kg_dir);
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = try std.fs.path.join(env.arena(), &.{ kg_dir, "daemon.json" }), .data = "{}" });
    env.clearProbeLog();
    _ = try env.run(.{});
    try expectLine(env.probeLog(), &.{ "kg", "install" });
}

test "update: the TinyKG repin prints nothing when it succeeds and all it printed when it fails" {
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    try env.publish(.{ .version = "1.1.0", .tinykgd = .{ .text = "tinykgd-2" } }, false);
    try env.setLatest("1.1.0");
    const kg_dir = try std.fs.path.join(env.arena(), &.{ env.prefix, "state", "kg" });

    for ([_][:0]const u8{ "0", "1" }) |code| {
        try env.installDirect(.{ .version = "1.0.0" }, try env.mirrorSource());
        try std.Io.Dir.cwd().createDirPath(testing.io, kg_dir);
        try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = try std.fs.path.join(env.arena(), &.{ kg_dir, "daemon.json" }), .data = "{}" });
        platform.paths.setEnv(KG_EXIT_ENV, code);
        const outcome = try env.run(.{});
        const log = env.log.written();
        try testing.expect(std.mem.indexOf(u8, log, "repinning the TinyKG service (") == null);
        if (std.mem.eql(u8, code, "0")) {
            try testing.expect(std.mem.indexOf(u8, log, "TinyKG configured.") == null);
            try testing.expect(std.mem.indexOf(u8, log, "kg install diagnostic") == null);
            try testing.expectEqual(@as(usize, 0), outcome.notes.len);
        } else {
            try testing.expect(std.mem.indexOf(u8, log, "TinyKG configured.\n  store:   /probe/kg/store\n") != null);
            try testing.expect(std.mem.indexOf(u8, log, "kg install diagnostic") != null);
            try testing.expectEqual(@as(usize, 1), outcome.notes.len);
            try testing.expect(std.mem.indexOf(u8, outcome.notes[0], "repinning the TinyKG service failed") != null);
        }
    }
}

test "update: a release update prints the new version and how to run it; --verbose the details" {
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    try env.publish(.{ .version = "1.1.0" }, false);
    try env.setLatest("1.1.0");

    try env.installDirect(.{ .version = "1.0.0" }, try env.mirrorSource());
    _ = try env.run(.{});
    try testing.expectEqualStrings(try std.fmt.allocPrint(env.arena(), "update: metacodes 1.0.0 → 1.1.0\nmetacodes 1.1.0 is updated.\n  run: {s}\n", .{try std.fs.path.join(env.arena(), &.{ env.prefix, "bin", EXE })}), env.log.written());

    _ = try env.run(.{});
    try testing.expectEqualStrings("update: metacodes 1.1.0 is up to date\n", env.log.written());

    try env.installDirect(.{ .version = "1.0.0" }, try env.mirrorSource());
    _ = try env.run(.{ .verbose = true });
    const verbose = env.log.written();
    for ([_][]const u8{ "checking ", "downloading metacodes-1.1.0-", "SHA-256 matches the release", "metacodes 1.1.0 is installed at " }) |line| {
        try testing.expect(std.mem.indexOf(u8, verbose, line) != null);
    }
    try testing.expect(std.mem.indexOf(u8, verbose, "is updated.") == null);

    try env.installDirect(.{ .version = "1.0.0" }, try env.mirrorSource());
    platform.paths.setEnv(EXIT_ENV, "4");
    try testing.expectError(error.InstallFailed, env.run(.{}));
    try testing.expect(std.mem.indexOf(u8, env.log.written(), "the installer exited with 4") != null);
    try testing.expect(std.mem.indexOf(u8, env.log.written(), "error: install failed (ProbeExit)\n") != null);
}

test "update: --verbose reaches a release unit whose installer names it, and only then" {
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    try env.publish(.{ .version = "1.1.0" }, false);
    try env.setLatest("1.1.0");
    const verbose_help =
        \\usage: metacodes install --prefix <dir> [--sdk <agentcore-bundle-dir>]
        \\                         [--upgrade] [--allow-downgrade] [--force]
        \\                         [--release-base <url> | --checkout <dir>] [--verbose]
        \\
    ;
    const cases = [_]struct { help: ?[:0]const u8, verbose: bool, passed: bool }{
        .{ .help = verbose_help, .verbose = true, .passed = true },
        .{ .help = verbose_help, .verbose = false, .passed = false },
        .{ .help = null, .verbose = true, .passed = false },
    };
    for (cases) |case| {
        try env.installDirect(.{ .version = "1.0.0" }, try env.mirrorSource());
        if (case.help) |help| platform.paths.setEnv(HELP_ENV, help) else platform.paths.unsetEnv(HELP_ENV);
        env.clearProbeLog();
        const outcome = try env.run(.{ .verbose = case.verbose });
        try testing.expectEqual(update.Action.upgrade, outcome.action);
        if (case.passed) {
            try expectLine(env.probeLog(), &.{ "install", "--prefix", env.prefix, "--upgrade", "--verbose" });
        } else {
            try expectLine(env.probeLog(), &.{ "install", "--prefix", env.prefix, "--upgrade" });
        }
    }
}

test "update: a bad version and a bad release base refuse before any request" {
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    try env.installDirect(.{ .version = "1.0.0" }, null);
    try testing.expectError(error.InvalidVersion, env.run(.{ .version = "v1.2" }));
    try testing.expectError(error.InvalidReleaseBase, env.run(.{ .release_base = "http://mirror.example/r" }));
    try testing.expectEqual(@as(usize, 0), env.mirror.requestCount());
}

test "update: a linked .update folder or lock is refused before anything is locked, removed or fetched" {
    if (is_windows) return error.SkipZigTest;
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    const a = env.arena();
    try env.installDirect(.{ .version = "1.0.0" }, null);
    const cwd = std.Io.Dir.cwd();
    const outside = try std.fs.path.join(a, &.{ env.root, "outside" });
    try cwd.createDirPath(testing.io, try std.fs.path.join(a, &.{ outside, "run-keep" }));
    try cwd.writeFile(testing.io, .{ .sub_path = try std.fs.path.join(a, &.{ outside, "run-keep", "file" }), .data = "kept" });
    const update_dir = try std.fs.path.join(a, &.{ env.prefix, ".update" });
    try cwd.symLink(testing.io, outside, update_dir, .{});

    const linked_dir = env.run(.{ .check = true });
    try testing.expectEqualStrings("kept", try cwd.readFileAlloc(testing.io, try std.fs.path.join(a, &.{ outside, "run-keep", "file" }), a, .limited(64)));
    try testing.expectError(error.FileNotFound, cwd.access(testing.io, try std.fs.path.join(a, &.{ outside, "lock" }), .{}));
    try testing.expectError(error.UpdateDirLinked, linked_dir);

    try cwd.deleteFile(testing.io, update_dir);
    try cwd.createDirPath(testing.io, update_dir);
    const outside_lock = try std.fs.path.join(a, &.{ env.root, "outside-lock" });
    try cwd.symLink(testing.io, outside_lock, try std.fs.path.join(a, &.{ update_dir, "lock" }), .{});
    const linked_lock = env.run(.{ .check = true });
    try testing.expectError(error.FileNotFound, cwd.access(testing.io, outside_lock, .{}));
    try testing.expectError(error.UpdateDirLinked, linked_lock);
    try testing.expectEqual(@as(usize, 0), env.mirror.requestCount());
}

test "update: a unit that was never installed, such as an npm package's, refuses before any request" {
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    _ = try env.stage(.{ .version = "1.1.0" });
    try std.Io.Dir.cwd().createDirPath(testing.io, try std.fs.path.join(env.arena(), &.{ env.prefix, "bin" }));
    try testing.expectError(error.NotAnInstall, env.run(.{}));
    try testing.expectError(error.NotAnInstall, env.run(.{ .check = true }));
    try testing.expectEqual(@as(usize, 0), env.mirror.requestCount());
    try testing.expectEqualStrings("", env.probeLog());
}

test "update: a pre-channel install with no recorded source moves to the release, as a development build" {
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    try env.installDirect(.{ .version = "1.0.0" }, null);
    const manifest_path = try std.fs.path.join(env.arena(), &.{ env.prefix, "manifest.json" });
    const manifest = try std.Io.Dir.cwd().readFileAlloc(testing.io, manifest_path, env.arena(), .limited(1 << 20));
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = manifest_path, .data = try std.mem.replaceOwned(u8, env.arena(), manifest, "\"stable\"", "\"pre\"") });
    try env.publish(.{ .version = "1.1.0" }, false);
    try env.setLatest("1.1.0");

    const outcome = try env.run(.{});
    try testing.expectEqual(update.Action.upgrade, outcome.action);
    try testing.expectEqualStrings("1.1.0", outcome.to);
    try testing.expect(std.mem.indexOf(u8, env.log.written(), "metacodes 1.0.0 (development build) → 1.1.0") != null);
    try testing.expect(std.mem.indexOf(u8, env.log.written(), "replaced the development build with release 1.1.0; to return to a dev build, run:\n  scripts/install.sh --dev --prefix ") != null);
}

test "install: a session running from the prefix keeps the legacy state root this time; a TinyKG service alone is stopped and the state moved (#1238)" {
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    const a = env.arena();
    try env.installDirect(.{ .version = "1.0.0", .tinykgd = .probe }, null);
    const legacy = try std.fs.path.join(a, &.{ env.prefix, "state" });
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = try std.fs.path.join(a, &.{ legacy, "auth.json" }), .data = "auth" });
    const home = try std.fs.path.join(a, &.{ env.root, "home" });
    const shared = try std.fs.path.join(a, &.{ home, ".metacodes" });
    const staged = try env.stage(.{ .version = "1.1.0", .tinykgd = .probe });
    const exe = try std.fs.path.join(a, &.{ env.prefix, "bin", EXE });
    const options: install.Options = .{ .prefix = env.prefix, .upgrade = true, .shared_state = true, .home = home, .self_check = false, .blocks_migration = update.blocksMigration };

    {
        var session = try std.process.spawn(testing.io, .{ .argv = &.{ try env.sideSession(), "wait-stdin" }, .stdin = .pipe, .stdout = .ignore, .stderr = .ignore });
        defer session.kill(testing.io);
        try waitForProcesses(&env, 1);
        env.log.clearRetainingCapacity();
        const kept = try install.run(a, testing.io, staged.dir, options, &env.log.writer);
        try testing.expectEqualStrings("1.1.0", kept.version);
        try testing.expectEqualStrings(legacy, kept.state_root);
        try testing.expectEqualStrings("auth", try std.Io.Dir.cwd().readFileAlloc(testing.io, try std.fs.path.join(a, &.{ legacy, "auth.json" }), a, .limited(64)));
        try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(testing.io, try std.fs.path.join(a, &.{ shared, "auth.json" }), .{}));
        try testing.expect(std.mem.indexOf(u8, env.log.written(), "metacodes is running") != null);
    }
    try waitForProcesses(&env, 0);

    var service = try std.process.spawn(testing.io, .{ .argv = &.{ exe, "kgd" }, .stdin = .pipe, .stdout = .ignore, .stderr = .ignore });
    defer service.kill(testing.io);
    try waitForService(&env, &service);
    env.log.clearRetainingCapacity();
    const moved = try install.run(a, testing.io, staged.dir, options, &env.log.writer);
    try testing.expectEqualStrings(shared, moved.state_root);
    try testing.expectEqualStrings("auth", try std.Io.Dir.cwd().readFileAlloc(testing.io, try std.fs.path.join(a, &.{ shared, "auth.json" }), a, .limited(64)));
    try testing.expect(std.mem.indexOf(u8, env.log.written(), "moved your settings, sign-in and sessions") != null);
}

test "install: a TinyKG service running from the prefix is stopped before the files are replaced" {
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    const a = env.arena();
    try env.installDirect(.{ .version = "1.0.0", .tinykgd = .probe }, null);
    const staged = try env.stage(.{ .version = "1.1.0", .tinykgd = .probe });
    const exe = try std.fs.path.join(a, &.{ env.prefix, "bin", EXE });
    var service = try std.process.spawn(testing.io, .{ .argv = &.{ exe, "kgd" }, .stdin = .pipe, .stdout = .ignore, .stderr = .ignore });
    defer service.kill(testing.io);
    try waitForService(&env, &service);

    env.log.clearRetainingCapacity();
    const outcome = try install.run(a, testing.io, staged.dir, .{ .prefix = env.prefix, .upgrade = true, .self_check = false, .blocks_migration = update.blocksMigration }, &env.log.writer);
    try testing.expectEqualStrings("1.1.0", outcome.version);
    try testing.expectEqualStrings(try std.fs.path.join(a, &.{ env.prefix, "state" }), outcome.state_root);
    try testing.expectEqual(@as(usize, 0), (try platform.process_scan.listUnder(a, testing.io, env.prefix)).len);
    try testing.expect((try install.measure(a, testing.io, env.prefix)).intact());
}

test "install: on Windows a session running the installed executable makes the install refuse in plain words" {
    if (!is_windows) return error.SkipZigTest;
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    const a = env.arena();
    try env.installDirect(.{ .version = "1.0.0" }, null);
    const staged = try env.stage(.{ .version = "1.1.0" });
    const exe = try std.fs.path.join(a, &.{ env.prefix, "bin", EXE });
    var session = try std.process.spawn(testing.io, .{ .argv = &.{ exe, "wait-stdin" }, .stdin = .pipe, .stdout = .ignore, .stderr = .ignore });
    defer session.kill(testing.io);
    try waitForProcesses(&env, 1);
    try testing.expectError(error.ReplaceRefused, install.run(a, testing.io, staged.dir, .{ .prefix = env.prefix, .upgrade = true, .self_check = false }, &env.log.writer));
}

test "install: on Windows a file held open without delete sharing makes the install refuse in plain words, and a rerun after it closes succeeds" {
    if (!is_windows) return error.SkipZigTest;
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    const a = env.arena();
    try env.installDirect(.{ .version = "1.0.0" }, null);
    const staged = try env.stage(.{ .version = "1.1.0" });
    const exe = try a.dupeZ(u8, try std.fs.path.join(a, &.{ env.prefix, "bin", EXE }));
    const holder = platform.fs.open(exe.ptr, .{ .ACCMODE = .RDONLY }, 0);
    try testing.expect(holder >= 0);
    var held = true;
    defer if (held) platform.fs.close(holder);
    const refused = install.run(a, testing.io, staged.dir, .{ .prefix = env.prefix, .upgrade = true, .self_check = false }, &env.log.writer);
    try testing.expectError(error.ReplaceRefused, refused);
    try testing.expect(std.mem.startsWith(u8, install.failureHint(error.ReplaceRefused), "metacodes is still running from this install, so its files cannot be replaced; close every metacodes window"));
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(testing.io, try std.mem.concat(a, u8, &.{ exe, ".metacodes-new" }), .{}));
    platform.fs.close(holder);
    held = false;
    const outcome = try install.run(a, testing.io, staged.dir, .{ .prefix = env.prefix, .upgrade = true, .self_check = false }, &env.log.writer);
    try testing.expectEqualStrings("1.1.0", outcome.version);
    try testing.expect((try install.measure(a, testing.io, env.prefix)).intact());
}

var late_session_exe: []const u8 = "";
var late_session_prefix: []const u8 = "";
var late_session: ?std.process.Child = null;

fn startLateSession() void {
    late_session = std.process.spawn(testing.io, .{ .argv = &.{ late_session_exe, "wait-stdin" }, .stdin = .pipe, .stdout = .ignore, .stderr = .ignore }) catch return;
    var tries: usize = 0;
    while (tries < 200) : (tries += 1) {
        var scratch = std.heap.ArenaAllocator.init(testing.allocator);
        defer scratch.deinit();
        const found = platform.process_scan.listUnder(scratch.allocator(), testing.io, late_session_prefix) catch return;
        if (found.len > 0) return;
        std.Io.sleep(testing.io, .fromMilliseconds(25), .awake) catch return;
    }
}

test "install: a session that starts while the TinyKG service stops still keeps the legacy state root (#1238)" {
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    const a = env.arena();
    try env.installDirect(.{ .version = "1.0.0", .tinykgd = .probe }, null);
    const legacy = try std.fs.path.join(a, &.{ env.prefix, "state" });
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = try std.fs.path.join(a, &.{ legacy, "auth.json" }), .data = "auth" });
    const home = try std.fs.path.join(a, &.{ env.root, "home" });
    const staged = try env.stage(.{ .version = "1.1.0", .tinykgd = .probe });
    const exe = try std.fs.path.join(a, &.{ env.prefix, "bin", EXE });
    late_session_exe = try env.sideSession();
    late_session_prefix = env.prefix;
    defer if (late_session) |*session| {
        session.kill(testing.io);
        late_session = null;
    };

    var service = try std.process.spawn(testing.io, .{ .argv = &.{ exe, "kgd" }, .stdin = .pipe, .stdout = .ignore, .stderr = .ignore });
    defer service.kill(testing.io);
    try waitForService(&env, &service);
    env.log.clearRetainingCapacity();
    const outcome = try install.run(a, testing.io, staged.dir, .{
        .prefix = env.prefix,
        .upgrade = true,
        .shared_state = true,
        .home = home,
        .self_check = false,
        .blocks_migration = update.migrationBlocker(startLateSession),
    }, &env.log.writer);
    try testing.expect(late_session != null);
    try testing.expectEqualStrings(legacy, outcome.state_root);
    try testing.expectEqualStrings("auth", try std.Io.Dir.cwd().readFileAlloc(testing.io, try std.fs.path.join(a, &.{ legacy, "auth.json" }), a, .limited(64)));
    try testing.expect(std.mem.indexOf(u8, env.log.written(), "metacodes is running") != null);
}

test "update: a session running from the install refuses the update; this install's TinyKG service is stopped" {
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    try env.installDirect(.{ .version = "1.0.0", .tinykgd = .probe }, try env.mirrorSource());
    try env.publish(.{ .version = "1.1.0", .tinykgd = .probe }, false);
    try env.setLatest("1.1.0");
    const exe = try std.fs.path.join(env.arena(), &.{ env.prefix, "bin", EXE });

    // A session.
    {
        var session = try std.process.spawn(testing.io, .{ .argv = &.{ exe, "wait-stdin" }, .stdin = .pipe, .stdout = .ignore, .stderr = .ignore });
        defer session.kill(testing.io);
        try waitForProcesses(&env, 1);
        try testing.expectError(error.SessionsRunning, env.run(.{}));
        try testing.expect(std.mem.indexOf(u8, env.log.written(), "pid ") != null);
        try testing.expect(std.mem.indexOf(u8, env.probeLog(), "--upgrade") == null);
        env.mirror.clearRequests();
        const checked = try env.run(.{ .check = true });
        try testing.expect(checked.checked_only and checked.changes());
        try testing.expectEqualSlices(update.Pid, &.{pidOf(&session)}, checked.sessions);
        try testing.expectEqual(@as(usize, 0), checked.services.len);
        try testing.expectEqual(@as(usize, 0), checked.running_sessions.len);
        const text = env.log.written();
        try testing.expect(std.mem.indexOf(u8, text, try std.fmt.allocPrint(env.arena(), "pid {d}  {s}", .{ pidOf(&session), exe })) != null);
        try testing.expect(std.mem.indexOf(u8, text, "the update would be refused until they exit") != null);
        try testing.expectEqual(!is_windows, std.mem.indexOf(u8, text, "or with --ignore-running") != null);
        const doc = try jsonOf(&env, checked);
        try testing.expect(std.mem.indexOf(u8, doc, try std.fmt.allocPrint(env.arena(), "\"sessions\":[{d}],\"services\":[]", .{pidOf(&session)})) != null);
        try testing.expect(std.mem.indexOf(u8, doc, "\"stopped_services\":[],\"running_sessions\":[]") != null);
        try testing.expect(!env.mirror.requested("SHA256SUMS"));
        try testing.expect(std.mem.indexOf(u8, env.probeLog(), "--upgrade") == null);
        try testing.expectEqualStrings("1.0.0", (try install.measure(env.arena(), testing.io, env.prefix)).record.version);
        if (is_windows) try testing.expectError(error.IgnoreRunningUnsupported, env.run(.{ .ignore_running = true }));
        session.stdin.?.close(testing.io);
        session.stdin = null;
        try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, try session.wait(testing.io));
    }
    try waitForProcesses(&env, 0);

    // The service: a kgd stand-in with its tinykgd child on a pipe.
    var service = try std.process.spawn(testing.io, .{ .argv = &.{ exe, "kgd" }, .stdin = .pipe, .stdout = .ignore, .stderr = .ignore });
    defer service.kill(testing.io);
    try waitForService(&env, &service);
    const checked = try env.run(.{ .check = true });
    try testing.expectEqualSlices(update.Pid, &.{pidOf(&service)}, checked.services);
    try testing.expectEqual(@as(usize, 0), checked.sessions.len);
    try testing.expect(std.mem.indexOf(u8, env.log.written(), "a real run stops this install's TinyKG service") != null);
    try testing.expect(std.mem.indexOf(u8, try jsonOf(&env, checked), try std.fmt.allocPrint(env.arena(), "\"sessions\":[],\"services\":[{d}]", .{pidOf(&service)})) != null);
    try testing.expectEqual(@as(usize, 2), (try platform.process_scan.listUnder(env.arena(), testing.io, env.prefix)).len);
    const outcome = try env.run(.{});
    try testing.expectEqual(update.Action.upgrade, outcome.action);
    try testing.expectEqualSlices(update.Pid, checked.services, outcome.stopped_services);
    _ = try service.wait(testing.io);
    // Its tinykgd went with it, and the install went ahead.
    try waitForProcesses(&env, 0);
    try testing.expectEqualStrings("1.1.0", (try install.measure(env.arena(), testing.io, env.prefix)).record.version);
}

test "update: --ignore-running goes ahead and names the sessions left running" {
    if (is_windows) return error.SkipZigTest; // refused there, covered above
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    try env.installDirect(.{ .version = "1.0.0" }, try env.mirrorSource());
    try env.publish(.{ .version = "1.1.0" }, false);
    try env.setLatest("1.1.0");
    const exe = try std.fs.path.join(env.arena(), &.{ env.prefix, "bin", EXE });
    var session = try std.process.spawn(testing.io, .{ .argv = &.{ exe, "wait-stdin" }, .stdin = .pipe, .stdout = .ignore, .stderr = .ignore });
    defer session.kill(testing.io);
    try waitForProcesses(&env, 1);
    const outcome = try env.run(.{ .ignore_running = true });
    try testing.expectEqual(update.Action.upgrade, outcome.action);
    try testing.expectEqual(@as(usize, 1), outcome.running_sessions.len);
    try testing.expectEqual(pidOf(&session), outcome.running_sessions[0]);
    session.stdin.?.close(testing.io);
    session.stdin = null;
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, try session.wait(testing.io));
    try waitForProcesses(&env, 0);
}

test "update: fixture service and its child exit when the test closes stdin" {
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    try env.installDirect(.{ .version = "1.0.0", .tinykgd = .probe }, try env.mirrorSource());
    const exe = try std.fs.path.join(env.arena(), &.{ env.prefix, "bin", EXE });
    var service = try std.process.spawn(testing.io, .{ .argv = &.{ exe, "kgd" }, .stdin = .pipe, .stdout = .ignore, .stderr = .ignore });
    defer service.kill(testing.io);
    try waitForService(&env, &service);
    service.stdin.?.close(testing.io);
    service.stdin = null;
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, try service.wait(testing.io));
    try waitForProcesses(&env, 0);
}

fn jsonOf(env: *Env, outcome: update.Outcome) ![]const u8 {
    var doc: std.Io.Writer.Allocating = .init(env.arena());
    try outcome.writeJson(&doc.writer);
    return doc.written();
}

fn pidOf(child: *const std.process.Child) update.Pid {
    if (is_windows) return GetProcessId(child.id.?);
    return @intCast(child.id.?);
}
extern "kernel32" fn GetProcessId(process: std.os.windows.HANDLE) callconv(.winapi) u32;

/// Wait until exactly `count` processes run from the env's prefix.
fn waitForProcesses(env: *Env, count: usize) !void {
    try waitForPrefix(env, count, null);
}

fn waitForService(env: *Env, service: *const std.process.Child) !void {
    try waitForPrefix(env, 2, pidOf(service));
}

fn waitForPrefix(env: *Env, count: usize, service_pid: ?update.Pid) !void {
    var tries: usize = 0;
    while (tries < 200) : (tries += 1) {
        const found = try platform.process_scan.listUnder(env.arena(), testing.io, env.prefix);
        if (found.len == count) {
            const parent = service_pid orelse return;
            for (found) |process| {
                if (process.ppid == parent and std.mem.eql(u8, std.fs.path.basename(process.exe), TINYKGD)) return;
            }
        }
        try std.Io.sleep(testing.io, .fromMilliseconds(25), .awake);
    }
    return error.TestUnexpectedResult;
}

// ── development installs ─────────────────────────────────────────────────────

test "update: a source install is replaced by the latest release; --check names the way back and changes nothing" {
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    const checkout = try std.fs.path.join(env.arena(), &.{ env.root, "src", "metacodes" });
    try env.installDirect(.{ .version = "1.1.1-dev" }, try release_source.parseCheckout(env.arena(), checkout));
    try env.publish(.{ .version = "1.1.0" }, false);
    try env.setLatest("1.1.0");
    const return_note = try std.fmt.allocPrint(env.arena(), "replaces the source build with release 1.1.0; to return to a dev build, run:\n  sh {s}/scripts/install.sh --dev --prefix {s}", .{ checkout, env.prefix });

    const checked = try env.run(.{ .check = true });
    try testing.expectEqual(update.Action.upgrade, checked.action);
    try testing.expect(checked.checked_only and checked.changes());
    try testing.expect(std.mem.indexOf(u8, env.log.written(), return_note) != null);
    try testing.expect(!env.mirror.requested(EXT));
    try testing.expectEqualStrings("", env.probeLog());
    try testing.expect(std.mem.indexOf(u8, try env.recordText(), "checkout") != null);

    const outcome = try env.run(.{});
    try testing.expectEqual(update.Action.upgrade, outcome.action);
    try testing.expectEqualStrings("1.1.0", outcome.to);
    const log = env.log.written();
    try testing.expect(std.mem.indexOf(u8, log, try std.fmt.allocPrint(env.arena(), "update: metacodes 1.1.1-dev (source build from {s}) → 1.1.0\n", .{checkout})) != null);
    try testing.expect(std.mem.indexOf(u8, log, "is updated.\n  run: ") != null);
    try testing.expect(std.mem.indexOf(u8, log, try std.fmt.allocPrint(env.arena(), "update: replaced the source build with release 1.1.0; to return to a dev build, run:\n  sh {s}/scripts/install.sh --dev --prefix {s}\n", .{ checkout, env.prefix })) != null);
    try expectLine(env.probeLog(), &.{ "install", "--prefix", env.prefix, "--upgrade", "--allow-downgrade" });
    const measured = try install.measure(env.arena(), testing.io, env.prefix);
    try testing.expect(measured.intact());
    try testing.expectEqualStrings("1.1.0", measured.record.version);
    try testing.expect(measured.record.update_source == .default_release);
    try testing.expect(std.mem.indexOf(u8, try env.recordText(), "update_source") == null);
    try env.noStaging();
}

test "update: the default base is CloudBase: an install moves to the version latest.txt names and to a --version, never asking for /latest" {
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    env.default_base = try env.cloudBase();
    try env.installDirect(.{ .version = "1.0.0" }, null);
    try env.publishCloudBase(.{ .version = "1.1.0" });
    try env.publishCloudBase(.{ .version = "1.2.0" });
    try env.setLatestManifest("1.1.0");

    const checked = try env.run(.{ .check = true });
    try testing.expectEqual(update.Action.upgrade, checked.action);
    try testing.expectEqualStrings("1.1.0", checked.to);
    try testing.expect(env.mirror.requested("/cb/latest.txt"));
    try testing.expect(!env.mirror.requested("SHA256SUMS"));

    const latest = try env.run(.{});
    try testing.expectEqual(update.Action.upgrade, latest.action);
    try testing.expectEqualStrings("1.1.0", latest.to);
    try testing.expectEqualStrings(try env.cloudBase(), latest.origin);
    try testing.expect(env.mirror.requested("/files/v1.1.0/metacodes-1.1.0-SHA256SUMS"));
    try testing.expect(env.mirror.requested(try std.fmt.allocPrint(env.arena(), "/files/v1.1.0/metacodes-1.1.0-{s}{s}", .{ update.hostTargetId(), EXT })));
    try expectLine(env.probeLog(), &.{ "install", "--prefix", env.prefix, "--upgrade" });
    const measured = try install.measure(env.arena(), testing.io, env.prefix);
    try testing.expect(measured.intact());
    try testing.expectEqualStrings("1.1.0", measured.manifest.?.release.version);
    try testing.expect(measured.record.update_source == .default_release);

    env.mirror.clearRequests();
    const pinned = try env.run(.{ .version = "1.2.0" });
    try testing.expectEqual(update.Action.upgrade, pinned.action);
    try testing.expect(env.mirror.requested("/files/v1.2.0/metacodes-1.2.0-SHA256SUMS"));
    try testing.expectEqualStrings("1.2.0", (try install.measure(env.arena(), testing.io, env.prefix)).record.version);

    env.mirror.clearRequests();
    const newer = try env.run(.{});
    try testing.expectEqual(update.Action.newer_installed, newer.action);
    try testing.expect(!env.mirror.requested("SHA256SUMS"));
    try testing.expect(!env.mirror.requested("/latest"));
    try testing.expect(!env.mirror.requested("/download/"));
}

test "update: a release that lists a .tar.xz beside its .tar.gz installs from the .tar.xz on macOS and Linux, from the zip on Windows" {
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    env.default_base = try env.cloudBase();
    try env.installDirect(.{ .version = "1.0.0" }, null);
    try env.publishCloudBaseWithXz(.{ .version = "1.1.0" });
    try env.setLatestManifest("1.1.0");

    const outcome = try env.run(.{});
    try testing.expectEqual(update.Action.upgrade, outcome.action);
    try testing.expectEqualStrings("1.1.0", outcome.to);
    const stem = try std.fmt.allocPrint(env.arena(), "/files/v1.1.0/metacodes-1.1.0-{s}", .{update.hostTargetId()});
    if (is_windows) {
        try testing.expect(env.mirror.requested(try std.fmt.allocPrint(env.arena(), "{s}.zip", .{stem})));
    } else {
        try testing.expect(env.mirror.requested(try std.fmt.allocPrint(env.arena(), "{s}.tar.xz", .{stem})));
        try testing.expect(!env.mirror.requested(".tar.gz"));
    }
    try expectLine(env.probeLog(), &.{ "install", "--prefix", env.prefix, "--upgrade" });
    const measured = try install.measure(env.arena(), testing.io, env.prefix);
    try testing.expect(measured.intact());
    try testing.expectEqualStrings("1.1.0", measured.manifest.?.release.version);
}

test "update: --release-base names CloudBase over a releases-page default, and nothing is recorded" {
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    try env.installDirect(.{ .version = "1.0.0" }, try env.mirrorSource());
    try env.publishCloudBase(.{ .version = "1.1.0" });
    try env.setLatestManifest("1.1.0");

    const outcome = try env.run(.{ .release_base = try std.fmt.allocPrint(env.arena(), "{s}/", .{try env.cloudBase()}) });
    try testing.expectEqual(update.Action.upgrade, outcome.action);
    try testing.expect(!env.mirror.requested("/latest"));
    try testing.expect(std.mem.indexOf(u8, try env.recordText(), "update_source") == null);

    env.default_base = try env.cloudBase();
    try env.mirror.route(.{ .path = "/cb/latest.txt", .body = "format=1\nversion=1.2.0\n" });
    env.mirror.clearRequests();
    env.clearProbeLog();
    try testing.expectError(error.MalformedLatestManifest, env.run(.{}));
    try testing.expect(!env.mirror.requested("SHA256SUMS"));
    try testing.expectEqualStrings("", env.probeLog());
}

test "update: a fresh install and a legacy GitHub record both read the default base's latest.txt, never /latest or GitHub" {
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    try env.installDirect(.{ .version = "1.0.0" }, null);
    try testing.expect(std.mem.indexOf(u8, try env.recordText(), "update_source") == null);
    const curl = try env.curlStandIn();
    env.default_base = release_source.cloudbase_release_base;

    try testing.expectError(error.MalformedLatestManifest, env.run(.{ .curl = curl }));
    try testing.expect(std.mem.indexOf(u8, env.probeLog(), release_source.cloudbase_release_base ++ "/latest.txt\n") != null);
    try testing.expect(std.mem.indexOf(u8, env.probeLog(), "/latest\n") == null);

    try env.setRecordSource("{\"kind\": \"release\", \"base\": \"https://github.com/metask-ai/metacodes/releases\"}");
    env.clearProbeLog();
    try testing.expectError(error.MalformedLatestManifest, env.run(.{ .curl = curl }));
    try testing.expect(std.mem.indexOf(u8, env.probeLog(), release_source.cloudbase_release_base ++ "/latest.txt\n") != null);
    try testing.expect(std.mem.indexOf(u8, env.probeLog(), "github.com") == null);
    try testing.expectEqual(@as(usize, 0), env.mirror.requestCount());
}

test "update: with --version, an install that is up to date, a refused downgrade and --check decide without a request" {
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    env.default_base = release_source.cloudbase_release_base;
    try env.installDirect(.{ .version = "1.0.0" }, null);
    const curl = try env.curlStandIn();
    platform.paths.setEnv(CURL_EXIT_ENV, "7");
    env.clearProbeLog();

    try testing.expectEqual(update.Action.up_to_date, (try env.run(.{ .version = "1.0.0", .curl = curl })).action);
    try testing.expectEqual(update.Action.up_to_date, (try env.run(.{ .version = "1.0.0", .check = true, .curl = curl })).action);
    try testing.expectError(error.DowngradeRefused, env.run(.{ .version = "0.9.0", .curl = curl }));
    const checked = try env.run(.{ .version = "1.1.0", .check = true, .curl = curl });
    try testing.expectEqual(update.Action.upgrade, checked.action);
    try testing.expect(checked.checked_only);
    try testing.expectEqualStrings("", env.probeLog());

    try testing.expectError(error.ConnectFailed, env.run(.{ .version = "1.1.0", .curl = curl }));
    try testing.expect(std.mem.indexOf(u8, env.probeLog(), release_source.cloudbase_release_base ++ "/latest.txt\n") != null);
    env.clearProbeLog();
    try testing.expectError(error.ConnectFailed, env.run(.{ .curl = curl }));
    try testing.expect(std.mem.indexOf(u8, env.probeLog(), release_source.cloudbase_release_base ++ "/latest.txt\n") != null);
    try testing.expectEqual(@as(usize, 0), env.mirror.requestCount());
    try testing.expectEqualStrings("1.0.0", (try install.measure(env.arena(), testing.io, env.prefix)).record.version);
}

const fallback_page = "<!DOCTYPE html><html><head><meta name=\"tcb-spa-fallback\" content=\"true\"><title>Not found</title></head><body>Not found</body></html>\n";

test "update: a mirror that answers a missing file with 200 and its fallback page fails, naming the mirror, and changes nothing" {
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    env.default_base = try env.cloudBase();
    try env.installDirect(.{ .version = "1.0.0" }, null);
    env.mirror.fallback_page = fallback_page;

    try testing.expectError(error.NoLatestTag, env.run(.{}));
    try testing.expect(env.mirror.requested("/cb/latest.txt"));
    try testing.expect(std.mem.indexOf(u8, env.log.written(), try std.fmt.allocPrint(env.arena(), "{s} names no latest release", .{try env.cloudBase()})) != null);
    try testing.expectError(error.NoLatestTag, env.run(.{ .check = true }));

    try env.setLatestManifest("1.1.0");
    try testing.expectError(error.MissingOnMirror, env.run(.{}));
    const sums_message = try std.fmt.allocPrint(env.arena(), "{s} answered {s}/files/v1.1.0/metacodes-1.1.0-SHA256SUMS with a page or unreadable text, not the file", .{ try env.cloudBase(), try env.base() });
    try testing.expect(std.mem.indexOf(u8, env.log.written(), sums_message) != null);
    try testing.expectError(error.MissingOnMirror, env.run(.{ .version = "1.2.0" }));

    const sums_path = "/files/v1.1.0/metacodes-1.1.0-SHA256SUMS";
    for ([_][]const u8{ "not a sums file\n", "a" ** 64 ++ "  x\n" ++ "b" ** 64 ++ "  x\n" }) |unreadable| {
        try env.mirror.route(.{ .path = sums_path, .body = unreadable });
        try testing.expectError(error.MissingOnMirror, env.run(.{ .version = "1.1.0" }));
        try testing.expect(std.mem.indexOf(u8, env.log.written(), try std.fmt.allocPrint(env.arena(), "{s} answered {s}{s} with a page or unreadable text, not the file", .{ try env.cloudBase(), try env.base(), sums_path })) != null);
    }

    try env.publishCloudBase(.{ .version = "1.1.0" });
    const asset = try std.fmt.allocPrint(env.arena(), "/files/v1.1.0/metacodes-1.1.0-{s}{s}", .{ update.hostTargetId(), EXT });
    try env.mirror.route(.{ .path = asset, .body = fallback_page });
    try testing.expectError(error.MissingOnMirror, env.run(.{}));
    try testing.expect(std.mem.indexOf(u8, env.log.written(), asset) != null);

    try testing.expectEqualStrings("", env.probeLog());
    const measured = try install.measure(env.arena(), testing.io, env.prefix);
    try testing.expect(measured.intact());
    try testing.expectEqualStrings("1.0.0", measured.record.version);
    try testing.expect(measured.record.update_source == .default_release);
    try env.noStaging();
}

// ── the contract with future releases ────────────────────────────────────────

fn pinnedRipgrep() !?[]const u8 {
    const path = std.mem.span(std.c.getenv("METACODES_TEST_PINNED_RG") orelse return error.PinnedRipgrepNotWired);
    if (std.mem.eql(u8, path, "unavailable")) return null;
    const want = std.mem.span(std.c.getenv("METACODES_TEST_PINNED_RG_SHA256") orelse return error.PinnedRipgrepNotWired);
    const got = try install.fileDigest(testing.io, path);
    try testing.expectEqualStrings(want, &got);
    return path;
}

fn stageRealUnit(env: *Env) ![]const u8 {
    const a = env.arena();
    var sources: std.ArrayList([2][]const u8) = .empty;
    for ([_][2][]const u8{
        .{ "bin/metacodes", "METACODES_TEST_CLI_BIN" },
        .{ "vendor/tinykg/tinykg", "METACODES_TEST_TINYKG_BIN" },
        .{ "vendor/tinykg/tinykgd", "METACODES_TEST_TINYKGD_BIN" },
    }) |entry| {
        const path = std.c.getenv(try a.dupeZ(u8, entry[1])) orelse return error.SkipZigTest;
        try sources.append(a, .{ entry[0], std.mem.span(path) });
    }
    if (try pinnedRipgrep()) |ripgrep| try sources.append(a, .{ "bin/rg", ripgrep });
    const unit = try std.fs.path.join(a, &.{ env.root, "unit" });
    var files: std.ArrayList(install.FileEntry) = .empty;
    for (sources.items) |source| {
        const destination = try std.fs.path.join(a, &.{ unit, source[0] });
        try std.Io.Dir.cwd().createDirPath(testing.io, std.fs.path.dirname(destination).?);
        try std.Io.Dir.cwd().copyFile(source[1], std.Io.Dir.cwd(), destination, testing.io, .{});
        const digest = try install.fileDigest(testing.io, destination);
        try files.append(a, .{ .path = source[0], .sha256 = try a.dupe(u8, &digest) });
    }
    const manifest = try std.json.Stringify.valueAlloc(a, .{
        .schema_version = 2,
        .name = "metacodes-cli",
        .release = .{ .version = "1.0.0", .channel = "stable" },
        .build = .{ .tui = "embedded" },
        .files = files.items,
    }, .{ .whitespace = .indent_2 });
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = try std.fs.path.join(a, &.{ unit, "manifest.json" }), .data = manifest });
    return std.fs.path.join(a, &.{ unit, "bin", "metacodes" });
}

fn runReal(env: *Env, home: []const u8, argv: []const []const u8) ![]const u8 {
    const a = env.arena();
    var map: std.process.Environ.Map = .init(a);
    try map.put("PATH", "/usr/bin:/bin");
    try map.put("HOME", home);
    try map.put("TTY_SKIP_MODEL", "1");
    const result = try std.process.run(a, testing.io, .{
        .argv = argv,
        .environ_map = &map,
        .timeout = .{ .duration = .{ .raw = .fromSeconds(180), .clock = .awake } },
    });
    if (result.term != .exited or result.term.exited != 0) {
        std.debug.print("{s} {s} failed:\n{s}{s}\n", .{ argv[1], argv[2], result.stdout, result.stderr });
        for ([_][]const u8{ result.stdout, result.stderr }) |output| printSelfCheckReport(a, output);
        return error.TestUnexpectedResult;
    }
    return std.mem.concat(a, u8, &.{ result.stdout, result.stderr });
}

const SELF_CHECK_REPORT_NOTICE = "failed its self-check; the details are in ";

fn printSelfCheckReport(a: std.mem.Allocator, output: []const u8) void {
    const start = (std.mem.indexOf(u8, output, SELF_CHECK_REPORT_NOTICE) orelse return) + SELF_CHECK_REPORT_NOTICE.len;
    const end = std.mem.indexOfAnyPos(u8, output, start, "\r\n") orelse output.len;
    const path = output[start..end];
    const report = std.Io.Dir.cwd().readFileAlloc(testing.io, path, a, .limited(1 << 20)) catch |err| {
        std.debug.print("{s} could not be read: {s}\n", .{ path, @errorName(err) });
        return;
    };
    std.debug.print("{s}:\n{s}\n", .{ path, report });
}

test "install: install --help and an install to another state root leave the home state root alone" {
    if (is_windows) return error.SkipZigTest;
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    const a = env.arena();
    const exe = try stageRealUnit(&env);
    const home = try std.fs.path.join(a, &.{ env.root, "home" });
    try std.Io.Dir.cwd().createDirPath(testing.io, home);
    const elsewhere = try std.fs.path.join(a, &.{ env.root, "elsewhere" });
    const runs = [_][]const []const u8{
        &.{ exe, "install", "--help" },
        &.{ exe, "install", "--prefix", try std.fs.path.join(a, &.{ env.root, "opt", "mc" }), "--state-dir", elsewhere },
    };
    for (runs) |argv| {
        _ = try runReal(&env, home, argv);
        try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(testing.io, try std.fs.path.join(a, &.{ home, ".metacodes" }), .{}));
    }
    try std.Io.Dir.cwd().access(testing.io, try std.fs.path.join(a, &.{ elsewhere, ".env.example" }), .{});
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(testing.io, try std.fs.path.join(a, &.{ elsewhere, "models.toml" }), .{}));
}

test "install: --shared-state after install --help moves the legacy state, also past a home root holding only the bundled models.toml (#1238)" {
    if (is_windows) return error.SkipZigTest;
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    const a = env.arena();
    const exe = try stageRealUnit(&env);
    for ([_]bool{ false, true }) |bundled_at_home| {
        const case = if (bundled_at_home) "bundled" else "empty";
        const home = try std.fs.path.join(a, &.{ env.root, case, "home" });
        const prefix = try std.fs.path.join(a, &.{ env.root, case, "opt", "mc" });
        const shared = try std.fs.path.join(a, &.{ home, ".metacodes" });
        try std.Io.Dir.cwd().createDirPath(testing.io, home);
        _ = try runReal(&env, home, &.{ exe, "install", "--prefix", prefix });
        try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = try std.fs.path.join(a, &.{ prefix, "state", "auth.json" }), .data = "{}" });
        if (bundled_at_home) {
            try std.Io.Dir.cwd().createDirPath(testing.io, shared);
            try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = try std.fs.path.join(a, &.{ shared, "models.toml" }), .data = state_env.bundled_models_toml });
        }

        _ = try runReal(&env, home, &.{ exe, "install", "--help" });
        const output = try runReal(&env, home, &.{ exe, "install", "--prefix", prefix, "--upgrade", "--shared-state" });
        if (std.mem.indexOf(u8, output, "moved your settings, sign-in and sessions") == null) {
            std.debug.print("{s} home: {s}\n", .{ case, output });
            return error.TestUnexpectedResult;
        }
        try testing.expectEqualStrings("{}", try std.Io.Dir.cwd().readFileAlloc(testing.io, try std.fs.path.join(a, &.{ shared, "auth.json" }), a, .limited(1 << 10)));
    }
}

test "update: a release without an SDK removes the SDK an earlier install left once nothing uses it" {
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    try env.publish(.{ .version = "1.1.0" }, false);
    try env.setLatest("1.1.0");

    try env.installDirect(.{ .version = "1.0.0" }, try env.mirrorSource());
    try env.leaveSdk();
    env.clearProbeLog();
    _ = try env.run(.{ .no_sdk = true });
    try expectLine(env.probeLog(), &.{ "install", "--prefix", env.prefix, "--upgrade" });
    try testing.expect(env.sdkLeft());

    try env.installDirect(.{ .version = "1.0.0" }, try env.mirrorSource());
    platform.paths.setEnv(HELP_ENV, "usage: metacodes install --prefix <dir> [--sdk <agentcore-bundle-dir>] [--upgrade]\n");
    env.clearProbeLog();
    _ = try env.run(.{});
    try expectLine(env.probeLog(), &.{ "install", "--prefix", env.prefix, "--upgrade" });
    try testing.expect(env.sdkLeft());
    platform.paths.unsetEnv(HELP_ENV);

    if (!is_windows) {
        try env.installDirect(.{ .version = "1.0.0" }, try env.mirrorSource());
        const held = try std.fs.path.join(env.arena(), &.{ env.prefix, "sdk", "agentcore", "lib", "libagentcore.a" });
        var child = try std.process.spawn(testing.io, .{
            .argv = &.{ "/bin/sh", "-c", "exec 3<\"$0\"; exec sleep 60", held },
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
        });
        var tries: usize = 0;
        while (tries < 200) : (tries += 1) {
            if (try platform.process_scan.heldOpenByOthers(try env.arena().dupeZ(u8, held))) break;
            try std.Io.sleep(testing.io, .fromMilliseconds(10), .awake);
        }
        env.clearProbeLog();
        const kept = env.run(.{});
        child.kill(testing.io);
        try testing.expectEqual(update.Action.upgrade, (try kept).action);
        try expectLine(env.probeLog(), &.{ "install", "--prefix", env.prefix, "--upgrade", "--no-sdk" });
        try testing.expect(env.sdkLeft());
    }

    try env.installDirect(.{ .version = "1.0.0" }, try env.mirrorSource());
    env.clearProbeLog();
    const removed = try env.run(.{});
    try testing.expectEqual(update.Action.upgrade, removed.action);
    try expectLine(env.probeLog(), &.{ "install", "--prefix", env.prefix, "--upgrade", "--no-sdk" });
    try testing.expect(!env.sdkLeft());
    const measured = try install.measure(env.arena(), testing.io, env.prefix);
    try testing.expect(measured.intact());
    try testing.expect(measured.sdk == null);
}

test "update: the real installer names every option update passes to a release unit" {
    const cli = std.mem.span(std.c.getenv("METACODES_TEST_CLI_BIN") orelse return error.SkipZigTest);
    const result = try std.process.run(testing.allocator, testing.io, .{ .argv = &.{ cli, "install", "--help" } });
    defer testing.allocator.free(result.stdout);
    defer testing.allocator.free(result.stderr);
    for ([_][]const u8{ "--prefix", "--upgrade", "--sdk", "--no-sdk", "--allow-downgrade", "--release-base", "--checkout", "--skip-lean", "--no-alias", "--no-path", "--ensure-path" }) |flag| {
        if (std.mem.indexOf(u8, result.stdout, flag) == null) {
            std.debug.print("`metacodes install --help` no longer names {s}:\n{s}\n", .{ flag, result.stdout });
            return error.TestExpectedEqual;
        }
    }
    const help = try std.process.run(testing.allocator, testing.io, .{ .argv = &.{ cli, "--help" } });
    defer testing.allocator.free(help.stdout);
    defer testing.allocator.free(help.stderr);
    try testing.expect(std.mem.indexOf(u8, help.stdout, "  update") != null);
}

fn reuseInstall(env: *Env, home: []const u8, prefix: []const u8, detail: install.Detail) ![]const u8 {
    const a = env.arena();
    const unit = try env.stage(.{ .version = "1.0.0" });
    var first: std.Io.Writer.Allocating = .init(a);
    _ = try install.run(a, testing.io, unit.dir, .{ .prefix = prefix, .self_check = false, .home = home }, &first.writer);
    var options: install.Options = .{ .prefix = prefix, .shared_state = true, .self_check = false, .home = home };
    switch (detail) {
        .brief => {},
        .full => options.update_source = .{ .set = .{ .checkout = try std.fs.path.join(a, &.{ env.root, "src" }) } },
        .verbose => options.verbose = true,
    }
    var log: std.Io.Writer.Allocating = .init(a);
    try testing.expectEqual(detail, (try install.run(a, testing.io, unit.dir, options, &log.writer)).detail);
    return log.written();
}

fn reuseNotices(log: []const u8) usize {
    return std.mem.count(u8, log, "using the settings and sign-in already in ");
}

fn sharedRootWithSignIn(env: *Env) !struct { home: []const u8, shared: []const u8 } {
    const a = env.arena();
    const home = try std.fs.path.join(a, &.{ env.root, "home" });
    const shared = try std.fs.path.join(a, &.{ home, ".metacodes" });
    try std.Io.Dir.cwd().createDirPath(testing.io, shared);
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = try std.fs.path.join(a, &.{ shared, "auth.json" }), .data = "{}\n" });
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = try std.fs.path.join(a, &.{ shared, "config.json" }), .data = "{}\n" });
    return .{ .home = home, .shared = shared };
}

test "install: a home state root with a sign-in and settings from earlier is named as reused in one line when the install takes it over" {
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    const a = env.arena();
    const roots = try sharedRootWithSignIn(&env);

    const log = try reuseInstall(&env, roots.home, env.prefix, .brief);
    try testing.expectEqualStrings(try std.fmt.allocPrint(a, "using the settings and sign-in already in {s}\n", .{roots.shared}), log);
    try testing.expectEqualStrings(roots.shared, (try install.readRecord(a, testing.io, env.prefix)).state_root);
}

test "install: a verbose or checkout install that takes over a home state root names the reused files and how to start over or keep its own state" {
    for ([_]install.Detail{ .verbose, .full }) |detail| {
        var env: Env = undefined;
        try env.init();
        defer env.deinit();
        const a = env.arena();
        const roots = try sharedRootWithSignIn(&env);

        const log = try reuseInstall(&env, roots.home, env.prefix, detail);
        try testing.expectEqual(@as(usize, 1), reuseNotices(log));
        try testing.expect(std.mem.indexOf(u8, log, try std.fmt.allocPrint(a, "using the settings and sign-in already in {s} (auth.json, config.json), which this install did not write. To start over, move that folder aside and run the installer again. To keep this install's own state instead, run it again with --state-dir {s}\n", .{ roots.shared, try std.fs.path.join(a, &.{ env.prefix, "state" }) })) != null);
        try testing.expectEqualStrings(roots.shared, (try install.readRecord(a, testing.io, env.prefix)).state_root);
    }
}

test "install: a clean home state root is taken over without a reuse notice" {
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    const a = env.arena();
    const home = try std.fs.path.join(a, &.{ env.root, "home" });
    const shared = try std.fs.path.join(a, &.{ home, ".metacodes" });

    const log = try reuseInstall(&env, home, env.prefix, .verbose);
    try testing.expect(std.mem.indexOf(u8, log, "already in ") == null);
    try testing.expect(std.mem.indexOf(u8, log, "--state-dir") == null);
    try testing.expectEqualStrings(shared, (try install.readRecord(a, testing.io, env.prefix)).state_root);
}

test "install: a rerun that finds an interrupted move's files in the shared root names only the entries this install did not move" {
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    const a = env.arena();
    const home = try std.fs.path.join(a, &.{ env.root, "home" });
    const shared = try std.fs.path.join(a, &.{ home, ".metacodes" });
    const legacy = try std.fs.path.join(a, &.{ env.prefix, "state" });
    try std.Io.Dir.cwd().createDirPath(testing.io, shared);
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = try std.fs.path.join(a, &.{ shared, "auth.json" }), .data = "{}\n" });
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = try std.fs.path.join(a, &.{ shared, "config.json" }), .data = "{}\n" });
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = try std.fs.path.join(a, &.{ shared, ".metacodes-migration" }), .data = try std.fmt.allocPrint(a, "{s}\nconfig.json\n", .{legacy}) });

    const unit = try env.stage(.{ .version = "1.0.0" });
    var first: std.Io.Writer.Allocating = .init(a);
    _ = try install.run(a, testing.io, unit.dir, .{ .prefix = env.prefix, .self_check = false, .home = home }, &first.writer);
    var log: std.Io.Writer.Allocating = .init(a);
    _ = try install.run(a, testing.io, unit.dir, .{ .prefix = env.prefix, .shared_state = true, .self_check = false, .home = home, .verbose = true }, &log.writer);
    try testing.expectEqual(@as(usize, 1), reuseNotices(log.written()));
    try testing.expect(std.mem.indexOf(u8, log.written(), try std.fmt.allocPrint(a, "using the settings and sign-in already in {s} (auth.json), which this install did not write. To start over, move that folder aside and run the installer again. To keep this install's own state instead, run it again with --state-dir {s}\n", .{ shared, legacy })) != null);
    try testing.expectEqualStrings(shared, (try install.readRecord(a, testing.io, env.prefix)).state_root);
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(testing.io, try std.fs.path.join(a, &.{ shared, ".metacodes-migration" }), .{}));
}

test "uninstall: removes its own install, launcher and inside state root" {
    if (is_windows) return error.SkipZigTest;
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    const staged = try env.stage(.{ .version = "1.0.0" });
    const installed = try install.run(env.arena(), testing.io, staged.dir, .{
        .prefix = env.prefix,
        .link_dir = try std.fs.path.join(env.arena(), &.{ env.root, "link" }),
        .self_check = false,
    }, &env.log.writer);
    const state_file = try std.fs.path.join(env.arena(), &.{ env.prefix, "state", "config.json" });
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = state_file, .data = "{}" });
    env.log.clearRetainingCapacity();
    const outcome = try uninstall.run(env.arena(), testing.io, .{
        .prefix = env.prefix,
        .executable = installed.executable,
        .launcher = installed.launcher,
    }, &env.log.writer);
    try testing.expect(outcome.removal == .removed);
    try testing.expectEqual(@as(?[]const u8, null), outcome.kept_state_root);
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(testing.io, env.prefix, .{}));
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(testing.io, installed.launcher.?, .{}));
}

test "uninstall: keeps an outside state root and an unrelated launcher" {
    if (is_windows) return error.SkipZigTest;
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    const staged = try env.stage(.{ .version = "1.0.0" });
    const shared = try std.fs.path.join(env.arena(), &.{ env.root, "shared-state" });
    const installed = try install.run(env.arena(), testing.io, staged.dir, .{
        .prefix = env.prefix,
        .state_dir = shared,
        .self_check = false,
    }, &env.log.writer);
    const state_file = try std.fs.path.join(env.arena(), &.{ shared, "config.json" });
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = state_file, .data = "{}" });
    const other_launcher = try std.fs.path.join(env.arena(), &.{ env.root, "other-launcher" });
    const other_exe = try std.fs.path.join(env.arena(), &.{ env.root, "other", "bin", EXE });
    try std.Io.Dir.cwd().writeFile(testing.io, .{
        .sub_path = other_launcher,
        .data = try install.launcherBody(env.arena(), other_exe),
    });
    const outcome = try uninstall.run(env.arena(), testing.io, .{
        .prefix = env.prefix,
        .executable = installed.executable,
        .launcher = other_launcher,
    }, &env.log.writer);
    try testing.expectEqualStrings(shared, outcome.kept_state_root.?);
    try testing.expectEqual(@as(?[]const u8, null), outcome.launcher);
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(testing.io, env.prefix, .{}));
    try std.Io.Dir.cwd().access(testing.io, state_file, .{});
    try std.Io.Dir.cwd().access(testing.io, other_launcher, .{});
}

test "uninstall: refuses a running process or a missing install record without deleting anything" {
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    const foreign = try std.fs.path.join(env.arena(), &.{ env.root, "foreign" });
    try std.Io.Dir.cwd().createDirPath(testing.io, foreign);
    const marker = try std.fs.path.join(env.arena(), &.{ foreign, "keep" });
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = marker, .data = "keep" });
    try testing.expectError(error.NotAnInstall, uninstall.run(env.arena(), testing.io, .{
        .prefix = foreign,
        .executable = try std.fs.path.join(env.arena(), &.{ foreign, "bin", EXE }),
    }, &env.log.writer));
    try std.Io.Dir.cwd().access(testing.io, marker, .{});

    try env.installDirect(.{ .version = "1.0.0" }, null);
    const exe = try std.fs.path.join(env.arena(), &.{ env.prefix, "bin", EXE });
    var session = try std.process.spawn(testing.io, .{ .argv = &.{ exe, "wait-stdin" }, .stdin = .pipe, .stdout = .ignore, .stderr = .ignore });
    defer session.kill(testing.io);
    try waitForProcesses(&env, 1);
    env.log.clearRetainingCapacity();
    try testing.expectError(error.ProcessesRunning, uninstall.run(env.arena(), testing.io, .{
        .prefix = env.prefix,
        .executable = exe,
    }, &env.log.writer));
    try std.Io.Dir.cwd().access(testing.io, env.prefix, .{});
    session.stdin.?.close(testing.io);
    session.stdin = null;
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, try session.wait(testing.io));
    try waitForProcesses(&env, 0);
}

test "uninstall: removes only what the installer put in the prefix and keeps the rest with the folder" {
    if (is_windows) return error.SkipZigTest;
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    const staged = try env.stage(.{ .version = "1.0.0" });
    const installed = try install.run(env.arena(), testing.io, staged.dir, .{ .prefix = env.prefix, .self_check = false }, &env.log.writer);
    const a = env.arena();
    const state_file = try std.fs.path.join(a, &.{ env.prefix, "state", "config.json" });
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = state_file, .data = "{}" });
    const foreign_file = try std.fs.path.join(a, &.{ env.prefix, "Documents.txt" });
    const foreign_dir_file = try std.fs.path.join(a, &.{ env.prefix, "Other App", "keep.txt" });
    const beside_exe = try std.fs.path.join(a, &.{ env.prefix, "bin", "mine" });
    try std.Io.Dir.cwd().createDirPath(testing.io, std.fs.path.dirname(foreign_dir_file).?);
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = foreign_file, .data = "keep" });
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = foreign_dir_file, .data = "keep" });
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = beside_exe, .data = "keep" });
    env.log.clearRetainingCapacity();
    const outcome = try uninstall.run(a, testing.io, .{ .prefix = env.prefix, .executable = installed.executable }, &env.log.writer);
    try testing.expect(outcome.removal == .removed);
    for ([_][]const u8{ foreign_file, foreign_dir_file, beside_exe }) |path| {
        try std.Io.Dir.cwd().access(testing.io, path, .{});
        try testing.expect(std.mem.indexOf(u8, env.log.written(), std.fs.path.dirname(path).?) != null);
    }
    try testing.expect(std.mem.indexOf(u8, env.log.written(), foreign_file) != null);
    for ([_][]const []const u8{ &.{ "bin", EXE }, &.{"manifest.json"}, &.{ "etc", "metacodes", "install.json" }, &.{"vendor"}, &.{"share"}, &.{"etc"}, &.{"state"} }) |rel| {
        var parts: std.ArrayList([]const u8) = .empty;
        try parts.append(a, env.prefix);
        try parts.appendSlice(a, rel);
        try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(testing.io, try std.fs.path.join(a, parts.items), .{}));
    }
    try testing.expect(std.mem.indexOf(u8, env.log.written(), "kept the folder") != null);
}

test "uninstall: a state root recorded as ../ outside the prefix is kept" {
    if (is_windows) return error.SkipZigTest;
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    const staged = try env.stage(.{ .version = "1.0.0" });
    const a = env.arena();
    const installed = try install.run(a, testing.io, staged.dir, .{ .prefix = env.prefix, .self_check = false }, &env.log.writer);
    const record_file = try std.fs.path.join(a, &.{ env.prefix, "etc", "metacodes", "install.json" });
    const record = try std.Io.Dir.cwd().readFileAlloc(testing.io, record_file, a, .limited(64 << 10));
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = record_file, .data = try std.mem.replaceOwned(u8, a, record, "\"state_root\": \"state\"", "\"state_root\": \"../keep\"") });
    try testing.expect(std.mem.indexOf(u8, try std.Io.Dir.cwd().readFileAlloc(testing.io, record_file, a, .limited(64 << 10)), "../keep") != null);
    const sentinel = try std.fs.path.join(a, &.{ std.fs.path.dirname(env.prefix).?, "keep", "sentinel" });
    try std.Io.Dir.cwd().createDirPath(testing.io, std.fs.path.dirname(sentinel).?);
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = sentinel, .data = "keep" });
    const outcome = try uninstall.run(a, testing.io, .{ .prefix = env.prefix, .executable = installed.executable }, &env.log.writer);
    try testing.expectEqualStrings(std.fs.path.dirname(sentinel).?, outcome.kept_state_root.?);
    try std.Io.Dir.cwd().access(testing.io, sentinel, .{});
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(testing.io, env.prefix, .{}));
}

test "uninstall: never deletes through a link inside the prefix" {
    if (is_windows) return error.SkipZigTest;
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    const staged = try env.stage(.{ .version = "1.0.0" });
    const a = env.arena();
    const installed = try install.run(a, testing.io, staged.dir, .{ .prefix = env.prefix, .self_check = false }, &env.log.writer);
    const outside = try std.fs.path.join(a, &.{ env.root, "outside" });
    const vendor = try std.fs.path.join(a, &.{ env.prefix, "vendor" });
    try std.Io.Dir.cwd().deleteTree(testing.io, vendor);
    const sentinels = [_][]const u8{
        try std.fs.path.join(a, &.{ outside, "tinykg", "tinykg" }),
        try std.fs.path.join(a, &.{ outside, "tinykg", TINYKGD }),
    };
    for (sentinels) |path| {
        try std.Io.Dir.cwd().createDirPath(testing.io, std.fs.path.dirname(path).?);
        try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = path, .data = "keep" });
    }
    try std.Io.Dir.cwd().symLink(testing.io, outside, vendor, .{ .is_directory = true });
    env.log.clearRetainingCapacity();
    const outcome = try uninstall.run(a, testing.io, .{ .prefix = env.prefix, .executable = installed.executable }, &env.log.writer);
    try testing.expect(outcome.removal == .removed);
    for (sentinels) |path| try std.Io.Dir.cwd().access(testing.io, path, .{});
    try testing.expect(std.mem.indexOf(u8, env.log.written(), try std.fmt.allocPrint(a, "{s} is a link to elsewhere", .{vendor})) != null);
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(testing.io, installed.executable, .{}));
}

test "uninstall: a launcher that cannot be removed leaves the install in place" {
    if (is_windows) return error.SkipZigTest;
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    const staged = try env.stage(.{ .version = "1.0.0" });
    const a = env.arena();
    const link_dir = try std.fs.path.join(a, &.{ env.root, "link" });
    const installed = try install.run(a, testing.io, staged.dir, .{ .prefix = env.prefix, .link_dir = link_dir, .self_check = false }, &env.log.writer);
    const link_dir_z = try a.dupeZ(u8, link_dir);
    try testing.expectEqual(@as(c_int, 0), platform.fs.chmod(link_dir_z.ptr, 0o555));
    defer _ = platform.fs.chmod(link_dir_z.ptr, 0o755);
    if (std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = try std.fs.path.join(a, &.{ link_dir, "probe" }), .data = "" })) {
        return error.SkipZigTest;
    } else |_| {}
    try testing.expectError(error.AccessDenied, uninstall.run(a, testing.io, .{
        .prefix = env.prefix,
        .executable = installed.executable,
        .launcher = installed.launcher,
    }, &env.log.writer));
    try std.Io.Dir.cwd().access(testing.io, installed.executable, .{});
    try std.Io.Dir.cwd().access(testing.io, installed.launcher.?, .{});
    try std.Io.Dir.cwd().access(testing.io, try std.fs.path.join(a, &.{ env.prefix, "etc", "metacodes", "install.json" }), .{});
    try std.Io.Dir.cwd().access(testing.io, try std.fs.path.join(a, &.{ env.prefix, "vendor", "tinykg", TINYKGD }), .{});
}

test "uninstall: refuses a session but stops this install's TinyKG service itself" {
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    try env.installDirect(.{ .version = "1.0.0", .tinykgd = .probe }, null);
    const exe = try std.fs.path.join(env.arena(), &.{ env.prefix, "bin", EXE });
    var service = try std.process.spawn(testing.io, .{ .argv = &.{ exe, "kgd" }, .stdin = .pipe, .stdout = .ignore, .stderr = .ignore });
    defer service.kill(testing.io);
    try waitForService(&env, &service);
    {
        var session = try std.process.spawn(testing.io, .{ .argv = &.{ exe, "wait-stdin" }, .stdin = .pipe, .stdout = .ignore, .stderr = .ignore });
        defer session.kill(testing.io);
        try waitForProcesses(&env, 3);
        env.log.clearRetainingCapacity();
        try testing.expectError(error.ProcessesRunning, uninstall.run(env.arena(), testing.io, .{ .prefix = env.prefix, .executable = exe }, &env.log.writer));
        const text = env.log.written();
        try testing.expect(std.mem.indexOf(u8, text, try std.fmt.allocPrint(env.arena(), "pid {d}  {s}", .{ pidOf(&session), exe })) != null);
        try testing.expect(std.mem.indexOf(u8, text, try std.fmt.allocPrint(env.arena(), "pid {d} ", .{pidOf(&service)})) == null);
        try testing.expectEqual(@as(usize, 3), (try platform.process_scan.listUnder(env.arena(), testing.io, env.prefix)).len);
        session.stdin.?.close(testing.io);
        session.stdin = null;
        try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, try session.wait(testing.io));
    }
    try waitForService(&env, &service);
    if (is_windows) return;
    env.log.clearRetainingCapacity();
    const outcome = try uninstall.run(env.arena(), testing.io, .{ .prefix = env.prefix, .executable = exe }, &env.log.writer);
    try testing.expectEqualSlices(update.Pid, &.{pidOf(&service)}, outcome.stopped_services);
    try testing.expect(outcome.removal == .removed);
    try testing.expect(std.mem.indexOf(u8, env.log.written(), "uninstall: stopping this install's TinyKG service") != null);
    _ = try service.wait(testing.io);
    try waitForProcesses(&env, 0);
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(testing.io, env.prefix, .{}));
}

test "uninstall: on Windows the installed CLI removes its whole install after it exits and records that it did" {
    if (!is_windows) return error.SkipZigTest;
    const cli = std.mem.span(std.c.getenv("METACODES_TEST_CLI_BIN") orelse return error.SkipZigTest);
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    const a = env.arena();
    const prepared = try prepareInstalledCliForWindowsUninstall(&env, cli);
    const exe = prepared.exe;
    const state_file = prepared.state_file;
    const launcher = prepared.launcher;
    const temp = prepared.temp;
    const map = prepared.map;

    const tinykgd = try std.fs.path.join(a, &.{ env.prefix, "vendor", "tinykg", TINYKGD });
    var service = try std.process.spawn(testing.io, .{ .argv = &.{ tinykgd, "wait-stdin" }, .stdin = .pipe, .stdout = .ignore, .stderr = .ignore });
    defer service.kill(testing.io);
    try waitForProcesses(&env, 1);

    const inside = try runUninstall(a, exe, &map, std.fs.path.dirname(exe).?);
    try testing.expectEqual(@as(u8, 1), inside.code);
    try testing.expect(std.mem.indexOf(u8, inside.output, "CurrentDirectoryInside") != null);
    try std.Io.Dir.cwd().access(testing.io, state_file, .{});
    try waitForProcesses(&env, 1);

    const outside = try runUninstall(a, exe, &map, std.fs.path.dirname(env.root).?);
    if (outside.code != 0) std.debug.print("{s}\n", .{outside.output});
    try testing.expectEqual(@as(u8, 0), outside.code);
    try testing.expect(std.mem.indexOf(u8, outside.output, "uninstall: stopping this install's TinyKG service") != null);
    _ = try service.wait(testing.io);
    const log_name = "metacodes-uninstall-";
    try testing.expect(std.mem.indexOf(u8, outside.output, log_name) != null);

    var waited: usize = 0;
    while (waited < 1200) : (waited += 1) {
        const prefix_gone = if (std.Io.Dir.cwd().access(testing.io, env.prefix, .{})) false else |_| true;
        const launcher_gone = if (std.Io.Dir.cwd().access(testing.io, launcher, .{})) false else |_| true;
        if (prefix_gone and launcher_gone and recordedRemoval(a, temp) != null) break;
        try std.Io.sleep(testing.io, .fromMilliseconds(100), .awake);
    } else {
        std.debug.print("uninstall output:\n{s}\ncleanup log:\n{s}\n", .{ outside.output, cleanupLog(a, temp) orelse "(none)" });
        printRemainingInstall(testing.allocator, env.prefix, launcher);
        return error.TestUnexpectedResult;
    }
    const record = recordedRemoval(a, temp).?;
    if (!std.mem.startsWith(u8, record, "removed ")) {
        std.debug.print("cleanup log:\n{s}\n", .{cleanupLog(a, temp).?});
        printRemainingInstall(testing.allocator, env.prefix, launcher);
        return error.TestUnexpectedResult;
    }
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(testing.io, env.prefix, .{}));
    try std.Io.Dir.cwd().access(testing.io, std.fs.path.dirname(env.prefix).?, .{});
}

test "uninstall: on Windows cleanup records removal after a reader releases its log" {
    if (!is_windows) return error.SkipZigTest;
    const cli = std.mem.span(std.c.getenv("METACODES_TEST_CLI_BIN") orelse return error.SkipZigTest);
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    const a = env.arena();
    const prepared = try prepareInstalledCliForWindowsUninstall(&env, cli);
    var launcher_guard: ?LauncherDeleteGuard = try LauncherDeleteGuard.open(testing.allocator, prepared.launcher);
    defer if (launcher_guard) |guard| guard.close();
    const result = try runUninstall(a, prepared.exe, &prepared.map, std.fs.path.dirname(env.root).?);
    if (result.code != 0) {
        printCleanupOutcome(result.output, a, prepared.temp, env.prefix, prepared.launcher, "uninstall command did not succeed");
        return error.TestUnexpectedResult;
    }

    const log_path = (findCleanupLogPath(a, prepared.temp) catch |err| {
        printCleanupOutcome(result.output, a, prepared.temp, env.prefix, prepared.launcher, "cleanup log could not be located");
        return err;
    }) orelse {
        printCleanupOutcome(result.output, a, prepared.temp, env.prefix, prepared.launcher, "cleanup log was not created");
        return error.TestUnexpectedResult;
    };
    {
        const held_log = openCleanupLogForRead(log_path) catch |err| {
            printCleanupOutcome(result.output, a, prepared.temp, env.prefix, prepared.launcher, "cleanup log could not be held open within two seconds");
            std.debug.print("last cleanup log open error: {s}\n", .{@errorName(err)});
            return err;
        };
        defer held_log.close(testing.io);
        if (recordedRemoval(a, prepared.temp) != null) {
            printCleanupOutcome(result.output, a, prepared.temp, env.prefix, prepared.launcher, "cleanup recorded a result before the launcher delete guard was released");
            return error.TestUnexpectedResult;
        }
        launcher_guard.?.close();
        launcher_guard = null;
        var waited: usize = 0;
        var last_prefix_error: ?anyerror = null;
        var last_launcher_error: ?anyerror = null;
        while (waited < 1000) : (waited += 1) {
            const prefix_status = cleanupPathStatus(env.prefix);
            const launcher_status = cleanupPathStatus(prepared.launcher);
            switch (prefix_status) {
                .unknown => |err| last_prefix_error = err,
                else => {},
            }
            switch (launcher_status) {
                .unknown => |err| last_launcher_error = err,
                else => {},
            }
            if (confirmedAbsent(prefix_status) and confirmedAbsent(launcher_status)) break;
            try std.Io.sleep(testing.io, .fromMilliseconds(100), .awake);
        } else {
            printCleanupOutcome(result.output, a, prepared.temp, env.prefix, prepared.launcher, "cleanup did not remove the install and launcher within 100 seconds");
            if (last_prefix_error) |err| std.debug.print("last install directory access error: {s}\n", .{@errorName(err)});
            if (last_launcher_error) |err| std.debug.print("last launcher access error: {s}\n", .{@errorName(err)});
            return error.TestUnexpectedResult;
        }
        try std.Io.sleep(testing.io, .fromSeconds(2), .awake);
    }

    var waited: usize = 0;
    while (waited < 600 and recordedRemoval(a, prepared.temp) == null) : (waited += 1) {
        try std.Io.sleep(testing.io, .fromMilliseconds(100), .awake);
    }
    const record = recordedRemoval(a, prepared.temp) orelse {
        printCleanupOutcome(result.output, a, prepared.temp, env.prefix, prepared.launcher, "install and launcher were removed, but cleanup logged no result");
        return error.TestUnexpectedResult;
    };
    if (!std.mem.startsWith(u8, record, "removed ")) {
        printCleanupOutcome(result.output, a, prepared.temp, env.prefix, prepared.launcher, "cleanup did not record a removed result");
        return error.TestUnexpectedResult;
    }
    const prefix_status = cleanupPathStatus(env.prefix);
    if (!confirmedAbsent(prefix_status)) {
        printCleanupOutcome(result.output, a, prepared.temp, env.prefix, prepared.launcher, "cleanup logged removed, but the install directory is not confirmed absent");
        printCleanupStatus("install directory at final assertion", prefix_status);
    }
    try testing.expect(confirmedAbsent(prefix_status));
    const launcher_status = cleanupPathStatus(prepared.launcher);
    if (!confirmedAbsent(launcher_status)) {
        printCleanupOutcome(result.output, a, prepared.temp, env.prefix, prepared.launcher, "cleanup logged removed, but the launcher is not confirmed absent");
        printCleanupStatus("launcher at final assertion", launcher_status);
    }
    try testing.expect(confirmedAbsent(launcher_status));
}

test "uninstall: on Windows the installed CLI never deletes through a junction inside the prefix" {
    if (!is_windows) return error.SkipZigTest;
    const cli = std.mem.span(std.c.getenv("METACODES_TEST_CLI_BIN") orelse return error.SkipZigTest);
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    const a = env.arena();
    try env.installDirect(.{ .version = "1.0.0" }, null);
    const exe = try std.fs.path.join(a, &.{ env.prefix, "bin", EXE });
    try std.Io.Dir.cwd().deleteFile(testing.io, exe);
    try std.Io.Dir.cwd().copyFile(cli, std.Io.Dir.cwd(), exe, testing.io, .{});
    const outside = try std.fs.path.join(a, &.{ env.root, "outside" });
    const vendor = try std.fs.path.join(a, &.{ env.prefix, "vendor" });
    try std.Io.Dir.cwd().deleteTree(testing.io, vendor);
    const sentinels = [_][]const u8{
        try std.fs.path.join(a, &.{ outside, "tinykg", "tinykg.exe" }),
        try std.fs.path.join(a, &.{ outside, "tinykg", TINYKGD }),
    };
    for (sentinels) |path| {
        try std.Io.Dir.cwd().createDirPath(testing.io, std.fs.path.dirname(path).?);
        try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = path, .data = "keep" });
    }
    const junction = try std.process.run(a, testing.io, .{ .argv = &.{ "cmd.exe", "/c", "mklink", "/J", vendor, outside } });
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, junction.term);
    const temp = try std.fs.path.join(a, &.{ env.root, "temp" });
    try std.Io.Dir.cwd().createDirPath(testing.io, temp);
    var map: std.process.Environ.Map = .init(a);
    for ([_][]const u8{ "PATH", "SystemRoot", "SYSTEMROOT", "windir", "ComSpec" }) |name| {
        if (std.c.getenv(try a.dupeZ(u8, name))) |value| try map.put(name, std.mem.span(value));
    }
    try map.put("USERPROFILE", try std.fs.path.join(a, &.{ env.root, "home" }));
    try map.put("TEMP", temp);
    try map.put("TMP", temp);
    try map.put("METACODES_NO_PROBE", "1");
    try map.put("METACODES_KG_AUTOSTART", "0");
    const result = try runUninstall(a, exe, &map, std.fs.path.dirname(env.root).?);
    if (result.code != 0) std.debug.print("{s}\n", .{result.output});
    try testing.expectEqual(@as(u8, 0), result.code);
    try testing.expect(std.mem.indexOf(u8, result.output, "is a link to elsewhere") != null);
    var waited: usize = 0;
    while (waited < 1200 and recordedRemoval(a, temp) == null) : (waited += 1) try std.Io.sleep(testing.io, .fromMilliseconds(100), .awake);
    const record = recordedRemoval(a, temp) orelse {
        std.debug.print("uninstall output:\n{s}\ncleanup log:\n{s}\n", .{ result.output, cleanupLog(a, temp) orelse "(none)" });
        printRemainingInstall(testing.allocator, env.prefix, null);
        return error.TestUnexpectedResult;
    };
    try testing.expect(std.mem.startsWith(u8, record, "removed "));
    for (sentinels) |path| try std.Io.Dir.cwd().access(testing.io, path, .{});
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(testing.io, exe, .{}));
    try std.Io.Dir.cwd().access(testing.io, env.prefix, .{});
}

const WindowsInstalledCli = struct {
    exe: []const u8,
    state_file: []const u8,
    launcher: []const u8,
    temp: []const u8,
    map: std.process.Environ.Map,
};

const LauncherDeleteGuard = if (is_windows) struct {
    const win = std.os.windows;
    const GENERIC_READ: win.DWORD = 0x8000_0000;
    const FILE_SHARE_READ: win.DWORD = 0x1;
    const OPEN_EXISTING: win.DWORD = 3;
    const FILE_ATTRIBUTE_NORMAL: win.DWORD = 0x80;

    handle: win.HANDLE,

    fn open(gpa: std.mem.Allocator, path: []const u8) !@This() {
        const wide = try std.unicode.utf8ToUtf16LeAllocZ(gpa, path);
        defer gpa.free(wide);
        const handle = CreateFileW(wide.ptr, GENERIC_READ, FILE_SHARE_READ, null, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, null);
        if (handle == win.INVALID_HANDLE_VALUE) {
            std.debug.print("could not hold launcher open: CreateFileW failed with {s}\n", .{@tagName(win.GetLastError())});
            return error.LauncherHoldFailed;
        }
        return .{ .handle = handle };
    }

    fn close(self: @This()) void {
        win.CloseHandle(self.handle);
    }

    extern "kernel32" fn CreateFileW(lpFileName: [*:0]const u16, dwDesiredAccess: win.DWORD, dwShareMode: win.DWORD, lpSecurityAttributes: ?*win.SECURITY_ATTRIBUTES, dwCreationDisposition: win.DWORD, dwFlagsAndAttributes: win.DWORD, hTemplateFile: ?win.HANDLE) callconv(.winapi) win.HANDLE;
} else struct {
    fn open(_: std.mem.Allocator, _: []const u8) !@This() {
        return error.SkipZigTest;
    }

    fn close(_: @This()) void {}
};

fn prepareInstalledCliForWindowsUninstall(env: *Env, cli: []const u8) !WindowsInstalledCli {
    const a = env.arena();
    env.prefix = try std.fs.path.join(a, &.{ env.root, "O\u{2019}Brien \u{5B89}\u{88C5} it's", "mc" });
    try env.installDirect(.{ .version = "1.0.0", .tinykgd = .probe }, null);
    const exe = try std.fs.path.join(a, &.{ env.prefix, "bin", EXE });
    try std.Io.Dir.cwd().deleteFile(testing.io, exe);
    try std.Io.Dir.cwd().copyFile(cli, std.Io.Dir.cwd(), exe, testing.io, .{});
    const state_file = try std.fs.path.join(a, &.{ env.prefix, "state", "config.json" });
    try std.Io.Dir.cwd().createDirPath(testing.io, std.fs.path.dirname(state_file).?);
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = state_file, .data = "{}" });
    const launcher = try std.fs.path.join(a, &.{ env.root, "link dir", "metacodes.cmd" });
    try std.Io.Dir.cwd().createDirPath(testing.io, std.fs.path.dirname(launcher).?);
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = launcher, .data = try install.launcherBody(a, exe) });
    const temp = try std.fs.path.join(a, &.{ env.root, "temp \u{4E34}\u{65F6}" });
    try std.Io.Dir.cwd().createDirPath(testing.io, temp);
    var map: std.process.Environ.Map = .init(a);
    for ([_][]const u8{ "PATH", "SystemRoot", "SYSTEMROOT", "windir", "ComSpec" }) |name| {
        if (std.c.getenv(try a.dupeZ(u8, name))) |value| try map.put(name, std.mem.span(value));
    }
    const home = try std.fs.path.join(a, &.{ env.root, "home" });
    try map.put("USERPROFILE", home);
    try map.put("TEMP", temp);
    try map.put("TMP", temp);
    try map.put("METACODES_LAUNCHER", launcher);
    try map.put("METACODES_NO_PROBE", "1");
    try map.put("METACODES_KG_AUTOSTART", "0");
    return .{ .exe = exe, .state_file = state_file, .launcher = launcher, .temp = temp, .map = map };
}

fn findCleanupLogPath(a: std.mem.Allocator, temp: []const u8) !?[]const u8 {
    var dir = try std.Io.Dir.cwd().openDir(testing.io, temp, .{ .iterate = true });
    defer dir.close(testing.io);
    var iterator = dir.iterate();
    while (try iterator.next(testing.io)) |entry| {
        if (std.mem.startsWith(u8, entry.name, "metacodes-uninstall-")) return try std.fs.path.join(a, &.{ temp, entry.name });
    }
    return null;
}

fn openCleanupLogForRead(path: []const u8) !std.Io.File {
    var last_error: anyerror = error.FileNotFound;
    for (0..20) |attempt| {
        if (std.Io.Dir.cwd().openFile(testing.io, path, .{})) |file| return file else |err| {
            last_error = err;
            if (attempt < 19) try std.Io.sleep(testing.io, .fromMilliseconds(100), .awake);
        }
    }
    return last_error;
}

const CleanupPathStatus = union(enum) {
    present,
    absent,
    unknown: anyerror,
};

fn cleanupPathStatus(path: []const u8) CleanupPathStatus {
    std.Io.Dir.cwd().access(testing.io, path, .{}) catch |err| switch (err) {
        error.FileNotFound => return .absent,
        else => return .{ .unknown = err },
    };
    return .present;
}

fn confirmedAbsent(status: CleanupPathStatus) bool {
    return switch (status) {
        .absent => true,
        else => false,
    };
}

fn printCleanupOutcome(output: []const u8, a: std.mem.Allocator, temp: []const u8, prefix: []const u8, launcher: []const u8, reason: []const u8) void {
    std.debug.print("{s}\nuninstall output:\n{s}\ncleanup log:\n{s}\n", .{
        reason,
        output,
        cleanupLog(a, temp) orelse "(none)",
    });
    printCleanupPathStatus("install directory", prefix);
    printCleanupPathStatus("launcher", launcher);
}

fn printCleanupPathStatus(label: []const u8, path: []const u8) void {
    printCleanupStatus(label, cleanupPathStatus(path));
}

fn printCleanupStatus(label: []const u8, status: CleanupPathStatus) void {
    switch (status) {
        .present => std.debug.print("{s}: present\n", .{label}),
        .absent => std.debug.print("{s}: absent\n", .{label}),
        .unknown => |err| std.debug.print("{s}: not confirmed absent ({s})\n", .{ label, @errorName(err) }),
    }
}

const UninstallRun = struct { code: u8, output: []const u8 };

const RemainingInstall = struct {
    scratch: std.mem.Allocator,
    seen: usize = 0,
    unreadable: usize = 0,

    fn noteUnreadable(self: *@This(), path: []const u8, err: anyerror) void {
        self.unreadable += 1;
        if (self.seen <= 100) std.debug.print("  {s}: unreadable ({s})\n", .{ path, @errorName(err) });
    }

    fn list(self: *@This(), dir: std.Io.Dir, relative: []const u8) void {
        var iterator = dir.iterate();
        while (true) {
            const entry = iterator.next(testing.io) catch |err| {
                self.noteUnreadable(if (relative.len == 0) "." else relative, err);
                return;
            } orelse break;
            self.seen += 1;
            const path = std.fs.path.join(self.scratch, &.{ relative, entry.name }) catch |err| {
                self.noteUnreadable(relative, err);
                continue;
            };
            defer self.scratch.free(path);
            if (self.seen <= 100) std.debug.print("  {s} ({s})\n", .{ path, @tagName(entry.kind) });
            if (entry.kind != .directory) continue;
            const child = dir.openDir(testing.io, entry.name, .{ .iterate = true, .follow_symlinks = false }) catch |err| {
                self.noteUnreadable(path, err);
                continue;
            };
            defer child.close(testing.io);
            self.list(child, path);
        }
    }
};

fn printRemainingInstall(scratch: std.mem.Allocator, prefix: []const u8, launcher: ?[]const u8) void {
    if (std.Io.Dir.cwd().openDir(testing.io, prefix, .{ .iterate = true, .follow_symlinks = false })) |dir| {
        defer dir.close(testing.io);
        std.debug.print("remaining install paths:\n", .{});
        var listing = RemainingInstall{ .scratch = scratch };
        listing.list(dir, "");
        if (listing.seen == 0 and listing.unreadable == 0) std.debug.print("  (empty)\n", .{});
        if (listing.seen > 100) std.debug.print("  {d} more paths\n", .{listing.seen - 100});
        if (listing.unreadable > 0) std.debug.print("  {d} unreadable location(s)\n", .{listing.unreadable});
    } else |err| {
        if (err == error.FileNotFound) {
            std.debug.print("install directory: absent\n", .{});
        } else {
            std.debug.print("install directory: unreadable ({s})\n", .{@errorName(err)});
        }
    }
    if (launcher) |path| {
        if (std.Io.Dir.cwd().statFile(testing.io, path, .{ .follow_symlinks = false })) |_| {
            std.debug.print("launcher: present\n", .{});
        } else |err| {
            if (err == error.FileNotFound) {
                std.debug.print("launcher: absent\n", .{});
            } else {
                std.debug.print("launcher: unreadable ({s})\n", .{@errorName(err)});
            }
        }
    }
}

fn runUninstall(a: std.mem.Allocator, exe: []const u8, map: *const std.process.Environ.Map, cwd: []const u8) !UninstallRun {
    const result = try std.process.run(a, testing.io, .{
        .argv = &.{ exe, "uninstall" },
        .environ_map = map,
        .cwd = .{ .path = cwd },
        .timeout = .{ .duration = .{ .raw = .fromSeconds(60), .clock = .awake } },
    });
    const code: u8 = switch (result.term) {
        .exited => |code| code,
        else => return error.TestUnexpectedResult,
    };
    return .{ .code = code, .output = try std.mem.concat(a, u8, &.{ result.stdout, result.stderr }) };
}

fn cleanupLog(a: std.mem.Allocator, temp: []const u8) ?[]const u8 {
    var dir = std.Io.Dir.cwd().openDir(testing.io, temp, .{ .iterate = true }) catch return null;
    defer dir.close(testing.io);
    var iterator = dir.iterate();
    while (iterator.next(testing.io) catch return null) |entry| {
        if (!std.mem.startsWith(u8, entry.name, "metacodes-uninstall-")) continue;
        return dir.readFileAlloc(testing.io, entry.name, a, .limited(64 << 10)) catch null;
    }
    return null;
}

fn recordedRemoval(a: std.mem.Allocator, temp: []const u8) ?[]const u8 {
    const text = cleanupLog(a, temp) orelse return null;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimStart(u8, std.mem.trim(u8, raw, "\r"), "\u{FEFF}");
        if (std.mem.startsWith(u8, line, "removed ") or std.mem.startsWith(u8, line, "FAILED")) return line;
    }
    return null;
}

test "uninstall: refuses while the previous state inside the prefix still has files" {
    if (is_windows) return error.SkipZigTest;
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    const staged = try env.stage(.{ .version = "1.0.0" });
    const shared = try std.fs.path.join(env.arena(), &.{ env.root, "shared-state" });
    const installed = try install.run(env.arena(), testing.io, staged.dir, .{
        .prefix = env.prefix,
        .link_dir = try std.fs.path.join(env.arena(), &.{ env.root, "link" }),
        .state_dir = shared,
        .self_check = false,
    }, &env.log.writer);
    const previous = try std.fs.path.join(env.arena(), &.{ env.prefix, "state" });
    const hidden = try std.fs.path.join(env.arena(), &.{ previous, ".credentials" });
    try std.Io.Dir.cwd().createDirPath(testing.io, previous);
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = hidden, .data = "{}" });
    env.log.clearRetainingCapacity();
    try testing.expectError(error.PreviousStateRemains, uninstall.run(env.arena(), testing.io, .{
        .prefix = env.prefix,
        .executable = installed.executable,
        .launcher = installed.launcher,
    }, &env.log.writer));
    try testing.expect(std.mem.indexOf(u8, env.log.written(), previous) != null);
    try std.Io.Dir.cwd().access(testing.io, hidden, .{});
    try std.Io.Dir.cwd().access(testing.io, installed.launcher.?, .{});

    try std.Io.Dir.cwd().deleteFile(testing.io, hidden);
    const outcome = try uninstall.run(env.arena(), testing.io, .{
        .prefix = env.prefix,
        .executable = installed.executable,
        .launcher = installed.launcher,
    }, &env.log.writer);
    try testing.expectEqualStrings(shared, outcome.kept_state_root.?);
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(testing.io, env.prefix, .{}));
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(testing.io, installed.launcher.?, .{}));
}

const RECOVERED_ENV = "METACODES_RECOVERED_STATE";
const MARKER = ".metacodes-recovery-checked";
const TUI_STUB = if (is_windows) "zig-out/bin/tui_stub.exe" else "zig-out/bin/tui_stub";

const Orphaned = struct { home: []const u8, shared: []const u8, legacy: []const u8 };

fn putFile(a: std.mem.Allocator, base: []const u8, rel: []const u8, data: []const u8) !void {
    const path = try std.fs.path.join(a, &.{ base, rel });
    try std.Io.Dir.cwd().createDirPath(testing.io, std.fs.path.dirname(path).?);
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = path, .data = data });
}

fn readFile(a: std.mem.Allocator, base: []const u8, rel: []const u8) ![]const u8 {
    return std.Io.Dir.cwd().readFileAlloc(testing.io, try std.fs.path.join(a, &.{ base, rel }), a, .limited(1 << 20));
}

fn expectMissing(a: std.mem.Allocator, base: []const u8, rel: []const u8) !void {
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(testing.io, try std.fs.path.join(a, &.{ base, rel }), .{}));
}

fn putLegacyState(a: std.mem.Allocator, legacy: []const u8) !void {
    try putFile(a, legacy, "auth.json", "{\"old\":\"sign-in\"}");
    try putFile(a, legacy, "config.json", "{\"old\":\"config\"}");
    try putFile(a, legacy, "oauth/metask.json", "old-oauth");
    try putFile(a, legacy, "history", "old history\n");
    try putFile(a, legacy, "projects/0123456789abcdef/s-one/transcript.jsonl", "one\n");
    try putFile(a, legacy, "projects/0123456789abcdef/s-two/transcript.jsonl", "two\n");
    try putFile(a, legacy, "projects/fedcba9876543210/s-three/transcript.jsonl", "three\n");
    try putFile(a, legacy, "kg/store.kg.v2/data", "old-kg");
    try putFile(a, legacy, "kg/daemon.json", "{\"store\":\"old\"}");
}

fn pointRecordAtHome(env: *Env, version: []const u8, shared: []const u8) !void {
    const a = env.arena();
    const record = try std.json.Stringify.valueAlloc(a, .{ .schema_version = "metacodes-install-v1", .version = version, .state_root = shared }, .{ .whitespace = .indent_2 });
    try putFile(a, env.prefix, "etc/metacodes/install.json", try std.fmt.allocPrint(a, "{s}\n", .{record}));
}

fn orphanedInstall(env: *Env) !Orphaned {
    const a = env.arena();
    try env.installDirect(.{ .version = "0.16.0" }, null);
    const home = try std.fs.path.join(a, &.{ env.root, "home" });
    const shared = try std.fs.path.join(a, &.{ home, ".metacodes" });
    const legacy = try std.fs.path.join(a, &.{ env.prefix, "state" });
    try putLegacyState(a, legacy);
    try pointRecordAtHome(env, "0.16.0", shared);
    try putFile(a, shared, ".env.example", "template\n");
    return .{ .home = home, .shared = shared, .legacy = legacy };
}

fn reinstallOver(env: *Env, roots: Orphaned, shared_state: bool, verbose: bool) ![]const u8 {
    const a = env.arena();
    const unit = try env.stage(.{ .version = "1.0.0" });
    var log: std.Io.Writer.Allocating = .init(a);
    _ = try install.run(a, testing.io, unit.dir, .{
        .prefix = env.prefix,
        .upgrade = true,
        .shared_state = shared_state,
        .self_check = false,
        .verbose = verbose,
        .home = roots.home,
    }, &log.writer);
    try testing.expectEqualStrings(roots.shared, (try install.readRecord(a, testing.io, env.prefix)).state_root);
    return log.written();
}

test "install: an install the 0.17.0 or 0.18.0 script moved to the home root gets back what it left in <prefix>/state, once (#1615)" {
    for ([_]bool{ true, false }) |shared_state| {
        var env: Env = undefined;
        try env.init();
        defer env.deinit();
        const a = env.arena();
        const roots = try orphanedInstall(&env);

        const log = try reinstallOver(&env, roots, shared_state, false);
        try testing.expect(std.mem.indexOf(u8, log, try std.fmt.allocPrint(a, "recovered settings, 3 sessions, history and the knowledge graph from {s} (left in place); the earlier sign-in and keys stay in {s} (auth.json, oauth): sign in again, or copy them into {s} if you need them\n", .{ roots.legacy, roots.legacy, roots.shared })) != null);
        try expectMissing(a, roots.shared, "auth.json");
        try testing.expectEqualStrings("{\"old\":\"config\"}", try readFile(a, roots.shared, "config.json"));
        try expectMissing(a, roots.shared, "oauth");
        try testing.expectEqualStrings("old history\n", try readFile(a, roots.shared, "history"));
        try testing.expectEqualStrings("three\n", try readFile(a, roots.shared, "projects/fedcba9876543210/s-three/transcript.jsonl"));
        try testing.expectEqualStrings("old-kg", try readFile(a, roots.shared, "kg/store.kg.v2/data"));
        try expectMissing(a, roots.shared, "kg/daemon.json");
        try testing.expectEqualStrings("{\"old\":\"sign-in\"}", try readFile(a, roots.legacy, "auth.json"));
        try testing.expectEqualStrings("{\"store\":\"old\"}", try readFile(a, roots.legacy, "kg/daemon.json"));
        _ = try readFile(a, roots.shared, MARKER);

        const again = try reinstallOver(&env, roots, shared_state, false);
        try testing.expect(std.mem.indexOf(u8, again, "recovered") == null);
        try testing.expect(std.mem.indexOf(u8, again, "already in") == null);
        try expectMissing(a, roots.shared, "auth.json");
        try testing.expectEqualStrings("one\n", try readFile(a, roots.shared, "projects/0123456789abcdef/s-one/transcript.jsonl"));
    }
}

test "install: a home root signed in again keeps its sign-in, settings and history and gets only the sessions it lacks (#1615)" {
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    const a = env.arena();
    const roots = try orphanedInstall(&env);
    try putFile(a, roots.shared, "auth.json", "{\"new\":\"sign-in\"}");
    try putFile(a, roots.shared, "config.json", "{\"new\":\"config\"}");
    try putFile(a, roots.shared, "history", "new history\n");
    try putFile(a, roots.shared, "projects/0123456789abcdef/s-one/transcript.jsonl", "one, continued\n");
    try putFile(a, roots.shared, "projects/0123456789abcdef/s-new/transcript.jsonl", "new\n");

    const log = try reinstallOver(&env, roots, true, false);
    try testing.expect(std.mem.indexOf(u8, log, try std.fmt.allocPrint(a, "recovered 2 sessions and the knowledge graph from {s} (left in place); the earlier sign-in and keys stay in {s} (oauth): sign in again, or copy them into {s} if you need them\n", .{ roots.legacy, roots.legacy, roots.shared })) != null);
    try testing.expectEqualStrings("{\"new\":\"sign-in\"}", try readFile(a, roots.shared, "auth.json"));
    try testing.expectEqualStrings("{\"new\":\"config\"}", try readFile(a, roots.shared, "config.json"));
    try testing.expectEqualStrings("new history\n", try readFile(a, roots.shared, "history"));
    try testing.expectEqualStrings("one, continued\n", try readFile(a, roots.shared, "projects/0123456789abcdef/s-one/transcript.jsonl"));
    try testing.expectEqualStrings("two\n", try readFile(a, roots.shared, "projects/0123456789abcdef/s-two/transcript.jsonl"));
    try testing.expectEqualStrings("three\n", try readFile(a, roots.shared, "projects/fedcba9876543210/s-three/transcript.jsonl"));
    try testing.expectEqualStrings("new\n", try readFile(a, roots.shared, "projects/0123456789abcdef/s-new/transcript.jsonl"));
}

test "install: when both roots hold a knowledge graph the stores are not merged and the line says where the earlier one is (#1615)" {
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    const a = env.arena();
    const roots = try orphanedInstall(&env);
    try putFile(a, roots.shared, "kg/store.kg.v2/data", "new-kg");

    const log = try reinstallOver(&env, roots, true, false);
    const kg = try std.fs.path.join(a, &.{ roots.legacy, "kg" });
    try testing.expect(std.mem.indexOf(u8, log, try std.fmt.allocPrint(a, "recovered settings, 3 sessions and history from {s} (left in place); the earlier knowledge graph stays in {s}; the earlier sign-in and keys stay in {s} (auth.json, oauth): sign in again, or copy them into {s} if you need them\n", .{ roots.legacy, kg, roots.legacy, roots.shared })) != null);
    try testing.expectEqualStrings("new-kg", try readFile(a, roots.shared, "kg/store.kg.v2/data"));
    try expectMissing(a, roots.shared, "kg/daemon.json");
}

test "install: --verbose lists each recovered entry under the line (#1615)" {
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    const roots = try orphanedInstall(&env);
    const log = try reinstallOver(&env, roots, true, true);
    for ([_][]const u8{ "config.json", "projects", "history", "kg" }) |rel| {
        try testing.expect(std.mem.indexOf(u8, log, try std.fmt.allocPrint(env.arena(), "  recovered {s}\n", .{rel})) != null);
    }
    for ([_][]const u8{ "auth.json", "oauth" }) |rel| {
        try testing.expect(std.mem.indexOf(u8, log, try std.fmt.allocPrint(env.arena(), "  recovered {s}\n", .{rel})) == null);
    }
}

test "install: a recovery cut short by an unreadable entry says so in one line, the install succeeds, and the next run finishes it (#1615)" {
    if (is_windows) return error.SkipZigTest;
    if (std.c.geteuid() == 0) return error.SkipZigTest;
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    const a = env.arena();
    const roots = try orphanedInstall(&env);
    const history = try a.dupeZ(u8, try std.fs.path.join(a, &.{ roots.legacy, "history" }));
    try testing.expectEqual(@as(c_int, 0), platform.fs.chmod(history.ptr, 0));
    defer _ = platform.fs.chmod(history.ptr, 0o600);

    const log = try reinstallOver(&env, roots, true, false);
    try testing.expect(std.mem.indexOf(u8, log, "history could not be copied (AccessDenied), the rest is tried again next time") != null);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, log, "recovered"));
    try testing.expectEqualStrings("{\"old\":\"config\"}", try readFile(a, roots.shared, "config.json"));
    try expectMissing(a, roots.shared, "history");
    try expectMissing(a, roots.shared, MARKER);

    _ = platform.fs.chmod(history.ptr, 0o600);
    const again = try reinstallOver(&env, roots, true, false);
    try testing.expect(std.mem.indexOf(u8, again, try std.fmt.allocPrint(a, "recovered history from {s} (left in place); the earlier sign-in and keys stay in {s} (auth.json, oauth): sign in again, or copy them into {s} if you need them\n", .{ roots.legacy, roots.legacy, roots.shared })) != null);
    try testing.expectEqualStrings("old history\n", try readFile(a, roots.shared, "history"));
    _ = try readFile(a, roots.shared, MARKER);
}

test "install: an install that only `metacodes update` upgraded keeps <prefix>/state as its root and copies nothing (#1615)" {
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    const a = env.arena();
    try env.installDirect(.{ .version = "0.16.0" }, null);
    const home = try std.fs.path.join(a, &.{ env.root, "home" });
    const legacy = try std.fs.path.join(a, &.{ env.prefix, "state" });
    try putLegacyState(a, legacy);
    const unit = try env.stage(.{ .version = "1.0.0" });
    var log: std.Io.Writer.Allocating = .init(a);
    _ = try install.run(a, testing.io, unit.dir, .{ .prefix = env.prefix, .upgrade = true, .self_check = false, .home = home }, &log.writer);
    try testing.expectEqualStrings("state", (try install.readRecord(a, testing.io, env.prefix)).state_root);
    try testing.expect(std.mem.indexOf(u8, log.written(), "recovered") == null);
    try expectMissing(a, home, ".metacodes");
    try testing.expectEqualStrings("{\"old\":\"sign-in\"}", try readFile(a, legacy, "auth.json"));
}

const Started = struct { code: u8, stderr: []const u8 };

fn startInstalled(env: *Env, home: []const u8, extra: []const [2][]const u8, args: []const []const u8) !Started {
    const a = env.arena();
    var map: std.process.Environ.Map = .init(a);
    try map.put("PATH", "/usr/bin:/bin");
    try map.put("HOME", home);
    try map.put("TTY_SKIP_MODEL", "1");
    try map.put("METACODES_KG_AUTOSTART", "0");
    try map.put("METACODES_NO_PROBE", "1");
    try map.put("METACODES_JEV_URL", "off");
    for (extra) |pair| try map.put(pair[0], pair[1]);
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.append(a, try std.fs.path.join(a, &.{ env.prefix, "bin", EXE }));
    try argv.appendSlice(a, args);
    const result = try std.process.run(a, testing.io, .{
        .argv = argv.items,
        .environ_map = &map,
        .cwd = .{ .path = env.root },
        .timeout = .{ .duration = .{ .raw = .fromSeconds(120), .clock = .awake } },
    });
    return .{ .code = switch (result.term) {
        .exited => |code| code,
        else => return error.TestUnexpectedResult,
    }, .stderr = result.stderr };
}

fn installedOrphan(env: *Env) !Orphaned {
    const a = env.arena();
    const exe = try stageRealUnit(env);
    const home = try std.fs.path.join(a, &.{ env.root, "home" });
    try std.Io.Dir.cwd().createDirPath(testing.io, home);
    _ = try runReal(env, home, &.{ exe, "install", "--prefix", env.prefix });
    const shared = try std.fs.path.join(a, &.{ home, ".metacodes" });
    const legacy = try std.fs.path.join(a, &.{ env.prefix, "state" });
    try putLegacyState(a, legacy);
    try pointRecordAtHome(env, "1.0.0", shared);
    return .{ .home = home, .shared = shared, .legacy = legacy };
}

test "startup: the first start of an install left on the home root recovers <prefix>/state, and later starts only look for the marker (#1615)" {
    if (is_windows) return error.SkipZigTest;
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    const a = env.arena();
    const roots = try installedOrphan(&env);

    const first = try startInstalled(&env, roots.home, &.{}, &.{"--check-providers"});
    const line = try std.fmt.allocPrint(a, "recovered settings, 3 sessions, history and the knowledge graph from {s} (left in place); the earlier sign-in and keys stay in {s} (auth.json, oauth): sign in again, or copy them into {s} if you need them\n", .{ roots.legacy, roots.legacy, roots.shared });
    if (std.mem.indexOf(u8, first.stderr, line) == null) {
        std.debug.print("exit {d}, stderr:\n{s}\n", .{ first.code, first.stderr });
        return error.TestUnexpectedResult;
    }
    try expectMissing(a, roots.shared, "auth.json");
    try testing.expectEqualStrings("two\n", try readFile(a, roots.shared, "projects/0123456789abcdef/s-two/transcript.jsonl"));
    try testing.expectEqualStrings(try std.fmt.allocPrint(a, "{s}\n", .{roots.legacy}), try readFile(a, roots.shared, MARKER));

    try std.Io.Dir.cwd().deleteFile(testing.io, try std.fs.path.join(a, &.{ roots.shared, "config.json" }));
    const second = try startInstalled(&env, roots.home, &.{}, &.{"--check-providers"});
    try testing.expect(std.mem.indexOf(u8, second.stderr, "recovered") == null);
    try expectMissing(a, roots.shared, "config.json");
}

test "startup: an interactive start hands the recovered line to metacodes-tui, which shows it, and only the first time (#1615)" {
    if (is_windows) return error.SkipZigTest;
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    const a = env.arena();
    const roots = try installedOrphan(&env);
    try std.Io.Dir.cwd().copyFile(TUI_STUB, std.Io.Dir.cwd(), try std.fs.path.join(a, &.{ env.prefix, "bin", "metacodes-tui" }), testing.io, .{});
    const stub_log = try std.fs.path.join(a, &.{ env.root, "tui.log" });
    const stub_env = [_][2][]const u8{
        .{ "METACODES_TUI_STUB_LOG", stub_log },
        .{ "METACODES_TUI_STUB_RECOVERED", "1" },
        .{ "METACODES_TUI_STUB_EXIT", "0" },
    };

    const first = try startInstalled(&env, roots.home, &stub_env, &.{});
    const second = try startInstalled(&env, roots.home, &stub_env, &.{});
    errdefer std.debug.print("first exit {d}:\n{s}\nsecond exit {d}:\n{s}\n", .{ first.code, first.stderr, second.code, second.stderr });
    const want = try std.fmt.allocPrint(a, "invoked=metacodes tui=- recovered=recovered settings, 3 sessions, history and the knowledge graph from {s} (left in place); the earlier sign-in and keys stay in {s} (auth.json, oauth): sign in again, or copy them into {s} if you need them\ninvoked=metacodes tui=- recovered=-\n", .{ roots.legacy, roots.legacy, roots.shared });
    try testing.expectEqualStrings(want, try readFile(a, env.root, "tui.log"));
    try testing.expect(std.mem.indexOf(u8, first.stderr, "recovered") == null);
    try expectMissing(a, roots.shared, "auth.json");
}

test "install: a <prefix>/state whose entries cannot be read is named in one line, the install succeeds, nothing is marked done, and the next run recovers it (#1615)" {
    if (is_windows) return error.SkipZigTest;
    if (std.c.geteuid() == 0) return error.SkipZigTest;
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    const a = env.arena();
    const roots = try orphanedInstall(&env);
    const legacy_z = try a.dupeZ(u8, roots.legacy);
    try testing.expectEqual(@as(c_int, 0), platform.fs.chmod(legacy_z.ptr, 0o600));
    defer _ = platform.fs.chmod(legacy_z.ptr, 0o700);

    const log = try reinstallOver(&env, roots, true, false);
    try testing.expect(std.mem.indexOf(u8, log, try std.fmt.allocPrint(a, "could not recover your sign-in, settings and sessions from {s}: {s} (AccessDenied); it is tried again next time\n", .{ roots.legacy, roots.legacy })) != null);
    try expectMissing(a, roots.shared, MARKER);
    try expectMissing(a, roots.shared, "auth.json");

    _ = platform.fs.chmod(legacy_z.ptr, 0o700);
    const again = try reinstallOver(&env, roots, true, false);
    try testing.expect(std.mem.indexOf(u8, again, try std.fmt.allocPrint(a, "recovered settings, 3 sessions, history and the knowledge graph from {s} (left in place); the earlier sign-in and keys stay in {s} (auth.json, oauth): sign in again, or copy them into {s} if you need them\n", .{ roots.legacy, roots.legacy, roots.shared })) != null);
    _ = try readFile(a, roots.shared, MARKER);
}

test "install: an entry of the home root that cannot be looked at is never taken as present: one line, no marker, and the next run fills it (#1615)" {
    if (is_windows) return error.SkipZigTest;
    if (std.c.geteuid() == 0) return error.SkipZigTest;
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    const a = env.arena();
    const roots = try orphanedInstall(&env);
    try putFile(a, roots.shared, "projects/0123456789abcdef/s-new/transcript.jsonl", "new\n");
    const projects_z = try a.dupeZ(u8, try std.fs.path.join(a, &.{ roots.shared, "projects" }));
    try testing.expectEqual(@as(c_int, 0), platform.fs.chmod(projects_z.ptr, 0o600));
    defer _ = platform.fs.chmod(projects_z.ptr, 0o700);

    const log = try reinstallOver(&env, roots, true, false);
    try testing.expect(std.mem.indexOf(u8, log, "could not be copied (AccessDenied), the rest is tried again next time") != null);
    try expectMissing(a, roots.shared, MARKER);

    _ = platform.fs.chmod(projects_z.ptr, 0o700);
    const again = try reinstallOver(&env, roots, true, false);
    try testing.expect(std.mem.indexOf(u8, again, try std.fmt.allocPrint(a, "recovered 3 sessions from {s} (left in place); the earlier sign-in and keys stay in {s} (auth.json, oauth): sign in again, or copy them into {s} if you need them\n", .{ roots.legacy, roots.legacy, roots.shared })) != null);
    try testing.expectEqualStrings("three\n", try readFile(a, roots.shared, "projects/fedcba9876543210/s-three/transcript.jsonl"));
    try testing.expectEqualStrings("new\n", try readFile(a, roots.shared, "projects/0123456789abcdef/s-new/transcript.jsonl"));
}

test "install: an edited models.toml comes back over the bundled default the 0.17.0 install wrote, and an edited one in the home root is kept (#1615)" {
    for ([_]bool{ false, true }) |edited_at_home| {
        var env: Env = undefined;
        try env.init();
        defer env.deinit();
        const a = env.arena();
        const roots = try orphanedInstall(&env);
        try putFile(a, roots.legacy, "models.toml", "# edited\n");
        try putFile(a, roots.shared, "models.toml", if (edited_at_home) "# mine\n" else state_env.bundled_models_toml);
        const unit = try env.stage(.{ .version = "1.0.0" });
        var log: std.Io.Writer.Allocating = .init(a);
        _ = try install.run(a, testing.io, unit.dir, .{
            .prefix = env.prefix,
            .upgrade = true,
            .shared_state = true,
            .self_check = false,
            .verbose = true,
            .home = roots.home,
            .bundled_models = state_env.bundled_models_toml,
        }, &log.writer);
        try testing.expectEqualStrings(if (edited_at_home) "# mine\n" else "# edited\n", try readFile(a, roots.shared, "models.toml"));
        try testing.expectEqual(!edited_at_home, std.mem.indexOf(u8, log.written(), "  recovered models.toml\n") != null);
        try testing.expectEqualStrings("# edited\n", try readFile(a, roots.legacy, "models.toml"));
    }
}

test "install: an older historical bundled models.toml in the home root is replaced by a recovered edited one" {
    for (state_env.known_bundled_models_toml) |stock| {
        var env: Env = undefined;
        try env.init();
        defer env.deinit();
        const a = env.arena();
        const roots = try orphanedInstall(&env);
        try putFile(a, roots.legacy, "models.toml", "# edited\n");
        try putFile(a, roots.shared, "models.toml", stock);
        const unit = try env.stage(.{ .version = "1.0.0" });
        var log: std.Io.Writer.Allocating = .init(a);
        _ = try install.run(a, testing.io, unit.dir, .{
            .prefix = env.prefix,
            .upgrade = true,
            .shared_state = true,
            .self_check = false,
            .verbose = true,
            .home = roots.home,
            .bundled_models = state_env.bundled_models_toml,
            .known_bundled_models = state_env.known_bundled_models_toml,
        }, &log.writer);
        try testing.expectEqualStrings("# edited\n", try readFile(a, roots.shared, "models.toml"));
        try testing.expect(std.mem.indexOf(u8, log.written(), "  recovered models.toml\n") != null);
    }
}

test "startup: a <prefix>/state that cannot be read leaves the start working, says so, marks nothing, and the next start recovers, models.toml included (#1615)" {
    if (is_windows) return error.SkipZigTest;
    if (std.c.geteuid() == 0) return error.SkipZigTest;
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    const a = env.arena();
    const roots = try installedOrphan(&env);
    try putFile(a, roots.legacy, "models.toml", "# edited\n");
    try putFile(a, roots.shared, "models.toml", state_env.bundled_models_toml);
    const legacy_z = try a.dupeZ(u8, roots.legacy);
    try testing.expectEqual(@as(c_int, 0), platform.fs.chmod(legacy_z.ptr, 0o600));
    defer _ = platform.fs.chmod(legacy_z.ptr, 0o700);

    const first = try startInstalled(&env, roots.home, &.{}, &.{"--check-providers"});
    errdefer std.debug.print("first exit {d}:\n{s}\n", .{ first.code, first.stderr });
    try testing.expect(std.mem.indexOf(u8, first.stderr, try std.fmt.allocPrint(a, "could not recover your sign-in, settings and sessions from {s}", .{roots.legacy})) != null);
    try expectMissing(a, roots.shared, MARKER);

    _ = platform.fs.chmod(legacy_z.ptr, 0o700);
    const second = try startInstalled(&env, roots.home, &.{}, &.{"--check-providers"});
    errdefer std.debug.print("second exit {d}:\n{s}\n", .{ second.code, second.stderr });
    try testing.expect(std.mem.indexOf(u8, second.stderr, try std.fmt.allocPrint(a, "recovered settings, 3 sessions, history and the knowledge graph from {s} (left in place); the earlier sign-in and keys stay in {s} (auth.json, oauth): sign in again, or copy them into {s} if you need them\n", .{ roots.legacy, roots.legacy, roots.shared })) != null);
    try testing.expectEqualStrings("# edited\n", try readFile(a, roots.shared, "models.toml"));
    _ = try readFile(a, roots.shared, MARKER);
}

const FAKE_KEYS = "FAKE_PROVIDER_API_KEY=FAKE-not-a-real-key-0000\n";
const FAKE_INSTRUCTIONS = "# FAKE instructions, not real\n";
const DELETED_SINCE = [_][]const u8{ "config.json", "CLAUDE.md", "projects/0123456789abcdef/s-one" };
const LEFT_IN_PLACE = [_][]const u8{ "auth.json", "oauth", ".env" };
const PENDING = "left-sign-in\n";

fn putKeysAndInstructions(a: std.mem.Allocator, legacy: []const u8) !void {
    try putFile(a, legacy, ".env", FAKE_KEYS);
    try putFile(a, legacy, "CLAUDE.md", FAKE_INSTRUCTIONS);
}

fn deleteSinceRecovery(a: std.mem.Allocator, shared: []const u8) !void {
    for (DELETED_SINCE) |rel| {
        const path = try std.fs.path.join(a, &.{ shared, rel });
        try std.Io.Dir.cwd().access(testing.io, path, .{});
        try std.Io.Dir.cwd().deleteTree(testing.io, path);
    }
}

fn expectDeletedSinceRecovery(a: std.mem.Allocator, roots: Orphaned) !void {
    for (DELETED_SINCE) |rel| try expectMissing(a, roots.shared, rel);
    for (LEFT_IN_PLACE) |rel| try expectMissing(a, roots.shared, rel);
    try testing.expectEqualStrings("two\n", try readFile(a, roots.shared, "projects/0123456789abcdef/s-two/transcript.jsonl"));
    try testing.expectEqualStrings(FAKE_KEYS, try readFile(a, roots.legacy, ".env"));
    try testing.expectEqualStrings("{\"old\":\"sign-in\"}", try readFile(a, roots.legacy, "auth.json"));
}

fn expectRecoveredOnce(a: std.mem.Allocator, roots: Orphaned, log: []const u8, then: []const u8) !void {
    const line = try std.fmt.allocPrint(a, "recovered settings, 3 sessions, history and the knowledge graph from {s} (left in place); {s}", .{ roots.legacy, try leftLine(a, roots) });
    if (std.mem.indexOf(u8, log, line) == null) {
        std.debug.print("expected:\n{s}in:\n{s}\n", .{ line, log });
        return error.TestUnexpectedResult;
    }
    for (LEFT_IN_PLACE) |rel| try expectMissing(a, roots.shared, rel);
    try testing.expectEqualStrings(FAKE_INSTRUCTIONS, try readFile(a, roots.shared, "CLAUDE.md"));
    try testing.expectEqualStrings(try std.fmt.allocPrint(a, "{s}\n{s}", .{ roots.legacy, then }), try readFile(a, roots.shared, MARKER));
}

fn leftLine(a: std.mem.Allocator, roots: Orphaned) ![]const u8 {
    return std.fmt.allocPrint(a, "the earlier sign-in and keys stay in {s} (auth.json, oauth, .env): sign in again, or copy them into {s} if you need them\n", .{ roots.legacy, roots.shared });
}

fn expectNothingRecovered(log: []const u8) !void {
    if (std.mem.indexOf(u8, log, "recovered") == null) return;
    std.debug.print("nothing should have been recovered:\n{s}\n", .{log});
    return error.TestUnexpectedResult;
}

fn runInstallScript(env: *Env, home: []const u8, unit: []const u8) ![]const u8 {
    const a = env.arena();
    const scratch = try std.fs.path.join(a, &.{ env.root, "scratch" });
    try std.Io.Dir.cwd().createDirPath(testing.io, scratch);
    var map: std.process.Environ.Map = .init(a);
    try map.put("PATH", "/usr/bin:/bin");
    try map.put("HOME", home);
    try map.put("TMPDIR", scratch);
    try map.put("TTY_SKIP_MODEL", "1");
    try map.put("METACODES_KG_AUTOSTART", "0");
    const result = try std.process.run(a, testing.io, .{
        .argv = &.{ "/bin/sh", "scripts/install.sh", unit, "--prefix", env.prefix, "--no-link", "--no-sdk" },
        .environ_map = &map,
        .timeout = .{ .duration = .{ .raw = .fromSeconds(180), .clock = .awake } },
    });
    if (result.term != .exited or result.term.exited != 0) {
        std.debug.print("install.sh failed:\n{s}{s}\n", .{ result.stdout, result.stderr });
        return error.TestUnexpectedResult;
    }
    return std.mem.concat(a, u8, &.{ result.stdout, result.stderr });
}

test "install: once <prefix>/state was recovered, a rerun brings back none of the settings, instructions or sessions deleted since, and never the sign-in or keys" {
    for ([_]bool{ true, false }) |shared_state| {
        var env: Env = undefined;
        try env.init();
        defer env.deinit();
        const a = env.arena();
        const roots = try orphanedInstall(&env);
        try putKeysAndInstructions(a, roots.legacy);

        try expectRecoveredOnce(a, roots, try reinstallOver(&env, roots, shared_state, false), PENDING);
        try deleteSinceRecovery(a, roots.shared);
        try expectNothingRecovered(try reinstallOver(&env, roots, shared_state, false));
        try expectDeletedSinceRecovery(a, roots);
    }
}

test "install: a 0.16 install still on <prefix>/state moves its sign-in and .env to ~/.metacodes with everything else, and stays signed in" {
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    const a = env.arena();
    try env.installDirect(.{ .version = "0.16.0" }, null);
    const home = try std.fs.path.join(a, &.{ env.root, "home" });
    const roots: Orphaned = .{
        .home = home,
        .shared = try std.fs.path.join(a, &.{ home, ".metacodes" }),
        .legacy = try std.fs.path.join(a, &.{ env.prefix, "state" }),
    };
    try putLegacyState(a, roots.legacy);
    try putKeysAndInstructions(a, roots.legacy);
    try testing.expectEqualStrings("state", (try install.readRecord(a, testing.io, env.prefix)).state_root);

    const log = try reinstallOver(&env, roots, true, false);
    errdefer std.debug.print("install:\n{s}\n", .{log});
    try testing.expect(std.mem.indexOf(u8, log, try std.fmt.allocPrint(a, "moved your settings, sign-in and sessions from {s} to {s}\n", .{ roots.legacy, roots.shared })) != null);
    try expectNothingRecovered(log);
    try testing.expect(std.mem.indexOf(u8, log, "the earlier sign-in") == null);
    try testing.expectEqualStrings("{\"old\":\"sign-in\"}", try readFile(a, roots.shared, "auth.json"));
    try testing.expectEqualStrings("old-oauth", try readFile(a, roots.shared, "oauth/metask.json"));
    try testing.expectEqualStrings(FAKE_KEYS, try readFile(a, roots.shared, ".env"));
    try testing.expectEqualStrings(FAKE_INSTRUCTIONS, try readFile(a, roots.shared, "CLAUDE.md"));
    try expectMissing(a, env.prefix, "state");
}

test "install.sh: the first rerun recovers <prefix>/state but leaves the sign-in, the next start says where it is once, and a later rerun brings back nothing deleted since" {
    if (is_windows) return error.SkipZigTest;
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    const a = env.arena();
    const exe = try stageRealUnit(&env);
    const unit = std.fs.path.dirname(std.fs.path.dirname(exe).?).?;
    const home = try std.fs.path.join(a, &.{ env.root, "home" });
    try std.Io.Dir.cwd().createDirPath(testing.io, home);
    _ = try runInstallScript(&env, home, unit);
    const roots: Orphaned = .{
        .home = home,
        .shared = try std.fs.path.join(a, &.{ home, ".metacodes" }),
        .legacy = try std.fs.path.join(a, &.{ env.prefix, "state" }),
    };
    try putLegacyState(a, roots.legacy);
    try putKeysAndInstructions(a, roots.legacy);
    try pointRecordAtHome(&env, "1.0.0", roots.shared);
    try expectMissing(a, roots.shared, MARKER);

    try expectRecoveredOnce(a, roots, try runInstallScript(&env, home, unit), PENDING);
    const first = try startInstalled(&env, home, &.{}, &.{"--check-providers"});
    errdefer std.debug.print("first start exit {d}:\n{s}\n", .{ first.code, first.stderr });
    try testing.expect(std.mem.indexOf(u8, first.stderr, try leftLine(a, roots)) != null);
    try testing.expectEqualStrings(try std.fmt.allocPrint(a, "{s}\n", .{roots.legacy}), try readFile(a, roots.shared, MARKER));
    const second = try startInstalled(&env, home, &.{}, &.{"--check-providers"});
    errdefer std.debug.print("second start exit {d}:\n{s}\n", .{ second.code, second.stderr });
    try testing.expect(std.mem.indexOf(u8, second.stderr, "the earlier sign-in") == null);
    try deleteSinceRecovery(a, roots.shared);
    try expectNothingRecovered(try runInstallScript(&env, home, unit));
    try expectDeletedSinceRecovery(a, roots);
}

test "update: without --verbose the first update says what it recovered from <prefix>/state, and a later update brings back nothing deleted since" {
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    const a = env.arena();
    try env.installDirect(.{ .version = "1.0.0" }, null);
    const home = try std.fs.path.join(a, &.{ env.root, "home" });
    const roots: Orphaned = .{
        .home = home,
        .shared = try std.fs.path.join(a, &.{ home, ".metacodes" }),
        .legacy = try std.fs.path.join(a, &.{ env.prefix, "state" }),
    };
    try putLegacyState(a, roots.legacy);
    try putKeysAndInstructions(a, roots.legacy);
    try pointRecordAtHome(&env, "1.0.0", roots.shared);
    platform.paths.setEnv(PROBE_HOME_ENV, try a.dupeZ(u8, home));

    try env.publish(.{ .version = "1.1.0" }, false);
    try env.setLatest("1.1.0");
    _ = try env.run(.{});
    try expectRecoveredOnce(a, roots, env.log.written(), PENDING);

    try deleteSinceRecovery(a, roots.shared);
    try env.publish(.{ .version = "1.2.0" }, false);
    try env.setLatest("1.2.0");
    _ = try env.run(.{});
    try testing.expect(std.mem.indexOf(u8, env.log.written(), "metacodes 1.2.0 is updated.") != null);
    try expectNothingRecovered(env.log.written());
    try expectDeletedSinceRecovery(a, roots);
}

test "startup: the first start recovers <prefix>/state, and a later start brings back none of the settings, instructions or sessions deleted since, and never the sign-in or keys" {
    if (is_windows) return error.SkipZigTest;
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    const a = env.arena();
    const roots = try installedOrphan(&env);
    try putKeysAndInstructions(a, roots.legacy);

    try expectRecoveredOnce(a, roots, (try startInstalled(&env, roots.home, &.{}, &.{"--check-providers"})).stderr, "");
    try deleteSinceRecovery(a, roots.shared);
    try expectNothingRecovered((try startInstalled(&env, roots.home, &.{}, &.{"--check-providers"})).stderr);
    try expectDeletedSinceRecovery(a, roots);
}

test "logout: signing out before <prefix>/state was ever recovered marks it handled, so no later install or start brings the sign-in back, and names the copy left there" {
    if (is_windows) return error.SkipZigTest;
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    const a = env.arena();
    const roots = try installedOrphan(&env);
    try putKeysAndInstructions(a, roots.legacy);
    try putFile(a, roots.legacy, "keys/metask.json", "{\"api_key\":\"FAKE-not-a-real-key-0000\"}");
    try putFile(a, roots.shared, "auth.json", "{\"api_key\":\"FAKE-not-a-real-key-0000\"}");
    try expectMissing(a, roots.shared, MARKER);

    const loopback_site = [_][2][]const u8{.{ "METASK_SITE_URL", "http://127.0.0.1:9" }};
    const out = try startInstalled(&env, roots.home, &loopback_site, &.{"logout"});
    errdefer std.debug.print("logout exit {d}:\n{s}\n", .{ out.code, out.stderr });
    try testing.expectEqual(@as(u8, 0), out.code);
    try testing.expect(std.mem.indexOf(u8, out.stderr, "Logged out of Metask.\n") != null);
    try testing.expect(std.mem.indexOf(u8, out.stderr, try std.fmt.allocPrint(a, "note: an older install left a copy of your sign-in and keys in {s} (auth.json, oauth, keys, .env); delete them there if you no longer need them.\n", .{roots.legacy})) != null);
    try testing.expectEqualStrings(try std.fmt.allocPrint(a, "{s}\n", .{roots.legacy}), try readFile(a, roots.shared, MARKER));
    try expectMissing(a, roots.shared, "auth.json");

    try expectNothingRecovered((try startInstalled(&env, roots.home, &.{}, &.{"--check-providers"})).stderr);
    try expectMissing(a, roots.shared, "auth.json");
    const exe = try std.fs.path.join(a, &.{ env.root, "unit", "bin", "metacodes" });
    try expectNothingRecovered(try runReal(&env, roots.home, &.{ exe, "install", "--prefix", env.prefix }));
    try expectMissing(a, roots.shared, "auth.json");
    try expectMissing(a, roots.shared, ".env");
    try testing.expectEqualStrings(FAKE_KEYS, try readFile(a, roots.legacy, ".env"));
}

test "logout: an install whose <prefix>/state holds no sign-in or keys names no copy" {
    if (is_windows) return error.SkipZigTest;
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    const a = env.arena();
    const roots = try installedOrphan(&env);
    for ([_][]const u8{ "auth.json", "oauth" }) |rel| try std.Io.Dir.cwd().deleteTree(testing.io, try std.fs.path.join(a, &.{ roots.legacy, rel }));
    try std.Io.Dir.cwd().createDirPath(testing.io, roots.shared);

    const loopback_site = [_][2][]const u8{.{ "METASK_SITE_URL", "http://127.0.0.1:9" }};
    const out = try startInstalled(&env, roots.home, &loopback_site, &.{"logout"});
    errdefer std.debug.print("logout exit {d}:\n{s}\n", .{ out.code, out.stderr });
    try testing.expectEqual(@as(u8, 0), out.code);
    try testing.expect(std.mem.indexOf(u8, out.stderr, "older install left") == null);
    _ = try readFile(a, roots.shared, MARKER);
}

test "update: upgrading from dual-kernel 0.18.2 layout removes both old kernels and sidecars" {
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    const a = env.arena();
    const ext = if (is_windows) ".exe" else "";
    const old_files = [_]ExtraFile{
        .{ .rel = try std.fmt.allocPrint(a, "libexec/metacodes/metacodes-formal-kernel{s}", .{ext}), .data = "old-formal", .exec = true },
        .{ .rel = try std.fmt.allocPrint(a, "libexec/metacodes/metacodes-formal-kernel{s}.provenance.json", .{ext}), .data = "{}\n" },
        .{ .rel = try std.fmt.allocPrint(a, "libexec/metacodes/metacodes-formal-kernel{s}.build-receipt.json", .{ext}), .data = "{}\n" },
        .{ .rel = try std.fmt.allocPrint(a, "libexec/metacodes/metacodes-project-kernel{s}", .{ext}), .data = "old-project", .exec = true },
        .{ .rel = try std.fmt.allocPrint(a, "libexec/metacodes/metacodes-project-kernel{s}.provenance.json", .{ext}), .data = "{}\n" },
        .{ .rel = try std.fmt.allocPrint(a, "libexec/metacodes/metacodes-project-kernel{s}.build-receipt.json", .{ext}), .data = "{}\n" },
    };
    const new_files = [_]ExtraFile{
        .{ .rel = try std.fmt.allocPrint(a, "libexec/metacodes/metacodes-lean-kernel{s}", .{ext}), .data = "merged-kernel", .exec = true },
        .{ .rel = try std.fmt.allocPrint(a, "libexec/metacodes/metacodes-lean-kernel{s}.provenance.json", .{ext}), .data = "{\"schema_version\":\"metacodes-lean-kernel-artifact-v1\"}\n" },
        .{ .rel = try std.fmt.allocPrint(a, "libexec/metacodes/metacodes-lean-kernel{s}.build-receipt.json", .{ext}), .data = "{\"schema_version\":\"metacodes-lean-kernel-build-receipt-v1\"}\n" },
    };
    try env.installDirect(.{ .version = "0.18.2", .extra_files = &old_files }, try env.mirrorSource());
    for (old_files) |f| {
        try testing.expectEqualStrings(f.data, try readFile(a, env.prefix, f.rel));
    }
    try env.publish(.{ .version = "0.19.0", .extra_files = &new_files }, false);
    try env.setLatest("0.19.0");
    const result = try env.run(.{});
    try testing.expectEqual(update.Action.upgrade, result.action);
    for (old_files) |f| {
        try expectMissing(a, env.prefix, f.rel);
    }
    for (new_files) |f| {
        try testing.expectEqualStrings(f.data, try readFile(a, env.prefix, f.rel));
    }
}

test "install --upgrade from 0.18.x removes the dropped bin/metacodes-runner file" {
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    const a = env.arena();
    const runner_rel = if (is_windows) "bin/metacodes-runner.exe" else "bin/metacodes-runner";

    const old_unit = try env.stage(.{ .version = "0.18.3" });
    const old_manifest_path = try std.fs.path.join(a, &.{ old_unit.dir, "manifest.json" });
    const old_runner_path = try std.fs.path.join(a, &.{ old_unit.dir, runner_rel });
    try std.Io.Dir.cwd().createDirPath(testing.io, std.fs.path.dirname(old_runner_path).?);
    const old_runner_bytes = "legacy-runner";
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = old_runner_path, .data = old_runner_bytes });
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(old_runner_bytes, &digest, .{});
    const old_manifest_raw = try std.Io.Dir.cwd().readFileAlloc(testing.io, old_manifest_path, a, .limited(1 << 20));
    var old_manifest = try std.json.parseFromSliceLeaky(install.UnitManifest, a, old_manifest_raw, .{ .ignore_unknown_fields = true });
    var old_files: std.ArrayList(install.FileEntry) = .empty;
    try old_files.appendSlice(a, old_manifest.files);
    try old_files.append(a, .{ .path = runner_rel, .sha256 = try a.dupe(u8, &std.fmt.bytesToHex(digest, .lower)) });
    old_manifest.files = old_files.items;
    const patched_manifest = try std.json.Stringify.valueAlloc(a, .{
        .schema_version = 2,
        .name = "metacodes-cli",
        .release = .{ .version = "0.18.3", .channel = "stable" },
        .source = .{ .commit = "0123456789ab", .dirty = false },
        .target = .{ .id = update.hostTargetId() },
        .build = .{ .tui = "off" },
        .files = old_manifest.files,
    }, .{ .whitespace = .indent_2 });
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = old_manifest_path, .data = patched_manifest });

    var log: std.Io.Writer.Allocating = .init(a);
    _ = try install.run(a, testing.io, old_unit.dir, .{ .prefix = env.prefix, .self_check = false }, &log.writer);
    const installed_runner = try std.fs.path.join(a, &.{ env.prefix, runner_rel });
    _ = try std.Io.Dir.cwd().statFile(testing.io, installed_runner, .{});

    const new_unit = try env.stage(.{ .version = "0.19.0" });
    var upgrade_log: std.Io.Writer.Allocating = .init(a);
    const outcome = try install.run(a, testing.io, new_unit.dir, .{ .prefix = env.prefix, .upgrade = true, .self_check = false }, &upgrade_log.writer);
    try testing.expectEqual(install.Detail.brief, outcome.detail);
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(testing.io, installed_runner, .{}));
    try testing.expect(std.mem.indexOf(u8, upgrade_log.written(), "removed ") != null);
}

test "update: upgrading from 0.18.2 removes legacy bin/metacodes-tui and preserves neighbors" {
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    const a = env.arena();
    const ext = if (is_windows) ".exe" else "";
    const legacy_tui = try std.fmt.allocPrint(a, "bin/metacodes-tui{s}", .{ext});
    const neighbor_rg = try std.fmt.allocPrint(a, "bin/rg{s}", .{ext});
    const neighbor_bak = try std.fmt.allocPrint(a, "bin/metacodes-tui.bak", .{});
    const neighbor_helper = try std.fmt.allocPrint(a, "bin/metacodes-tui-helper", .{});
    const neighbor_other = try std.fmt.allocPrint(a, "bin/other", .{});
    const old_files = [_]ExtraFile{
        .{ .rel = legacy_tui, .data = "old-tui", .exec = true },
    };
    const new_files = [_]ExtraFile{
        .{ .rel = "share/licenses/metacodes-tui-NOTICES.md", .data = "notices\n" },
    };
    try env.installDirect(.{ .version = "0.18.2", .extra_files = &old_files }, try env.mirrorSource());
    try putFile(a, env.prefix, neighbor_rg, "keep-rg");
    try putFile(a, env.prefix, neighbor_bak, "keep-bak");
    try putFile(a, env.prefix, neighbor_helper, "keep-helper");
    try putFile(a, env.prefix, neighbor_other, "keep-other");
    try testing.expectEqualStrings("old-tui", try readFile(a, env.prefix, legacy_tui));

    try env.publish(.{ .version = "0.19.0", .extra_files = &new_files }, false);
    try env.setLatest("0.19.0");
    const result = try env.run(.{});
    try testing.expectEqual(update.Action.upgrade, result.action);
    try expectMissing(a, env.prefix, legacy_tui);
    try testing.expectEqualStrings("notices\n", try readFile(a, env.prefix, "share/licenses/metacodes-tui-NOTICES.md"));
    try testing.expectEqualStrings("keep-rg", try readFile(a, env.prefix, neighbor_rg));
    try testing.expectEqualStrings("keep-bak", try readFile(a, env.prefix, neighbor_bak));
    try testing.expectEqualStrings("keep-helper", try readFile(a, env.prefix, neighbor_helper));
    try testing.expectEqualStrings("keep-other", try readFile(a, env.prefix, neighbor_other));
    try std.Io.Dir.cwd().access(testing.io, try std.fs.path.join(a, &.{ env.prefix, "bin", "metacodes" ++ ext }), .{});

    try env.publish(.{ .version = "0.19.1", .extra_files = &new_files }, false);
    try env.setLatest("0.19.1");
    const second = try env.run(.{});
    try testing.expectEqual(update.Action.upgrade, second.action);
    try expectMissing(a, env.prefix, legacy_tui);
    try testing.expectEqualStrings("keep-bak", try readFile(a, env.prefix, neighbor_bak));
    try testing.expectEqualStrings("keep-helper", try readFile(a, env.prefix, neighbor_helper));
    try testing.expectEqualStrings("keep-other", try readFile(a, env.prefix, neighbor_other));
}

test "update: removes unmanifested legacy bin/metacodes-tui and preserves neighbors" {
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    const a = env.arena();
    const ext = if (is_windows) ".exe" else "";
    const legacy_tui = try std.fmt.allocPrint(a, "bin/metacodes-tui{s}", .{ext});
    const neighbor = "bin/metacodes-tui.bak";
    try env.installDirect(.{ .version = "0.18.2" }, try env.mirrorSource());
    try putFile(a, env.prefix, legacy_tui, "stray-tui");
    try putFile(a, env.prefix, neighbor, "keep-bak");

    const new_files = [_]ExtraFile{
        .{ .rel = "share/licenses/metacodes-tui-NOTICES.md", .data = "notices\n" },
    };
    try env.publish(.{ .version = "0.19.0", .extra_files = &new_files }, false);
    try env.setLatest("0.19.0");
    const result = try env.run(.{});
    try testing.expectEqual(update.Action.upgrade, result.action);
    try expectMissing(a, env.prefix, legacy_tui);
    try testing.expectEqualStrings("keep-bak", try readFile(a, env.prefix, neighbor));
}

test "update: legacy bin/metacodes-tui cleanup failure warns, preserves entry, succeeds, and still repins TinyKG" {
    if (is_windows) return error.SkipZigTest;
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    const a = env.arena();
    const legacy_tui = "bin/metacodes-tui";
    const blocker = legacy_tui ++ "/blocker";

    try env.installDirect(.{ .version = "1.0.0" }, try env.mirrorSource());
    const kg_dir = try std.fs.path.join(a, &.{ env.prefix, "state", "kg" });
    try std.Io.Dir.cwd().createDirPath(testing.io, kg_dir);
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = try std.fs.path.join(a, &.{ kg_dir, "daemon.json" }), .data = "{}" });
    try putFile(a, env.prefix, blocker, "keep");

    try env.publish(.{ .version = "1.1.0", .tinykgd = .{ .text = "tinykgd-2" } }, false);
    try env.setLatest("1.1.0");
    env.clearProbeLog();

    const result = try env.run(.{});
    try testing.expectEqual(update.Action.upgrade, result.action);
    try expectLine(env.probeLog(), &.{ "kg", "install" });
    try testing.expectEqualStrings("keep", try readFile(a, env.prefix, blocker));
    try testing.expect(std.mem.indexOf(u8, env.log.written(), "warning: could not remove legacy ") != null);
    try testing.expect(std.mem.indexOf(u8, env.log.written(), legacy_tui) != null);
}

const legacy_kernels = [_]ExtraFile{
    .{ .rel = "libexec/metacodes/metacodes-formal-kernel" ++ LEGACY_KERNEL_SUFFIX, .data = "formal-0.18.2", .exec = true },
    .{ .rel = "libexec/metacodes/metacodes-formal-kernel" ++ LEGACY_KERNEL_SUFFIX ++ ".provenance.json", .data = "{}" },
    .{ .rel = "libexec/metacodes/metacodes-project-kernel" ++ LEGACY_KERNEL_SUFFIX, .data = "project-0.18.2", .exec = true },
    .{ .rel = "libexec/metacodes/metacodes-project-kernel" ++ LEGACY_KERNEL_SUFFIX ++ ".provenance.json", .data = "{}" },
};

fn hexDigest(a: std.mem.Allocator, data: []const u8) ![]const u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(data, &digest, .{});
    return a.dupe(u8, &std.fmt.bytesToHex(digest, .lower));
}

fn libexecPath(env: *Env, name: []const u8) ![]const u8 {
    return std.fs.path.join(env.arena(), &.{ env.prefix, "libexec", "metacodes", name });
}

fn present(path: []const u8) bool {
    std.Io.Dir.cwd().access(testing.io, path, .{}) catch return false;
    return true;
}

fn readText(env: *Env, path: []const u8) ![]const u8 {
    return std.Io.Dir.cwd().readFileAlloc(testing.io, path, env.arena(), .limited(1 << 20));
}

fn leanRelease(env: *Env, version: []const u8, kernel: []const u8) !Release {
    return .{ .version = version, .lean_pin = try hexDigest(env.arena(), kernel) };
}

fn serveLean(env: *Env, kernel: ?[]const u8) !void {
    const a = env.arena();
    if (kernel) |bytes| {
        try env.mirror.route(.{ .path = "/lean/kernel", .body = bytes });
        platform.paths.setEnv(LEAN_PIN_ENV, try a.dupeZ(u8, try hexDigest(a, bytes)));
    }
    platform.paths.setEnv(LEAN_BASE_ENV, try a.dupeZ(u8, try env.base()));
}

fn installWithState(env: *Env, release: Release, state_dir: []const u8) !install.Outcome {
    const staged = try env.stage(release);
    const outcome = try install.run(env.arena(), testing.io, staged.dir, .{
        .prefix = env.prefix,
        .state_dir = state_dir,
        .upgrade = true,
        .allow_downgrade = true,
        .self_check = false,
    }, &env.log.writer);
    env.clearProbeLog();
    return outcome;
}

fn installedLean(env: *Env, kernel: []const u8) !void {
    const path = try libexecPath(env, LEAN_KERNEL);
    try std.Io.Dir.cwd().createDirPath(testing.io, std.fs.path.dirname(path).?);
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = path, .data = kernel });
}

fn ranLeanInstall(env: *Env) bool {
    return std.mem.indexOf(u8, env.probeLog(), "lean\tinstall") != null;
}

test "update: an install that never had the Lean component asks for none of it" {
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    try env.installDirect(.{ .version = "1.0.0" }, null);
    try env.publish(try leanRelease(&env, "1.1.0", "lean-1.1.0"), false);
    try env.setLatest("1.1.0");
    try serveLean(&env, "lean-1.1.0");

    const outcome = try env.run(.{});
    try testing.expectEqual(update.Action.upgrade, outcome.action);
    try testing.expect(!env.mirror.requested("/lean/kernel"));
    try testing.expect(!ranLeanInstall(&env));
    try testing.expect(!present(try libexecPath(&env, LEAN_KERNEL)));
    try testing.expect(std.mem.indexOf(u8, env.log.written(), "Lean") == null);
}

test "update: --skip-lean and lean_kernel.auto_download false keep the new version's Lean component off the install without a request" {
    for ([_]bool{ true, false }) |skip| {
        var env: Env = undefined;
        try env.init();
        defer env.deinit();
        try env.installDirect(try leanRelease(&env, "0.19.0", "lean-0.19.0"), null);
        try installedLean(&env, "lean-0.19.0");
        try env.publish(try leanRelease(&env, "0.20.0", "lean-0.20.0"), false);
        try env.setLatest("0.20.0");
        try serveLean(&env, "lean-0.20.0");
        platform.paths.setEnv(LEAN_ACTIVE_ENV, "true");
        if (!skip) platform.paths.setEnv(LEAN_AUTO_ENV, "false");

        const outcome = try env.run(.{ .skip_lean = skip });
        try testing.expectEqual(update.Action.upgrade, outcome.action);
        try testing.expect(!env.mirror.requested("/lean/kernel"));
        try testing.expect(!ranLeanInstall(&env));
        try testing.expectEqualStrings("lean-0.19.0", try readText(&env, try libexecPath(&env, LEAN_KERNEL)));
        if (skip) try expectLine(env.probeLog(), &.{ "install", "--prefix", env.prefix, "--upgrade", "--skip-lean" });
    }
}

test "update: the 0.18.2 layout with two kernels and no active project rules anywhere drops both and asks for no Lean component" {
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    try env.installDirect(.{ .version = "0.18.2", .extra_files = &legacy_kernels }, null);
    try env.publish(try leanRelease(&env, "0.19.0", "lean-0.19.0"), false);
    try env.setLatest("0.19.0");
    try serveLean(&env, "lean-0.19.0");

    const outcome = try env.run(.{});
    try testing.expectEqual(update.Action.upgrade, outcome.action);
    for (legacy_kernels) |legacy| try testing.expect(!present(try std.fs.path.join(env.arena(), &.{ env.prefix, legacy.rel })));
    try testing.expect(!env.mirror.requested("/lean/kernel"));
    try testing.expect(!ranLeanInstall(&env));
    try testing.expect(!present(try libexecPath(&env, LEAN_KERNEL)));
    try testing.expect(!present(try std.fs.path.join(env.arena(), &.{ env.prefix, "libexec" })));
}

test "update: the 0.18.2 layout with two kernels gets the on-demand Lean component when a project has active rules, and uninstall then leaves no Lean file and keeps project-rules" {
    if (is_windows) return error.SkipZigTest;
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    const state = try std.fs.path.join(env.arena(), &.{ env.root, "state" });
    _ = try installWithState(&env, .{ .version = "0.18.2", .extra_files = &legacy_kernels }, state);
    try env.publish(try leanRelease(&env, "0.19.0", "lean-0.19.0"), false);
    try env.setLatest("0.19.0");
    try serveLean(&env, "lean-0.19.0");
    platform.paths.setEnv(LEAN_ACTIVE_ENV, "true");

    const outcome = try env.run(.{});
    try testing.expectEqual(update.Action.upgrade, outcome.action);
    for (legacy_kernels) |legacy| try testing.expect(!present(try std.fs.path.join(env.arena(), &.{ env.prefix, legacy.rel })));
    try testing.expect(env.mirror.requested("/lean/kernel"));
    try testing.expectEqualStrings("lean-0.19.0", try readText(&env, try libexecPath(&env, LEAN_KERNEL)));

    const rules = try std.fs.path.join(env.arena(), &.{ try rules_layout.underRoot(env.arena(), state, "0123456789abcdef"), "active.json" });
    try std.Io.Dir.cwd().createDirPath(testing.io, std.fs.path.dirname(rules).?);
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = rules, .data = "{\"rules\":\"kept\"}" });
    const shared_current = try std.fs.path.join(env.arena(), &.{ state, "components", "lean-kernel", "current" });
    try std.Io.Dir.cwd().createDirPath(testing.io, std.fs.path.dirname(shared_current).?);
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = shared_current, .data = "gen-0123456789abcdef\n" });
    for ([_][]const u8{
        LEAN_KERNEL ++ ".provenance.json",
        LEAN_KERNEL ++ ".build-receipt.json",
        "install.lock",
        "staging" ++ std.fs.path.sep_str ++ "payload",
        "downloads" ++ std.fs.path.sep_str ++ "archive.partial",
        "retired-0123" ++ std.fs.path.sep_str ++ LEAN_KERNEL,
        ".tmp-lean-1",
        LEAN_KERNEL ++ ".4242.old",
        LEAN_KERNEL ++ ".4242.3.old",
    }) |rel| {
        const path = try libexecPath(&env, rel);
        try std.Io.Dir.cwd().createDirPath(testing.io, std.fs.path.dirname(path).?);
        try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = path, .data = "x" });
    }

    env.log.clearRetainingCapacity();
    const removed = try uninstall.run(env.arena(), testing.io, .{
        .prefix = env.prefix,
        .executable = try std.fs.path.join(env.arena(), &.{ env.prefix, "bin", EXE }),
    }, &env.log.writer);
    try testing.expect(removed.removal == .removed);
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(testing.io, env.prefix, .{}));
    try testing.expectEqualStrings("{\"rules\":\"kept\"}", try readText(&env, rules));
    try std.Io.Dir.cwd().access(testing.io, shared_current, .{});
    try testing.expect(std.mem.indexOf(u8, env.log.written(), "run metacodes lean remove") != null);
}

test "update: a failed Lean component download for a machine with active project rules warns how to repair it and the update still succeeds" {
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    try env.installDirect(.{ .version = "0.18.2", .extra_files = &legacy_kernels }, null);
    try env.publish(try leanRelease(&env, "0.19.0", "lean-0.19.0"), false);
    try env.setLatest("0.19.0");
    try serveLean(&env, null);
    platform.paths.setEnv(LEAN_ACTIVE_ENV, "true");
    platform.paths.setEnv(LEAN_PIN_ENV, try env.arena().dupeZ(u8, try hexDigest(env.arena(), "lean-0.19.0")));

    const outcome = try env.run(.{});
    try testing.expectEqual(update.Action.upgrade, outcome.action);
    try testing.expect(env.mirror.requested("/lean/kernel"));
    try testing.expect(!present(try libexecPath(&env, LEAN_KERNEL)));
    try testing.expectEqualStrings("0.19.0", (try install.measure(env.arena(), testing.io, env.prefix)).installedVersion());
    const log = env.log.written();
    try testing.expect(std.mem.indexOf(u8, log, "warning: the Lean component for metacodes 0.19.0 could not be installed") != null);
    try testing.expect(std.mem.indexOf(u8, log, "metacodes lean install --from <archive>") != null);
}

test "update: a repair of the same version keeps a Lean component that matches its pin and asks for nothing" {
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    const release = try leanRelease(&env, "0.19.0", "lean-0.19.0");
    try env.installDirect(release, null);
    try installedLean(&env, "lean-0.19.0");
    try env.publish(release, false);
    try env.setLatest("0.19.0");
    try serveLean(&env, "lean-0.19.0");
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = try std.fs.path.join(env.arena(), &.{ env.prefix, "share", "doc", "README.md" }), .data = "damaged" });

    const outcome = try env.run(.{});
    try testing.expectEqual(update.Action.repair, outcome.action);
    try testing.expect(!env.mirror.requested("/lean/kernel"));
    try testing.expect(!ranLeanInstall(&env));
    try testing.expectEqualStrings("lean-0.19.0", try readText(&env, try libexecPath(&env, LEAN_KERNEL)));
}

test "update: an installed Lean component that does not match the new release's pin is replaced" {
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    try env.installDirect(try leanRelease(&env, "0.19.0", "lean-0.19.0"), null);
    try installedLean(&env, "lean-0.19.0");
    try env.publish(try leanRelease(&env, "0.20.0", "lean-0.20.0"), false);
    try env.setLatest("0.20.0");
    try serveLean(&env, "lean-0.20.0");

    const outcome = try env.run(.{});
    try testing.expectEqual(update.Action.upgrade, outcome.action);
    try testing.expect(env.mirror.requested("/lean/kernel"));
    try testing.expectEqualStrings("lean-0.20.0", try readText(&env, try libexecPath(&env, LEAN_KERNEL)));
}

test "update: Lean kernels an earlier run moved aside as .old are removed, and other files there are kept" {
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    try env.installDirect(.{ .version = "1.0.0" }, null);
    try env.publish(.{ .version = "1.1.0" }, false);
    try env.setLatest("1.1.0");
    const leftovers = [_][]const u8{ "metacodes-lean-kernel.exe.4242.old", "metacodes-formal-kernel.exe.4242.7.old" };
    const kept = [_][]const u8{ "notes.old", "metacodes-lean-kernel.exe.old" };
    for (leftovers ++ kept) |name| {
        const path = try libexecPath(&env, name);
        try std.Io.Dir.cwd().createDirPath(testing.io, std.fs.path.dirname(path).?);
        try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = path, .data = "x" });
    }

    _ = try env.run(.{});
    for (leftovers) |name| try testing.expect(!present(try libexecPath(&env, name)));
    for (kept) |name| try testing.expect(present(try libexecPath(&env, name)));
}

test "uninstall: removes the Lean kernel and, with the state root inside the prefix, keeps every projects/<hash>/project-rules byte for byte and removes the rest" {
    if (is_windows) return error.SkipZigTest;
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    const a = env.arena();
    const state = try std.fs.path.join(a, &.{ env.prefix, "state" });
    _ = try installWithState(&env, .{ .version = "1.0.0" }, state);
    const ruled = "0123456789abcdef";
    const active = try std.fs.path.join(a, &.{ try rules_layout.underRoot(a, state, ruled), "active.json" });
    const evidence = try std.fs.path.join(a, &.{ try rules_layout.underRoot(a, state, ruled), "evidence", "receipt.json" });
    const session = try std.fs.path.join(a, &.{ try rules_layout.projectsOf(a, state), ruled, "0123456789abcdef01234567", "transcript.jsonl" });
    const unruled = try std.fs.path.join(a, &.{ try rules_layout.projectsOf(a, state), "fedcba9876543210", "transcript.jsonl" });
    const config = try std.fs.path.join(a, &.{ state, "config.json" });
    try installedLean(&env, "lean-kernel");
    for ([_][2][]const u8{ .{ active, "{\"active\":1}" }, .{ evidence, "receipt bytes" }, .{ session, "session" }, .{ unruled, "other" }, .{ config, "{}" } }) |item| {
        try std.Io.Dir.cwd().createDirPath(testing.io, std.fs.path.dirname(item[0]).?);
        try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = item[0], .data = item[1] });
    }

    env.log.clearRetainingCapacity();
    _ = try uninstall.run(a, testing.io, .{
        .prefix = env.prefix,
        .executable = try std.fs.path.join(a, &.{ env.prefix, "bin", EXE }),
    }, &env.log.writer);
    try testing.expectEqualStrings("{\"active\":1}", try readText(&env, active));
    try testing.expectEqualStrings("receipt bytes", try readText(&env, evidence));
    for ([_][]const u8{ session, unruled, config, try libexecPath(&env, LEAN_KERNEL), try std.fs.path.join(a, &.{ env.prefix, "bin", EXE }), try std.fs.path.join(a, &.{ env.prefix, "manifest.json" }) }) |gone| {
        try testing.expect(!present(gone));
    }
    try testing.expect(std.mem.indexOf(u8, env.log.written(), "your project rules and their evidence") != null);
    try testing.expect(std.mem.indexOf(u8, env.log.written(), "kept the install's state root for its project rules") != null);
    try testing.expect(std.mem.indexOf(u8, env.log.written(), "removed the install's state root with it") == null);
}

test "update: --check on a downgrade previews Lean removal without touching disk, and --allow-downgrade removes leftover Lean files while keeping non-Lean files" {
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    const a = env.arena();
    try env.installDirect(try leanRelease(&env, "0.19.0", "lean-0.19.0"), null);
    try installedLean(&env, "lean-0.19.0");
    for ([_][]const u8{
        LEAN_KERNEL ++ ".provenance.json",
        LEAN_KERNEL ++ ".build-receipt.json",
        "install.lock",
        "staging" ++ std.fs.path.sep_str ++ "payload",
        "downloads" ++ std.fs.path.sep_str ++ "archive.partial",
        "retired-0123" ++ std.fs.path.sep_str ++ LEAN_KERNEL,
        ".tmp-lean-1",
    }) |rel| {
        const path = try libexecPath(&env, rel);
        try std.Io.Dir.cwd().createDirPath(testing.io, std.fs.path.dirname(path).?);
        try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = path, .data = "x" });
    }
    const keep_note = try libexecPath(&env, "custom-note.txt");
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = keep_note, .data = "keep" });

    try env.publish(.{ .version = "0.18.2", .extra_files = &legacy_kernels }, false);

    env.log.clearRetainingCapacity();
    const checked = try env.run(.{ .version = "0.18.2", .allow_downgrade = true, .check = true });
    try testing.expectEqual(update.Action.downgrade, checked.action);
    try testing.expect(checked.checked_only);
    try testing.expect(checked.notes.len >= 1);
    try testing.expect(std.mem.indexOf(u8, checked.notes[checked.notes.len - 1], "removes Lean component files") != null);
    try testing.expect(std.mem.indexOf(u8, env.log.written(), "removes Lean component files") != null);
    try testing.expect(present(try libexecPath(&env, LEAN_KERNEL)));

    env.log.clearRetainingCapacity();
    const down = try env.run(.{ .version = "0.18.2", .allow_downgrade = true });
    try testing.expectEqual(update.Action.downgrade, down.action);
    try testing.expectEqualStrings("0.18.2", (try install.measure(a, testing.io, env.prefix)).installedVersion());
    for ([_][]const u8{
        LEAN_KERNEL,
        LEAN_KERNEL ++ ".provenance.json",
        LEAN_KERNEL ++ ".build-receipt.json",
        "install.lock",
        "staging",
        "downloads",
        "retired-0123",
        ".tmp-lean-1",
    }) |rel| {
        try testing.expect(!present(try libexecPath(&env, rel)));
    }
    for (legacy_kernels) |legacy| {
        try testing.expect(present(try std.fs.path.join(a, &.{ env.prefix, legacy.rel })));
    }
    try testing.expectEqualStrings("keep", try readText(&env, keep_note));
}

test "update: --allow-downgrade removes empty libexec dirs for older releases without libexec files and keeps Lean when the target pins the same digest" {
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    const a = env.arena();

    try env.installDirect(try leanRelease(&env, "0.20.0", "lean-shared"), null);
    try installedLean(&env, "lean-shared");
    try env.publish(try leanRelease(&env, "0.19.0", "lean-shared"), false);
    const same_pin = try env.run(.{ .version = "0.19.0", .allow_downgrade = true });
    try testing.expectEqual(update.Action.downgrade, same_pin.action);
    try testing.expectEqualStrings("lean-shared", try readText(&env, try libexecPath(&env, LEAN_KERNEL)));

    try env.publish(.{ .version = "0.18.0" }, false);
    const to_no_libexec = try env.run(.{ .version = "0.18.0", .allow_downgrade = true });
    try testing.expectEqual(update.Action.downgrade, to_no_libexec.action);
    try testing.expect(!present(try libexecPath(&env, LEAN_KERNEL)));
    try testing.expect(!present(try std.fs.path.join(a, &.{ env.prefix, "libexec" })));
}

test "update: a failed downgrade leaves the existing Lean installation intact" {
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    try env.installDirect(try leanRelease(&env, "0.19.0", "lean-0.19.0"), null);
    try installedLean(&env, "lean-0.19.0");
    const prov = try libexecPath(&env, LEAN_KERNEL ++ ".provenance.json");
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = prov, .data = "{\"ok\":true}" });
    try env.publish(.{ .version = "0.18.2", .extra_files = &legacy_kernels }, false);

    platform.paths.setEnv(EXIT_ENV, "1");
    try testing.expectError(error.InstallFailed, env.run(.{ .version = "0.18.2", .allow_downgrade = true }));
    platform.paths.unsetEnv(EXIT_ENV);

    try testing.expectEqualStrings("lean-0.19.0", try readText(&env, try libexecPath(&env, LEAN_KERNEL)));
    try testing.expectEqualStrings("{\"ok\":true}", try readText(&env, prov));
    try testing.expectEqualStrings("0.19.0", (try install.measure(env.arena(), testing.io, env.prefix)).installedVersion());
}

test "update: cross-version downgrade replaces Lean with the target version's matching kernel and cleans mismatched leftovers" {
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    const a = env.arena();

    try env.installDirect(try leanRelease(&env, "0.20.0", "lean-0.20.0"), null);
    try installedLean(&env, "lean-0.20.0");
    const retired = try libexecPath(&env, "retired-old" ++ std.fs.path.sep_str ++ LEAN_KERNEL);
    try std.Io.Dir.cwd().createDirPath(testing.io, std.fs.path.dirname(retired).?);
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = retired, .data = "old" });
    const tmp_leftover = try libexecPath(&env, ".tmp-lean-old");
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = tmp_leftover, .data = "tmp" });

    try env.publish(try leanRelease(&env, "0.19.0", "lean-0.19.0"), false);
    try serveLean(&env, "lean-0.19.0");

    const replaced = try env.run(.{ .version = "0.19.0", .allow_downgrade = true });
    try testing.expectEqual(update.Action.downgrade, replaced.action);
    try testing.expect(env.mirror.requested("/lean/kernel"));
    try testing.expectEqualStrings("lean-0.19.0", try readText(&env, try libexecPath(&env, LEAN_KERNEL)));
    try testing.expect(!present(try libexecPath(&env, "retired-old")));
    try testing.expect(!present(tmp_leftover));

    try env.publish(try leanRelease(&env, "0.18.5", "lean-0.18.5"), false);
    const skipped = try env.run(.{ .version = "0.18.5", .allow_downgrade = true, .skip_lean = true });
    try testing.expectEqual(update.Action.downgrade, skipped.action);
    try testing.expect(!present(try libexecPath(&env, LEAN_KERNEL)));
    try testing.expect(!present(try std.fs.path.join(a, &.{ env.prefix, "libexec" })));
}

test "update: upgrade adds metacode alias with warnings and downgrade to an older unit removes it and restores legacy" {
    if (is_windows) return error.SkipZigTest;
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    const a = env.arena();
    const cwd = std.Io.Dir.cwd();

    const home = try std.fs.path.join(a, &.{ env.root, "home" });
    const default_prefix = try std.fs.path.join(a, &.{ home, ".local", "opt", "metacodes" });
    const link_dir = try std.fs.path.join(a, &.{ home, ".local", "bin" });
    const data_dir = try std.fs.path.join(a, &.{ home, ".metacode" });
    env.prefix = default_prefix;
    try cwd.createDirPath(testing.io, link_dir);
    try cwd.createDirPath(testing.io, data_dir);

    const staged_old = try env.stage(.{ .version = "0.19.2" });
    var init_log: std.Io.Writer.Allocating = .init(a);
    _ = try install.run(a, testing.io, staged_old.dir, .{
        .prefix = default_prefix,
        .link_dir = link_dir,
        .no_alias = true,
        .home = home,
        .self_check = false,
    }, &init_log.writer);

    const old_path = try std.fs.path.join(a, &.{ link_dir, "metacode" });
    const legacy_path = try std.fs.path.join(a, &.{ link_dir, "metacode-legacy" });
    const old_bytes = "ELF...\"format\":\"metacode-distribution-identity-v1\",\"product_version\":\"0.2.33\"...";
    try cwd.writeFile(testing.io, .{ .sub_path = old_path, .data = old_bytes });
    try cwd.writeFile(testing.io, .{
        .sub_path = try std.fs.path.join(a, &.{ data_dir, "install.json" }),
        .data = try std.json.Stringify.valueAlloc(a, .{
            .source = "website-install-script",
            .install_dir = link_dir,
            .installed_version = "0.2.33",
        }, .{}),
    });

    platform.paths.setEnv(PROBE_HOME_ENV, try a.dupeZ(u8, home));
    platform.paths.setEnv("METACODES_UPDATE_PROBE_METACODE_DATA_DIR", try a.dupeZ(u8, data_dir));
    platform.paths.setEnv("METACODES_UPDATE_PROBE_PATH", try a.dupeZ(u8, link_dir));
    defer platform.paths.unsetEnv("METACODES_UPDATE_PROBE_METACODE_DATA_DIR");
    defer platform.paths.unsetEnv("METACODES_UPDATE_PROBE_PATH");

    try env.publish(.{ .version = "0.19.3" }, false);
    try env.setLatest("0.19.3");
    var up_env = std.process.Environ.Map.init(testing.allocator);
    defer up_env.deinit();
    try up_env.put("HOME", home);
    try up_env.put("METACODE_DATA_DIR", data_dir);
    try up_env.put("METACODES_LAUNCHER", try std.fs.path.join(a, &.{ link_dir, "metacodes" }));

    const upgraded = try update.run(a, testing.io, .{
        .prefix = default_prefix,
        .release_base = try env.mirror.base(a),
        .environ = &up_env,
        .hooks = .{ .self_pid = 1 },
    }, &env.log.writer);
    try testing.expectEqual(update.Action.upgrade, upgraded.action);
    try testing.expectEqualStrings(old_bytes, try readText(&env, legacy_path));
    const alias_body = try readText(&env, old_path);
    try testing.expectEqualStrings(try std.fs.path.join(a, &.{ default_prefix, "bin", "metacodes" }), (try install.launcherTarget(a, alias_body)).?);
    try testing.expect(std.mem.indexOf(u8, env.log.written(), "warning: `metacode` now starts MetaCodes") != null);
    try testing.expect(std.mem.indexOf(u8, env.log.written(), "warning: MetaCodes is not signed in yet") != null);

    try env.publish(.{ .version = "0.19.2" }, false);
    platform.paths.setEnv(HELP_ENV, "usage: metacodes install --prefix <dir> [--upgrade] [--allow-downgrade]\n");
    env.log.clearRetainingCapacity();
    const downgraded = try update.run(a, testing.io, .{
        .prefix = default_prefix,
        .version = "0.19.2",
        .allow_downgrade = true,
        .release_base = try env.mirror.base(a),
        .environ = &up_env,
        .hooks = .{ .self_pid = 1 },
    }, &env.log.writer);
    try testing.expectEqual(update.Action.downgrade, downgraded.action);
    try testing.expectEqualStrings(old_bytes, try readText(&env, old_path));
    try testing.expect(!present(legacy_path));
}

test "update: expired or untrusted TLS certificate on the release server fails with TlsCertificateFailed and offers no verification bypass" {
    if (is_windows) return error.SkipZigTest;
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    const a = env.arena();
    const staged_exe = try stageRealUnit(&env);
    const home = try std.fs.path.join(a, &.{ env.root, "tls-home" });
    const prefix = try std.fs.path.join(a, &.{ env.root, "tls-opt", "mc" });
    try std.Io.Dir.cwd().createDirPath(testing.io, home);
    _ = try runReal(&env, home, &.{ staged_exe, "install", "--prefix", prefix });
    const installed_exe = try std.fs.path.join(a, &.{ prefix, "bin", "metacodes" });

    const tls_dir = try std.fs.path.join(a, &.{ env.root, "tls-cert" });
    try std.Io.Dir.cwd().createDirPath(testing.io, tls_dir);
    const script =
        "import ssl, socket, subprocess, sys\n" ++
        "d = sys.argv[1]\n" ++
        "with open(f'{d}/ca.cnf', 'w') as f:\n" ++
        "    f.write('[ca]\\ndefault_ca=CA_default\\n[CA_default]\\ndir=' + d + '\\ndatabase=' + d + '/index.txt\\nnew_certs_dir=' + d + '\\nserial=' + d + '/serial\\ndefault_md=sha256\\npolicy=p\\nx509_extensions=v3\\n[p]\\ncommonName=supplied\\n[v3]\\nsubjectAltName=IP:127.0.0.1\\n')\n" ++
        "open(f'{d}/index.txt', 'w').close()\n" ++
        "open(f'{d}/serial', 'w').write('01\\n')\n" ++
        "subprocess.run(['/usr/bin/openssl', 'req', '-x509', '-newkey', 'rsa:2048', '-nodes', '-keyout', f'{d}/ca.key', '-out', f'{d}/ca.pem', '-days', '365', '-subj', '/CN=TestCA'], check=True, stderr=subprocess.DEVNULL)\n" ++
        "subprocess.run(['/usr/bin/openssl', 'req', '-newkey', 'rsa:2048', '-nodes', '-keyout', f'{d}/srv.key', '-out', f'{d}/srv.csr', '-subj', '/CN=127.0.0.1'], check=True, stderr=subprocess.DEVNULL)\n" ++
        "subprocess.run(['/usr/bin/openssl', 'ca', '-batch', '-config', f'{d}/ca.cnf', '-cert', f'{d}/ca.pem', '-keyfile', f'{d}/ca.key', '-in', f'{d}/srv.csr', '-out', f'{d}/srv.pem', '-startdate', '200101000000Z', '-enddate', '200102000000Z'], check=True, stderr=subprocess.DEVNULL)\n" ++
        "ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)\n" ++
        "ctx.load_cert_chain(f'{d}/srv.pem', f'{d}/srv.key')\n" ++
        "ls = socket.socket()\n" ++
        "ls.bind(('127.0.0.1', 0))\n" ++
        "ls.listen(16)\n" ++
        "sys.stdout.write(str(ls.getsockname()[1]) + '\\n')\n" ++
        "sys.stdout.flush()\n" ++
        "while True:\n" ++
        "    try:\n" ++
        "        c, _ = ls.accept()\n" ++
        "    except OSError:\n" ++
        "        break\n" ++
        "    try:\n" ++
        "        s = ctx.wrap_socket(c, server_side=True)\n" ++
        "        s.recv(1024)\n" ++
        "        s.close()\n" ++
        "    except Exception:\n" ++
        "        c.close()\n";
    var srv = try std.process.spawn(testing.io, .{
        .argv = &.{ "/usr/bin/python3", "-c", script, tls_dir },
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .ignore,
    });
    defer srv.kill(testing.io);
    var port_buf: [64]u8 = undefined;
    var port_reader = srv.stdout.?.reader(testing.io, &port_buf);
    const port_line = (try port_reader.interface.takeDelimiter('\n')) orelse return error.TestUnexpectedResult;
    const port = try std.fmt.parseInt(u16, std.mem.trim(u8, port_line, " \r\n"), 10);
    const release_base = try std.fmt.allocPrint(a, "https://127.0.0.1:{d}/r", .{port});
    const ca_pem = try std.fs.path.join(a, &.{ tls_dir, "ca.pem" });

    for ([_]bool{ true, false }) |trust_test_ca| {
        var map: std.process.Environ.Map = .init(a);
        try map.put("PATH", "/usr/bin:/bin");
        try map.put("HOME", home);
        try map.put("TTY_SKIP_MODEL", "1");
        if (trust_test_ca) try map.put("CURL_CA_BUNDLE", ca_pem);

        const plain = try std.process.run(a, testing.io, .{
            .argv = &.{ installed_exe, "update", "--release-base", release_base },
            .environ_map = &map,
            .timeout = .{ .duration = .{ .raw = .fromSeconds(60), .clock = .awake } },
        });
        errdefer std.debug.print("update plain stdout:\n{s}\nstderr:\n{s}\n", .{ plain.stdout, plain.stderr });
        try testing.expectEqual(std.process.Child.Term{ .exited = 1 }, plain.term);
        try testing.expect(std.mem.indexOf(u8, plain.stderr, "error: update failed (TlsCertificateFailed):") != null);
        try testing.expect(std.mem.indexOf(u8, plain.stderr, "TLS certificate verification") != null);
        try testing.expect(std.mem.indexOf(u8, plain.stderr, "system clock") != null);
        try testing.expect(std.mem.indexOf(u8, plain.stderr, "curl: (60)") != null);
        for ([_][]const u8{ "NoLatestTag", "NoCliAsset", "--insecure", "-k ", "skip", "disable", "bypass" }) |forbidden| {
            try testing.expect(std.mem.indexOf(u8, plain.stderr, forbidden) == null);
            try testing.expect(std.mem.indexOf(u8, plain.stdout, forbidden) == null);
        }

        const as_json = try std.process.run(a, testing.io, .{
            .argv = &.{ installed_exe, "update", "--json", "--release-base", release_base },
            .environ_map = &map,
            .timeout = .{ .duration = .{ .raw = .fromSeconds(60), .clock = .awake } },
        });
        errdefer std.debug.print("update json stdout:\n{s}\nstderr:\n{s}\n", .{ as_json.stdout, as_json.stderr });
        try testing.expectEqual(std.process.Child.Term{ .exited = 1 }, as_json.term);
        try testing.expectEqualStrings("{\"action\":\"refused\",\"error\":\"TlsCertificateFailed\"}\n", as_json.stdout);
    }
}

test "update: first curl attempt fails and retry succeeds with exit 0 while stderr retains curl failure notice" {
    if (is_windows) return error.SkipZigTest;
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    const a = env.arena();

    try env.installDirect(.{ .version = "1.0.0" }, try env.mirrorSource());
    try env.publish(.{ .version = "1.1.0" }, false);
    try env.setLatest("1.1.0");

    const curl_wrapper = try std.fs.path.join(a, &.{ env.root, "retry-curl" });
    const wrapper_body =
        "#!/bin/sh\n" ++
        "printf 'curl: (7) Failed to connect to 127.0.0.1 port 9: Connection refused\\n' >&2\n" ++
        "exec /usr/bin/curl \"$@\"\n";
    try std.Io.Dir.cwd().writeFile(testing.io, .{
        .sub_path = curl_wrapper,
        .data = wrapper_body,
        .flags = .{ .permissions = .executable_file },
    });

    const outcome = try env.run(.{ .curl = curl_wrapper });
    try testing.expectEqual(update.Action.upgrade, outcome.action);
    try testing.expectEqualStrings("1.1.0", (try install.measure(a, testing.io, env.prefix)).record.version);

    try env.publish(.{ .version = "1.2.0" }, false);
    try env.setLatest("1.2.0");
    env.mirror.clearRequests();
    env.mirror.fail_first_per_path = true;
    const retried_real = try env.run(.{});
    try testing.expectEqual(update.Action.upgrade, retried_real.action);
    try testing.expectEqualStrings("1.2.0", (try install.measure(a, testing.io, env.prefix)).record.version);
}
