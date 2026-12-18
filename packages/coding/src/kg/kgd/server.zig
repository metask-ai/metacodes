//! `metacodes kgd`: the Metacodes-owned TinyKG service.
//!
//! It owns one `tinykgd` child (which owns the Store) and serves the
//! authenticated HTTP contract `packages/coding/src/kg/transport.zig` speaks, so a Metacodes
//! session needs nothing but `~/.metacodes/kg/daemon.json` to reach its
//! knowledge graph. The upstream TinyKG Web service serves the same contract
//! for shared deployments; this is the single-user local equivalent, in the
//! product binary, with no Node runtime.
//!
//! Deliberately serial: `tinykgd` answers one request at a time, so accepting
//! and handling one connection at a time removes every cross-request data race
//! at the cost of queueing behind a slow peer, which socket timeouts bound.

const std = @import("std");
const http = @import("metacodes-base").util.http;
const net = @import("platform").net;
const pfs = @import("platform").fs;
const log = @import("metacodes-base").util.log;
const time = @import("metacodes-base").util.time;
const identity_mod = @import("identity.zig");
const bridge_mod = @import("bridge.zig");

/// The HTTP envelope version Metacodes clients speak. Unrelated to the stdio
/// protocol version in `bridge.zig`.
pub const PROTOCOL_VERSION: u32 = 2;
pub const CONTROL_PLANE_VERSION: u32 = 1;
pub const SCHEMA_MODE = "server-canonical";

pub const MAX_HEAD_BYTES: usize = 16 * 1024;
/// Markdown import carries a whole document; everything else is far smaller.
pub const MAX_BODY_BYTES: usize = 16 * 1024 * 1024;
pub const SOCKET_TIMEOUT_MS: u32 = 30_000;
/// Wall-clock budget for reading a request and writing its response. The socket
/// timeout only bounds one read or write, so a peer that dribbles a byte before
/// each timeout could hold this single-threaded server forever. Time spent in
/// the child is bounded separately, by the request's own `timeoutMs`.
pub const SOCKET_IO_DEADLINE_MS: i64 = 30_000;
/// How long one blocking socket read or write may wait before the deadline is
/// re-checked. Keeps a failed `SO_RCVTIMEO` from turning into an infinite wait.
pub const SOCKET_POLL_SLICE_MS: u32 = 250;
/// How long the accept loop waits for a connection before re-reading the stop
/// flag. It bounds shutdown latency, nothing else.
pub const ACCEPT_POLL_SLICE_MS: u32 = 200;
pub const WATCH_INTERVAL_MS: u32 = 60_000;
const MAX_REQUEST_ID_BYTES: usize = 128;

pub const Error = error{
    IdentityUnavailable,
    DaemonUnavailable,
    StoreContractUnreadable,
    ListenFailed,
    OutOfMemory,
};

pub const Options = struct {
    store_path: []const u8,
    cli_path: []const u8,
    daemon_path: []const u8,
    /// Compared against every request's `x-api-key`. Never logged.
    api_key: []const u8,
    port: u16,
    /// Where markdown is staged for the engine to read back by pathname.
    ///
    /// Required, and deliberately not derived from `--store` or `--config`:
    /// both can point anywhere, and a staging path whose ancestors someone
    /// else can rename is a path the engine can be redirected through. The
    /// service passes a directory under the user's own home, and every
    /// component of it is validated to the filesystem root before use.
    staging_dir: []const u8,
    watch: Watch = .{},
};

pub const Watch = struct {
    required_paths: []const []const u8 = &.{},
    executables: []const []const u8 = &.{},
    interval_ms: u32 = WATCH_INTERVAL_MS,
};

pub const WorldChange = enum {
    path_gone,
    executable_changed,
};

const FileMark = struct {
    identity: pfs.FileIdentity,
    size: u64,
    modified_wall_ns: i128,

    fn take(path: []const u8) error{ Missing, Unreadable }!FileMark {
        var buffer: [std.fs.max_path_bytes:0]u8 = undefined;
        if (path.len >= buffer.len) return error.Unreadable;
        @memcpy(buffer[0..path.len], path);
        buffer[path.len] = 0;
        const fd = pfs.openReadShared(&buffer);
        if (fd < 0) return switch (pfs.presence(&buffer)) {
            .absent => error.Missing,
            .present, .unknown => error.Unreadable,
        };
        defer pfs.close(fd);
        const info = pfs.fileInfo(fd) catch return error.Unreadable;
        const identity = (pfs.regularFileIdentity(fd) catch return error.Unreadable) orelse return error.Missing;
        return .{ .identity = identity, .size = info.size, .modified_wall_ns = info.modified_wall_ns };
    }

    fn sameFile(self: FileMark, other: FileMark) bool {
        return self.identity.volume == other.identity.volume and
            std.mem.eql(u8, &self.identity.id, &other.identity.id) and
            self.size == other.size and
            self.modified_wall_ns == other.modified_wall_ns;
    }
};

const WatchedExecutable = struct {
    path: []const u8,
    mark: union(enum) { pending, taken: FileMark },
};

fn pathPresence(path: []const u8) pfs.Presence {
    var buffer: [std.fs.max_path_bytes:0]u8 = undefined;
    if (path.len >= buffer.len) return .unknown;
    @memcpy(buffer[0..path.len], path);
    buffer[path.len] = 0;
    return pfs.presence(&buffer);
}

