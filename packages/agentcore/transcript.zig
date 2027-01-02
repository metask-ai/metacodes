const std = @import("std");
const wire = @import("metask_agentcore_types");
const auth = @import("auth.zig");
const session_copies = @import("session_copies.zig");
const provider = @import("provider.zig");
const host_path = @import("host_path.zig");
const runtime_settings = @import("runtime_settings.zig");
const pfs = @import("platform").fs;
const pdir = @import("platform").dir;
const transcript = @import("metacodes-coding").core.transcript;
const content_id = @import("metacodes-coding").core.content_id;
const json = @import("core_imports.zig").json;
const session_query = @import("metacodes-coding").core.session_query;
const session_migrate = @import("metacodes-coding").core.session_migrate;
const state_root_mod = @import("metacodes-base").util.state_root;
const session_import = @import("metacodes-coding").core.session_import;
const session_bundle = @import("metacodes-coding").core.session_bundle;
const skill_catalog_handles = @import("skill_catalog_handles.zig");
const host_injection_meter = @import("metacodes-coding").core.host_injection_meter;
const context_blocks = @import("metacodes-coding").core.context_blocks;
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
    cwd: ?[]const u8 = null,
    scope: []const u8 = "project",
    query: []const u8 = "",
    match_mode: []const u8 = "picker",
    source: []const u8 = "all",
    sort: []const u8 = "updated_desc",
    include_archived: bool = false,
    modified_after_ms: ?i64 = null,
    modified_before_ms: ?i64 = null,
    only_archived: ?bool = null,
    limit: ?usize = null,
};

const ResolveRequest = struct {
    cwd: []const u8,
    query: []const u8 = "",
    latest: bool = false,
    include_archived: bool = false,
};

const RenameRequest = struct {
    cwd: []const u8,
    session_id: []const u8,
    custom_title: []const u8,
};

const SetArchivedRequest = struct {
    cwd: []const u8,
    session_id: []const u8,
    archived: bool,
};

const MigrateCwdEntry = struct {
    session_id: []const u8,
    cwd: []const u8,
};

const MigrateRequest = struct {
    source_state_dir: []const u8,
    legacy_blobs_only: bool = false,
    session_cwd_map: []const MigrateCwdEntry = &.{},
    dry_run: bool = false,
};

const ReadRequest = struct {
    cwd: []const u8,
    session_id: []const u8,
    offset: usize = 0,
    limit: usize = DEFAULT_PAGE,
    include_image_data: bool = true,
};

const ImportRequest = struct {
    cwd: []const u8,
    source: []const u8,
    path: []const u8,
    report_id: ?[]const u8 = null,
    copy_id: ?[]const u8 = null,
};

const ExportRequest = struct {
    cwd: []const u8,
    session_id: []const u8,
    dest_dir: []const u8,
};

const DeleteRequest = struct {
    cwd: []const u8,
    session_id: []const u8,
    expected_content_id: ?[]const u8 = null,
};

pub fn importSession(copies: *session_copies.ActiveCopies, request_json: []const u8, failure: *Failure) Error![]u8 {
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
    var active: session_copies.ActiveCopies.Active = .{ .copies = copies, .id = request.copy_id orelse "" };
    if (request.copy_id) |id| {
        if (!session_copies.isCopyId(id)) return session_copies.invalidCopyId(failure, id);
        copies.begin(&active) catch return provider.invalid(failure, "copy_id_in_use", &.{.{ .key = "copy_id", .value = id }});
    }
    defer if (request.copy_id != null) copies.end(&active);
    const root = try stateRoot(failure);
    const writer_product = runtime_settings.writerProduct();
    var tool_results: ?session_migrate.ToolResultsCopied = null;
    const imported_id = (if (foreign) |source|
        importForeign(root, cwd.canonical, source, request.path, writer_product)
    else
        copySaved(arena, root, cwd.canonical, &request, writer_product, if (request.copy_id != null) active.observer() else null, &tool_results)) catch |err| return switch (err) {
        error.OutOfMemory => auth.outOfMemory(failure),
        error.InvalidReportId => provider.invalid(failure, "invalid_report_id", &.{.{ .key = "report_id", .value = request.report_id orelse "" }}),
        error.FileNotReadable => importRefused(failure, "the session file cannot be read", "file_not_readable", request),
        error.SessionFileTooLarge => importRefused(failure, "the session file is larger than 256 MiB", "file_too_large", request),
        error.InvalidSession => importRefused(failure, "the file is not a session this source writes", "not_a_session", request),
        error.EmptySession => importRefused(failure, "the session holds no messages", "empty_session", request),
        error.SessionTooLarge => importRefused(failure, if (foreign != null) "the session is larger than a saved session can be (128 MiB in all, 16 MiB for one text, tool input or result)" else "the session is larger than a saved session can be (128 MiB)", "session_too_large", request),
        error.UnsupportedTranscriptFormat => unsupportedImportRefused(arena, failure, request),
        error.NoSpace => insufficientSpace(failure),
        else => provider.reject(failure, wire.STATUS_CORE_ERROR, "the imported session cannot be saved", "transcript_unwritable", &.{.{ .key = "cause", .value = @errorName(err) }}),
    };
    var entry: transcript.SessionListEntry = undefined;
    var label_info: session_query.DisplayLabelInfo = undefined;
    if (transcript.listSessionsMerged(cwd.raw, root, legacyRoot(), arena)) |sessions| {
        if (findDisplayLabelForSession(arena, sessions, imported_id.bytes[0..]) catch return auth.outOfMemory(failure)) |found| {
            entry = sessions[found.entry_index];
            label_info = found;
        } else {
            entry = try importedFallbackEntry(arena, root, cwd.canonical, imported_id.bytes[0..]);
            label_info = fallbackDisplayLabel(entry);
        }
    } else |_| {
        entry = try importedFallbackEntry(arena, root, cwd.canonical, imported_id.bytes[0..]);
        label_info = fallbackDisplayLabel(entry);
    }
    var out = Writer.init();
    defer out.deinit();
    writeImported(&out, entry, label_info, tool_results) catch return auth.outOfMemory(failure);
    return out.finish() catch auth.outOfMemory(failure);
}

fn importedFallbackEntry(
    arena: std.mem.Allocator,
    root: transcript.StateRoot,
    canonical_cwd: []const u8,
    id: []const u8,
) Error!transcript.SessionListEntry {
    const project_dir = transcript.projectDir(arena, root, canonical_cwd) catch return .{ .id = id, .path = "", .title = "", .last_modified_ns = 0, .message_count = 0, .model = "" };
    const session_dir = std.fmt.allocPrint(arena, "{s}/{s}", .{ project_dir, id }) catch return .{ .id = id, .path = "", .title = "", .last_modified_ns = 0, .message_count = 0, .model = "" };
    const meta = transcript.readSessionMeta(session_dir, arena) catch return .{ .id = id, .path = session_dir, .title = "", .last_modified_ns = 0, .message_count = 0, .model = "" };
    const title = if (meta.custom_title.len > 0) meta.custom_title else if (meta.auto_title.len > 0) meta.auto_title else meta.title_guess;
    return .{
        .id = id,
        .path = session_dir,
        .title = title,
        .last_modified_ns = meta.last_modified_ns,
        .message_count = meta.message_count,
        .model = meta.model,
        .format_version = meta.format_version,
        .writer_product = meta.writer_product,
        .kernel_version = meta.kernel_version,
        .creator_product = meta.creator_product,
        .title_guess = meta.title_guess,
        .auto_title = meta.auto_title,
        .custom_title = meta.custom_title,
        .created_at_ms = meta.created_at_ms,
        .archived = meta.archived,
        .byte_size = meta.byte_size,
    };
}

fn fallbackDisplayLabel(entry: transcript.SessionListEntry) session_query.DisplayLabelInfo {
    const eff = session_query.entryEffectiveTitle(entry);
    return .{
        .entry_index = 0,
        .display_label = eff.text,
        .time_suffix = "",
        .has_time_suffix = false,
        .source = eff.text,
        .title_source = eff.source,
    };
}

fn importForeign(root: transcript.StateRoot, cwd: []const u8, source: session_import.Source, path: []const u8, writer_product: []const u8) !SessionId {
    const imported = try session_import.importFileWithProduct(allocator, root, cwd, source, path, writer_product);
    return imported.id;
}

fn copySaved(
    arena: std.mem.Allocator,
    root: transcript.StateRoot,
    cwd: []const u8,
    request: *const ImportRequest,
    writer_product: []const u8,
    observer: ?session_migrate.CopyObserver,
    tool_results: *?session_migrate.ToolResultsCopied,
) !SessionId {
    var earlier: std.ArrayList([]const u8) = .empty;
    if (state_root_mod.resolve()) |state| try earlier.append(arena, state.path) else |_| {}
    if (legacyRoot()) |legacy| try earlier.append(arena, legacy.path);
    const restored = try session_bundle.restoreCopy(allocator, root, cwd, request.path, .{
        .report_id = request.report_id,
        .writer_product = writer_product,
        .earlier_state_dirs = earlier.items,
        .observer = observer,
    });
    tool_results.* = restored.tool_results;
    return restored.id;
}

fn writeImported(out: *Writer, entry: transcript.SessionListEntry, label: session_query.DisplayLabelInfo, tool_results: ?session_migrate.ToolResultsCopied) !void {
    try out.raw("{");
    try writeSessionFields(out, entry, label.display_label, label.title_source);
    try out.raw(",\"tool_results\":");
    const copied = tool_results orelse return out.raw("null}");
    try out.raw("{\"referenced\":");
    try out.number(copied.referenced);
    try out.raw(",\"copied\":");
    try out.number(copied.copied);
    try out.raw(",\"missing\":");
    try out.number(copied.missing);
    try out.raw(",\"failed\":");
    try out.number(copied.failed);
    try out.raw(",\"bytes\":");
    try out.number(copied.bytes);
    if (copied.images) |images| {
        try out.raw(",\"images\":{\"referenced\":");
        try out.number(images.referenced);
        inline for (.{ "copied", "missing", "failed" }) |name| {
            try out.raw(",\"" ++ name ++ "\":");
            try out.number(@field(images, name));
        }
        try out.raw("}");
    }
    try out.raw("}}");
}

fn insufficientSpace(failure: *Failure) Error {
    return provider.reject(failure, wire.STATUS_CORE_ERROR, "there is not enough disk space to copy the session; no copy was made", "insufficient_space", &.{});
}

fn importRefused(failure: *Failure, text: []const u8, kind: []const u8, request: ImportRequest) Error {
    return provider.reject(failure, wire.STATUS_INVALID_ARGUMENT, text, kind, &.{ .{ .key = "source", .value = request.source }, .{ .key = "path", .value = request.path } });
}

