const std = @import("std");
const wire = @import("metask_agentcore_types");
const auth = @import("auth.zig");
const provider = @import("provider.zig");
const host_path = @import("host_path.zig");
const runtime_settings = @import("runtime_settings.zig");
const pfs = @import("platform").fs;
const pdir = @import("platform").dir;
const transcript = @import("metacodes-coding").core.transcript;
const state_root_mod = @import("metacodes-base").util.state_root;
const session_import = @import("metacodes-coding").core.session_import;
const session_bundle = @import("metacodes-coding").core.session_bundle;
const skill_catalog_handles = @import("skill_catalog_handles.zig");
const host_injection_meter = @import("metacodes-coding").core.host_injection_meter;
const message = @import("metacodes-kernel").message;
const Conversation = @import("metacodes-kernel").conversation.Conversation;
const SessionId = @import("metacodes-kernel").session_id.SessionId;
const AgentRuntime = @import("core_imports.zig").agent_session.AgentRuntime;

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

const ImportRequest = struct {
    cwd: []const u8,
    source: []const u8,
    path: []const u8,
    report_id: ?[]const u8 = null,
};

const ExportRequest = struct {
    cwd: []const u8,
    session_id: []const u8,
    dest_dir: []const u8,
};

const DeleteRequest = struct {
    cwd: []const u8,
    session_id: []const u8,
};

pub fn importSession(request_json: []const u8, failure: *Failure) Error![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var request = try provider.parse(ImportRequest, arena, request_json, failure);
    request.path = try host_path.fromJson(arena, failure, "path", request.path);
    const cwd = try canonicalCwd(arena, request.cwd, failure);
    const saved = std.mem.eql(u8, request.source, session_bundle.source_name);
    const foreign: ?session_import.Source = if (saved) null else session_import.Source.fromName(request.source) orelse
        return provider.invalid(failure, "invalid_source", &.{.{ .key = "source", .value = request.source }});
    if (foreign != null and request.report_id != null)
        return provider.invalid(failure, "report_id_unsupported", &.{.{ .key = "source", .value = request.source }});
    if (request.path.len == 0 or !std.fs.path.isAbsolute(request.path))
        return provider.invalid(failure, "invalid_path", &.{.{ .key = "path", .value = request.path }});
    const root = try stateRoot(failure);
    const writer_product = runtime_settings.writerProduct();
    const imported = (if (foreign) |source|
        session_import.importFileWithProduct(allocator, root, cwd.canonical, source, request.path, writer_product)
    else
        session_bundle.restoreWithProduct(allocator, root, cwd.canonical, request.path, request.report_id, writer_product)) catch |err| return switch (err) {
        error.OutOfMemory => auth.outOfMemory(failure),
        error.InvalidReportId => provider.invalid(failure, "invalid_report_id", &.{.{ .key = "report_id", .value = request.report_id orelse "" }}),
        error.FileNotReadable => importRefused(failure, "the session file cannot be read", "file_not_readable", request),
        error.SessionFileTooLarge => importRefused(failure, "the session file is larger than 256 MiB", "file_too_large", request),
        error.InvalidSession => importRefused(failure, "the file is not a session this source writes", "not_a_session", request),
        error.EmptySession => importRefused(failure, "the session holds no messages", "empty_session", request),
        error.SessionTooLarge => importRefused(failure, "the session is larger than a saved session can be (16 MiB per message, 128 MiB in all)", "session_too_large", request),
        error.UnsupportedTranscriptFormat => unsupportedImportRefused(arena, failure, request),
        else => provider.reject(failure, wire.STATUS_CORE_ERROR, "the imported session cannot be saved", "transcript_unwritable", &.{.{ .key = "cause", .value = @errorName(err) }}),
    };
    const sessions = transcript.listSessions(cwd.canonical, root, arena) catch return unreadable(failure);
    const entry = transcript.findSession(sessions, imported.id.bytes[0..]) orelse return unreadable(failure);
    var out = Writer.init();
    defer out.deinit();
    writeEntry(&out, entry.*) catch return auth.outOfMemory(failure);
    return out.finish() catch auth.outOfMemory(failure);
}