pub const Supervisor = struct {
    allocator: std.mem.Allocator,
    options: Options,
    identity: identity_mod.Identity,
    /// `identity.capabilities` as the const-of-const slice JSON emission needs.
    capabilities: [][]const u8,
    bridge: bridge_mod.Bridge,
    schema_digest: [64]u8,
    listener: net.Listener,
    request_seq: u64 = 0,
    /// Set when the daemon stopped answering. The service then stops, because
    /// every later request would queue behind a child that will not reply.
    daemon_wedged: bool = false,
    /// Absolute deadline for writing the current response. Set per connection;
    /// a client that reads one byte at a time cannot outlast it.
    response_deadline_ms: i64 = 0,
    /// Set by `stop`; the accept loop's only exit condition.
    stopping: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// The store's full-text index lags its contents. Every committed write
    /// leaves it so, and the engine refuses the agent-retrieval (JSON) form of
    /// `search` on a stale index (`Unsupported`), so this service rebuilds it
    /// before serving a retrieval rather than letting every search after a
    /// write fail. Read from `store-info` at start; only `handle*` touches it,
    /// and the accept loop is single-threaded.
    text_stale: bool = false,
    world_change: ?WorldChange = null,
    executables: []WatchedExecutable = &.{},

    pub fn port(self: *const Supervisor) u16 {
        return self.listener.port;
    }

    /// Establish identity, start the daemon, learn the store contract, bind.
    /// Every step fails closed: a supervisor that cannot say what it is must
    /// not answer a client that pins what it expects.
    pub fn start(allocator: std.mem.Allocator, options: Options) Error!*Supervisor {
        var identity = identity_mod.discover(allocator, options.cli_path, options.daemon_path) catch |err| {
            log.err("kgd", "cannot establish TinyKG identity: {s}", .{@errorName(err)});
            return Error.IdentityUnavailable;
        };
        errdefer identity.deinit();

        const capabilities = allocator.alloc([]const u8, identity.capabilities.len) catch return Error.OutOfMemory;
        errdefer allocator.free(capabilities);
        for (identity.capabilities, 0..) |capability, index| capabilities[index] = capability;

        var bridge = bridge_mod.Bridge.start(allocator, options.daemon_path, options.store_path) catch |err| {
            log.err("kgd", "cannot start tinykgd: {s}", .{@errorName(err)});
            return Error.DaemonUnavailable;
        };

        const self = allocator.create(Supervisor) catch {
            bridge.stop();
            return Error.OutOfMemory;
        };
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .options = options,
            .identity = identity,
            .capabilities = capabilities,
            .bridge = bridge,
            .schema_digest = undefined,
            .listener = undefined,
        };
        // The bridge now lives in `self`: its read buffer grows there, so a
        // failure from here on must stop that copy, not the one moved from.
        errdefer self.bridge.stop();
        self.schema_digest = try self.readStoreContract();
        // A store that was never indexed (an upgraded or imported one) gets its
        // index before the first client can ask for it.
        if (self.text_stale) self.refreshTextIndex();
        try self.watchExecutables();
        errdefer allocator.free(self.executables);

        self.listener = net.listenLoopback(options.port, 16) catch return Error.ListenFailed;
        log.info("kgd", "serving http://127.0.0.1:{d} store={s} build={s}", .{
            self.listener.port,
            options.store_path,
            self.identity.buildId(),
        });
        return self;
    }

    pub fn deinit(self: *Supervisor) void {
        net.closeSocket(self.listener.sock);
        self.bridge.stop();
        self.allocator.free(self.executables);
        self.allocator.free(self.capabilities);
        self.identity.deinit();
        self.allocator.destroy(self);
    }

    /// Asks the accept loop to finish. It only sets a flag: closing the
    /// listening socket from another thread does not reliably wake a blocked
    /// `accept`, and the fd could be reused by a socket this process opens in
    /// the same instant. The loop polls, so it notices within one slice.
    pub fn stop(self: *Supervisor) void {
        self.stopping.store(true, .release);
    }

    pub fn daemonWedged(self: *const Supervisor) bool {
        return self.daemon_wedged;
    }

    pub fn worldChanged(self: *const Supervisor) ?WorldChange {
        return self.world_change;
    }

    pub fn serveForever(self: *Supervisor) void {
        const interval_ms: i64 = self.options.watch.interval_ms;
        var next_watch_ms = time.nowMs() +| interval_ms;
        while (!self.stopping.load(.acquire)) {
            if (time.nowMs() >= next_watch_ms) {
                if (self.observeWorld()) |change| {
                    self.world_change = change;
                    return;
                }
                next_watch_ms = time.nowMs() +| interval_ms;
            }
            // Bounded wait so `stop` is observed without a second wakeup
            // mechanism, and so a signal that interrupts the poll just
            // re-checks the flag.
            if (!net.pollReadable(self.listener.sock, ACCEPT_POLL_SLICE_MS)) continue;
            const conn = net.acceptConn(self.listener.sock) orelse {
                if (self.stopping.load(.acquire)) return;
                // EINTR, ECONNABORTED and EMFILE are transient: a server that
                // exits on the first of them is a server that silently dies.
                time.sleepMs(10);
                continue;
            };
            defer net.closeSocket(conn);
            net.setRecvTimeoutMs(conn, SOCKET_TIMEOUT_MS);
            net.setSendTimeoutMs(conn, SOCKET_TIMEOUT_MS);
            self.handle(conn);
        }
    }

    fn watchExecutables(self: *Supervisor) Error!void {
        const paths = self.options.watch.executables;
        const watched = self.allocator.alloc(WatchedExecutable, paths.len) catch return Error.OutOfMemory;
        for (paths, watched) |path, *slot| {
            slot.* = .{ .path = path, .mark = .pending };
            if (FileMark.take(path)) |mark| {
                slot.mark = .{ .taken = mark };
            } else |_| {
                log.warn("kgd", "cannot read {s} yet; it is marked at a later check", .{path});
            }
        }
        self.executables = watched;
    }

    fn observeWorld(self: *Supervisor) ?WorldChange {
        for (self.options.watch.required_paths) |path| {
            switch (pathPresence(path)) {
                .present, .unknown => {},
                .absent => {
                    log.info("kgd", "{s} is gone; the service stops", .{path});
                    return .path_gone;
                },
            }
        }
        for (self.executables) |*watched| {
            const now = FileMark.take(watched.path) catch |err| switch (err) {
                error.Unreadable => continue,
                error.Missing => {
                    log.info("kgd", "{s} was removed; the service stops", .{watched.path});
                    return .executable_changed;
                },
            };
            switch (watched.mark) {
                .pending => watched.mark = .{ .taken = now },
                .taken => |mark| if (!mark.sameFile(now)) {
                    log.info("kgd", "{s} was replaced; the service stops", .{watched.path});
                    return .executable_changed;
                },
            }
        }
        return null;
    }

    fn readStoreContract(self: *Supervisor) Error![64]u8 {
        var request_id_buffer: [64]u8 = undefined;
        var response = self.bridge.run(.{
            .request_id = self.nextRequestId(&request_id_buffer),
            .command = "store-info",
        }) catch |err| {
            log.err("kgd", "tinykgd store-info failed: {s}", .{@errorName(err)});
            return Error.StoreContractUnreadable;
        };
        defer response.deinit();
        if (!response.boolean("ok")) {
            log.err("kgd", "tinykgd store-info: {s}", .{response.string("stderr") orelse "unknown error"});
            return Error.StoreContractUnreadable;
        }
        const stdout = response.string("stdout") orelse return Error.StoreContractUnreadable;
        const storage = infoField(stdout, "storage_format_version") orelse return Error.StoreContractUnreadable;
        const schema = infoField(stdout, "schema_version") orelse return Error.StoreContractUnreadable;
        self.text_stale = std.mem.eql(u8, infoField(stdout, "text_stale") orelse "0", "1");
        return self.identity.schemaDigest(storage, schema);
    }

    /// Unique per request and valid under the daemon's identifier charset. The
    /// daemon deduplicates replays by id, so two different requests must never
    /// share one.
    fn nextRequestId(self: *Supervisor, buffer: []u8) []const u8 {
        self.request_seq += 1;
        return std.fmt.bufPrint(buffer, "metacodes-kgd-{d}-{d}", .{
            @as(u64, @intCast(@max(0, time.nowMs()))),
            self.request_seq,
        }) catch "metacodes-kgd-fallback";
    }

    fn handle(self: *Supervisor, conn: net.Socket) void {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();

        const deadline = time.nowMs() +| SOCKET_IO_DEADLINE_MS;
        self.response_deadline_ms = deadline;
        var reader = RequestReader.init(allocator, conn, deadline);
        defer reader.deinit();

        // The head first, then authentication, and only then the body: reading
        // a 16 MB body from a peer that has not proved it may talk to us is
        // exactly the work an unauthenticated peer must not be able to demand.
        const head = reader.readHead() catch |err| {
            self.sendError(conn, statusForRead(err), @errorName(err));
            return;
        };
        const line = http.parseRequestLine(head) orelse {
            self.sendError(conn, 400, "malformed request line");
            return;
        };
        const presented = http.headerValue(head, "x-api-key") orelse "";
        if (!http.constantTimeEql(presented, self.options.api_key)) {
            self.sendError(conn, 401, "invalid or missing x-api-key");
            return;
        }
        const body = reader.readBody(head) catch |err| {
            self.sendError(conn, statusForRead(err), @errorName(err));
            return;
        };

        if (std.mem.eql(u8, line.method, "GET") and std.mem.eql(u8, line.path, "/api/ready")) {
            self.handleReady(conn, allocator);
            return;
        }
        if (std.mem.eql(u8, line.method, "POST") and std.mem.eql(u8, line.path, "/api/run")) {
            self.handleRun(conn, allocator, body);
            return;
        }
        if (std.mem.eql(u8, line.method, "POST") and std.mem.eql(u8, line.path, "/api/import-markdown")) {
            self.handleImportMarkdown(conn, allocator, body);
            return;
        }
        self.sendError(conn, 404, "no such endpoint");
    }

    fn handleReady(self: *Supervisor, conn: net.Socket, allocator: std.mem.Allocator) void {
        var request_id_buffer: [64]u8 = undefined;
        var response = self.bridge.run(.{
            .request_id = self.nextRequestId(&request_id_buffer),
            .command = "store-info",
        }) catch |err| {
            // Readiness goes through the same handler: a child that died during
            // a health probe is just as terminal as one that died during a run.
            self.reportDaemonFailure(conn, err);
            return;
        };
        defer response.deinit();
        const ok = response.boolean("ok");
        const body = std.fmt.allocPrint(
            allocator,
            "{{\"ok\":{s},\"ready\":{s},\"degraded\":{s}}}",
            .{ boolText(ok), boolText(ok), boolText(!ok) },
        ) catch return;
        self.send(conn, if (ok) 200 else 503, body);
    }

    fn handleRun(self: *Supervisor, conn: net.Socket, allocator: std.mem.Allocator, body: []const u8) void {
        var parsed = std.json.parseFromSlice(std.json.Value, allocator, body, .{}) catch {
            self.sendError(conn, 400, "request body is not JSON");
            return;
        };
        defer parsed.deinit();
        if (parsed.value != .object) {
            self.sendError(conn, 400, "request body is not a JSON object");
            return;
        }
        const root = parsed.value.object;
        if (!self.protocolAccepted(conn, root)) return;
        const request_id = self.requestIdOf(conn, root) orelse return;
        const command = stringOf(root, "command") orelse {
            self.sendError(conn, 400, "command is required");
            return;
        };
        if (!self.capabilitiesSatisfied(conn, root)) return;

        var args: std.ArrayList([]const u8) = .empty;
        defer args.deinit(allocator);
        if (root.get("args")) |raw| {
            if (raw != .array) {
                self.sendError(conn, 400, "args must be an array of strings");
                return;
            }
            for (raw.array.items) |item| {
                if (item != .string) {
                    self.sendError(conn, 400, "args must be an array of strings");
                    return;
                }
                args.append(allocator, item.string) catch return;
            }
        }

        const session_id = stringOf(root, "sessionId");
        if (self.text_stale and readsTextIndex(command)) self.refreshTextIndex();
        var response = self.bridge.run(.{
            .request_id = request_id,
            .command = command,
            .args = args.items,
            .session_id = session_id,
            .timeout_ms = timeoutOf(root),
        }) catch |err| {
            self.reportBridgeError(conn, err);
            return;
        };
        defer response.deinit();
        self.noteCommit(&response);
        self.sendEnvelope(conn, allocator, request_id, session_id, &response);
    }

    /// The retrieval commands whose agent (JSON) form needs a current index.
    fn readsTextIndex(command: []const u8) bool {
        for ([_][]const u8{ "search", "context-plan", "context-packet" }) |name| {
            if (std.mem.eql(u8, command, name)) return true;
        }
        return false;
    }

    /// A committed write may have changed text the index does not cover yet.
    fn noteCommit(self: *Supervisor, response: *const bridge_mod.Response) void {
        if (std.mem.eql(u8, commitStateOf(response), "committed")) self.text_stale = true;
    }

    /// `rebuild-text` through the daemon that owns the store. It is a derived
    /// structure, so a failed rebuild only leaves the flag set: the retrieval
    /// then returns the engine's own error, and the next one tries again.
    fn refreshTextIndex(self: *Supervisor) void {
        var request_id_buffer: [64]u8 = undefined;
        var response = self.bridge.run(.{
            .request_id = self.nextRequestId(&request_id_buffer),
            .command = "rebuild-text",
        }) catch |err| {
            log.warn("kgd", "rebuild-text failed: {s}", .{@errorName(err)});
            return;
        };
        defer response.deinit();
        if (!response.boolean("ok")) {
            log.warn("kgd", "rebuild-text: {s}", .{response.string("stderr") orelse "unknown error"});
            return;
        }
        self.text_stale = false;
        log.info("kgd", "full-text index rebuilt", .{});
    }

    /// One place decides what a bridge failure means to the client, so a new
    /// endpoint cannot report a locally refused request as the daemon dying.
    fn reportBridgeError(self: *Supervisor, conn: net.Socket, err: anyerror) void {
        if (err == bridge_mod.Error.RequestTooLarge) {
            // Refused before the child saw a byte: the client's request is too
            // large, and the daemon is fine.
            self.sendError(conn, 413, "the encoded request exceeds the TinyKG request limit");
            return;
        }
        self.reportDaemonFailure(conn, err);
    }

    /// Any failure after the request reached the child desynchronizes the pipe
    /// — a timeout, an exit, a malformed line — and the bridge marks itself
    /// broken. Every later request would then fail the same way, so the service
    /// stops and says so instead of answering 503 forever.
    fn reportDaemonFailure(self: *Supervisor, conn: net.Socket, err: anyerror) void {
        log.warn("kgd", "tinykgd request failed: {s}", .{@errorName(err)});
        if (self.bridge.isBroken()) {
            self.daemon_wedged = true;
            self.stop();
        }
        self.sendError(conn, 503, "tinykgd is not answering");
    }

    /// Markdown never reaches the daemon as an argument: the engine ingests a
    /// file, so the bytes are staged in a directory this process owns and the
    /// path is what crosses the boundary. The client's `sourceKey` keeps the
    /// engine's stable-external-key upsert behaviour, so it names the file.
    fn handleImportMarkdown(self: *Supervisor, conn: net.Socket, allocator: std.mem.Allocator, body: []const u8) void {
        var parsed = std.json.parseFromSlice(std.json.Value, allocator, body, .{}) catch {
            self.sendError(conn, 400, "request body is not JSON");
            return;
        };
        defer parsed.deinit();
        if (parsed.value != .object) {
            self.sendError(conn, 400, "request body is not a JSON object");
            return;
        }
        const root = parsed.value.object;
        if (!self.protocolAccepted(conn, root)) return;
        const request_id = self.requestIdOf(conn, root) orelse return;
        const markdown = stringOf(root, "markdown") orelse {
            self.sendError(conn, 400, "markdown is required");
            return;
        };
        const source_key = stringOf(root, "sourceKey") orelse "";
        if (!sourceKeyValid(source_key)) {
            self.sendError(conn, 400, "sourceKey must be 16 lowercase hexadecimal characters");
            return;
        }

        const staged = self.stageMarkdown(allocator, source_key, markdown) catch {
            self.sendError(conn, 500, "cannot stage the markdown document");
            return;
        };
        defer removeFile(staged);

        var digest_buffer: [71]u8 = undefined;
        @memcpy(digest_buffer[0..7], "sha256:");
        var hash: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(markdown, &hash, .{});
        _ = std.fmt.bufPrint(digest_buffer[7..], "{x}", .{&hash}) catch unreachable;

        var args: std.ArrayList([]const u8) = .empty;
        defer args.deinit(allocator);
        args.append(allocator, staged) catch return;
        if (stringOf(root, "sourceLabel")) |label| {
            if (label.len > 0) {
                args.append(allocator, "--source-label") catch return;
                args.append(allocator, label) catch return;
            }
        }

        var response = self.bridge.run(.{
            .request_id = request_id,
            .command = "import-md-doc",
            .args = args.items,
            .content_digest = digest_buffer[0..],
            .timeout_ms = timeoutOf(root),
        }) catch |err| {
            self.reportBridgeError(conn, err);
            return;
        };
        defer response.deinit();
        self.noteCommit(&response);
        self.sendEnvelope(conn, allocator, request_id, null, &response);
    }

    /// The engine ingests a file, and its stable-external-key upsert wants the
    /// name to be the client's `sourceKey`. That name is predictable, and the
    /// store can sit in a shared directory, so it is never opened directly:
    /// someone could have left a symlink there and an authenticated import
    /// would truncate whatever it points at. The bytes go into an exclusive
    /// randomly named temporary that refuses to follow a link, and a rename
    /// then puts them under the stable name — replacing a planted link itself
    /// rather than writing through it.
    fn stageMarkdown(
        self: *Supervisor,
        allocator: std.mem.Allocator,
        source_key: []const u8,
        markdown: []const u8,
    ) ![]const u8 {
        const dir = self.options.staging_dir;
        try ensurePrivateDirectory(allocator, dir);

        var suffix: [8]u8 = undefined;
        if (!@import("platform").rng.randomBytes(&suffix)) return error.StageFailed;
        var suffix_hex: [16]u8 = undefined;
        _ = std.fmt.bufPrint(&suffix_hex, "{x}", .{&suffix}) catch return error.StageFailed;
        const temporary = try std.fmt.allocPrintSentinel(allocator, "{s}/{s}.{s}.tmp", .{ dir, source_key, suffix_hex }, 0);
        const fd = pfs.open(
            temporary.ptr,
            .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .NOFOLLOW = true },
            0o600,
        );
        if (fd < 0) return error.StageFailed;
        errdefer removeFile(temporary);
        var written: usize = 0;
        while (written < markdown.len) {
            const n = pfs.write(fd, markdown[written..]);
            if (n <= 0) {
                _ = pfs.close(fd);
                return error.StageFailed;
            }
            written += @intCast(n);
        }
        _ = pfs.close(fd);

        const path = try std.fmt.allocPrintSentinel(allocator, "{s}/{s}.md", .{ dir, source_key }, 0);
        if (pfs.renameReplace(temporary.ptr, path.ptr) != 0) {
            removeFile(temporary);
            return error.StageFailed;
        }
        return path;
    }

    fn protocolAccepted(self: *Supervisor, conn: net.Socket, root: std.json.ObjectMap) bool {
        const value = root.get("protocolVersion") orelse return true;
        if (value == .integer and value.integer == @as(i64, PROTOCOL_VERSION)) return true;
        self.sendError(conn, 409, "protocol version mismatch");
        return false;
    }

    fn requestIdOf(self: *Supervisor, conn: net.Socket, root: std.json.ObjectMap) ?[]const u8 {
        const value = stringOf(root, "requestId") orelse {
            self.sendError(conn, 400, "requestId is required");
            return null;
        };
        if (!identifierValid(value)) {
            self.sendError(conn, 400, "requestId is not a valid identifier");
            return null;
        }
        return value;
    }

    /// Every capability the client requires must be one the engine declares.
    /// Serving a request whose requirement is unmet would answer with data the
    /// client believes carries a guarantee it does not have.
    fn capabilitiesSatisfied(self: *Supervisor, conn: net.Socket, root: std.json.ObjectMap) bool {
        const raw = root.get("requiredCapabilities") orelse return true;
        if (raw != .array or raw.array.items.len > identity_mod.MAX_CAPABILITIES) {
            self.sendError(conn, 400, "requiredCapabilities must be an array of capability names");
            return false;
        }
        for (raw.array.items) |item| {
            if (item != .string or item.string.len == 0) {
                self.sendError(conn, 400, "requiredCapabilities must be an array of capability names");
                return false;
            }
            if (!self.identity.declares(item.string)) {
                self.sendError(conn, 409, "the TinyKG engine does not declare a required capability");
                return false;
            }
        }
        return true;
    }

    fn sendEnvelope(
        self: *Supervisor,
        conn: net.Socket,
        allocator: std.mem.Allocator,
        request_id: []const u8,
        requested_session: ?[]const u8,
        response: *const bridge_mod.Response,
    ) void {
        const body = self.renderEnvelope(allocator, request_id, requested_session, response) catch {
            self.sendError(conn, 500, "cannot render the response envelope");
            return;
        };
        self.send(conn, 200, body);
    }

    pub fn renderEnvelope(
        self: *const Supervisor,
        allocator: std.mem.Allocator,
        request_id: []const u8,
        requested_session: ?[]const u8,
        response: *const bridge_mod.Response,
    ) ![]u8 {
        const Session = struct { sessionId: []const u8, generation: i64 };
        // A session receipt the client cannot check is worse than none: the
        // client validates `session` only when it is present, so dropping a
        // malformed one would turn a broken receipt into an unbound answer.
        const session: ?Session = blk: {
            const raw = response.parsed.value.object.get("session") orelse break :blk null;
            // The daemon emits `"session":null` for commands that have none.
            // That is an absent session — unless this request asked for one, in
            // which case an answer without a receipt is exactly the unbound
            // result the client's session check exists to refuse.
            if (raw == .null) {
                if (requested_session != null) return error.MalformedSession;
                break :blk null;
            }
            if (raw != .object) return error.MalformedSession;
            const id = raw.object.get("sessionId") orelse return error.MalformedSession;
            const generation = raw.object.get("generation") orelse return error.MalformedSession;
            if (id != .string or generation != .integer) return error.MalformedSession;
            break :blk .{ .sessionId = id.string, .generation = generation.integer };
        };
        const envelope = .{
            .protocolVersion = PROTOCOL_VERSION,
            .controlPlaneVersion = CONTROL_PLANE_VERSION,
            .implementation = identity_mod.SERVICE_IMPLEMENTATION,
            .schemaMode = SCHEMA_MODE,
            .buildId = self.identity.buildId(),
            .requestId = request_id,
            .engine = .{
                .implementation = self.identity.engine_implementation,
                .version = self.identity.engine_version,
                .binarySha256 = self.identity.cli_sha256[0..],
                .metadataValid = true,
            },
            .capabilities = self.capabilities,
            .schemaDigest = self.schema_digest[0..],
            .ok = response.boolean("ok"),
            .code = response.integer("code") orelse 1,
            .stdout = response.string("stdout") orelse "",
            .stderr = response.string("stderr") orelse "",
            .generation = response.integer("generation") orelse 0,
            .commitState = commitStateOf(response),
            .replayed = response.boolean("replayed"),
            .session = session,
        };
        var out: std.Io.Writer.Allocating = .init(allocator);
        errdefer out.deinit();
        try std.json.Stringify.value(envelope, .{ .emit_null_optional_fields = false }, &out.writer);
        return out.toOwnedSlice();
    }

    fn sendError(self: *Supervisor, conn: net.Socket, status: u16, reason: []const u8) void {
        var buffer: [512]u8 = undefined;
        // The reason is a fixed string chosen here, never client-supplied
        // bytes, so no escaping question arises.
        const body = std.fmt.bufPrint(&buffer, "{{\"ok\":false,\"error\":\"{s}\"}}", .{reason}) catch
            "{\"ok\":false,\"error\":\"request refused\"}";
        self.send(conn, status, body);
    }

    fn send(self: *Supervisor, conn: net.Socket, status: u16, body: []const u8) void {
        var head_buffer: [256]u8 = undefined;
        const head = std.fmt.bufPrint(
            &head_buffer,
            "HTTP/1.1 {d} {s}\r\ncontent-type: application/json\r\ncontent-length: {d}\r\nconnection: close\r\n\r\n",
            .{ status, statusText(status), body.len },
        ) catch return;
        const deadline = self.response_deadline_ms;
        sendAll(conn, head, deadline);
        sendAll(conn, body, deadline);
    }
};