fn unsupportedImportRefused(arena: std.mem.Allocator, failure: *Failure, request: ImportRequest) Error {
    const info: transcript.FormatInfo = if (std.fs.path.dirname(request.path)) |dir|
        transcript.readFormatInfo(dir, arena) catch .{ .format_version = transcript.FORMAT_VERSION + 1 }
    else
        .{ .format_version = transcript.FORMAT_VERSION + 1 };
    const owned_msg = transcript.formatUnsupportedDiagnostic(allocator, info) catch null;
    const msg = owned_msg orelse "saved session uses a newer format version than this build supports; upgrade before continuing";
    const fmt_ver = std.fmt.allocPrint(arena, "{d}", .{info.format_version}) catch "2";
    const max_ver = std.fmt.allocPrint(arena, "{d}", .{transcript.FORMAT_VERSION}) catch "1";
    const err = provider.reject(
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
    failure.owned_message = owned_msg;
    return err;
}

fn mutationRoots(root: transcript.StateRoot) session_migrate.MutationRoots {
    return .{ .sessions_root = root.path, .legacy_root = if (legacyRoot()) |legacy| legacy.path else null };
}

fn moveRefused(
    arena: std.mem.Allocator,
    failure: *Failure,
    dir: []const u8,
    session_id: []const u8,
    reason: []const u8,
    err: transcript.MetaMutationError,
    code: []const u8,
) Error {
    return switch (err) {
        error.OutOfMemory => auth.outOfMemory(failure),
        error.UnsupportedTranscriptFormat => unsupportedDirRefused(arena, failure, dir, session_id),
        error.HandoffInProgress => handoffInProgress(failure, session_id),
        error.SessionOpen, error.LockBusy => provider.reject(
            failure,
            wire.STATUS_LOGICAL_SESSION_CONFLICT,
            reason,
            "session_open",
            &.{.{ .key = "session_id", .value = session_id }},
        ),
        else => provider.reject(
            failure,
            wire.STATUS_CORE_ERROR,
            reason,
            code,
            &.{ .{ .key = "session_id", .value = session_id }, .{ .key = "cause", .value = @errorName(err) } },
        ),
    };
}

pub fn unsupportedDirRefused(arena: std.mem.Allocator, failure: *Failure, dir: []const u8, session_id: []const u8) Error {
    const info = transcript.readFormatInfo(dir, arena) catch transcript.FormatInfo{ .format_version = transcript.FORMAT_VERSION + 1 };
    const owned_msg = transcript.formatUnsupportedDiagnostic(allocator, info) catch null;
    const msg = owned_msg orelse "saved session uses a newer format version than this build supports; upgrade before continuing";
    const fmt_ver = std.fmt.allocPrint(arena, "{d}", .{info.format_version}) catch "2";
    const max_ver = std.fmt.allocPrint(arena, "{d}", .{transcript.FORMAT_VERSION}) catch "1";
    const err = provider.reject(
        failure,
        wire.STATUS_TRANSCRIPT_FORMAT_UNSUPPORTED,
        msg,
        "unsupported_transcript_format",
        &.{
            .{ .key = "session_id", .value = session_id },
            .{ .key = "format_version", .value = fmt_ver },
            .{ .key = "max_supported_format_version", .value = max_ver },
            .{ .key = "writer_product", .value = info.writer_product },
            .{ .key = "kernel_version", .value = info.kernel_version },
        },
    );
    failure.owned_message = owned_msg;
    return err;
}

pub fn listSessions(request_json: []const u8, failure: *Failure) Error![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const request = try provider.parse(ListRequest, arena, request_json, failure);
    const all_scope = std.mem.eql(u8, request.scope, "all");
    if (!all_scope and !std.mem.eql(u8, request.scope, "project")) {
        return provider.invalid(failure, "invalid_scope", &.{.{ .key = "scope", .value = request.scope }});
    }
    const match_mode: session_query.MatchMode = if (std.mem.eql(u8, request.match_mode, "picker"))
        .picker
    else if (std.mem.eql(u8, request.match_mode, "exact_or_substring"))
        .exact_or_substring
    else
        return provider.invalid(failure, "invalid_match_mode", &.{.{ .key = "match_mode", .value = request.match_mode }});
    const sort: session_query.SortOrder = if (std.mem.eql(u8, request.sort, "updated_desc"))
        .updated_desc
    else if (std.mem.eql(u8, request.sort, "created_desc"))
        .created_desc
    else
        return provider.invalid(failure, "invalid_sort", &.{.{ .key = "sort", .value = request.sort }});

    if (!all_scope) {
        if (request.modified_after_ms != null or request.modified_before_ms != null or request.only_archived != null or request.limit != null) {
            return provider.invalid(failure, "invalid_filter_for_scope", &.{.{ .key = "scope", .value = request.scope }});
        }
        const raw_cwd = request.cwd orelse return provider.invalid(failure, "invalid_cwd", &.{});
        const cwd = try canonicalCwd(arena, raw_cwd, failure);
        const root = try stateRoot(failure);
        const project_dir = transcript.projectDir(arena, root, cwd.canonical) catch return auth.outOfMemory(failure);
        const sessions = transcript.listSessionsMerged(cwd.raw, root, legacyRoot(), arena) catch return unreadable(failure);
        const listed = session_query.list(arena, sessions, .{
            .query = request.query,
            .match_mode = match_mode,
            .source = request.source,
            .sort = sort,
            .include_archived = request.include_archived,
        }) catch return auth.outOfMemory(failure);
        const diverged_ids = loadDivergedIds(arena, root.path) catch return auth.outOfMemory(failure);
        var out = Writer.init();
        defer out.deinit();
        writeListed(&out, project_dir, listed, &diverged_ids) catch return auth.outOfMemory(failure);
        return out.finish() catch auth.outOfMemory(failure);
    }

    if (request.modified_after_ms) |after_ms| {
        if (after_ms < 0) return provider.invalid(failure, "invalid_modified_after_ms", &.{});
    }
    if (request.modified_before_ms) |before_ms| {
        if (before_ms < 0) return provider.invalid(failure, "invalid_modified_before_ms", &.{});
    }
    const limit = request.limit orelse MAX_PAGE;
    if (limit == 0 or limit > MAX_PAGE) {
        return provider.invalid(failure, "invalid_limit", &.{});
    }

    var cwd_pair: ?CwdPair = null;
    if (request.cwd) |raw_cwd| {
        cwd_pair = try canonicalCwd(arena, raw_cwd, failure);
    }

    const root = try stateRoot(failure);
    const cwd_raw: ?[]const u8 = if (cwd_pair) |pair| pair.raw else null;
    const project_dir: []const u8 = if (cwd_pair) |pair|
        transcript.projectDir(arena, root, pair.canonical) catch return auth.outOfMemory(failure)
    else
        "";

    const all = transcript.listSessionsAllFolders(cwd_raw, root, legacyRoot(), .{
        .modified_after_ms = request.modified_after_ms,
        .modified_before_ms = request.modified_before_ms,
    }, arena) catch |err| return switch (err) {
        error.OutOfMemory => auth.outOfMemory(failure),
        error.RootUnreadable => unreadable(failure),
    };
    const listed = session_query.list(arena, all.sessions, .{
        .query = request.query,
        .match_mode = match_mode,
        .source = request.source,
        .sort = sort,
        .include_archived = request.include_archived,
        .only_archived = request.only_archived orelse false,
    }) catch return auth.outOfMemory(failure);
    const truncated = listed.len > limit;
    const capped = if (truncated) listed[0..limit] else listed;
    const diverged_ids = loadDivergedIds(arena, root.path) catch return auth.outOfMemory(failure);
    var out = Writer.init();
    defer out.deinit();
    writeListedAll(&out, arena, project_dir, capped, truncated, all.unreadable_folders, &diverged_ids) catch return auth.outOfMemory(failure);
    return out.finish() catch auth.outOfMemory(failure);
}

pub fn resolveSessionId(request_json: []const u8, failure: *Failure) Error![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const request = try provider.parse(ResolveRequest, arena, request_json, failure);
    const trimmed_query = std.mem.trim(u8, request.query, " \t\r\n");
    if (request.latest and trimmed_query.len > 0) {
        return provider.reject(
            failure,
            wire.STATUS_INVALID_ARGUMENT,
            "latest and non-empty query are mutually exclusive",
            "conflicting_resolve_request",
            &.{.{ .key = "query", .value = request.query }},
        );
    }
    const cwd = try canonicalCwd(arena, request.cwd, failure);
    const root = try stateRoot(failure);
    const sessions = transcript.listSessionsMerged(cwd.raw, root, legacyRoot(), arena) catch return unreadable(failure);
    var resolved = session_query.resolve(arena, sessions, .{
        .query = request.query,
        .latest = request.latest,
        .include_archived = request.include_archived,
    }) catch return auth.outOfMemory(failure);
    defer resolved.deinit(arena);
    switch (resolved) {
        .one => |cand| {
            var out = Writer.init();
            defer out.deinit();
            writeSessionEntry(&out, cand.entry, cand.display_label, cand.title_source) catch return auth.outOfMemory(failure);
            return out.finish() catch auth.outOfMemory(failure);
        },
        .ambiguous => |amb| {
            const owned_msg = (session_query.formatResolveError(allocator, trimmed_query, resolved) catch null) orelse null;
            var out = Writer.init();
            defer out.deinit();
            writeAmbiguousError(&out, trimmed_query, amb) catch {
                if (owned_msg) |m| allocator.free(m);
                return auth.outOfMemory(failure);
            };
            const payload = out.finish() catch {
                if (owned_msg) |m| allocator.free(m);
                return auth.outOfMemory(failure);
            };
            failure.* = .{
                .status = wire.STATUS_INVALID_ARGUMENT,
                .message = owned_msg orelse "multiple saved sessions match the query",
                .owned_message = owned_msg,
                .result = payload,
            };
            return error.Refused;
        },
        .not_found => |nf| {
            if (findDeniedSessionForResolve(arena, root, cwd.raw, trimmed_query, request.latest) catch return auth.outOfMemory(failure)) |denied_id| {
                return provider.reject(
                    failure,
                    wire.STATUS_CORE_ERROR,
                    readFailureMessage(error.AccessDenied),
                    "transcript_unreadable",
                    &.{ .{ .key = "session_id", .value = denied_id.asSlice() }, .{ .key = "cause", .value = "AccessDenied" } },
                );
            }
            const owned_msg = (session_query.formatResolveError(allocator, trimmed_query, resolved) catch null) orelse null;
            var out = Writer.init();
            defer out.deinit();
            writeNotFoundError(&out, trimmed_query, nf.total) catch {
                if (owned_msg) |m| allocator.free(m);
                return auth.outOfMemory(failure);
            };
            const payload = out.finish() catch {
                if (owned_msg) |m| allocator.free(m);
                return auth.outOfMemory(failure);
            };
            failure.* = .{
                .status = wire.STATUS_INVALID_ARGUMENT,
                .message = owned_msg orelse "no saved session in this directory matches the query",
                .owned_message = owned_msg,
                .result = payload,
            };
            return error.Refused;
        },
        .no_sessions => {
            if (findDeniedSessionForResolve(arena, root, cwd.raw, trimmed_query, request.latest) catch return auth.outOfMemory(failure)) |denied_id| {
                return provider.reject(
                    failure,
                    wire.STATUS_CORE_ERROR,
                    readFailureMessage(error.AccessDenied),
                    "transcript_unreadable",
                    &.{ .{ .key = "session_id", .value = denied_id.asSlice() }, .{ .key = "cause", .value = "AccessDenied" } },
                );
            }
            const owned_msg = (session_query.formatResolveError(allocator, trimmed_query, resolved) catch null) orelse null;
            var out = Writer.init();
            defer out.deinit();
            out.raw("{\"error\":\"no_sessions\",\"kind\":\"no_sessions\"}") catch {
                if (owned_msg) |m| allocator.free(m);
                return auth.outOfMemory(failure);
            };
            const payload = out.finish() catch {
                if (owned_msg) |m| allocator.free(m);
                return auth.outOfMemory(failure);
            };
            failure.* = .{
                .status = wire.STATUS_INVALID_ARGUMENT,
                .message = owned_msg orelse "no saved sessions in this directory",
                .owned_message = owned_msg,
                .result = payload,
            };
            return error.Refused;
        },
        .empty_query => {
            const owned_msg = (session_query.formatResolveError(allocator, trimmed_query, resolved) catch null) orelse null;
            var out = Writer.init();
            defer out.deinit();
            out.raw("{\"error\":\"empty_query\",\"kind\":\"empty_query\"}") catch {
                if (owned_msg) |m| allocator.free(m);
                return auth.outOfMemory(failure);
            };
            const payload = out.finish() catch {
                if (owned_msg) |m| allocator.free(m);
                return auth.outOfMemory(failure);
            };
            failure.* = .{
                .status = wire.STATUS_INVALID_ARGUMENT,
                .message = owned_msg orelse "query must not be empty",
                .owned_message = owned_msg,
                .result = payload,
            };
            return error.Refused;
        },
    }
}

fn isMetaAccessDenied(arena: std.mem.Allocator, dir: []const u8) error{OutOfMemory}!bool {
    const meta_path = try std.fmt.allocPrintSentinel(arena, "{s}/meta.json", .{dir}, 0);
    const fd = pfs.openReadShared(meta_path.ptr);
    if (fd >= 0) {
        pfs.close(fd);
        return false;
    }
    return pfs.lastErrnoIs(.ACCES) or pfs.lastErrnoIs(.PERM);
}

fn findDeniedSessionForResolve(
    arena: std.mem.Allocator,
    root: transcript.StateRoot,
    raw_cwd: []const u8,
    trimmed_query: []const u8,
    latest: bool,
) error{OutOfMemory}!?SessionId {
    if (latest) return null;
    const id = SessionId.fromSlice(trimmed_query) orelse return null;
    if (std.mem.eql(u8, &id.bytes, &SessionId.single.bytes)) return null;
    const found = (try transcript.resolveExistingSessionDirWithLegacyRoot(arena, root, legacyRoot(), raw_cwd, id)) orelse return null;
    return if (try isMetaAccessDenied(arena, found.path)) id else null;
}

pub fn renameSession(core_runtime: *AgentRuntime, request_json: []const u8, failure: *Failure) Error![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const request = try provider.parse(RenameRequest, arena, request_json, failure);
    _ = try lexicalCwd(arena, request.cwd, failure);
    const root = try stateRoot(failure);
    transcript.validateCustomTitle(request.custom_title) catch {
        return provider.reject(
            failure,
            wire.STATUS_INVALID_ARGUMENT,
            "custom_title must be valid UTF-8 within 256 bytes without control characters",
            "invalid_custom_title",
            &.{},
        );
    };
    const id = SessionId.fromSlice(request.session_id) orelse {
        _ = try canonicalCwd(arena, request.cwd, failure);
        return sessionNotFound(failure, request.session_id);
    };
    if (std.mem.eql(u8, &id.bytes, &SessionId.single.bytes)) {
        _ = try canonicalCwd(arena, request.cwd, failure);
        return sessionNotFound(failure, request.session_id);
    }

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

    const lookup = try resolveSessionLexicalFirst(arena, root, request.cwd, id, failure);
    const dir = lookup.found.path;

    var move_reason: ?[]const u8 = null;
    session_migrate.renameSessionMigratingForHashes(arena, mutationRoots(root), lookup.hashes, id, request.custom_title, &move_reason) catch |err| return if (move_reason) |why| moveRefused(arena, failure, dir, request.session_id, why, err, "transcript_rename_failed") else switch (err) {
        error.InvalidCustomTitle, error.TitleTooLong => provider.reject(
            failure,
            wire.STATUS_INVALID_ARGUMENT,
            "custom_title must be valid UTF-8 within 256 bytes without control characters",
            "invalid_custom_title",
            &.{},
        ),
        error.NotFound => sessionNotFound(failure, request.session_id),
        error.OutOfMemory => auth.outOfMemory(failure),
        error.SessionOpen => provider.reject(
            failure,
            wire.STATUS_LOGICAL_SESSION_CONFLICT,
            "the session is currently open in another process",
            "session_open",
            &.{.{ .key = "session_id", .value = request.session_id }},
        ),
        error.UnsupportedTranscriptFormat => unsupportedDirRefused(arena, failure, dir, request.session_id),
        error.HandoffInProgress => handoffInProgress(failure, request.session_id),
        else => provider.reject(
            failure,
            wire.STATUS_CORE_ERROR,
            renameFailureMessage(err),
            "transcript_rename_failed",
            &.{ .{ .key = "session_id", .value = request.session_id }, .{ .key = "cause", .value = @errorName(err) } },
        ),
    };

    const sessions = transcript.listSessionsMergedForHashes(lookup.hashes, root, legacyRoot(), arena) catch return unreadable(failure);
    const label_info = (findDisplayLabelForSession(arena, sessions, request.session_id) catch return auth.outOfMemory(failure)) orelse
        return unreadable(failure);
    const entry = sessions[label_info.entry_index];
    const eff = session_query.entryEffectiveTitle(entry);
    var out = Writer.init();
    defer out.deinit();
    writeRenamed(&out, entry.id, eff.text, entry.custom_title, entry.auto_title, eff.source, label_info.display_label) catch return auth.outOfMemory(failure);
    return out.finish() catch auth.outOfMemory(failure);
}

pub fn setArchived(core_runtime: *AgentRuntime, request_json: []const u8, failure: *Failure) Error![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const request = try provider.parse(SetArchivedRequest, arena, request_json, failure);
    _ = try lexicalCwd(arena, request.cwd, failure);
    const root = try stateRoot(failure);
    const id = SessionId.fromSlice(request.session_id) orelse {
        _ = try canonicalCwd(arena, request.cwd, failure);
        return sessionNotFound(failure, request.session_id);
    };
    if (std.mem.eql(u8, &id.bytes, &SessionId.single.bytes)) {
        _ = try canonicalCwd(arena, request.cwd, failure);
        return sessionNotFound(failure, request.session_id);
    }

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

    const lookup = try resolveSessionLexicalFirst(arena, root, request.cwd, id, failure);
    const dir = lookup.found.path;

    var move_reason: ?[]const u8 = null;
    session_migrate.setArchivedMigratingForHashes(arena, mutationRoots(root), lookup.hashes, id, request.archived, &move_reason) catch |err| return if (move_reason) |why| moveRefused(arena, failure, dir, request.session_id, why, err, "transcript_archive_failed") else switch (err) {
        error.NotFound => sessionNotFound(failure, request.session_id),
        error.OutOfMemory => auth.outOfMemory(failure),
        error.SessionOpen => provider.reject(
            failure,
            wire.STATUS_LOGICAL_SESSION_CONFLICT,
            "the session is currently open in another process",
            "session_open",
            &.{.{ .key = "session_id", .value = request.session_id }},
        ),
        error.UnsupportedTranscriptFormat => unsupportedDirRefused(arena, failure, dir, request.session_id),
        error.HandoffInProgress => handoffInProgress(failure, request.session_id),
        else => provider.reject(
            failure,
            wire.STATUS_CORE_ERROR,
            archiveFailureMessage(err),
            "transcript_archive_failed",
            &.{ .{ .key = "session_id", .value = request.session_id }, .{ .key = "cause", .value = @errorName(err) } },
        ),
    };

    var out = Writer.init();
    defer out.deinit();
    writeArchived(&out, request.session_id, request.archived) catch return auth.outOfMemory(failure);
    return out.finish() catch auth.outOfMemory(failure);
}

pub fn migrateSessions(request_json: []const u8, failure: *Failure) Error![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const request = try provider.parse(MigrateRequest, arena, request_json, failure);
    const raw_source = try host_path.fromJson(arena, failure, "source_state_dir", request.source_state_dir);
    if (raw_source.len == 0 or !std.fs.path.isAbsolute(raw_source)) {
        return provider.invalid(failure, "invalid_source_state_dir", &.{.{ .key = "source_state_dir", .value = raw_source }});
    }
    const source_z = arena.dupeZ(u8, raw_source) catch return auth.outOfMemory(failure);
    const source_dir: []const u8 = if (pfs.exists(source_z.ptr))
        transcript.canonicalSessionCwd(arena, raw_source) catch |err| return switch (err) {
            error.OutOfMemory => auth.outOfMemory(failure),
            error.InvalidCwd => provider.invalid(failure, "invalid_source_state_dir", &.{.{ .key = "source_state_dir", .value = raw_source }}),
        }
    else
        raw_source;

    const mappings = arena.alloc(session_migrate.SessionCwdMapping, request.session_cwd_map.len) catch return auth.outOfMemory(failure);
    for (request.session_cwd_map, 0..) |entry, idx| {
        if (SessionId.fromSlice(entry.session_id) == null) {
            return provider.invalid(failure, "invalid_session_id", &.{.{ .key = "session_id", .value = entry.session_id }});
        }
        const raw_cwd = try host_path.fromJson(arena, failure, "session_cwd_map.cwd", entry.cwd);
        if (raw_cwd.len == 0 or !std.fs.path.isAbsolute(raw_cwd)) {
            return provider.invalid(failure, "invalid_cwd", &.{.{ .key = "cwd", .value = raw_cwd }});
        }
        const canonical_cwd = transcript.canonicalSessionCwd(arena, raw_cwd) catch |err| return switch (err) {
            error.OutOfMemory => auth.outOfMemory(failure),
            error.InvalidCwd => provider.invalid(failure, "invalid_cwd", &.{.{ .key = "cwd", .value = raw_cwd }}),
        };
        mappings[idx] = .{
            .session_id = entry.session_id,
            .cwd = canonical_cwd,
        };
    }

    const root = try stateRoot(failure);
    var report = session_migrate.migrate(allocator, source_dir, root.path, .{
        .legacy_blobs_only = request.legacy_blobs_only,
        .session_cwd_map = mappings,
        .dry_run = request.dry_run,
    }) catch return auth.outOfMemory(failure);
    defer report.deinit(allocator);

    var out = Writer.init();
    defer out.deinit();
    writeMigrateReport(&out, &report) catch return auth.outOfMemory(failure);
    return out.finish() catch auth.outOfMemory(failure);
}

pub fn readMessages(request_json: []const u8, failure: *Failure) Error![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const request = try provider.parse(ReadRequest, arena, request_json, failure);
    _ = try lexicalCwd(arena, request.cwd, failure);
    const root = try stateRoot(failure);
    if (request.limit == 0 or request.limit > MAX_PAGE) return provider.invalid(failure, "invalid_limit", &.{});
    const id = SessionId.fromSlice(request.session_id) orelse {
        _ = try canonicalCwd(arena, request.cwd, failure);
        return sessionNotFound(failure, request.session_id);
    };
    if (std.mem.eql(u8, &id.bytes, &SessionId.single.bytes)) {
        _ = try canonicalCwd(arena, request.cwd, failure);
        return sessionNotFound(failure, request.session_id);
    }
    const lookup = try resolveSessionLexicalFirst(arena, root, request.cwd, id, failure);
    const dir = lookup.found.path;

    const file = std.fmt.allocPrintSentinel(arena, "{s}/transcript.jsonl", .{dir}, 0) catch return auth.outOfMemory(failure);
    if (pfs.presence(file.ptr) == .absent) return sessionNotFound(failure, request.session_id);

    var conversation = Conversation.init(allocator);
    defer conversation.deinit();
    const content = transcript.viewTranscript(&conversation, dir, allocator) catch |err| return switch (err) {
        error.NoParentDir => sessionNotFound(failure, request.session_id),
        error.OutOfMemory => auth.outOfMemory(failure),
        else => provider.reject(failure, wire.STATUS_CORE_ERROR, readFailureMessage(err), "transcript_unreadable", &.{ .{ .key = "session_id", .value = request.session_id }, .{ .key = "cause", .value = @errorName(err) } }),
    };

    var out = Writer.init();
    defer out.deinit();
    writePage(&out, arena, &conversation, content, request) catch return auth.outOfMemory(failure);
    return out.finish() catch auth.outOfMemory(failure);
}

pub fn deleteSession(core_runtime: *AgentRuntime, request_json: []const u8, failure: *Failure) Error![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const request = try provider.parse(DeleteRequest, arena, request_json, failure);
    const expected: ?content_id.ContentId = if (request.expected_content_id) |text| content_id.ContentId.parse(text) orelse
        return provider.invalid(failure, "invalid_content_id", &.{.{ .key = "content_id", .value = text }}) else null;
    _ = try lexicalCwd(arena, request.cwd, failure);
    const root = try stateRoot(failure);
    const id = SessionId.fromSlice(request.session_id) orelse {
        _ = try canonicalCwd(arena, request.cwd, failure);
        return sessionNotFound(failure, request.session_id);
    };
    if (std.mem.eql(u8, &id.bytes, &SessionId.single.bytes)) {
        _ = try canonicalCwd(arena, request.cwd, failure);
        return sessionNotFound(failure, request.session_id);
    }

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

    const hashes = try resolveLookupHashes(arena, root, request.cwd, &.{id}, .any_copy, failure);

    var on_disk: content_id.ContentId = .none;
    const condition: ?transcript.ExpectedContent = if (expected) |wanted| .{ .id = wanted, .found = &on_disk } else null;
    const outcome = transcript.deleteSessionIfUnchangedForHashes(arena, root, legacyRoot(), hashes, id, condition) catch |err| return switch (err) {
        error.ContentChanged => contentChanged(failure, request.session_id, on_disk),
        error.NotFound => sessionNotFound(failure, request.session_id),
        error.OutOfMemory => auth.outOfMemory(failure),
        error.SessionOpen => provider.reject(
            failure,
            wire.STATUS_LOGICAL_SESSION_CONFLICT,
            "the session is currently open in another process",
            "session_open",
            &.{.{ .key = "session_id", .value = request.session_id }},
        ),
        error.HandoffInProgress => handoffInProgress(failure, request.session_id),
        else => provider.reject(
            failure,
            wire.STATUS_CORE_ERROR,
            if (err == error.NoSpace) "the saved session cannot be deleted because the disk is full" else "the saved session cannot be deleted",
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
        else => provider.reject(failure, wire.STATUS_CORE_ERROR, readFailureMessage(err), "transcript_unreadable", &.{ .{ .key = "session_id", .value = request.session_id }, .{ .key = "cause", .value = @errorName(err) } }),
    };
    defer bundle.deinit(allocator);
    if (!bundle.has(session_bundle.transcript_name)) return sessionNotFound(failure, request.session_id);

    session_bundle.writeNew(allocator, &bundle, request.dest_dir) catch |err| return switch (err) {
        error.OutOfMemory => auth.outOfMemory(failure),
        error.DestinationOccupied => provider.reject(failure, wire.STATUS_INVALID_ARGUMENT, "dest_dir already holds a session file; an export never replaces one", "dest_dir_occupied", &.{.{ .key = "dest_dir", .value = request.dest_dir }}),
        error.NoSpace, error.WriteFailed => provider.reject(failure, wire.STATUS_CORE_ERROR, exportFailureMessage(err), "export_unwritable", &.{.{ .key = "dest_dir", .value = request.dest_dir }}),
    };

    var out = Writer.init();
    defer out.deinit();
    writeExported(&out, request, &bundle) catch return auth.outOfMemory(failure);
    return out.finish() catch auth.outOfMemory(failure);
}

fn readFailureMessage(err: anyerror) []const u8 {
    return if (err == error.AccessDenied) "the saved session cannot be read: permission denied" else "the saved session cannot be read";
}

fn renameFailureMessage(err: anyerror) []const u8 {
    return if (err == error.NoSpace) "the saved session cannot be renamed because the disk is full" else "the saved session cannot be renamed";
}

fn archiveFailureMessage(err: anyerror) []const u8 {
    return if (err == error.NoSpace) "the saved session archive state cannot be updated because the disk is full" else "the saved session archive state cannot be updated";
}

fn exportFailureMessage(err: anyerror) []const u8 {
    return if (err == error.NoSpace) "the session files cannot be written to dest_dir because the disk is full" else "the session files cannot be written to dest_dir";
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

pub fn stateRoot(failure: *Failure) Error!transcript.StateRoot {
    return .{ .path = try auth.resolvedSessionsRoot(failure) };
}

pub fn legacyRoot() ?transcript.StateRoot {
    const legacy = state_root_mod.legacySessionsRoot() orelse return null;
    return .{ .path = legacy };
}

pub fn findDisplayLabelForSession(
    arena: std.mem.Allocator,
    sessions: []const transcript.SessionListEntry,
    target_id: []const u8,
) error{OutOfMemory}!?session_query.DisplayLabelInfo {
    var target_archived = false;
    for (sessions) |entry| {
        if (std.mem.eql(u8, entry.id, target_id)) {
            target_archived = entry.archived;
            break;
        }
    }
    const labels = try session_query.computeDisplayLabels(arena, sessions, target_archived, null);
    for (labels) |info| {
        if (std.mem.eql(u8, sessions[info.entry_index].id, target_id)) return info;
    }
    return null;
}

pub const CwdPair = struct {
    canonical: []const u8,
    raw: []const u8,
};

pub fn lexicalCwd(arena: std.mem.Allocator, host_cwd: []const u8, failure: *Failure) Error![]const u8 {
    const cwd = try host_path.fromJson(arena, failure, "cwd", host_cwd);
    if (cwd.len == 0 or !std.fs.path.isAbsolute(cwd))
        return provider.invalid(failure, "invalid_cwd", &.{.{ .key = "cwd", .value = cwd }});
    return cwd;
}

pub const ResolvedLookup = struct {
    hashes: transcript.CwdHashes,
    found: transcript.ResolvedSessionPath,
};

pub const LexicalHitMode = enum {
    existing_session,
    any_copy,
    existing_or_deleted,
};

pub fn resolveLookupHashes(
    arena: std.mem.Allocator,
    root: transcript.StateRoot,
    host_cwd: []const u8,
    ids: []const SessionId,
    mode: LexicalHitMode,
    failure: *Failure,
) Error!transcript.CwdHashes {
    const raw_cwd = try lexicalCwd(arena, host_cwd, failure);
    if (ids.len > 0) {
        const lex_hashes = transcript.lexicalSessionCwdHashes(arena, raw_cwd) catch return auth.outOfMemory(failure);
        var all_hit = true;
        for (ids) |id| {
            const hit = switch (mode) {
                .existing_session => (transcript.resolveExistingSessionDirForHashes(arena, root, legacyRoot(), lex_hashes, id) catch return auth.outOfMemory(failure)) != null,
                .any_copy => transcript.hasAnySessionCopyForHashes(arena, root, legacyRoot(), lex_hashes, id) catch return auth.outOfMemory(failure),
                .existing_or_deleted => (transcript.resolveExistingSessionDirForHashes(arena, root, legacyRoot(), lex_hashes, id) catch return auth.outOfMemory(failure)) != null or
                    (transcript.isDeletionCompleteForHashes(arena, root, lex_hashes, id) catch return auth.outOfMemory(failure)),
            };
            if (!hit) {
                all_hit = false;
                break;
            }
        }
        if (all_hit) {
            const verified_canonical = transcript.hasVerifiedCanonicalFolderRecord(arena, root, lex_hashes.canonical[0..]) catch return auth.outOfMemory(failure);
            if (verified_canonical) return lex_hashes;

            var any_marked_deleted = false;
            for (ids) |id| {
                if (transcript.isSessionDeleted(root.path, id.asSlice())) {
                    any_marked_deleted = true;
                    break;
                }
            }
            if (!any_marked_deleted) {
                const exists_elsewhere = transcript.hasAnySessionInOtherProjectDir(arena, root, legacyRoot(), lex_hashes, ids) catch return auth.outOfMemory(failure);
                if (!exists_elsewhere) return lex_hashes;
            }
        }
    }
    const cwd = try canonicalCwd(arena, host_cwd, failure);
    return transcript.sessionCwdHashes(arena, cwd.raw) catch return auth.outOfMemory(failure);
}

pub fn resolveSessionLexicalFirst(
    arena: std.mem.Allocator,
    root: transcript.StateRoot,
    host_cwd: []const u8,
    id: SessionId,
    failure: *Failure,
) Error!ResolvedLookup {
    const hashes = try resolveLookupHashes(arena, root, host_cwd, &.{id}, .existing_session, failure);
    const found = (transcript.resolveExistingSessionDirForHashes(arena, root, legacyRoot(), hashes, id) catch return auth.outOfMemory(failure)) orelse
        return sessionNotFound(failure, id.asSlice());
    return .{ .hashes = hashes, .found = found };
}

pub fn canonicalCwd(arena: std.mem.Allocator, host_cwd: []const u8, failure: *Failure) Error!CwdPair {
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

pub fn sessionNotFound(failure: *Failure, session_id: []const u8) Error {
    return provider.reject(failure, wire.STATUS_INVALID_ARGUMENT, "no saved session with this id in this directory", "session_not_found", &.{.{ .key = "session_id", .value = session_id }});
}

fn handoffInProgress(failure: *Failure, session_id: []const u8) Error {
    return provider.reject(failure, wire.STATUS_SESSION_HANDOFF_IN_PROGRESS, "the session is being handed over to another application", "handoff_in_progress", &.{.{ .key = "session_id", .value = session_id }});
}

fn contentChanged(failure: *Failure, session_id: []const u8, on_disk: content_id.ContentId) Error {
    var id_buf: [content_id.MAX_TEXT_BYTES]u8 = undefined;
    return provider.reject(failure, wire.STATUS_LOGICAL_SESSION_CONFLICT, "the session was changed since the version this request names; nothing was deleted", "content_changed", &.{
        .{ .key = "session_id", .value = session_id },
        .{ .key = "content_id", .value = on_disk.write(&id_buf) },
    });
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

fn loadDivergedIds(arena: std.mem.Allocator, sessions_root: []const u8) error{OutOfMemory}!std.StringHashMapUnmanaged(void) {
    var ids: std.StringHashMapUnmanaged(void) = .empty;
    const entries = try session_migrate.readDivergedSessions(arena, sessions_root);
    for (entries) |entry| {
        if (transcript.isSessionDeleted(sessions_root, entry.session_id)) continue;
        if (std.mem.indexOfScalar(u8, entry.legacy_path, 0) != null) continue;
        const legacy_z = try arena.dupeZ(u8, entry.legacy_path);
        if (pfs.presence(legacy_z.ptr) == .absent) continue;
        try ids.put(arena, entry.session_id, {});
    }
    return ids;
}

fn isDiverged(diverged_ids: *const std.StringHashMapUnmanaged(void), session_id: []const u8) bool {
    return diverged_ids.count() != 0 and diverged_ids.contains(session_id);
}

fn writeListed(
    out: *Writer,
    project_dir: []const u8,
    sessions: []const session_query.ListedSession,
    diverged_ids: *const std.StringHashMapUnmanaged(void),
) !void {
    try out.raw("{\"project_dir\":");
    try out.string(project_dir);
    try out.raw(",\"sessions\":[");
    for (sessions, 0..) |item, index| {
        if (index > 0) try out.raw(",");
        try out.raw("{");
        try writeSessionFields(out, item.entry, item.display_label, item.title_source);
        try out.raw(",\"diverged\":");
        try out.boolean(isDiverged(diverged_ids, item.entry.id));
        try out.raw("}");
    }
    try out.raw("]}");
}

fn hostFolderSpelling(arena: std.mem.Allocator, folder: []const u8, windows: bool) error{OutOfMemory}![]const u8 {
    if (!windows) return folder;
    const spelled = try arena.dupe(u8, folder);
    std.mem.replaceScalar(u8, spelled, '/', '\\');
    return spelled;
}

fn writeListedAll(
    out: *Writer,
    arena: std.mem.Allocator,
    project_dir: []const u8,
    sessions: []const session_query.ListedSession,
    truncated: bool,
    unreadable_folders: usize,
    diverged_ids: *const std.StringHashMapUnmanaged(void),
) !void {
    try out.raw("{\"project_dir\":");
    try out.string(project_dir);
    try out.raw(",\"sessions\":[");
    for (sessions, 0..) |item, index| {
        if (index > 0) try out.raw(",");
        try out.raw("{");
        try writeSessionFields(out, item.entry, item.display_label, item.title_source);
        try out.raw(",\"folder\":");
        const folder = if (item.entry.folder) |path| try hostFolderSpelling(arena, path, @import("builtin").os.tag == .windows) else null;
        try out.optionalString(folder);
        try out.raw(",\"folder_source\":");
        try out.string(@tagName(item.entry.folder_source));
        try out.raw(",\"in_current_folder\":");
        try out.boolean(item.entry.in_current_folder);
        try out.raw(",\"diverged\":");
        try out.boolean(isDiverged(diverged_ids, item.entry.id));
        try out.raw("}");
    }
    try out.raw("],\"truncated\":");
    try out.boolean(truncated);
    try out.raw(",\"unreadable_folders\":");
    try out.number(unreadable_folders);
    try out.raw("}");
}

fn writeSessionEntry(out: *Writer, entry: transcript.SessionListEntry, display_label: []const u8, title_source: session_query.TitleSource) !void {
    try out.raw("{");
    try writeSessionFields(out, entry, display_label, title_source);
    try out.raw("}");
}

fn writeSessionFields(out: *Writer, entry: transcript.SessionListEntry, display_label: []const u8, title_source: session_query.TitleSource) !void {
    const eff = session_query.entryEffectiveTitle(entry);
    const guess = if (entry.title_guess.len > 0) entry.title_guess else entry.title;
    try out.raw("\"session_id\":");
    try out.string(entry.id);
    try out.raw(",\"display_label\":");
    try out.string(session_query.displayLabelOrUntitled(display_label));
    try out.raw(",\"title\":");
    try out.string(eff.text);
    try out.raw(",\"title_guess\":");
    try out.string(guess);
    try out.raw(",\"auto_title\":");
    try out.string(entry.auto_title);
    try out.raw(",\"custom_title\":");
    try out.string(entry.custom_title);
    try out.raw(",\"title_source\":");
    try out.string(@tagName(title_source));
    try out.raw(",\"model\":");
    try out.string(entry.model);
    try out.raw(",\"created_at_ms\":");
    try out.number(session_query.effectiveCreatedAtMs(entry));
    try out.raw(",\"last_modified_ns\":");
    try out.number(entry.last_modified_ns);
    try out.raw(",\"message_count\":");
    try out.number(entry.message_count);
    try out.raw(",\"byte_size\":");
    try out.number(entry.byte_size);
    try out.raw(",\"archived\":");
    try out.boolean(entry.archived);
    try out.raw(",\"format_version\":");
    try out.number(entry.format_version);
    try out.raw(",\"writer_product\":");
    try out.string(entry.writer_product);
    try out.raw(",\"creator_product\":");
    try out.string(entry.creator_product);
    try out.raw(",\"kernel_version\":");
    try out.string(entry.kernel_version);
}

fn writeRenamed(
    out: *Writer,
    session_id: []const u8,
    title: []const u8,
    custom_title: []const u8,
    auto_title: []const u8,
    title_source: session_query.TitleSource,
    display_label: []const u8,
) !void {
    try out.raw("{\"session_id\":");
    try out.string(session_id);
    try out.raw(",\"title\":");
    try out.string(title);
    try out.raw(",\"custom_title\":");
    try out.string(custom_title);
    try out.raw(",\"auto_title\":");
    try out.string(auto_title);
    try out.raw(",\"title_source\":");
    try out.string(@tagName(title_source));
    try out.raw(",\"display_label\":");
    try out.string(session_query.displayLabelOrUntitled(display_label));
    try out.raw("}");
}

fn writeArchived(out: *Writer, session_id: []const u8, archived: bool) !void {
    try out.raw("{\"session_id\":");
    try out.string(session_id);
    try out.raw(",\"archived\":");
    try out.boolean(archived);
    try out.raw("}");
}

fn writeAmbiguousError(out: *Writer, query: []const u8, amb: session_query.Ambiguous) !void {
    try out.raw("{\"error\":\"ambiguous_session\",\"kind\":\"ambiguous_session\",\"query\":");
    try out.string(query);
    try out.raw(",\"total\":");
    try out.number(amb.total_sessions);
    try out.raw(",\"cross_source\":");
    try out.boolean(amb.cross_source);
    try out.raw(",\"candidates\":[");
    for (amb.candidates, 0..) |cand, idx| {
        if (idx > 0) try out.raw(",");
        const eff = session_query.entryEffectiveTitle(cand.entry);
        try out.raw("{\"session_id\":");
        try out.string(cand.entry.id);
        try out.raw(",\"display_label\":");
        try out.string(cand.display_label);
        try out.raw(",\"source\":");
        try out.string(cand.source);
        try out.raw(",\"match_reason\":");
        try out.string(@tagName(cand.match_reason));
        try out.raw(",\"title\":");
        try out.string(eff.text);
        try out.raw(",\"last_modified_ns\":");
        try out.number(cand.entry.last_modified_ns);
        try out.raw(",\"writer_product\":");
        try out.string(cand.entry.writer_product);
        try out.raw(",\"creator_product\":");
        try out.string(cand.entry.creator_product);
        try out.raw("}");
    }
    try out.raw("],\"truncated_count\":");
    try out.number(amb.truncated_count);
    try out.raw("}");
}

fn writeNotFoundError(out: *Writer, query: []const u8, total: usize) !void {
    try out.raw("{\"error\":\"no_matching_session\",\"kind\":\"no_matching_session\",\"query\":");
    try out.string(query);
    try out.raw(",\"total\":");
    try out.number(total);
    try out.raw("}");
}

const MigrateOutcome = enum {
    completed,
    lock_contended,
    target_unwritable,
    source_unreadable,

    fn of(report: *const session_migrate.MigrateReport) MigrateOutcome {
        if (report.lock_contended) return .lock_contended;
        if (report.target_unwritable) return .target_unwritable;
        return if (report.source_unreadable) .source_unreadable else .completed;
    }
};

fn writeMigrateReport(out: *Writer, report: *const session_migrate.MigrateReport) !void {
    try out.raw("{\"outcome\":");
    try out.string(@tagName(MigrateOutcome.of(report)));
    try out.raw(",\"migrated\":[");
    for (report.migrated, 0..) |item, idx| {
        if (idx > 0) try out.raw(",");
        try out.raw("{\"session_id\":");
        try out.string(item.session_id);
        try out.raw(",\"blobs_copied\":");
        try out.number(item.blobs_copied);
        try out.raw(",\"bytes_copied\":");
        try out.number(item.bytes_copied);
        try out.raw("}");
    }
    try out.raw("],\"missing_meta\":[");
    for (report.missing_meta, 0..) |sid, idx| {
        if (idx > 0) try out.raw(",");
        try out.string(sid);
    }
    try out.raw("],\"skipped_locked\":[");
    for (report.skipped_locked, 0..) |sid, idx| {
        if (idx > 0) try out.raw(",");
        try out.string(sid);
    }
    try out.raw("],\"unmapped_orphans\":[");
    for (report.unmapped_orphans, 0..) |sid, idx| {
        if (idx > 0) try out.raw(",");
        try out.string(sid);
    }
    try out.raw("],\"failed\":[");
    for (report.failed, 0..) |item, idx| {
        if (idx > 0) try out.raw(",");
        try out.raw("{\"session_id\":");
        try out.string(item.session_id);
        try out.raw(",\"reason\":");
        try out.string(item.reason);
        try out.raw("}");
    }
    try out.raw("]}");
}

fn writePage(out: *Writer, arena: std.mem.Allocator, conversation: *const Conversation, content: transcript.ContentId, request: ReadRequest) !void {
    const messages = conversation.messages.items;
    const start = @min(request.offset, messages.len);
    const end = @min(start + request.limit, messages.len);
    try out.raw("{\"session_id\":");
    try out.string(request.session_id);
    var id_buf: [content_id.MAX_TEXT_BYTES]u8 = undefined;
    try out.raw(",\"content_id\":");
    try out.string(content.write(&id_buf));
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
        try writeMessage(out, arena, m, index, request.include_image_data);
    }
    try out.raw("]}");
}

fn writeMessage(out: *Writer, arena: std.mem.Allocator, m: message.Message, index: usize, include_image_data: bool) !void {
    try out.raw("{\"index\":");
    try out.number(index);
    try out.raw(",\"role\":");
    try out.string(@tagName(m.role));
    try out.raw(",\"origin\":");
    try out.string(if (m.unknown_origin.len > 0) m.unknown_origin else @tagName(m.origin));
    try out.raw(",\"blocks\":[");
    for (m.blocks, 0..) |block, block_index| {
        if (block_index > 0) try out.raw(",");
        try writeBlock(out, arena, m, block, block_index, include_image_data);
    }
    try out.raw("]");
    try writeExtraMembers(out, arena, m.extra_json, &.{ "index", "role", "origin", "blocks" });
    try out.raw("}");
}

fn writeBlock(out: *Writer, arena: std.mem.Allocator, m: message.Message, block: message.Block, block_index: usize, include_image_data: bool) !void {
    switch (block) {
        .text => |text| {
            try out.raw("{\"type\":\"text\",\"text\":");
            try out.string(text);
            try out.raw(",\"host_injected\":");
            try out.boolean(host_injection_meter.isHostText(m, text) or context_blocks.leadsRun(m, block_index));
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
            const image = if (include_image_data) null else json.extractImageResult(result.content);
            try out.string(if (image) |omitted| try std.fmt.allocPrint(arena, "{f}", .{std.json.fmt(.{ .type = "image", .media_type = omitted.media_type }, .{})}) else result.content);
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
            if (include_image_data) {
                try out.raw(",\"data\":");
                try out.string(image.data);
            }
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
        const key_tok = scanner.nextAllocMax(arena, .alloc_if_needed, wrapped.len) catch return;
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

test "import_session refuses a copy id that is malformed or already used, and names a full disk" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];
    var copies: session_copies.ActiveCopies = .{};
    var active: session_copies.ActiveCopies.Active = .{ .copies = &copies, .id = "taken" };
    try copies.begin(&active);
    defer copies.end(&active);
    const Case = struct { copy_id: []const u8, kind: []const u8 };
    for ([_]Case{ .{ .copy_id = "taken", .kind = "copy_id_in_use" }, .{ .copy_id = "two words", .kind = "invalid_copy_id" }, .{ .copy_id = "", .kind = "invalid_copy_id" } }) |case| {
        const request = try std.json.Stringify.valueAlloc(allocator, .{ .cwd = root, .source = "metacodes", .path = "/nowhere/transcript.jsonl", .copy_id = case.copy_id }, .{});
        defer allocator.free(request);
        var failure: Failure = .{ .status = 0, .message = "" };
        try std.testing.expectError(error.Refused, importSession(&copies, request, &failure));
        defer allocator.free(failure.result.?);
        try std.testing.expectEqual(wire.STATUS_INVALID_ARGUMENT, failure.status);
        try std.testing.expect(std.mem.indexOf(u8, failure.result.?, case.kind) != null);
    }
    var full: Failure = .{ .status = 0, .message = "" };
    try std.testing.expectError(error.Refused, @as(Error!void, insufficientSpace(&full)));
    defer allocator.free(full.result.?);
    try std.testing.expectEqual(wire.STATUS_CORE_ERROR, full.status);
    try std.testing.expectEqualStrings("{\"error\":\"insufficient_space\"}", full.result.?);
}

test "rename, archive, and export failures name a full disk explicitly" {
    try std.testing.expect(std.mem.indexOf(u8, renameFailureMessage(error.NoSpace), "disk is full") != null);
    try std.testing.expect(std.mem.indexOf(u8, archiveFailureMessage(error.NoSpace), "disk is full") != null);
    try std.testing.expect(std.mem.indexOf(u8, exportFailureMessage(error.NoSpace), "disk is full") != null);
    try std.testing.expect(std.mem.indexOf(u8, renameFailureMessage(error.WriteFailed), "disk is full") == null);
    try std.testing.expect(std.mem.indexOf(u8, archiveFailureMessage(error.WriteFailed), "disk is full") == null);
    try std.testing.expect(std.mem.indexOf(u8, exportFailureMessage(error.WriteFailed), "disk is full") == null);
}

test "agentcore listSessions scope all returns folder metadata, honors limit and modified_after_ms, and leaves project scope unchanged" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];

    const sessions_dir = try std.fmt.allocPrint(a, "{s}/sessions", .{base});
    defer a.free(sessions_dir);
    const work_a = try std.fmt.allocPrint(a, "{s}/work-a", .{base});
    defer a.free(work_a);
    const work_b = try std.fmt.allocPrint(a, "{s}/work-b", .{base});
    defer a.free(work_b);
    const util_fs = @import("metacodes-base").util.fs;
    try util_fs.mkdirParents(sessions_dir);
    try util_fs.mkdirParents(work_a);
    try util_fs.mkdirParents(work_b);

    const root_sr: transcript.StateRoot = .{ .path = sessions_dir };
    const sid_a = transcript.genSessionId();
    {
        var w = try transcript.Writer.init(a, work_a, root_sr, "m-a", sid_a);
        defer w.deinit();
        var c = Conversation.init(a);
        defer c.deinit();
        try c.appendText(.user, "alpha task");
        w.flush(&c);
    }
    const sid_b = transcript.genSessionId();
    {
        var w = try transcript.Writer.init(a, work_b, root_sr, "m-b", sid_b);
        defer w.deinit();
        var c = Conversation.init(a);
        defer c.deinit();
        try c.appendText(.user, "beta task");
        w.flush(&c);
    }

    state_root_mod.resetForTest();
    defer state_root_mod.resetForTest();
    try state_root_mod.setFlagOverride(sessions_dir);
    try state_root_mod.setSessionsFlagOverride(sessions_dir);

    var failure: Failure = undefined;
    const proj_req = try std.json.Stringify.valueAlloc(a, .{ .cwd = work_a }, .{});
    defer a.free(proj_req);
    const proj_json = try listSessions(proj_req, &failure);
    defer allocator.free(proj_json);
    try std.testing.expect(std.mem.indexOf(u8, proj_json, sid_a.asSlice()) != null);
    try std.testing.expect(std.mem.indexOf(u8, proj_json, sid_b.asSlice()) == null);
    try std.testing.expect(std.mem.indexOf(u8, proj_json, "\"truncated\"") == null);
    try std.testing.expect(std.mem.indexOf(u8, proj_json, "\"folder_source\"") == null);

    const proj_explicit_req = try std.json.Stringify.valueAlloc(a, .{ .cwd = work_a, .scope = "project" }, .{});
    defer a.free(proj_explicit_req);
    const proj_explicit_json = try listSessions(proj_explicit_req, &failure);
    defer allocator.free(proj_explicit_json);
    try std.testing.expectEqualStrings(proj_json, proj_explicit_json);

    const all_req = try std.json.Stringify.valueAlloc(a, .{ .cwd = work_a, .scope = "all" }, .{});
    defer a.free(all_req);
    const all_json = try listSessions(all_req, &failure);
    defer allocator.free(all_json);
    var parsed = try std.json.parseFromSlice(std.json.Value, a, all_json, .{});
    defer parsed.deinit();
    const obj = parsed.value.object;
    try std.testing.expectEqual(false, obj.get("truncated").?.bool);
    try std.testing.expectEqual(@as(i64, 0), obj.get("unreadable_folders").?.integer);
    const items = obj.get("sessions").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), items.len);

    const lim_req = try std.json.Stringify.valueAlloc(a, .{ .cwd = work_a, .scope = "all", .limit = 1 }, .{});
    defer a.free(lim_req);
    const lim_json = try listSessions(lim_req, &failure);
    defer allocator.free(lim_json);
    var lim_parsed = try std.json.parseFromSlice(std.json.Value, a, lim_json, .{});
    defer lim_parsed.deinit();
    try std.testing.expectEqual(true, lim_parsed.value.object.get("truncated").?.bool);
    try std.testing.expectEqual(@as(usize, 1), lim_parsed.value.object.get("sessions").?.array.items.len);

    const bad_limit = try std.json.Stringify.valueAlloc(a, .{ .cwd = work_a, .scope = "all", .limit = 0 }, .{});
    defer a.free(bad_limit);
    try std.testing.expectError(error.Refused, listSessions(bad_limit, &failure));
    if (failure.result) |r| allocator.free(r);

    const over_limit = try std.json.Stringify.valueAlloc(a, .{ .cwd = work_a, .scope = "all", .limit = 1001 }, .{});
    defer a.free(over_limit);
    try std.testing.expectError(error.Refused, listSessions(over_limit, &failure));
    if (failure.result) |r| allocator.free(r);

    const bad_scope = try std.json.Stringify.valueAlloc(a, .{ .cwd = work_a, .scope = "invalid" }, .{});
    defer a.free(bad_scope);
    try std.testing.expectError(error.Refused, listSessions(bad_scope, &failure));
    if (failure.result) |r| allocator.free(r);

    const no_cwd_all = try listSessions("{\"scope\":\"all\"}", &failure);
    defer allocator.free(no_cwd_all);
    var no_cwd_parsed = try std.json.parseFromSlice(std.json.Value, a, no_cwd_all, .{});
    defer no_cwd_parsed.deinit();
    for (no_cwd_parsed.value.object.get("sessions").?.array.items) |item| {
        try std.testing.expectEqual(false, item.object.get("in_current_folder").?.bool);
    }

    const bad_proj_filter = try std.json.Stringify.valueAlloc(a, .{ .cwd = work_a, .scope = "project", .modified_before_ms = 1000 }, .{});
    defer a.free(bad_proj_filter);
    try std.testing.expectError(error.Refused, listSessions(bad_proj_filter, &failure));
    try std.testing.expect(std.mem.indexOf(u8, failure.result.?, "invalid_filter_for_scope") != null);
    allocator.free(failure.result.?);

    const bad_proj_archived = try std.json.Stringify.valueAlloc(a, .{ .cwd = work_a, .scope = "project", .only_archived = true }, .{});
    defer a.free(bad_proj_archived);
    try std.testing.expectError(error.Refused, listSessions(bad_proj_archived, &failure));
    try std.testing.expect(std.mem.indexOf(u8, failure.result.?, "invalid_filter_for_scope") != null);
    allocator.free(failure.result.?);

    try std.testing.expectError(error.Refused, listSessions("{\"scope\":\"project\"}", &failure));
    try std.testing.expect(std.mem.indexOf(u8, failure.result.?, "invalid_cwd") != null);
    allocator.free(failure.result.?);

    var runtime = try AgentRuntime.create(a, .{});
    defer runtime.destroy() catch {};
    const arch_req = try std.json.Stringify.valueAlloc(a, .{ .cwd = work_b, .session_id = sid_b.asSlice(), .archived = true }, .{});
    defer a.free(arch_req);
    const arch_json = try setArchived(runtime, arch_req, &failure);
    defer allocator.free(arch_json);

    const only_arch_json = try listSessions("{\"scope\":\"all\",\"only_archived\":true}", &failure);
    defer allocator.free(only_arch_json);
    var only_arch_parsed = try std.json.parseFromSlice(std.json.Value, a, only_arch_json, .{});
    defer only_arch_parsed.deinit();
    const arch_items = only_arch_parsed.value.object.get("sessions").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), arch_items.len);
    try std.testing.expectEqualStrings(sid_b.asSlice(), arch_items[0].object.get("session_id").?.string);

    const zero_before_json = try listSessions("{\"scope\":\"all\",\"modified_before_ms\":0}", &failure);
    defer allocator.free(zero_before_json);
    var zero_before_parsed = try std.json.parseFromSlice(std.json.Value, a, zero_before_json, .{});
    defer zero_before_parsed.deinit();
    try std.testing.expectEqual(@as(usize, 0), zero_before_parsed.value.object.get("sessions").?.array.items.len);
}