fn importRefused(failure: *Failure, text: []const u8, kind: []const u8, request: ImportRequest) Error {
    return provider.reject(failure, wire.STATUS_INVALID_ARGUMENT, text, kind, &.{ .{ .key = "source", .value = request.source }, .{ .key = "path", .value = request.path } });
}

fn unsupportedImportRefused(arena: std.mem.Allocator, failure: *Failure, request: ImportRequest) Error {
    const info: transcript.FormatInfo = if (std.fs.path.dirname(request.path)) |dir|
        transcript.readFormatInfo(dir, arena) catch .{ .format_version = transcript.FORMAT_VERSION + 1 }
    else
        .{ .format_version = transcript.FORMAT_VERSION + 1 };
    const msg = transcript.formatUnsupportedDiagnostic(arena, info) catch "saved session uses a newer format version than this build supports; upgrade before continuing";
    const fmt_ver = std.fmt.allocPrint(arena, "{d}", .{info.format_version}) catch "2";
    const max_ver = std.fmt.allocPrint(arena, "{d}", .{transcript.FORMAT_VERSION}) catch "1";
    return provider.reject(
        failure,
        wire.STATUS_TRANSCRIPT_FORMAT_UNSUPPORTED,
        msg,
        "unsupported_transcript_format",
        &.{
            .{ .key = "source", .value = request.source },
            .{ .key = "path", .value = request.path },
            .{ .key = "format_version", .value = fmt_ver },
            .{ .key = "max_supported_format_version", .value = max_ver },
            .{ .key = "writer_product", .value = info.writer_product },
            .{ .key = "kernel_version", .value = info.kernel_version },
        },
    );
}

pub fn listSessions(request_json: []const u8, failure: *Failure) Error![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const request = try provider.parse(ListRequest, arena, request_json, failure);
    const cwd = try canonicalCwd(arena, request.cwd, failure);
    const root = try stateRoot(failure);
    const sessions = transcript.listSessionsMerged(cwd.raw, root, legacyRoot(), arena) catch return unreadable(failure);
    const project_dir = transcript.projectDir(arena, root, cwd.canonical) catch return auth.outOfMemory(failure);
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
    const cwd = try canonicalCwd(arena, request.cwd, failure);
    const root = try stateRoot(failure);
    const sessions = transcript.listSessionsMerged(cwd.raw, root, legacyRoot(), arena) catch return unreadable(failure);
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
    const cwd = try canonicalCwd(arena, request.cwd, failure);
    const root = try stateRoot(failure);
    if (request.limit == 0 or request.limit > MAX_PAGE) return provider.invalid(failure, "invalid_limit", &.{});
    const id = SessionId.fromSlice(request.session_id) orelse return sessionNotFound(failure, request.session_id);
    if (std.mem.eql(u8, &id.bytes, &SessionId.single.bytes)) return sessionNotFound(failure, request.session_id);
    const found = (transcript.resolveExistingSessionDirWithLegacyRoot(arena, root, legacyRoot(), cwd.raw, id) catch return auth.outOfMemory(failure)) orelse
        return sessionNotFound(failure, request.session_id);
    const dir = found.path;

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
    writePage(&out, arena, &conversation, request) catch return auth.outOfMemory(failure);
    return out.finish() catch auth.outOfMemory(failure);
}