/// Reads one request in two phases so the caller can authenticate between
/// them, under one wall-clock deadline for the whole exchange.
const RequestReader = struct {
    allocator: std.mem.Allocator,
    conn: net.Socket,
    deadline_ms: i64,
    buffer: std.ArrayList(u8) = .empty,
    body_start: usize = 0,

    fn init(allocator: std.mem.Allocator, conn: net.Socket, deadline_ms: i64) RequestReader {
        return .{ .allocator = allocator, .conn = conn, .deadline_ms = deadline_ms };
    }

    fn deinit(self: *RequestReader) void {
        self.buffer.deinit(self.allocator);
    }

    /// The head including its final CRLF, so header parsing sees every header
    /// line and nothing of the body. Returned as its own allocation: reading
    /// the body appends to `buffer`, which can move it, and the caller still
    /// holds the request line and the API key header afterwards.
    fn readHead(self: *RequestReader) ![]const u8 {
        while (true) {
            if (std.mem.indexOf(u8, self.buffer.items, "\r\n\r\n")) |head_end| {
                // Checked here too: a head that crosses the cap inside the same
                // read that completes it would otherwise be accepted.
                if (head_end + 4 > MAX_HEAD_BYTES) return error.HeadTooLarge;
                self.body_start = head_end + 4;
                return try self.allocator.dupe(u8, self.buffer.items[0 .. head_end + 2]);
            }
            if (self.buffer.items.len > MAX_HEAD_BYTES) return error.HeadTooLarge;
            try self.fill();
        }
    }

    fn readBody(self: *RequestReader, head: []const u8) ![]const u8 {
        const content_length = http.parseContentLength(head) orelse 0;
        if (content_length > MAX_BODY_BYTES) return error.BodyTooLarge;
        // Bounded by the check above, so the sum cannot wrap on a hostile
        // content-length.
        while (self.buffer.items.len < self.body_start + content_length) try self.fill();
        return self.buffer.items[self.body_start .. self.body_start + content_length];
    }

    fn fill(self: *RequestReader) !void {
        // Poll in slices rather than trusting SO_RCVTIMEO: if the option did
        // not take, a peer that sends nothing would block `recv` forever and
        // the deadline check above it would never run again.
        while (!net.pollReadable(self.conn, SOCKET_POLL_SLICE_MS)) {
            if (time.nowMs() >= self.deadline_ms) return error.RequestDeadlineExceeded;
        }
        if (time.nowMs() >= self.deadline_ms) return error.RequestDeadlineExceeded;
        var chunk: [8 * 1024]u8 = undefined;
        const n = net.recv(self.conn, &chunk);
        if (n <= 0) return error.ConnectionClosed;
        try self.buffer.appendSlice(self.allocator, chunk[0..@intCast(n)]);
    }
};

