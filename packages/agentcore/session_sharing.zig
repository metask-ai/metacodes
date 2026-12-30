const std = @import("std");
const wire = @import("metask_agentcore_types");
const auth = @import("auth.zig");
const provider = @import("provider.zig");
const runtime_settings = @import("runtime_settings.zig");
const saved = @import("transcript.zig");
const core = @import("core_imports.zig");
const sync = @import("platform").sync;
const platform_process = @import("platform").process;
const session_query = @import("metacodes-coding").core.session_query;
const transcript = core.transcript;
const session_lock = core.session_lock;
const session_handoff = core.session_handoff;
const SessionId = core.session_id.SessionId;
const RequestId = session_handoff.RequestId;
const AgentRuntime = core.agent_session.AgentRuntime;

const allocator = std.heap.c_allocator;
const Failure = auth.Failure;
const Error = auth.Error;
const Writer = auth.Writer;

const MAX_SESSIONS: usize = 200;

pub const Outbox = struct {
    pub const CAPACITY: usize = 64;
    pub const Snapshot = struct {
        ids: [CAPACITY]RequestId = undefined,
        len: usize = 0,

        pub fn slice(self: *const Snapshot) []const RequestId {
            return self.ids[0..self.len];
        }
    };

    mutex: sync.Mutex = .{},
    sent: Snapshot = .{},

    pub fn remember(self: *Outbox, id: RequestId) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.sent.len == CAPACITY) self.removeAt(0);
        self.sent.ids[self.sent.len] = id;
        self.sent.len += 1;
    }

    pub fn forget(self: *Outbox, id: RequestId) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        for (self.sent.slice(), 0..) |known, index| if (known.eql(id)) return self.removeAt(index);
    }

    pub fn snapshot(self: *Outbox) Snapshot {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.sent;
    }

    fn removeAt(self: *Outbox, index: usize) void {
        const last = self.sent.len - 1;
        std.mem.copyForwards(RequestId, self.sent.ids[index..last], self.sent.ids[index + 1 .. self.sent.len]);
        self.sent.len = last;
    }
};

const OccupancyRequest = struct {
    cwd: []const u8,
    session_ids: []const []const u8,
};

const HandoffRequest = struct {
    cwd: []const u8,
    session_id: []const u8,
    action: enum { request, cancel },
    request_id: ?[]const u8 = null,
};

const Seen = struct {
    occupant: session_lock.Occupant,
    self: bool,

    fn of(core_runtime: *AgentRuntime, dir: []const u8, id: SessionId) Seen {
        const occupant = session_lock.probe(dir) catch session_lock.Occupant{ .held = .unknown };
        const own_process = switch (occupant) {
            .free => false,
            .held => |holder| switch (holder) {
                .process => |owner| owner.pid == platform_process.currentPid(),
                .none, .unknown => false,
            },
        };
        return .{ .occupant = occupant, .self = own_process and core_runtime.hasSessionId(id) };
    }

    fn isYielding(self: *const Seen) bool {
        return switch (self.occupant) {
            .free => false,
            .held => |holder| switch (holder) {
                .process => |owner| if (owner.presence) |presence| presence.phase == .yielding else false,
                .none, .unknown => false,
            },
        };
    }

    fn write(self: *const Seen, out: *Writer) !void {
        const holder = switch (self.occupant) {
            .free => return out.raw("{\"state\":\"free\"}"),
            .held => |holder| holder,
        };
        const owner: ?session_lock.LockOwner = if (holder == .process) holder.process else null;
        const presence = if (owner) |known| known.presence else null;
        try out.raw("{\"state\":\"held\",\"self\":");
        try out.boolean(self.self);
        try out.raw(",\"product\":");
        try out.optionalString(if (presence) |*known| known.product.slice() else null);
        try out.raw(",\"pid\":");
        try out.optionalNumber(if (owner) |known| known.pid else null);
        try out.raw(",\"phase\":");
        try out.string(if (presence) |known| @tagName(known.phase) else "unknown");
        try out.raw(",\"busy_reason\":");
        try out.optionalString(if (presence) |known| busyReason(known) else null);
        try out.raw(",\"phase_since_ms\":");
        try out.number(if (presence) |known| milliseconds(known.phase_wall_ns) else 0);
        try out.raw(",\"wakeups\":");
        try out.number(if (presence) |known| known.wakeups else 0);
        try out.raw(",\"handoff\":");
        try out.string(if (presence != null and presence.?.handoff) "supported" else "unsupported");
        try out.raw("}");
    }
};