test "lexical-first lookup allows read, rename, archive, occupancy, handoff and delete after cwd deletion and returns invalid_cwd when missing" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];

    const sessions_dir = try std.fmt.allocPrint(a, "{s}/sessions", .{base});
    defer a.free(sessions_dir);
    const gone_work = try std.fmt.allocPrint(a, "{s}/gone-work", .{base});
    defer a.free(gone_work);
    const util_fs = @import("metacodes-base").util.fs;
    try util_fs.mkdirParents(sessions_dir);
    try util_fs.mkdirParents(gone_work);

    const root_sr: transcript.StateRoot = .{ .path = sessions_dir };
    const sid = transcript.genSessionId();
    {
        var w = try transcript.Writer.init(a, gone_work, root_sr, "m", sid);
        defer w.deinit();
        var c = Conversation.init(a);
        defer c.deinit();
        try c.appendText(.user, "hello deleted folder");
        w.flush(&c);
    }

    const gone_z = try a.dupeZ(u8, gone_work);
    defer a.free(gone_z);
    try std.testing.expectEqual(@as(c_int, 0), pfs.rmdir(gone_z.ptr));

    state_root_mod.resetForTest();
    defer state_root_mod.resetForTest();
    try state_root_mod.setFlagOverride(sessions_dir);
    try state_root_mod.setSessionsFlagOverride(sessions_dir);

    var runtime = try AgentRuntime.create(a, .{});
    defer runtime.destroy() catch {};
    const sharing = @import("session_sharing.zig");
    var outbox: sharing.Outbox = .{};
    var failure: Failure = undefined;

    const read_req = try std.json.Stringify.valueAlloc(a, .{ .cwd = gone_work, .session_id = sid.asSlice() }, .{});
    defer a.free(read_req);
    const read_json = try readMessages(read_req, &failure);
    defer allocator.free(read_json);
    try std.testing.expect(std.mem.indexOf(u8, read_json, "hello deleted folder") != null);

    const occ_req = try std.json.Stringify.valueAlloc(a, .{ .cwd = gone_work, .session_ids = &[_][]const u8{sid.asSlice()} }, .{});
    defer a.free(occ_req);
    const occ_json = try sharing.occupancy(runtime, &outbox, occ_req, &failure);
    defer allocator.free(occ_json);
    try std.testing.expect(std.mem.indexOf(u8, occ_json, "\"exists\":true") != null);

    const handoff_req = try std.json.Stringify.valueAlloc(a, .{ .cwd = gone_work, .session_id = sid.asSlice(), .action = "request" }, .{});
    defer a.free(handoff_req);
    const handoff_json = try sharing.requestHandoff(runtime, &outbox, handoff_req, &failure);
    defer allocator.free(handoff_json);
    try std.testing.expect(std.mem.indexOf(u8, handoff_json, "\"outcome\":\"free\"") != null);

    const ren_req = try std.json.Stringify.valueAlloc(a, .{ .cwd = gone_work, .session_id = sid.asSlice(), .custom_title = "Renamed After Delete" }, .{});
    defer a.free(ren_req);
    const ren_json = try renameSession(runtime, ren_req, &failure);
    defer allocator.free(ren_json);
    try std.testing.expect(std.mem.indexOf(u8, ren_json, "Renamed After Delete") != null);

    const arch_req = try std.json.Stringify.valueAlloc(a, .{ .cwd = gone_work, .session_id = sid.asSlice(), .archived = true }, .{});
    defer a.free(arch_req);
    const arch_json = try setArchived(runtime, arch_req, &failure);
    defer allocator.free(arch_json);
    try std.testing.expect(std.mem.indexOf(u8, arch_json, "\"archived\":true") != null);

    const missing_sid = transcript.genSessionId();
    const missing_read = try std.json.Stringify.valueAlloc(a, .{ .cwd = gone_work, .session_id = missing_sid.asSlice() }, .{});
    defer a.free(missing_read);
    try std.testing.expectError(error.Refused, readMessages(missing_read, &failure));
    try std.testing.expect(std.mem.indexOf(u8, failure.result.?, "invalid_cwd") != null);
    allocator.free(failure.result.?);

    const del_req = try std.json.Stringify.valueAlloc(a, .{ .cwd = gone_work, .session_id = sid.asSlice() }, .{});
    defer a.free(del_req);
    const del_json = try deleteSession(runtime, del_req, &failure);
    defer allocator.free(del_json);
    try std.testing.expect(std.mem.indexOf(u8, del_json, "\"deleted\":true") != null);
}