fn statusForRead(err: anyerror) u16 {
    return switch (err) {
        error.BodyTooLarge, error.HeadTooLarge => 413,
        error.RequestDeadlineExceeded => 408,
        else => 400,
    };
}

/// Writes until done, the peer goes away, or the deadline passes.
///
/// The socket is non-blocking for this: writability only promises that *some*
/// space exists, while `send` is handed the whole remainder, so a blocking
/// write can still park inside the kernel after the poll said yes. With
/// `would_block` bouncing back to the poll, the deadline is the only thing that
/// decides how long this thread stays here.
fn sendAll(conn: net.Socket, bytes: []const u8, deadline_ms: i64) void {
    _ = net.setNonblocking(conn, true);
    defer _ = net.setNonblocking(conn, false);
    var offset: usize = 0;
    while (offset < bytes.len) {
        if (time.nowMs() >= deadline_ms) return;
        switch (net.sendSome(conn, bytes[offset..])) {
            .sent => |n| offset += n,
            .failed => return,
            .would_block => {
                // Waits for space or for the peer to fail; either way the next
                // iteration re-checks the clock.
                _ = net.pollWritable(conn, SOCKET_POLL_SLICE_MS);
            },
        }
    }
}

pub fn identifierValid(value: []const u8) bool {
    if (value.len == 0 or value.len > MAX_REQUEST_ID_BYTES) return false;
    for (value) |byte| switch (byte) {
        'a'...'z', 'A'...'Z', '0'...'9', '-', '_', '.', ':' => {},
        else => return false,
    };
    return true;
}