pub fn deleteSession(core_runtime: *AgentRuntime, request_json: []const u8, failure: *Failure) Error![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const request = try provider.parse(DeleteRequest, arena, request_json, failure);
    const cwd = try canonicalCwd(arena, request.cwd, failure);
    const root = try stateRoot(failure);
    const id = SessionId.fromSlice(request.session_id) orelse return sessionNotFound(failure, request.session_id);
    if (std.mem.eql(u8, &id.bytes, &SessionId.single.bytes)) return sessionNotFound(failure, request.session_id);

    const reserved = core_runtime.tryReserveSessionId(id) catch |err| return switch (err) {
        error.OutOfMemory => auth.outOfMemory(failure),
        error.RuntimeUnavailable => auth.refuse(failure, wire.STATUS_INVALID_STATE, "the runtime is no longer active"),
    };
    if (!reserved) {
        return provider.reject(
            failure,
            wire.STATUS_LOGICAL_SESSION_CONFLICT,
            "the session is currently open in this runtime",
            "session_open",
            &.{.{ .key = "session_id", .value = request.session_id }},
        );
    }
    defer core_runtime.releaseSessionIdReservation(id);

    const outcome = transcript.deleteSessionEverywhere(arena, root, legacyRoot(), cwd.raw, id) catch |err| return switch (err) {
        error.NotFound => sessionNotFound(failure, request.session_id),
        error.OutOfMemory => auth.outOfMemory(failure),
        error.SessionOpen => provider.reject(
            failure,
            wire.STATUS_LOGICAL_SESSION_CONFLICT,
            "the session is currently open in another process",
            "session_open",
            &.{.{ .key = "session_id", .value = request.session_id }},
        ),
        else => provider.reject(
            failure,
            wire.STATUS_CORE_ERROR,
            "the saved session cannot be deleted",
            "transcript_delete_failed",
            &.{ .{ .key = "session_id", .value = request.session_id }, .{ .key = "cause", .value = @errorName(err) } },
        ),
    };

    var out = Writer.init();
    defer out.deinit();
    writeDeleted(&out, request.session_id, outcome.legacy_retained) catch return auth.outOfMemory(failure);
    return out.finish() catch auth.outOfMemory(failure);
}

pub fn exportSession(request_json: []const u8, failure: *Failure) Error![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var request = try provider.parse(ExportRequest, arena, request_json, failure);
    request.dest_dir = try host_path.fromJson(arena, failure, "dest_dir", request.dest_dir);
    const cwd = try canonicalCwd(arena, request.cwd, failure);
    const root = try stateRoot(failure);
    const id = SessionId.fromSlice(request.session_id) orelse return sessionNotFound(failure, request.session_id);
    if (std.mem.eql(u8, &id.bytes, &SessionId.single.bytes)) return sessionNotFound(failure, request.session_id);
    if (!isExistingDir(arena, request.dest_dir))
        return provider.invalid(failure, "invalid_dest_dir", &.{.{ .key = "dest_dir", .value = request.dest_dir }});
    const found = (transcript.resolveExistingSessionDirWithLegacyRoot(arena, root, legacyRoot(), cwd.raw, id) catch return auth.outOfMemory(failure)) orelse
        return sessionNotFound(failure, request.session_id);
    const dir = found.path;

    var bundle = session_bundle.collect(allocator, dir) catch |err| return switch (err) {
        error.OutOfMemory => auth.outOfMemory(failure),
        else => provider.reject(failure, wire.STATUS_CORE_ERROR, "the saved session cannot be read", "transcript_unreadable", &.{ .{ .key = "session_id", .value = request.session_id }, .{ .key = "cause", .value = @errorName(err) } }),
    };
    defer bundle.deinit(allocator);
    if (!bundle.has(session_bundle.transcript_name)) return sessionNotFound(failure, request.session_id);

    session_bundle.writeNew(allocator, &bundle, request.dest_dir) catch |err| return switch (err) {
        error.OutOfMemory => auth.outOfMemory(failure),
        error.DestinationOccupied => provider.reject(failure, wire.STATUS_INVALID_ARGUMENT, "dest_dir already holds a session file; an export never replaces one", "dest_dir_occupied", &.{.{ .key = "dest_dir", .value = request.dest_dir }}),
        error.WriteFailed => provider.reject(failure, wire.STATUS_CORE_ERROR, "the session files cannot be written to dest_dir", "export_unwritable", &.{.{ .key = "dest_dir", .value = request.dest_dir }}),
    };

    var out = Writer.init();
    defer out.deinit();
    writeExported(&out, request, &bundle) catch return auth.outOfMemory(failure);
    return out.finish() catch auth.outOfMemory(failure);
}

fn isExistingDir(arena: std.mem.Allocator, path: []const u8) bool {
    if (path.len == 0 or !std.fs.path.isAbsolute(path)) return false;
    const path_z = arena.dupeZ(u8, path) catch return false;
    var listing = pdir.open(path_z.ptr) orelse return false;
    pdir.close(&listing);
    return true;
}