test "symlink cwd with canonical and legacy copies selects canonical across all six RPCs, hides deleted legacy copy, and refuses invalid_cwd when ambiguous" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];

    const sessions_dir = try std.fmt.allocPrint(a, "{s}/sessions", .{base});
    defer a.free(sessions_dir);
    const real_work = try std.fmt.allocPrint(a, "{s}/real-proj", .{base});
    defer a.free(real_work);
    const link_work = try std.fmt.allocPrint(a, "{s}/link-proj", .{base});
    defer a.free(link_work);
    const util_fs = @import("metacodes-base").util.fs;
    try util_fs.mkdirParents(sessions_dir);
    try util_fs.mkdirParents(real_work);
    try tmp.dir.symLink(std.testing.io, real_work, "link-proj", .{ .is_directory = true });

    const root_sr: transcript.StateRoot = .{ .path = sessions_dir };
    const real_hash = transcript.hashCwd(real_work);
    const link_hash = transcript.hashCwd(link_work);
    const sid = transcript.genSessionId();
    const real_dir = try transcript.sessionDirForHash(a, root_sr, real_hash[0..], sid);
    defer a.free(real_dir);
    const link_dir = try transcript.sessionDirForHash(a, root_sr, link_hash[0..], sid);
    defer a.free(link_dir);
    try util_fs.mkdirParents(real_dir);
    try util_fs.mkdirParents(link_dir);

    const writePair = struct {
        fn run(alloc: std.mem.Allocator, dir: []const u8, meta: []const u8, body: []const u8) !void {
            const mp = try std.fmt.allocPrintSentinel(alloc, "{s}/meta.json", .{dir}, 0);
            defer alloc.free(mp);
            const fd = pfs.open(mp.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o600);
            try std.testing.expect(fd >= 0);
            defer pfs.close(fd);
            try std.testing.expect(pfs.writeAll(fd, meta));
            const tp = try std.fmt.allocPrintSentinel(alloc, "{s}/transcript.jsonl", .{dir}, 0);
            defer alloc.free(tp);
            const tfd = pfs.open(tp.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o600);
            try std.testing.expect(tfd >= 0);
            defer pfs.close(tfd);
            try std.testing.expect(pfs.writeAll(tfd, body));
        }
    }.run;

    try writePair(
        a,
        real_dir,
        "{\"format_version\":1,\"writer_product\":\"metacodes\",\"model\":\"m\",\"last_modified_ns\":2000,\"message_count\":1,\"title_guess\":\"Canonical Real\",\"compact_boundary\":0,\"compact_summary\":null}\n",
        "{\"role\":\"user\",\"blocks\":[{\"type\":\"text\",\"text\":\"canonical-real-copy\"}]}\n",
    );
    try writePair(
        a,
        link_dir,
        "{\"format_version\":1,\"writer_product\":\"metacodes\",\"model\":\"m\",\"last_modified_ns\":1000,\"message_count\":1,\"title_guess\":\"Stale Link\",\"compact_boundary\":0,\"compact_summary\":null}\n",
        "{\"role\":\"user\",\"blocks\":[{\"type\":\"text\",\"text\":\"stale-link-copy\"}]}\n",
    );

    state_root_mod.resetForTest();
    defer state_root_mod.resetForTest();
    try state_root_mod.setFlagOverride(sessions_dir);
    try state_root_mod.setSessionsFlagOverride(sessions_dir);

    const runtime = try AgentRuntime.create(a, .{});
    defer runtime.destroy() catch {};
    const sharing = @import("session_sharing.zig");
    const session_handoff = @import("core_imports.zig").session_handoff;
    var outbox: sharing.Outbox = .{};
    var failure: Failure = undefined;

    const read_req = try std.json.Stringify.valueAlloc(a, .{ .cwd = link_work, .session_id = sid.asSlice() }, .{});
    defer a.free(read_req);
    const read_json = try readMessages(read_req, &failure);
    defer allocator.free(read_json);
    try std.testing.expect(std.mem.indexOf(u8, read_json, "canonical-real-copy") != null);
    try std.testing.expect(std.mem.indexOf(u8, read_json, "stale-link-copy") == null);

    const occ_req = try std.json.Stringify.valueAlloc(a, .{ .cwd = link_work, .session_ids = &[_][]const u8{sid.asSlice()} }, .{});
    defer a.free(occ_req);
    const occ_json = try sharing.occupancy(runtime, &outbox, occ_req, &failure);
    defer allocator.free(occ_json);
    try std.testing.expect(std.mem.indexOf(u8, occ_json, "Canonical Real") != null);
    try std.testing.expect(std.mem.indexOf(u8, occ_json, "Stale Link") == null);

    const sent = try session_handoff.submit(real_dir, .init("metawork"));
    const handoff_req = try std.json.Stringify.valueAlloc(a, .{ .cwd = link_work, .session_id = sid.asSlice(), .action = "request" }, .{});
    defer a.free(handoff_req);
    try std.testing.expectError(error.Refused, sharing.requestHandoff(runtime, &outbox, handoff_req, &failure));
    try std.testing.expectEqual(wire.STATUS_SESSION_HANDOFF_IN_PROGRESS, failure.status);
    if (failure.result) |r| allocator.free(r);
    session_handoff.withdraw(real_dir, sent);

    const ren_req = try std.json.Stringify.valueAlloc(a, .{ .cwd = link_work, .session_id = sid.asSlice(), .custom_title = "Canonical Renamed" }, .{});
    defer a.free(ren_req);
    const ren_json = try renameSession(runtime, ren_req, &failure);
    defer allocator.free(ren_json);
    try std.testing.expect(std.mem.indexOf(u8, ren_json, "Canonical Renamed") != null);
    const real_meta = try transcript.readSessionMeta(real_dir, a);
    defer real_meta.deinit(a);
    const link_meta = try transcript.readSessionMeta(link_dir, a);
    defer link_meta.deinit(a);
    try std.testing.expectEqualStrings("Canonical Renamed", real_meta.custom_title);
    try std.testing.expectEqualStrings("", link_meta.custom_title);

    const arch_req = try std.json.Stringify.valueAlloc(a, .{ .cwd = link_work, .session_id = sid.asSlice(), .archived = true }, .{});
    defer a.free(arch_req);
    const arch_json = try setArchived(runtime, arch_req, &failure);
    defer allocator.free(arch_json);
    const real_meta_arch = try transcript.readSessionMeta(real_dir, a);
    defer real_meta_arch.deinit(a);
    const link_meta_arch = try transcript.readSessionMeta(link_dir, a);
    defer link_meta_arch.deinit(a);
    try std.testing.expect(real_meta_arch.archived);
    try std.testing.expect(!link_meta_arch.archived);

    const del_req = try std.json.Stringify.valueAlloc(a, .{ .cwd = link_work, .session_id = sid.asSlice() }, .{});
    defer a.free(del_req);
    const del_json = try deleteSession(runtime, del_req, &failure);
    defer allocator.free(del_json);
    try std.testing.expect(std.mem.indexOf(u8, del_json, "\"deleted\":true") != null);
    const real_dir_z = try a.dupeZ(u8, real_dir);
    defer a.free(real_dir_z);
    const link_dir_z = try a.dupeZ(u8, link_dir);
    defer a.free(link_dir_z);
    try std.testing.expect(!pfs.exists(real_dir_z.ptr));
    try std.testing.expect(!pfs.exists(link_dir_z.ptr));

    const sid_del = transcript.genSessionId();
    const del_link_dir = try transcript.sessionDirForHash(a, root_sr, link_hash[0..], sid_del);
    defer a.free(del_link_dir);
    try util_fs.mkdirParents(del_link_dir);
    try writePair(
        a,
        del_link_dir,
        "{\"format_version\":1,\"writer_product\":\"metacodes\",\"model\":\"m\",\"last_modified_ns\":1000,\"message_count\":1,\"title_guess\":\"Deleted Legacy\",\"compact_boundary\":0,\"compact_summary\":null}\n",
        "{\"role\":\"user\",\"blocks\":[{\"type\":\"text\",\"text\":\"deleted-legacy-copy\"}]}\n",
    );
    const markers_dir = try std.fmt.allocPrint(a, "{s}/.deleted-sessions", .{sessions_dir});
    defer a.free(markers_dir);
    try util_fs.mkdirParents(markers_dir);
    const marker_path = try std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ markers_dir, sid_del.asSlice() }, 0);
    defer a.free(marker_path);
    {
        const mfd = pfs.open(marker_path.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o600);
        try std.testing.expect(mfd >= 0);
        defer pfs.close(mfd);
        const rec = try std.json.Stringify.valueAlloc(a, .{ .session_id = sid_del.asSlice(), .deleted_at_ms = @as(i64, 1000) }, .{});
        defer a.free(rec);
        try std.testing.expect(pfs.writeAll(mfd, rec));
    }
    try std.testing.expect(transcript.isSessionDeleted(sessions_dir, sid_del.asSlice()));

    const read_del_req = try std.json.Stringify.valueAlloc(a, .{ .cwd = link_work, .session_id = sid_del.asSlice() }, .{});
    defer a.free(read_del_req);
    try std.testing.expectError(error.Refused, readMessages(read_del_req, &failure));
    try std.testing.expect(std.mem.indexOf(u8, failure.result.?, "session_not_found") != null);
    allocator.free(failure.result.?);

    const sid_amb = transcript.genSessionId();
    const amb_real = try transcript.sessionDirForHash(a, root_sr, real_hash[0..], sid_amb);
    defer a.free(amb_real);
    const amb_link = try transcript.sessionDirForHash(a, root_sr, link_hash[0..], sid_amb);
    defer a.free(amb_link);
    try util_fs.mkdirParents(amb_real);
    try util_fs.mkdirParents(amb_link);
    try writePair(
        a,
        amb_real,
        "{\"format_version\":1,\"writer_product\":\"metacodes\",\"model\":\"m\",\"last_modified_ns\":2000,\"message_count\":1,\"title_guess\":\"Amb Real\",\"compact_boundary\":0,\"compact_summary\":null}\n",
        "{\"role\":\"user\",\"blocks\":[{\"type\":\"text\",\"text\":\"amb-real\"}]}\n",
    );
    try writePair(
        a,
        amb_link,
        "{\"format_version\":1,\"writer_product\":\"metacodes\",\"model\":\"m\",\"last_modified_ns\":1000,\"message_count\":1,\"title_guess\":\"Amb Link\",\"compact_boundary\":0,\"compact_summary\":null}\n",
        "{\"role\":\"user\",\"blocks\":[{\"type\":\"text\",\"text\":\"amb-link\"}]}\n",
    );
    const link_work_z = try a.dupeZ(u8, link_work);
    defer a.free(link_work_z);
    try pfs.unlinkPath(link_work_z.ptr);

    const read_amb_req = try std.json.Stringify.valueAlloc(a, .{ .cwd = link_work, .session_id = sid_amb.asSlice() }, .{});
    defer a.free(read_amb_req);
    try std.testing.expectError(error.Refused, readMessages(read_amb_req, &failure));
    try std.testing.expect(std.mem.indexOf(u8, failure.result.?, "invalid_cwd") != null);
    allocator.free(failure.result.?);
}