pub fn sourceKeyValid(value: []const u8) bool {
    if (value.len != 16) return false;
    for (value) |byte| switch (byte) {
        '0'...'9', 'a'...'f' => {},
        else => return false,
    };
    return true;
}

fn commitStateOf(response: *const bridge_mod.Response) []const u8 {
    const raw = response.string("commitState") orelse return "none";
    if (std.mem.eql(u8, raw, "committed")) return "committed";
    if (std.mem.eql(u8, raw, "ambiguous")) return "ambiguous";
    return "none";
}

fn timeoutOf(root: std.json.ObjectMap) u64 {
    const value = root.get("timeoutMs") orelse return 180_000;
    if (value != .integer or value.integer <= 0 or value.integer > 3_600_000) return 180_000;
    return @intCast(value.integer);
}

fn stringOf(root: std.json.ObjectMap, name: []const u8) ?[]const u8 {
    const value = root.get(name) orelse return null;
    return if (value == .string) value.string else null;
}

/// `key=value` lines, as every TinyKG CLI informational command prints them.
fn infoField(stdout: []const u8, name: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, stdout, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        const eq = std.mem.indexOfScalar(u8, trimmed, '=') orelse continue;
        if (std.mem.eql(u8, trimmed[0..eq], name)) return trimmed[eq + 1 ..];
    }
    return null;
}