fn writeExported(out: *Writer, request: ExportRequest, bundle: *const session_bundle.Bundle) !void {
    try out.raw("{\"session_id\":");
    try out.string(request.session_id);
    try out.raw(",\"dest_dir\":");
    try out.string(request.dest_dir);
    try out.raw(",\"total_bytes\":");
    try out.number(bundle.totalBytes());
    try out.raw(",\"files\":[");
    for (bundle.files, 0..) |file, index| {
        if (index > 0) try out.raw(",");
        try out.raw("{\"name\":");
        try out.string(file.name);
        try out.raw(",\"bytes\":");
        try out.number(file.redacted.text.len);
        try out.raw(",\"masked_lines\":");
        try out.number(file.redacted.hit_lines.len);
        try out.raw("}");
    }
    try out.raw("]}");
}

fn stateRoot(failure: *Failure) Error!transcript.StateRoot {
    return .{ .path = try auth.resolvedSessionsRoot(failure) };
}

fn legacyRoot() ?transcript.StateRoot {
    const legacy = state_root_mod.legacySessionsRoot() orelse return null;
    return .{ .path = legacy };
}

const CwdPair = struct {
    canonical: []const u8,
    raw: []const u8,
};

fn canonicalCwd(arena: std.mem.Allocator, host_cwd: []const u8, failure: *Failure) Error!CwdPair {
    const cwd = try host_path.fromJson(arena, failure, "cwd", host_cwd);
    if (cwd.len == 0 or !std.fs.path.isAbsolute(cwd))
        return provider.invalid(failure, "invalid_cwd", &.{.{ .key = "cwd", .value = cwd }});
    const workspace = skill_catalog_handles.CanonicalWorkspace.init(arena, cwd, cwd) catch |err| return switch (err) {
        error.OutOfMemory => auth.outOfMemory(failure),
        else => provider.invalid(failure, "invalid_cwd", &.{.{ .key = "cwd", .value = cwd }}),
    };
    const root_z = arena.dupeZ(u8, workspace.root) catch return auth.outOfMemory(failure);
    var listing = pdir.open(root_z.ptr) orelse
        return provider.invalid(failure, "invalid_cwd", &.{.{ .key = "cwd", .value = cwd }});
    pdir.close(&listing);
    const canonical = transcript.canonicalSessionCwd(arena, cwd) catch |err| return switch (err) {
        error.OutOfMemory => auth.outOfMemory(failure),
        error.InvalidCwd => provider.invalid(failure, "invalid_cwd", &.{.{ .key = "cwd", .value = cwd }}),
    };
    return .{ .canonical = canonical, .raw = cwd };
}

fn unreadable(failure: *Failure) Error {
    return auth.refuse(failure, wire.STATUS_CORE_ERROR, "the saved sessions cannot be listed");
}

fn sessionNotFound(failure: *Failure, session_id: []const u8) Error {
    return provider.reject(failure, wire.STATUS_INVALID_ARGUMENT, "no saved session with this id in this directory", "session_not_found", &.{.{ .key = "session_id", .value = session_id }});
}

fn writeDeleted(out: *Writer, session_id: []const u8, legacy_retained: ?[]const u8) !void {
    try out.raw("{\"session_id\":");
    try out.string(session_id);
    try out.raw(",\"deleted\":true");
    if (legacy_retained) |path| {
        try out.raw(",\"legacy_retained\":");
        try out.string(path);
    }
    try out.raw("}");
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
    try out.raw(",\"format_version\":");
    try out.number(entry.format_version);
    try out.raw(",\"writer_product\":");
    try out.string(entry.writer_product);
    try out.raw(",\"kernel_version\":");
    try out.string(entry.kernel_version);
    try out.raw("}");
}

fn writePage(out: *Writer, arena: std.mem.Allocator, conversation: *const Conversation, request: ReadRequest) !void {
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
        try writeMessage(out, arena, m, index);
    }
    try out.raw("]}");
}

fn writeMessage(out: *Writer, arena: std.mem.Allocator, m: message.Message, index: usize) !void {
    try out.raw("{\"index\":");
    try out.number(index);
    try out.raw(",\"role\":");
    try out.string(@tagName(m.role));
    try out.raw(",\"origin\":");
    try out.string(if (m.unknown_origin.len > 0) m.unknown_origin else @tagName(m.origin));
    try out.raw(",\"blocks\":[");
    for (m.blocks, 0..) |block, block_index| {
        if (block_index > 0) try out.raw(",");
        try writeBlock(out, arena, m, block, block_index);
    }
    try out.raw("]");
    try writeExtraMembers(out, arena, m.extra_json, &.{ "index", "role", "origin", "blocks" });
    try out.raw("}");
}