fn busyReason(presence: session_lock.Presence) ?[]const u8 {
    return switch (presence.phase) {
        .busy => |reason| @tagName(reason),
        .syncing, .idle, .yielding => null,
    };
}

fn milliseconds(wall_ns: i128) i64 {
    return std.math.cast(i64, @divFloor(wall_ns, std.time.ns_per_ms)) orelse 0;
}

fn publicId(text: []const u8) ?SessionId {
    const id = SessionId.fromSlice(text) orelse return null;
    return if (std.mem.eql(u8, &id.bytes, &SessionId.single.bytes)) null else id;
}

pub fn occupancy(core_runtime: *AgentRuntime, outbox: *Outbox, request_json: []const u8, failure: *Failure) Error![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const request = try provider.parse(OccupancyRequest, arena, request_json, failure);
    if (request.session_ids.len > MAX_SESSIONS) return provider.invalid(failure, "too_many_sessions", &.{});
    const raw_cwd = try saved.lexicalCwd(arena, request.cwd, failure);
    const root = try saved.stateRoot(failure);
    const lex_hashes = transcript.lexicalSessionCwdHashes(arena, raw_cwd) catch return auth.outOfMemory(failure);
    var all_lexical_hits = request.session_ids.len > 0;
    for (request.session_ids) |text| {
        const id = publicId(text) orelse {
            all_lexical_hits = false;
            break;
        };
        const found = transcript.resolveExistingSessionDirForHashes(arena, root, saved.legacyRoot(), lex_hashes, id) catch return auth.outOfMemory(failure);
        if (found == null) {
            const deleted = transcript.isDeletionCompleteForHashes(arena, root, lex_hashes, id) catch return auth.outOfMemory(failure);
            if (!deleted) {
                all_lexical_hits = false;
                break;
            }
        }
    }
    const hashes = if (all_lexical_hits) lex_hashes else blk: {
        const cwd = try saved.canonicalCwd(arena, request.cwd, failure);
        break :blk transcript.sessionCwdHashes(arena, cwd.raw) catch return auth.outOfMemory(failure);
    };
    const own_requests = outbox.snapshot();
    var out = Writer.init();
    defer out.deinit();
    out.raw("{\"sessions\":[") catch return auth.outOfMemory(failure);
    for (request.session_ids, 0..) |text, index| {
        if (index != 0) out.raw(",") catch return auth.outOfMemory(failure);
        writeSession(&out, arena, core_runtime, own_requests.slice(), root, hashes, text) catch return auth.outOfMemory(failure);
    }
    out.raw("]}") catch return auth.outOfMemory(failure);
    return out.finish() catch auth.outOfMemory(failure);
}