/// The staging directory must be private before anything is written into it,
/// and the check has to be a refusal rather than a repair.
///
/// The engine opens the staged file by pathname after we rename it there, so
/// between our rename and its open anyone who can write in that directory can
/// swap the file for a symlink and have the daemon follow it. No amount of care
/// with our own file closes that window; only a directory nobody else can write
/// does. A best-effort `chmod` was worse than nothing here: it also followed a
/// directory symlink, so a planted link could redirect both the tightening and
/// the staging itself.
/// Every component of the staging path, all the way to the filesystem root,
/// must be a directory that nobody but this user or root can write.
///
/// One component is not enough, and neither is stopping at the home directory.
/// The engine reopens the staged file by pathname after the service renames it
/// there, so anyone who can rename *any* ancestor substitutes the whole subtree
/// between our checks and that open — including the home directory itself, if
/// it happens to live somewhere shared. This is the same rule `ssh` applies to
/// an authorized-keys path and for the same reason: a pathname means what its
/// whole chain says it means.
///
/// Ancestors owned by root are accepted because `/`, `/home` and their like
/// normally are; only write access by anyone else is disqualifying.
fn ensurePrivateDirectory(allocator: std.mem.Allocator, path: []const u8) !void {
    const util_fs = @import("metacodes-base").util.fs;
    if (!std.fs.path.isAbsolute(path)) return error.StagingDirectoryUnusable;

    const path_z = try allocator.dupeZ(u8, path);
    defer allocator.free(path_z);
    const existed = pfs.exists(path_z.ptr);
    util_fs.mkdirParents(path) catch return error.StagingDirectoryUnusable;
    // Tightened only when this process created it. Repairing a directory that
    // was already there would silently accept a shared one — and would follow a
    // planted directory symlink while doing it.
    if (!existed and @import("builtin").os.tag != .windows) {
        if (pfs.chmod(path_z.ptr, 0o700) != 0) return error.StagingDirectoryUnusable;
    }
    if (@import("builtin").os.tag == .windows) {
        // MSVCRT cannot open a directory, so there is no descriptor to
        // validate and no portable owner or ACL check here. A reparse point is
        // refused and the rest of the chain is trusted. Staging lives under the
        // user's profile, which bounds who can reach it in practice;
        // doc/TINYKG_INTEGRATION.md records what is and is not proven.
        if (pfs.isSymlink(path_z.ptr)) return error.StagingDirectoryUnusable;
        return;
    }

    var component: []const u8 = path;
    while (true) {
        try validatePrivateComponent(allocator, component);
        const parent = std.fs.path.dirname(component) orelse return;
        // `dirname("/")` is "/" on this platform; that fixed point is the end
        // of the walk, not a reason to keep going.
        if (parent.len >= component.len) return;
        component = parent;
    }
}

