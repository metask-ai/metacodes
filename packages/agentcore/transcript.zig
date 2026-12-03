const std = @import("std");
const wire = @import("metask_agentcore_types");
const auth = @import("auth.zig");
const provider = @import("provider.zig");
const pfs = @import("platform").fs;
const transcript = @import("metacodes-coding").core.transcript;
const host_injection_meter = @import("metacodes-coding").core.host_injection_meter;
const message = @import("metacodes-kernel").message;
const Conversation = @import("metacodes-kernel").conversation.Conversation;
const SessionId = @import("metacodes-kernel").session_id.SessionId;

const allocator = std.heap.c_allocator;
const Failure = auth.Failure;
const Error = auth.Error;
const Writer = auth.Writer;

const DEFAULT_PAGE: usize = 100;
const MAX_PAGE: usize = 1000;

const ListRequest = struct {
    cwd: []const u8,
};

const ResolveRequest = struct {
    cwd: []const u8,
    query: []const u8,
};

const ReadRequest = struct {
    cwd: []const u8,
    session_id: []const u8,
    offset: usize = 0,
    limit: usize = DEFAULT_PAGE,
};

pub fn listSessions(request_json: []const u8, failure: *Failure) Error![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const request = try provider.parse(ListRequest, arena, request_json, failure);
    try requireCwd(request.cwd, failure);
    const root = try stateRoot(failure);
    const sessions = transcript.listSessions(request.cwd, root, arena) catch return unreadable(failure);
    const project_dir = transcript.projectDir(arena, root, request.cwd) catch return auth.outOfMemory(failure);
    var out = Writer.init();
    defer out.deinit();
    writeList(&out, project_dir, sessions) catch return auth.outOfMemory(failure);
    return out.finish() catch auth.outOfMemory(failure);
}

pub fn resolveSessionId(request_json: []const u8, failure: *Failure) Error![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const request = try provider.parse(ResolveRequest, arena, request_json, failure);
    try requireCwd(request.cwd, failure);
    const root = try stateRoot(failure);
    const sessions = transcript.listSessions(request.cwd, root, arena) catch return unreadable(failure);
    const entry = transcript.findSession(sessions, request.query) orelse
        return provider.reject(failure, wire.STATUS_INVALID_ARGUMENT, "no saved session in this directory matches the query", "no_matching_session", &.{.{ .key = "query", .value = request.query }});
    var out = Writer.init();
    defer out.deinit();
    writeEntry(&out, entry.*) catch return auth.outOfMemory(failure);
    return out.finish() catch auth.outOfMemory(failure);
}

pub fn readMessages(request_json: []const u8, failure: *Failure) Error![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const request = try provider.parse(ReadRequest, arena, request_json, failure);
    try requireCwd(request.cwd, failure);
    const root = try stateRoot(failure);
    if (request.limit == 0 or request.limit > MAX_PAGE) return provider.invalid(failure, "invalid_limit", &.{});
    const id = SessionId.fromSlice(request.session_id) orelse return sessionNotFound(failure, request.session_id);
    if (std.mem.eql(u8, &id.bytes, &SessionId.single.bytes)) return sessionNotFound(failure, request.session_id);
    const dir = transcript.sessionDir(arena, root, request.cwd, id) catch return auth.outOfMemory(failure);

    const file = std.fmt.allocPrintSentinel(arena, "{s}/transcript.jsonl", .{dir}, 0) catch return auth.outOfMemory(failure);
    if (!pfs.exists(file.ptr)) return sessionNotFound(failure, request.session_id);

    var conversation = Conversation.init(allocator);
    defer conversation.deinit();
    transcript.loadTranscript(&conversation, dir, allocator) catch |err| return switch (err) {
        error.OpenFailed => sessionNotFound(failure, request.session_id),
        error.OutOfMemory => auth.outOfMemory(failure),
        else => provider.reject(failure, wire.STATUS_CORE_ERROR, "the saved session cannot be read", "transcript_unreadable", &.{ .{ .key = "session_id", .value = request.session_id }, .{ .key = "cause", .value = @errorName(err) } }),
    };

    var out = Writer.init();
    defer out.deinit();
    writePage(&out, &conversation, request) catch return auth.outOfMemory(failure);
    return out.finish() catch auth.outOfMemory(failure);
}

fn stateRoot(failure: *Failure) Error!transcript.StateRoot {
    return .{ .path = try auth.resolvedRoot(failure) };
}