fn writeBlock(out: *Writer, arena: std.mem.Allocator, m: message.Message, block: message.Block, block_index: usize) !void {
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
        .unknown => |raw| {
            try out.raw(raw);
            return;
        },
    }
    const skip_keys: []const []const u8 = switch (block) {
        .text => &.{ "type", "text", "host_injected" },
        .tool_use => &.{ "type", "id", "name", "input" },
        .tool_result => &.{ "type", "tool_use_id", "content", "is_error" },
        .thinking => &.{ "type", "thinking" },
        .image => &.{ "type", "media_type", "data" },
        .reasoning_item => &.{ "type", "model" },
        .unknown => &.{},
    };
    if (m.blockExtraJson(block_index)) |extra| {
        try writeExtraMembers(out, arena, extra, skip_keys);
    }
    try out.raw("}");
}

fn writeExtraMembers(out: *Writer, arena: std.mem.Allocator, raw_members: []const u8, skip_keys: []const []const u8) !void {
    const trimmed = std.mem.trim(u8, raw_members, " \t\r\n");
    if (trimmed.len == 0) return;
    const wrapped = try std.fmt.allocPrint(arena, "{{{s}}}", .{trimmed});
    var scanner = std.json.Scanner.initCompleteInput(arena, wrapped);
    defer scanner.deinit();
    if ((scanner.next() catch return) != .object_begin) return;
    while (true) {
        const next_type = scanner.peekNextTokenType() catch return;
        if (next_type == .object_end) break;
        if (next_type != .string) return;
        const key_start = scanner.cursor;
        const key_tok = scanner.nextAlloc(arena, .alloc_if_needed) catch return;
        const key_end = scanner.cursor;
        const key_raw = std.mem.trim(u8, wrapped[key_start..key_end], " \t\r\n");
        const key_str: []const u8 = switch (key_tok) {
            .string => |s| s,
            .allocated_string => |s| s,
            else => return,
        };
        var val_start = scanner.cursor;
        while (val_start < wrapped.len and (wrapped[val_start] == ' ' or wrapped[val_start] == '\t' or wrapped[val_start] == '\r' or wrapped[val_start] == '\n' or wrapped[val_start] == ':')) : (val_start += 1) {}
        scanner.skipValue() catch return;
        const val_raw = std.mem.trim(u8, wrapped[val_start..scanner.cursor], " \t\r\n");
        var skip = false;
        for (skip_keys) |k| {
            if (std.mem.eql(u8, key_str, k)) {
                skip = true;
                break;
            }
        }
        if (skip) continue;
        try out.raw(",");
        try out.raw(key_raw);
        try out.raw(":");
        try out.raw(val_raw);
    }
}