fn writeSession(
    out: *Writer,
    arena: std.mem.Allocator,
    core_runtime: *AgentRuntime,
    own_requests: []const RequestId,
    root: transcript.StateRoot,
    hashes: transcript.CwdHashes,
    text: []const u8,
) !void {
    try out.raw("{\"session_id\":");
    try out.string(text);
    const id = publicId(text) orelse return out.raw(",\"exists\":false,\"deleted\":false}");
    const found = try transcript.resolveExistingSessionDirForHashes(arena, root, saved.legacyRoot(), hashes, id) orelse {
        try out.raw(",\"exists\":false,\"deleted\":");
        try out.boolean(try transcript.isDeletionCompleteForHashes(arena, root, hashes, id));
        return out.raw("}");
    };
    const seen = Seen.of(core_runtime, found.path, id);
    try out.raw(",\"exists\":true,\"deleted\":false,\"occupancy\":");
    try seen.write(out);
    try out.raw(",\"handoff_request\":");
    if (session_handoff.readRequest(found.path)) |pending| {
        try out.raw("{\"request_id\":");
        try out.string(pending.id.slice());
        try out.raw(",\"requester_product\":");
        try out.string(pending.product.slice());
        try out.raw(",\"requested_at_ms\":");
        try out.number(milliseconds(pending.requested_wall_ns));
        try out.raw(",\"mine\":");
        try out.boolean(pending.id.isAmong(own_requests));
        try out.raw("}");
    } else try out.raw("null");
    try out.raw(",\"handoff_reply\":");
    if (session_handoff.readReply(found.path)) |reply| {
        try out.raw("{\"request_id\":");
        try out.string(reply.id.slice());
        try out.raw(",\"reason\":");
        try out.string(@tagName(reply.reason));
        try out.raw("}");
    } else try out.raw("null");
    const meta: transcript.SessionMeta = transcript.readSessionMeta(found.path, arena) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => .{},
    };
    const title = session_query.effectiveTitle(meta.custom_title, meta.auto_title, meta.title_guess);
    try out.raw(",\"message_count\":");
    try out.number(meta.message_count);
    try out.raw(",\"last_modified_ns\":");
    try out.number(meta.last_modified_ns);
    try out.raw(",\"transcript_bytes\":");
    try out.number(transcript.transcriptFileByteSize(found.path));
    try out.raw(",\"compact_boundary\":");
    try out.number(meta.compact_boundary);
    try out.raw(",\"title\":");
    try out.string(title.text);
    try out.raw(",\"title_source\":");
    try out.string(@tagName(title.source));
    try out.raw(",\"archived\":");
    try out.boolean(meta.archived);
    try out.raw(",\"format_version\":");
    try out.number(meta.format_version);
    try out.raw(",\"writer_product\":");
    const written_by = meta.writer_product;
    try out.optionalString(if (written_by.len > 0 and written_by.len <= wire.MAX_WRITER_PRODUCT_BYTES_V1) written_by else null);
    try out.raw("}");
}

pub fn requestHandoff(core_runtime: *AgentRuntime, outbox: *Outbox, request_json: []const u8, failure: *Failure) Error![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const request = try provider.parse(HandoffRequest, arena, request_json, failure);
    _ = try saved.lexicalCwd(arena, request.cwd, failure);
    const root = try saved.stateRoot(failure);
    const id = publicId(request.session_id) orelse {
        _ = try saved.canonicalCwd(arena, request.cwd, failure);
        return saved.sessionNotFound(failure, request.session_id);
    };
    const lookup = try saved.resolveSessionLexicalFirst(arena, root, request.cwd, id, failure);
    const dir = lookup.found.path;
    switch (request.action) {
        .cancel => {
            const sent = RequestId.fromSlice(request.request_id orelse "") orelse
                return provider.invalid(failure, "invalid_request_id", &.{.{ .key = "request_id", .value = request.request_id }});
            const own_requests = outbox.snapshot();
            if (sent.isAmong(own_requests.slice())) takeBack(outbox, dir, sent);
            return outcome("{\"outcome\":\"cancelled\"}", failure);
        },
        .request => if (request.request_id != null) return provider.invalid(failure, "unexpected_request_id", &.{}),
    }
    transcript.checkWritableFormat(dir, arena) catch |err| switch (err) {
        error.UnsupportedTranscriptFormat => return saved.unsupportedDirRefused(arena, failure, dir, request.session_id),
        error.OutOfMemory => return auth.outOfMemory(failure),
        else => {},
    };
    const seen = Seen.of(core_runtime, dir, id);
    if (seen.self) return provider.reject(failure, wire.STATUS_LOGICAL_SESSION_CONFLICT, "the session is currently open in this runtime", "session_open", &.{.{ .key = "session_id", .value = request.session_id }});
    if (session_handoff.readRequest(dir)) |pending| {
        const own_requests = outbox.snapshot();
        if (!pending.id.isAmong(own_requests.slice()) or seen.isYielding()) return requestPending(failure, request.session_id);
        takeBack(outbox, dir, pending.id);
    }
    const holder = switch (seen.occupant) {
        .free => return outcome("{\"outcome\":\"free\"}", failure),
        .held => |holder| holder,
    };
    const presence = switch (holder) {
        .process => |owner| owner.presence orelse return unsupported(failure, request.session_id),
        .none, .unknown => return unsupported(failure, request.session_id),
    };
    switch (presence.phase) {
        .yielding => return requestPending(failure, request.session_id),
        .busy => |reason| if (reason == .migrating or presence.handoff) return holderBusy(failure, request.session_id, presence),
        .syncing => if (presence.handoff) return holderBusy(failure, request.session_id, presence),
        .idle => {},
    }
    if (!presence.handoff) return unsupported(failure, request.session_id);
    const sent = session_handoff.submit(dir, .init(runtime_settings.writerProduct())) catch |err| return switch (err) {
        error.RequestPending => requestPending(failure, request.session_id),
        error.WriteFailed, error.PathTooLong => provider.reject(failure, wire.STATUS_CORE_ERROR, "the hand-over request cannot be written", "handoff_unwritable", &.{ .{ .key = "session_id", .value = request.session_id }, .{ .key = "cause", .value = @errorName(err) } }),
    };
    outbox.remember(sent);
    var out = Writer.init();
    defer out.deinit();
    writeRequested(&out, sent, &seen) catch return auth.outOfMemory(failure);
    return out.finish() catch auth.outOfMemory(failure);
}