test "single copy without folder.json stays readable and deletable after cwd deletion" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];

    const sessions_dir = try std.fmt.allocPrint(a, "{s}/sessions", .{base});
    defer a.free(sessions_dir);
    const gone_work = try std.fmt.allocPrint(a, "{s}/gone-no-meta", .{base});
    defer a.free(gone_work);
    const util_fs = @import("metacodes-base").util.fs;
    try util_fs.mkdirParents(sessions_dir);
    try util_fs.mkdirParents(gone_work);

    const root_sr: transcript.StateRoot = .{ .path = sessions_dir };
    const sid = transcript.genSessionId();
    const h = try transcript.sessionCwdHash(a, gone_work);
    const sess_dir = try transcript.sessionDirForHash(a, root_sr, h[0..], sid);
    defer a.free(sess_dir);
    try util_fs.mkdirParents(sess_dir);
    {
        const mp = try std.fmt.allocPrintSentinel(a, "{s}/meta.json", .{sess_dir}, 0);
        defer a.free(mp);
        const fd = pfs.open(mp.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o600);
        try std.testing.expect(fd >= 0);
        defer pfs.close(fd);
        try std.testing.expect(pfs.writeAll(fd, "{\"format_version\":1,\"writer_product\":\"metacodes\",\"model\":\"m\",\"last_modified_ns\":1000,\"message_count\":1,\"title_guess\":\"Solo Deleted Folder\",\"compact_boundary\":0,\"compact_summary\":null}\n"));
        const tp = try std.fmt.allocPrintSentinel(a, "{s}/transcript.jsonl", .{sess_dir}, 0);
        defer a.free(tp);
        const tfd = pfs.open(tp.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o600);
        try std.testing.expect(tfd >= 0);
        defer pfs.close(tfd);
        try std.testing.expect(pfs.writeAll(tfd, "{\"role\":\"user\",\"blocks\":[{\"type\":\"text\",\"text\":\"solo-without-folder-json\"}]}\n"));
    }

    const gone_z = try a.dupeZ(u8, gone_work);
    defer a.free(gone_z);
    try std.testing.expectEqual(@as(c_int, 0), pfs.rmdir(gone_z.ptr));

    state_root_mod.resetForTest();
    defer state_root_mod.resetForTest();
    try state_root_mod.setFlagOverride(sessions_dir);
    try state_root_mod.setSessionsFlagOverride(sessions_dir);

    var failure: Failure = undefined;
    const read_req = try std.json.Stringify.valueAlloc(a, .{ .cwd = gone_work, .session_id = sid.asSlice() }, .{});
    defer a.free(read_req);
    const read_json = try readMessages(read_req, &failure);
    defer allocator.free(read_json);
    try std.testing.expect(std.mem.indexOf(u8, read_json, "solo-without-folder-json") != null);

    const runtime = try AgentRuntime.create(a, .{});
    defer runtime.destroy() catch {};
    const del_req = try std.json.Stringify.valueAlloc(a, .{ .cwd = gone_work, .session_id = sid.asSlice() }, .{});
    defer a.free(del_req);
    const del_json = try deleteSession(runtime, del_req, &failure);
    defer allocator.free(del_json);
    try std.testing.expect(std.mem.indexOf(u8, del_json, "\"deleted\":true") != null);
}