test "agentcore transcript resolves legacy symlink hash and transitional legacy root" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];

    const real_work = try std.fmt.allocPrint(a, "{s}/real-proj", .{base});
    defer a.free(real_work);
    const link_work = try std.fmt.allocPrint(a, "{s}/link-proj", .{base});
    defer a.free(link_work);
    const new_sessions = try std.fmt.allocPrint(a, "{s}/metask-sessions", .{base});
    defer a.free(new_sessions);
    const old_state = try std.fmt.allocPrint(a, "{s}/old-state", .{base});
    defer a.free(old_state);

    const util_fs = @import("metacodes-base").util.fs;
    try util_fs.mkdirParents(real_work);
    try util_fs.mkdirParents(new_sessions);
    try util_fs.mkdirParents(old_state);
    try tmp.dir.symLink(std.testing.io, real_work, "link-proj", .{ .is_directory = true });

    const legacy_hash = transcript.hashCwd(link_work);
    const sid_legacy_hash = transcript.genSessionId();
    const legacy_hash_dir = try transcript.sessionDirForHash(a, .{ .path = new_sessions }, legacy_hash[0..], sid_legacy_hash);
    defer a.free(legacy_hash_dir);
    try util_fs.mkdirParents(legacy_hash_dir);
    {
        const mp = try std.fmt.allocPrintSentinel(a, "{s}/meta.json", .{legacy_hash_dir}, 0);
        defer a.free(mp);
        const fd = pfs.open(mp.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o600);
        try std.testing.expect(fd >= 0);
        defer pfs.close(fd);
        try std.testing.expect(pfs.writeAll(fd, "{\"format_version\":1,\"writer_product\":\"metacodes\",\"model\":\"m\",\"last_modified_ns\":200,\"message_count\":1,\"title_guess\":\"legacy-hash\",\"compact_boundary\":0,\"compact_summary\":null}\n"));
        const tp = try std.fmt.allocPrintSentinel(a, "{s}/transcript.jsonl", .{legacy_hash_dir}, 0);
        defer a.free(tp);
        const tfd = pfs.open(tp.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o600);
        try std.testing.expect(tfd >= 0);
        defer pfs.close(tfd);
        try std.testing.expect(pfs.writeAll(tfd, "{\"role\":\"user\",\"blocks\":[{\"type\":\"text\",\"text\":\"legacy-hash\"}]}\n"));
    }

    const sid_old_root = transcript.genSessionId();
    const old_root_dir = try transcript.sessionDir(a, .{ .path = old_state }, real_work, sid_old_root);
    defer a.free(old_root_dir);
    try util_fs.mkdirParents(old_root_dir);
    {
        const mp = try std.fmt.allocPrintSentinel(a, "{s}/meta.json", .{old_root_dir}, 0);
        defer a.free(mp);
        const fd = pfs.open(mp.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o600);
        try std.testing.expect(fd >= 0);
        defer pfs.close(fd);
        try std.testing.expect(pfs.writeAll(fd, "{\"format_version\":1,\"writer_product\":\"metacodes\",\"model\":\"m\",\"last_modified_ns\":100,\"message_count\":1,\"title_guess\":\"old-root\",\"compact_boundary\":0,\"compact_summary\":null}\n"));
        const tp = try std.fmt.allocPrintSentinel(a, "{s}/transcript.jsonl", .{old_root_dir}, 0);
        defer a.free(tp);
        const tfd = pfs.open(tp.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o600);
        try std.testing.expect(tfd >= 0);
        defer pfs.close(tfd);
        try std.testing.expect(pfs.writeAll(tfd, "{\"role\":\"user\",\"blocks\":[{\"type\":\"text\",\"text\":\"old-root\"}]}\n"));
    }

    state_root_mod.resetForTest();
    defer state_root_mod.resetForTest();
    try state_root_mod.setFlagOverride(old_state);
    try state_root_mod.setSessionsFlagOverride(new_sessions);
    try state_root_mod.setLegacySessionsRoot(old_state);

    var req_buf: [std.fs.max_path_bytes + 64]u8 = undefined;
    const list_req = try std.fmt.bufPrint(&req_buf, "{{\"cwd\":\"{s}\"}}", .{link_work});
    var failure: Failure = undefined;
    const list_json = try listSessions(list_req, &failure);
    defer allocator.free(list_json);
    try std.testing.expect(std.mem.indexOf(u8, list_json, sid_legacy_hash.asSlice()) != null);
    try std.testing.expect(std.mem.indexOf(u8, list_json, sid_old_root.asSlice()) != null);

    var read_buf: [std.fs.max_path_bytes + 128]u8 = undefined;
    const read_req = try std.fmt.bufPrint(&read_buf, "{{\"cwd\":\"{s}\",\"session_id\":\"{s}\"}}", .{ link_work, sid_old_root.asSlice() });
    const read_json = try readMessages(read_req, &failure);
    defer allocator.free(read_json);
    try std.testing.expect(std.mem.indexOf(u8, read_json, "old-root") != null);

    var runtime = try AgentRuntime.create(a, .{});
    defer runtime.destroy() catch {};
    const del_req = try std.fmt.bufPrint(&read_buf, "{{\"cwd\":\"{s}\",\"session_id\":\"{s}\"}}", .{ link_work, sid_legacy_hash.asSlice() });
    const del_json = try deleteSession(runtime, del_req, &failure);
    defer allocator.free(del_json);
    try std.testing.expect(std.mem.indexOf(u8, del_json, "\"deleted\":true") != null);
    try std.testing.expect((try transcript.resolveExistingSessionDir(a, .{ .path = new_sessions }, link_work, sid_legacy_hash)) == null);
}