fn takeBack(outbox: *Outbox, dir: []const u8, id: RequestId) void {
    session_handoff.withdraw(dir, id);
    if (session_handoff.readRequest(dir)) |left| if (left.id.eql(id)) return;
    outbox.forget(id);
}

fn writeRequested(out: *Writer, sent: RequestId, seen: *const Seen) !void {
    try out.raw("{\"outcome\":\"requested\",\"request_id\":");
    try out.string(sent.slice());
    try out.raw(",\"holder\":");
    try seen.write(out);
    try out.raw("}");
}

fn outcome(json: []const u8, failure: *Failure) Error![]u8 {
    return allocator.dupe(u8, json) catch auth.outOfMemory(failure);
}

fn requestPending(failure: *Failure, session_id: []const u8) Error {
    return provider.reject(failure, wire.STATUS_SESSION_HANDOFF_IN_PROGRESS, "the session is already being handed over", "request_pending", &.{.{ .key = "session_id", .value = session_id }});
}

fn unsupported(failure: *Failure, session_id: []const u8) Error {
    return provider.reject(failure, wire.STATUS_INVALID_STATE, "the application using the session does not answer hand-over requests", "handoff_unsupported", &.{.{ .key = "session_id", .value = session_id }});
}

fn holderBusy(failure: *Failure, session_id: []const u8, presence: session_lock.Presence) Error {
    return provider.reject(failure, wire.STATUS_BUSY, "the application using the session is busy with it", "holder_busy", &.{
        .{ .key = "session_id", .value = session_id },
        .{ .key = "phase", .value = @tagName(presence.phase) },
        .{ .key = "busy_reason", .value = busyReason(presence) },
    });
}

test "an outbox keeps the newest requests and forgets the ones that ended" {
    var outbox: Outbox = .{};
    const first = RequestId.gen();
    outbox.remember(first);
    try std.testing.expect(first.isAmong(outbox.snapshot().slice()));
    outbox.forget(first);
    try std.testing.expectEqual(@as(usize, 0), outbox.snapshot().len);
    outbox.remember(first);
    for (0..Outbox.CAPACITY) |_| outbox.remember(RequestId.gen());
    try std.testing.expectEqual(Outbox.CAPACITY, outbox.snapshot().len);
    try std.testing.expect(!first.isAmong(outbox.snapshot().slice()));
}