fn validatePrivateComponent(allocator: std.mem.Allocator, path: []const u8) !void {
    const path_z = try allocator.dupeZ(u8, path);
    defer allocator.free(path_z);
    const fd = pfs.open(path_z.ptr, .{ .ACCMODE = .RDONLY, .NOFOLLOW = true }, 0);
    if (fd < 0) return error.StagingDirectoryUnusable;
    defer _ = pfs.close(fd);
    const info = pfs.fileInfo(fd) catch return error.StagingDirectoryUnusable;
    if (!info.is_dir) return error.StagingDirectoryUnusable;
    // Root-owned ancestors are normal (`/`, `/home`, `/Users`); anything owned
    // by a third party is not.
    if (info.uid != std.c.geteuid() and info.uid != 0) return error.StagingDirectoryUnusable;
    // Group or world write on any component is what lets someone else rename
    // the subtree out from under a pathname the engine will reopen.
    if ((info.mode & 0o022) != 0) return error.StagingDirectoryUnusable;
}

fn removeFile(path: []const u8) void {
    var buffer: [std.fs.max_path_bytes:0]u8 = undefined;
    if (path.len >= buffer.len) return;
    @memcpy(buffer[0..path.len], path);
    buffer[path.len] = 0;
    pfs.unlinkPath(&buffer) catch {};
}

fn boolText(value: bool) []const u8 {
    return if (value) "true" else "false";
}

fn statusText(status: u16) []const u8 {
    return switch (status) {
        200 => "OK",
        400 => "Bad Request",
        401 => "Unauthorized",
        404 => "Not Found",
        409 => "Conflict",
        413 => "Payload Too Large",
        500 => "Internal Server Error",
        503 => "Service Unavailable",
        else => "Error",
    };
}

const testing = std.testing;

test {
    _ = identity_mod;
}

test "KgdServer: identifiers and source keys reject what the daemon would" {
    try testing.expect(identifierValid("metacodes-kgd-1.2:3_4"));
    try testing.expect(!identifierValid(""));
    try testing.expect(!identifierValid("has space"));
    try testing.expect(!identifierValid("has/slash"));
    try testing.expect(!identifierValid("x" ** 129));
    try testing.expect(sourceKeyValid("0123456789abcdef"));
    try testing.expect(!sourceKeyValid("0123456789ABCDEF"));
    try testing.expect(!sourceKeyValid("0123456789abcde"));
}