test "importSession keeps unsupported format refusal message owned after returning" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];

    const work_dir = try std.fs.path.join(a, &.{ base, "work" });
    defer a.free(work_dir);
    const state_dir = try std.fs.path.join(a, &.{ base, "state" });
    defer a.free(state_dir);
    const bundle_dir = try std.fs.path.join(a, &.{ base, "bundle" });
    defer a.free(bundle_dir);

    const util_fs = @import("metacodes-base").util.fs;
    try util_fs.mkdirParents(work_dir);
    try util_fs.mkdirParents(state_dir);
    try util_fs.mkdirParents(bundle_dir);

    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "bundle/transcript.jsonl",
        .data = "{\"role\":\"user\",\"blocks\":[{\"type\":\"text\",\"text\":\"hello\"}]}\n",
    });
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "bundle/meta.json",
        .data = "{\"format_version\":99,\"writer_product\":\"future-client\",\"kernel_version\":\"9.9.0\",\"model\":\"m\",\"last_modified_ns\":1,\"message_count\":1}\n",
    });
    const transcript_path = try std.fs.path.join(a, &.{ bundle_dir, "transcript.jsonl" });
    defer a.free(transcript_path);

    state_root_mod.resetForTest();
    defer state_root_mod.resetForTest();
    try state_root_mod.setFlagOverride(state_dir);
    try state_root_mod.setSessionsFlagOverride(state_dir);

    const request = try std.json.Stringify.valueAlloc(a, .{
        .cwd = work_dir,
        .source = session_bundle.source_name,
        .path = transcript_path,
    }, .{});
    defer a.free(request);

    var copies: session_copies.ActiveCopies = .{};
    var failure: Failure = .{ .status = 0, .message = "" };
    try std.testing.expectError(error.Refused, importSession(&copies, request, &failure));
    defer if (failure.result) |res| allocator.free(res);
    defer if (failure.owned_message) |msg| allocator.free(msg);

    try std.testing.expectEqual(wire.STATUS_TRANSCRIPT_FORMAT_UNSUPPORTED, failure.status);
    const owned = failure.owned_message orelse return error.TestExpectedEqual;
    try std.testing.expectEqual(@intFromPtr(owned.ptr), @intFromPtr(failure.message.ptr));
    try std.testing.expectEqual(owned.len, failure.message.len);
    try std.testing.expect(std.mem.indexOf(u8, failure.message, "format_version 99") != null);
    try std.testing.expect(std.mem.indexOf(u8, failure.message, "future-client") != null);
    try std.testing.expect(std.mem.indexOf(u8, failure.message, "9.9.0") != null);

    const result_json = failure.result orelse return error.TestExpectedEqual;
    try std.testing.expect(std.mem.indexOf(u8, result_json, "\"unsupported_transcript_format\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, result_json, "\"format_version\":\"99\"") != null);
}

test "listSessions spells a folder the way the host system writes paths" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expectEqualStrings("C:\\Users\\dev\\repo", try hostFolderSpelling(arena, "C:/Users/dev/repo", true));
    try std.testing.expectEqualStrings("\\\\server\\share\\repo", try hostFolderSpelling(arena, "//server/share/repo", true));
    try std.testing.expectEqualStrings("/home/dev/a\\b", try hostFolderSpelling(arena, "/home/dev/a\\b", false));
}