fn requireCwd(cwd: []const u8, failure: *Failure) Error!void {
    if (cwd.len == 0 or !std.fs.path.isAbsolute(cwd))
        return provider.invalid(failure, "invalid_cwd", &.{.{ .key = "cwd", .value = cwd }});
}

fn unreadable(failure: *Failure) Error {
    return auth.refuse(failure, wire.STATUS_CORE_ERROR, "the saved sessions cannot be listed");
}

fn sessionNotFound(failure: *Failure, session_id: []const u8) Error {
    return provider.reject(failure, wire.STATUS_INVALID_ARGUMENT, "no saved session with this id in this directory", "session_not_found", &.{.{ .key = "session_id", .value = session_id }});
}

fn writeList(out: *Writer, project_dir: []const u8, sessions: []const transcript.SessionListEntry) !void {
    try out.raw("{\"project_dir\":");
    try out.string(project_dir);
    try out.raw(",\"sessions\":[");
    for (sessions, 0..) |entry, index| {
        if (index > 0) try out.raw(",");
        try writeEntry(out, entry);
    }
    try out.raw("]}");
}

fn writeEntry(out: *Writer, entry: transcript.SessionListEntry) !void {
    try out.raw("{\"session_id\":");
    try out.string(entry.id);
    try out.raw(",\"title\":");
    try out.string(entry.title);
    try out.raw(",\"model\":");
    try out.string(entry.model);
    try out.raw(",\"last_modified_ns\":");
    try out.number(entry.last_modified_ns);
    try out.raw(",\"message_count\":");
    try out.number(entry.message_count);
    try out.raw("}");
}

fn writePage(out: *Writer, conversation: *const Conversation, request: ReadRequest) !void {
    const messages = conversation.messages.items;
    const start = @min(request.offset, messages.len);
    const end = @min(start + request.limit, messages.len);
    try out.raw("{\"session_id\":");
    try out.string(request.session_id);
    try out.raw(",\"total\":");
    try out.number(messages.len);
    try out.raw(",\"offset\":");
    try out.number(start);
    try out.raw(",\"next_offset\":");
    try out.optionalNumber(if (end < messages.len) end else null);
    try out.raw(",\"compact_boundary\":");
    try out.number(conversation.activeStart());
    try out.raw(",\"compact_summary\":");
    try out.optionalString(conversation.compact_summary);
    try out.raw(",\"messages\":[");
    for (messages[start..end], start..) |m, index| {
        if (index > start) try out.raw(",");
        try writeMessage(out, m, index);
    }
    try out.raw("]}");
}

fn writeMessage(out: *Writer, m: message.Message, index: usize) !void {
    try out.raw("{\"index\":");
    try out.number(index);
    try out.raw(",\"role\":");
    try out.string(@tagName(m.role));
    try out.raw(",\"origin\":");
    try out.string(@tagName(m.origin));
    try out.raw(",\"blocks\":[");
    for (m.blocks, 0..) |block, block_index| {
        if (block_index > 0) try out.raw(",");
        try writeBlock(out, m, block);
    }
    try out.raw("]}");
}

fn writeBlock(out: *Writer, m: message.Message, block: message.Block) !void {
    switch (block) {
        .text => |text| {
            try out.raw("{\"type\":\"text\",\"text\":");
            try out.string(text);
            try out.raw(",\"host_injected\":");
            try out.boolean(host_injection_meter.isHostText(m, text));
        },
        .tool_use => |use| {
            try out.raw("{\"type\":\"tool_use\",\"id\":");
            try out.string(use.id);
            try out.raw(",\"name\":");
            try out.string(use.name);
            try out.raw(",\"input\":");
            try out.string(use.input);
        },
        .tool_result => |result| {
            try out.raw("{\"type\":\"tool_result\",\"tool_use_id\":");
            try out.string(result.tool_use_id);
            try out.raw(",\"content\":");
            try out.string(result.content);
            try out.raw(",\"is_error\":");
            try out.boolean(result.is_error);
        },
        .thinking => |thinking| {
            try out.raw("{\"type\":\"thinking\",\"thinking\":");
            try out.string(thinking);
        },
        .image => |image| {
            try out.raw("{\"type\":\"image\",\"media_type\":");
            try out.string(image.media_type);
            try out.raw(",\"data\":");
            try out.string(image.data);
        },
        .reasoning_item => |item| {
            try out.raw("{\"type\":\"reasoning_item\",\"model\":");
            try out.string(item.model);
        },
    }
    try out.raw("}");
}