test "KgdServer: informational fields are read by exact key" {
    const stdout = "db=/tmp/x\nstorage_format_version=3\nschema_version=3\nnodes=0\n";
    try testing.expectEqualStrings("3", infoField(stdout, "storage_format_version").?);
    try testing.expectEqualStrings("3", infoField(stdout, "schema_version").?);
    try testing.expectEqualStrings("/tmp/x", infoField(stdout, "db").?);
    try testing.expect(infoField(stdout, "version") == null);
    try testing.expect(infoField(stdout, "nodes_total") == null);
}

test "KgdServer: staging refuses a directory other people can write" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const a = testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];

    // Created fresh under a trusted root: private, and usable.
    const fresh = try std.fmt.allocPrint(a, "{s}/nested/fresh.import", .{root});
    defer a.free(fresh);
    try ensurePrivateDirectory(a, fresh);

    // The walk reaches the filesystem root through directories root owns, so
    // it has to accept those: requiring every component to be owned by this
    // user would refuse every real path. (The converse — a component owned by
    // a third party — cannot be built in a unit test without a second
    // account; it is one comparison away in `validatePrivateComponent`.)
    try ensurePrivateDirectory(a, "/usr");

    // A relative path: the chain walk only means something on absolutes.
    try testing.expectError(error.StagingDirectoryUnusable, ensurePrivateDirectory(a, "relative/import"));

    // Group- and world-writable: the daemon opens the staged file by name
    // after we rename it, so anyone who can write here can swap it for a
    // symlink in between. Refuse rather than stage.
    const shared = try std.fmt.allocPrintSentinel(a, "{s}/shared.import", .{root}, 0);
    defer a.free(shared);
    try @import("metacodes-base").util.fs.mkdirParents(std.mem.span(shared.ptr));
    try testing.expectEqual(@as(c_int, 0), pfs.chmod(shared.ptr, 0o777));
    try testing.expectError(error.StagingDirectoryUnusable, ensurePrivateDirectory(a, std.mem.span(shared.ptr)));

    // A shared parent: the engine reopens the staged file by pathname, so
    // someone able to write the parent can swap this directory for a symlink
    // after the check and before that open. Private child, shared parent, no.
    const shared_parent = try std.fmt.allocPrintSentinel(a, "{s}/open-parent", .{root}, 0);
    defer a.free(shared_parent);
    try @import("metacodes-base").util.fs.mkdirParents(std.mem.span(shared_parent.ptr));
    try testing.expectEqual(@as(c_int, 0), pfs.chmod(shared_parent.ptr, 0o777));
    const under_shared = try std.fmt.allocPrint(a, "{s}/open-parent/child.import", .{root});
    defer a.free(under_shared);
    try testing.expectError(error.StagingDirectoryUnusable, ensurePrivateDirectory(a, under_shared));

    // And a grandparent: one level of checking was never enough, because any
    // ancestor that can be renamed substitutes the whole subtree.
    const deep = try std.fmt.allocPrint(a, "{s}/open-parent/mid/deep.import", .{root});
    defer a.free(deep);
    try testing.expectError(error.StagingDirectoryUnusable, ensurePrivateDirectory(a, deep));

    // A symlink standing in for the directory: following it would stage into
    // someone else's directory, and the old code would have chmod'ed it too.
    const target = try std.fmt.allocPrintSentinel(a, "{s}/elsewhere", .{root}, 0);
    defer a.free(target);
    try @import("metacodes-base").util.fs.mkdirParents(std.mem.span(target.ptr));
    const linked = try std.fmt.allocPrintSentinel(a, "{s}/linked.import", .{root}, 0);
    defer a.free(linked);
    try testing.expectEqual(@as(c_int, 0), std.c.symlink(target.ptr, linked.ptr));
    try testing.expectError(error.StagingDirectoryUnusable, ensurePrivateDirectory(a, std.mem.span(linked.ptr)));
}

test "KgdServer: a timeout outside the daemon's range falls back to the default" {
    const a = testing.allocator;
    for ([_][]const u8{
        "{\"timeoutMs\":0}",
        "{\"timeoutMs\":-1}",
        "{\"timeoutMs\":3600001}",
        "{\"timeoutMs\":\"soon\"}",
        "{}",
    }) |body| {
        var parsed = try std.json.parseFromSlice(std.json.Value, a, body, .{});
        defer parsed.deinit();
        try testing.expectEqual(@as(u64, 180_000), timeoutOf(parsed.value.object));
    }
    var parsed = try std.json.parseFromSlice(std.json.Value, a, "{\"timeoutMs\":35000}", .{});
    defer parsed.deinit();
    try testing.expectEqual(@as(u64, 35_000), timeoutOf(parsed.value.object));
}

test "KgdServer: sendAll gives up at its deadline when the peer never reads" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const listener = try net.listenLoopback(0, 4);
    defer net.closeSocket(listener.sock);
    const client = try net.connectLoopback(listener.port);
    defer net.closeSocket(client);
    const conn = net.acceptConn(listener.sock) orelse return error.AcceptFailed;
    defer net.closeSocket(conn);

    const payload = try testing.allocator.alloc(u8, 64 * 1024 * 1024);
    defer testing.allocator.free(payload);
    @memset(payload, 0x5a);

    var done = std.atomic.Value(bool).init(false);
    var expired = std.atomic.Value(bool).init(false);
    const Watchdog = struct {
        fn run(sock: net.Socket, finished: *std.atomic.Value(bool), timed_out: *std.atomic.Value(bool)) void {
            for (0..500) |_| {
                if (finished.load(.acquire)) return;
                @import("platform").sync.sleepMs(10);
            }
            timed_out.store(true, .release);
            net.shutdownSocket(sock);
        }
    };
    const watchdog = try std.Thread.spawn(.{}, Watchdog.run, .{ client, &done, &expired });
    defer {
        done.store(true, .release);
        watchdog.join();
    }

    const deadline = time.nowMs() + 200;
    sendAll(client, payload, deadline);
    try testing.expect(time.nowMs() >= deadline);
    try testing.expect(!expired.load(.acquire));
}
