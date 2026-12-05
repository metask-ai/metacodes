const std = @import("std");
const wire = @import("metask_agentcore_types");
const auth = @import("auth.zig");
const provider = @import("provider.zig");
const swarm_tools = @import("metacodes-coding").swarm.tools;
const swarm_team = @import("metacodes-coding").swarm.team;
const swarm_mailbox = @import("metacodes-coding").swarm.mailbox;
const SwarmContext = @import("metacodes-coding").swarm.context.SwarmContext;
const SpawnRequest = @import("metacodes-coding").swarm.context.SpawnRequest;

const allocator = std.heap.c_allocator;
const Failure = auth.Failure;
const Error = auth.Error;
const Writer = auth.Writer;

const DeliverRequest = struct {
    to: []const u8,
    text: []const u8,
    summary: ?[]const u8 = null,
};

pub fn deliver(swarm: ?*SwarmContext, request_json: []const u8, failure: *Failure) Error![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const request = try provider.parse(DeliverRequest, arena, request_json, failure);
    const sw = try activeTeam(swarm, failure);
    if (request.to.len == 0 or std.mem.indexOfScalar(u8, request.to, '@') != null)
        return provider.invalid(failure, "invalid_recipient", &.{.{ .key = "to", .value = request.to }});
    if (request.text.len == 0) return provider.invalid(failure, "empty_message", &.{});
    return swarm_tools.sendMessage(allocator, sw, request.to, request.text, request.summary) catch |err| switch (err) {
        error.OutOfMemory => auth.outOfMemory(failure),
        error.UnknownRecipient => provider.reject(failure, wire.STATUS_INVALID_ARGUMENT, "no such teammate in this session's team", "unknown_recipient", &.{.{ .key = "to", .value = request.to }}),
        error.NoActiveTeam => noTeam(failure),
        else => provider.reject(failure, wire.STATUS_CORE_ERROR, "the message was not delivered", "delivery_failed", &.{.{ .key = "cause", .value = @errorName(err) }}),
    };
}

pub fn readInbox(swarm: ?*SwarmContext, failure: *Failure) Error![]u8 {
    const sw = try activeTeam(swarm, failure);
    var inbox_buf: [std.fs.max_path_bytes]u8 = undefined;
    const inbox = swarm_team.inboxPath(sw.state_root, sw.team_sanitized, sw.self_name, &inbox_buf);
    var messages = swarm_mailbox.readUnread(allocator, inbox) catch |err| return switch (err) {
        error.OutOfMemory => auth.outOfMemory(failure),
        else => provider.reject(failure, wire.STATUS_CORE_ERROR, "the inbox cannot be read", "inbox_unreadable", &.{.{ .key = "cause", .value = @errorName(err) }}),
    };
    defer messages.deinit();
    var out = Writer.init();
    defer out.deinit();
    writeInbox(&out, sw.self_name, messages.items.items) catch return auth.outOfMemory(failure);
    return out.finish() catch auth.outOfMemory(failure);
}

/// Hands the Host the lead's oldest pending `SpawnTeammate` request and
/// forgets it, as `{"spawn":{name,prompt,agent_type,effort,model}}`, or
/// `{"spawn":null}` when none is pending. A later request for the same name
/// is a new request.
pub fn takeSpawn(swarm: ?*SwarmContext, failure: *Failure) Error![]u8 {
    const sw = try activeTeam(swarm, failure);
    var taken = sw.popPendingSpawn();
    defer if (taken) |*request| request.deinit(sw.allocator);
    var out = Writer.init();
    defer out.deinit();
    writeTaken(&out, if (taken) |*request| request else null) catch return auth.outOfMemory(failure);
    return out.finish() catch auth.outOfMemory(failure);
}

fn writeTaken(out: *Writer, request: ?*const SpawnRequest) !void {
    try out.raw("{\"spawn\":");
    if (request) |spawn| try swarm_tools.writeSpawnRequest(&out.buf.writer, spawn) else try out.raw("null");
    try out.raw("}");
}

fn activeTeam(swarm: ?*SwarmContext, failure: *Failure) Error!*SwarmContext {
    const sw = swarm orelse return noTeam(failure);
    if (!sw.hasTeam()) return noTeam(failure);
    return sw;
}

fn noTeam(failure: *Failure) Error {
    return provider.reject(failure, wire.STATUS_INVALID_STATE, "the session has no active team", "no_team", &.{});
}

fn writeInbox(out: *Writer, owner: []const u8, messages: []const swarm_mailbox.Message) !void {
    try out.raw("{\"owner\":");
    try out.string(owner);
    try out.raw(",\"messages\":[");
    for (messages, 0..) |m, index| {
        if (index > 0) try out.raw(",");
        try out.raw("{\"from\":");
        try out.string(m.from);
        try out.raw(",\"text\":");
        try out.string(m.text);
        try out.raw(",\"summary\":");
        try out.optionalString(m.summary);
        try out.raw(",\"timestamp\":");
        try out.string(m.timestamp);
        try out.raw(",\"session_id\":");
        try out.optionalString(m.session_id);
        try out.raw(",\"lease_id\":");
        try out.optionalString(m.lease_id);
        try out.raw("}");
    }
    try out.raw("]}");
}
