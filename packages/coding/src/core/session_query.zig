const std = @import("std");
const platform_timezone = @import("platform").timezone;
const pfs = @import("platform").fs;
const util_time = @import("metacodes-base").util.time;
const transcript = @import("transcript.zig");
const session_autotitle = @import("session_autotitle.zig");

const SessionId = transcript.SessionId;

pub const MAX_AMBIGUOUS_CANDIDATES: usize = 20;
pub const DISPLAY_SEPARATOR: []const u8 = " \xc2\xb7 ";
pub const untitled_session_label: []const u8 = "(untitled session)";
const MIDDLE_DOT_UTF8: []const u8 = "\xc2\xb7";

pub fn displayLabelOrUntitled(label: []const u8) []const u8 {
    return if (label.len > 0) label else untitled_session_label;
}

pub const TitleSource = enum {
    user,
    auto,
    guess,
};

pub const EffectiveTitle = struct {
    text: []const u8,
    source: TitleSource,
};

pub fn effectiveTitle(custom_title: []const u8, auto_title: []const u8, title_guess: []const u8) EffectiveTitle {
    if (custom_title.len > 0) return .{ .text = custom_title, .source = .user };
    if (auto_title.len > 0) return .{ .text = auto_title, .source = .auto };
    return .{ .text = title_guess, .source = .guess };
}

pub fn entryEffectiveTitle(entry: transcript.SessionListEntry) EffectiveTitle {
    const guess = if (entry.title_guess.len > 0) entry.title_guess else entry.title;
    return effectiveTitle(entry.custom_title, entry.auto_title, guess);
}

pub fn normalizeSource(product: []const u8) []const u8 {
    if (product.len == 0) return "metacodes";
    if (std.mem.eql(u8, product, "metacodes") or std.mem.eql(u8, product, "metacodes-agentcore")) {
        return "metacodes";
    }
    if (std.mem.eql(u8, product, "metawork")) return "metawork";
    return product;
}

pub fn effectiveSource(creator_product: []const u8, writer_product: []const u8) []const u8 {
    const raw = if (creator_product.len > 0) creator_product else writer_product;
    return normalizeSource(raw);
}

pub fn effectiveCreatedAtMs(entry: transcript.SessionListEntry) i64 {
    if (entry.created_at_ms > 0) return entry.created_at_ms;
    if (transcript.createdAtMsFromSessionId(entry.id)) |from_id| return from_id;
    const ms = @divFloor(entry.last_modified_ns, std.time.ns_per_ms);
    if (ms <= 0) return 0;
    return std.math.cast(i64, ms) orelse 0;
}

pub const TimeContext = struct {
    now_unix_seconds: i64,
    fixed_offset_minutes: ?i32 = null,

    pub fn systemNow() TimeContext {
        const now_ns = util_time.nowWallNs();
        return .{ .now_unix_seconds = @intCast(@divFloor(now_ns, std.time.ns_per_s)) };
    }

    pub fn offsetMinutesAt(self: TimeContext, unix_seconds: i64) i32 {
        if (self.fixed_offset_minutes) |fixed| return fixed;
        const zone = platform_timezone.boundedLocal(unix_seconds) orelse return 0;
        return zone.offset_minutes;
    }
};

pub const LocalDateTime = struct {
    year: i32,
    month: u8,
    day: u8,
    hour: u8,
    minute: u8,
    second: u8,
};

pub fn localDateTime(unix_seconds: i64, offset_minutes: i32) LocalDateTime {
    const date = platform_timezone.civilDate(unix_seconds, offset_minutes);
    const local_seconds = unix_seconds + @as(i64, offset_minutes) * 60;
    const sod = @mod(local_seconds, std.time.s_per_day);
    return .{
        .year = date.year,
        .month = date.month,
        .day = date.day,
        .hour = @intCast(@divFloor(sod, 3600)),
        .minute = @intCast(@divFloor(@mod(sod, 3600), 60)),
        .second = @intCast(@mod(sod, 60)),
    };
}

pub fn sanitizeTerminalDisplay(allocator: std.mem.Allocator, text: []const u8) error{OutOfMemory}![]u8 {
    return session_autotitle.stripTerminalUnsafe(allocator, text);
}

pub fn normalizeText(allocator: std.mem.Allocator, input: []const u8) error{OutOfMemory}![]u8 {
    const clean = try sanitizeTerminalDisplay(allocator, input);
    errdefer allocator.free(clean);
    for (clean) |*b| {
        if (b.* < 0x80) b.* = std.ascii.toLower(b.*);
    }
    return clean;
}

pub const DisplayLabelInfo = struct {
    entry_index: usize,
    display_label: []const u8,
    time_suffix: []const u8,
    has_time_suffix: bool,
    source: []const u8,
    title_source: TitleSource,
};

pub fn freeDisplayLabels(allocator: std.mem.Allocator, labels: []DisplayLabelInfo) void {
    for (labels) |item| {
        allocator.free(item.display_label);
        if (item.time_suffix.len > 0) allocator.free(item.time_suffix);
    }
    allocator.free(labels);
}

const PreparedItem = struct {
    entry_index: usize,
    entry: transcript.SessionListEntry,
    effective_title: []const u8,
    title_source: TitleSource,
    norm_title: []const u8,
    norm_title_guess: []const u8 = "",
    norm_auto_title: []const u8 = "",
    source: []const u8,
    created_at_ms: i64,
    local_dt: LocalDateTime,
    has_time_suffix: bool = false,
    time_suffix: []const u8 = "",
    display_label: []const u8 = "",
    norm_display_label: []const u8 = "",
    norm_space_label: []const u8 = "",
};

fn buildPreparedItems(
    arena: std.mem.Allocator,
    entries: []const transcript.SessionListEntry,
    include_archived: bool,
    time_ctx_opt: ?TimeContext,
) error{OutOfMemory}![]PreparedItem {
    const time_ctx = time_ctx_opt orelse TimeContext.systemNow();
    const now_offset = time_ctx.offsetMinutesAt(time_ctx.now_unix_seconds);
    const now_year = platform_timezone.civilDate(time_ctx.now_unix_seconds, now_offset).year;

    var items = std.ArrayList(PreparedItem).empty;
    for (entries, 0..) |entry, idx| {
        if (!include_archived and entry.archived) continue;
        const eff = entryEffectiveTitle(entry);
        const clean_title = try sanitizeTerminalDisplay(arena, eff.text);
        const norm_title = try normalizeText(arena, clean_title);
        const raw_guess = if (entry.title_guess.len > 0) entry.title_guess else entry.title;
        const norm_guess = if (eff.source != .guess and raw_guess.len > 0) try normalizeText(arena, raw_guess) else "";
        const norm_auto = if (eff.source == .user and entry.auto_title.len > 0) try normalizeText(arena, entry.auto_title) else "";
        const src = effectiveSource(entry.creator_product, entry.writer_product);
        const created_ms = effectiveCreatedAtMs(entry);
        const created_s = @divFloor(created_ms, 1000);
        const off = time_ctx.offsetMinutesAt(created_s);
        const dt = localDateTime(created_s, off);
        try items.append(arena, .{
            .entry_index = idx,
            .entry = entry,
            .effective_title = clean_title,
            .title_source = eff.source,
            .norm_title = norm_title,
            .norm_title_guess = norm_guess,
            .norm_auto_title = norm_auto,
            .source = src,
            .created_at_ms = created_ms,
            .local_dt = dt,
        });
    }

    var groups = std.StringHashMap(std.ArrayList(usize)).init(arena);
    for (items.items, 0..) |item, i| {
        const key = try std.fmt.allocPrint(arena, "{s}\x00{s}\x00{s}", .{ item.entry.folder_hash, item.source, item.norm_title });
        const gop = try groups.getOrPut(key);
        if (!gop.found_existing) {
            gop.value_ptr.* = .empty;
        }
        try gop.value_ptr.append(arena, i);
    }

    var group_iter = groups.valueIterator();
    while (group_iter.next()) |indices| {
        if (indices.items.len <= 1) {
            const idx = indices.items[0];
            items.items[idx].has_time_suffix = false;
            items.items[idx].time_suffix = "";
            items.items[idx].display_label = items.items[idx].effective_title;
            items.items[idx].norm_display_label = items.items[idx].norm_title;
            items.items[idx].norm_space_label = items.items[idx].norm_title;
            continue;
        }

        var needs_year = false;
        var needs_seconds = false;
        for (indices.items, 0..) |idx_a, a_pos| {
            const dt_a = items.items[idx_a].local_dt;
            if (dt_a.year != now_year) needs_year = true;
            for (indices.items[a_pos + 1 ..]) |idx_b| {
                const dt_b = items.items[idx_b].local_dt;
                if (dt_a.year == dt_b.year and
                    dt_a.month == dt_b.month and
                    dt_a.day == dt_b.day and
                    dt_a.hour == dt_b.hour and
                    dt_a.minute == dt_b.minute)
                {
                    needs_seconds = true;
                }
            }
        }

        for (indices.items) |idx| {
            const suffix = try formatTimeSuffix(arena, items.items[idx].local_dt, needs_year, needs_seconds);

            const base = if (items.items[idx].effective_title.len > 0) items.items[idx].effective_title else untitled_session_label;
            const label = try std.fmt.allocPrint(arena, "{s}" ++ DISPLAY_SEPARATOR ++ "{s}", .{ base, suffix });
            const norm_label = try normalizeText(arena, label);
            const norm_space = if (items.items[idx].norm_title.len > 0)
                try std.fmt.allocPrint(arena, "{s} {s}", .{ items.items[idx].norm_title, suffix })
            else
                suffix;

            items.items[idx].has_time_suffix = true;
            items.items[idx].time_suffix = suffix;
            items.items[idx].display_label = label;
            items.items[idx].norm_display_label = norm_label;
            items.items[idx].norm_space_label = norm_space;
        }
    }

    return items.toOwnedSlice(arena);
}

pub fn formatTimeSuffix(allocator: std.mem.Allocator, dt: LocalDateTime, with_year: bool, with_seconds: bool) error{OutOfMemory}![]u8 {
    const year_u: u32 = @intCast(@max(0, dt.year));
    return if (with_year and with_seconds)
        std.fmt.allocPrint(allocator, "{d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}:{d:0>2}", .{ year_u, dt.month, dt.day, dt.hour, dt.minute, dt.second })
    else if (with_year)
        std.fmt.allocPrint(allocator, "{d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}", .{ year_u, dt.month, dt.day, dt.hour, dt.minute })
    else if (with_seconds)
        std.fmt.allocPrint(allocator, "{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}:{d:0>2}", .{ dt.month, dt.day, dt.hour, dt.minute, dt.second })
    else
        std.fmt.allocPrint(allocator, "{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}", .{ dt.month, dt.day, dt.hour, dt.minute });
}

pub fn computeDisplayLabels(
    allocator: std.mem.Allocator,
    entries: []const transcript.SessionListEntry,
    include_archived: bool,
    time_ctx: ?TimeContext,
) error{OutOfMemory}![]DisplayLabelInfo {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const prepared = try buildPreparedItems(arena, entries, include_archived, time_ctx);
    var out = std.ArrayList(DisplayLabelInfo).empty;
    errdefer {
        for (out.items) |item| {
            allocator.free(item.display_label);
            if (item.time_suffix.len > 0) allocator.free(item.time_suffix);
        }
        out.deinit(allocator);
    }

    for (prepared) |item| {
        const label = try allocator.dupe(u8, item.display_label);
        errdefer allocator.free(label);
        const suffix = if (item.time_suffix.len > 0) try allocator.dupe(u8, item.time_suffix) else "";
        errdefer if (suffix.len > 0) allocator.free(suffix);
        try out.append(allocator, .{
            .entry_index = item.entry_index,
            .display_label = label,
            .time_suffix = suffix,
            .has_time_suffix = item.has_time_suffix,
            .source = item.source,
            .title_source = item.title_source,
        });
    }
    return out.toOwnedSlice(allocator);
}

fn matchLabelWithTrailingSep(norm_title: []const u8, time_suffix: []const u8, q_norm: []const u8) bool {
    if (time_suffix.len == 0) return false;
    if (!std.mem.endsWith(u8, q_norm, time_suffix)) return false;
    const before_suffix = q_norm[0 .. q_norm.len - time_suffix.len];
    if (before_suffix.len == 0) return false;

    const trimmed_before_dot = std.mem.trimEnd(u8, before_suffix, " ");
    if (std.mem.endsWith(u8, trimmed_before_dot, MIDDLE_DOT_UTF8)) {
        const before_dot = std.mem.trimEnd(u8, trimmed_before_dot[0 .. trimmed_before_dot.len - MIDDLE_DOT_UTF8.len], " ");
        if (std.mem.eql(u8, before_dot, norm_title)) return true;
    }

    if (before_suffix[before_suffix.len - 1] == ' ') {
        const before_space = std.mem.trimEnd(u8, before_suffix, " ");
        if (std.mem.eql(u8, before_space, norm_title)) return true;
    }

    return false;
}

fn compareUpdatedDesc(_: void, a: PreparedItem, b: PreparedItem) bool {
    if (a.entry.last_modified_ns != b.entry.last_modified_ns) {
        return a.entry.last_modified_ns > b.entry.last_modified_ns;
    }
    if (a.created_at_ms != b.created_at_ms) {
        return a.created_at_ms > b.created_at_ms;
    }
    return std.mem.order(u8, a.entry.id, b.entry.id) == .gt;
}

fn compareCreatedDesc(_: void, a: PreparedItem, b: PreparedItem) bool {
    if (a.created_at_ms != b.created_at_ms) {
        return a.created_at_ms > b.created_at_ms;
    }
    if (a.entry.last_modified_ns != b.entry.last_modified_ns) {
        return a.entry.last_modified_ns > b.entry.last_modified_ns;
    }
    return std.mem.order(u8, a.entry.id, b.entry.id) == .gt;
}

pub const MatchReason = enum {
    latest,
    session_id,
    raw_title,
    display_label,
};

pub const Candidate = struct {
    entry_index: usize,
    entry: transcript.SessionListEntry,
    display_label: []const u8,
    has_time_suffix: bool,
    source: []const u8,
    title_source: TitleSource,
    match_reason: MatchReason,
};

pub const Ambiguous = struct {
    candidates: []Candidate,
    cross_source: bool,
    same_second_collision: bool,
    total_matches: usize,
    truncated_count: usize,
    total_sessions: usize,
};

pub const NotFound = struct {
    total: usize,
};

pub const ResolveRequest = struct {
    query: []const u8 = "",
    latest: bool = false,
    include_archived: bool = false,
    time_context: ?TimeContext = null,
};

pub const ResolveResult = union(enum) {
    one: Candidate,
    ambiguous: Ambiguous,
    not_found: NotFound,
    no_sessions,
    empty_query,

    pub fn deinit(self: *ResolveResult, allocator: std.mem.Allocator) void {
        switch (self.*) {
            .one => |cand| allocator.free(cand.display_label),
            .ambiguous => |amb| {
                for (amb.candidates) |cand| allocator.free(cand.display_label);
                allocator.free(amb.candidates);
            },
            .not_found, .no_sessions, .empty_query => {},
        }
        self.* = .no_sessions;
    }
};

const MatchedPrepared = struct {
    item: PreparedItem,
    reason: MatchReason,
};

fn collectExactMatches(
    arena: std.mem.Allocator,
    prepared: []const PreparedItem,
    q_norm: []const u8,
    source_filter: ?[]const u8,
) error{OutOfMemory}![]MatchedPrepared {
    var matches = std.ArrayList(MatchedPrepared).empty;
    if (q_norm.len == 0) return matches.toOwnedSlice(arena);

    var seen_ids = std.StringHashMap(void).init(arena);
    for (prepared) |item| {
        if (source_filter) |src| {
            if (!std.mem.eql(u8, item.source, src)) continue;
        }
        const raw_match = std.mem.eql(u8, item.norm_title, q_norm);
        const label_match = item.has_time_suffix and matchLabelWithTrailingSep(item.norm_title, item.time_suffix, q_norm);
        if (!raw_match and !label_match) continue;
        const gop = try seen_ids.getOrPut(item.entry.id);
        if (gop.found_existing) continue;
        try matches.append(arena, .{
            .item = item,
            .reason = if (raw_match) .raw_title else .display_label,
        });
    }
    return matches.toOwnedSlice(arena);
}

fn collectHistoricalExactMatches(
    arena: std.mem.Allocator,
    prepared: []const PreparedItem,
    q_norm: []const u8,
    source_filter: ?[]const u8,
) error{OutOfMemory}![]MatchedPrepared {
    var matches = std.ArrayList(MatchedPrepared).empty;
    if (q_norm.len == 0) return matches.toOwnedSlice(arena);

    var seen_ids = std.StringHashMap(void).init(arena);
    for (prepared) |item| {
        if (source_filter) |src| {
            if (!std.mem.eql(u8, item.source, src)) continue;
        }
        const guess_match = item.norm_title_guess.len > 0 and std.mem.eql(u8, item.norm_title_guess, q_norm);
        const auto_match = item.norm_auto_title.len > 0 and std.mem.eql(u8, item.norm_auto_title, q_norm);
        if (!guess_match and !auto_match) continue;
        const gop = try seen_ids.getOrPut(item.entry.id);
        if (gop.found_existing) continue;
        try matches.append(arena, .{
            .item = item,
            .reason = .raw_title,
        });
    }
    return matches.toOwnedSlice(arena);
}

fn isKnownSourceQualifier(prepared: []const PreparedItem, candidate: []const u8) bool {
    if (candidate.len == 0) return false;
    if (std.mem.eql(u8, candidate, "metacodes") or std.mem.eql(u8, candidate, "metawork")) return true;
    for (prepared) |item| {
        if (std.mem.eql(u8, item.source, candidate)) return true;
    }
    return false;
}

const SourceSuffixSplit = struct {
    base_query: []const u8,
    source: []const u8,
};

fn splitSourceQualifier(prepared: []const PreparedItem, q: []const u8) ?SourceSuffixSplit {
    if (q.len < 4 or q[q.len - 1] != ']') return null;
    const open_idx = std.mem.lastIndexOfScalar(u8, q, '[') orelse return null;
    if (open_idx == 0) return null;
    const before_open = q[open_idx - 1];
    if (before_open != ' ' and before_open != '\t') return null;
    const src = q[open_idx + 1 .. q.len - 1];
    if (!isKnownSourceQualifier(prepared, src)) return null;
    const base = std.mem.trimEnd(u8, q[0..open_idx], " \t\r\n");
    if (base.len == 0) return null;
    return .{ .base_query = base, .source = src };
}

fn buildResolveOutcome(
    allocator: std.mem.Allocator,
    matches: []const MatchedPrepared,
    total_sessions: usize,
) error{OutOfMemory}!ResolveResult {
    if (matches.len == 1) {
        const m = matches[0];
        return .{ .one = .{
            .entry_index = m.item.entry_index,
            .entry = m.item.entry,
            .display_label = try allocator.dupe(u8, m.item.display_label),
            .has_time_suffix = m.item.has_time_suffix,
            .source = m.item.source,
            .title_source = m.item.title_source,
            .match_reason = m.reason,
        } };
    }

    var cross_source = false;
    var same_second_collision = false;
    const first_source = matches[0].item.source;
    for (matches, 0..) |a, i| {
        if (!std.mem.eql(u8, a.item.source, first_source)) cross_source = true;
        if (a.item.has_time_suffix) {
            for (matches[i + 1 ..]) |b| {
                if (b.item.has_time_suffix and
                    std.mem.eql(u8, a.item.source, b.item.source) and
                    std.mem.eql(u8, a.item.display_label, b.item.display_label))
                {
                    same_second_collision = true;
                }
            }
        }
    }

    const keep = @min(matches.len, MAX_AMBIGUOUS_CANDIDATES);
    const out = try allocator.alloc(Candidate, keep);
    var built: usize = 0;
    errdefer {
        for (out[0..built]) |cand| allocator.free(cand.display_label);
        allocator.free(out);
    }
    for (matches[0..keep], 0..) |m, idx| {
        out[idx] = .{
            .entry_index = m.item.entry_index,
            .entry = m.item.entry,
            .display_label = try allocator.dupe(u8, m.item.display_label),
            .has_time_suffix = m.item.has_time_suffix,
            .source = m.item.source,
            .title_source = m.item.title_source,
            .match_reason = m.reason,
        };
        built += 1;
    }

    return .{ .ambiguous = .{
        .candidates = out,
        .cross_source = cross_source,
        .same_second_collision = same_second_collision,
        .total_matches = matches.len,
        .truncated_count = matches.len - keep,
        .total_sessions = total_sessions,
    } };
}

pub fn resolve(
    allocator: std.mem.Allocator,
    entries: []const transcript.SessionListEntry,
    request: ResolveRequest,
) error{OutOfMemory}!ResolveResult {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const prepared = try buildPreparedItems(arena, entries, request.include_archived, request.time_context);
    std.sort.heap(PreparedItem, prepared, {}, compareUpdatedDesc);

    if (request.latest) {
        if (prepared.len == 0) return .no_sessions;
        const top = prepared[0];
        return .{ .one = .{
            .entry_index = top.entry_index,
            .entry = top.entry,
            .display_label = try allocator.dupe(u8, top.display_label),
            .has_time_suffix = top.has_time_suffix,
            .source = top.source,
            .title_source = top.title_source,
            .match_reason = .latest,
        } };
    }

    const q = std.mem.trim(u8, request.query, " \t\r\n");
    if (q.len == 0) return .empty_query;

    if (SessionId.fromSlice(q) != null) {
        for (prepared) |item| {
            if (std.mem.eql(u8, item.entry.id, q)) {
                return .{ .one = .{
                    .entry_index = item.entry_index,
                    .entry = item.entry,
                    .display_label = try allocator.dupe(u8, item.display_label),
                    .has_time_suffix = item.has_time_suffix,
                    .source = item.source,
                    .title_source = item.title_source,
                    .match_reason = .session_id,
                } };
            }
        }
    }

    const q_norm = try normalizeText(arena, q);
    if (q_norm.len == 0) return .empty_query;
    const direct_matches = try collectExactMatches(arena, prepared, q_norm, null);
    if (direct_matches.len > 0) {
        return buildResolveOutcome(allocator, direct_matches, prepared.len);
    }

    const source_split = splitSourceQualifier(prepared, q);
    if (source_split) |split| {
        const base_norm = try normalizeText(arena, split.base_query);
        const scoped_matches = try collectExactMatches(arena, prepared, base_norm, split.source);
        if (scoped_matches.len > 0) {
            return buildResolveOutcome(allocator, scoped_matches, prepared.len);
        }
    }

    const historical_direct = try collectHistoricalExactMatches(arena, prepared, q_norm, null);
    if (historical_direct.len > 0) {
        return buildResolveOutcome(allocator, historical_direct, prepared.len);
    }

    if (source_split) |split| {
        const base_norm = try normalizeText(arena, split.base_query);
        const historical_scoped = try collectHistoricalExactMatches(arena, prepared, base_norm, split.source);
        if (historical_scoped.len > 0) {
            return buildResolveOutcome(allocator, historical_scoped, prepared.len);
        }
    }

    return .{ .not_found = .{ .total = prepared.len } };
}

fn hasMixedReasonCollision(candidates: []const Candidate) bool {
    var saw_raw = false;
    var saw_label = false;
    for (candidates) |cand| {
        if (cand.match_reason == .raw_title) saw_raw = true;
        if (cand.match_reason == .display_label) saw_label = true;
    }
    return saw_raw and saw_label;
}

fn candidateSharesSecond(candidates: []const Candidate, target: Candidate) bool {
    if (!target.has_time_suffix) return false;
    var count: usize = 0;
    for (candidates) |other| {
        if (other.has_time_suffix and
            std.mem.eql(u8, other.source, target.source) and
            std.mem.eql(u8, other.display_label, target.display_label))
        {
            count += 1;
        }
    }
    return count >= 2;
}

pub fn formatResolveError(
    allocator: std.mem.Allocator,
    query: []const u8,
    result: ResolveResult,
) error{OutOfMemory}!?[]u8 {
    switch (result) {
        .one => return null,
        .empty_query => return try allocator.dupe(u8, "error: --resume: query must not be empty"),
        .no_sessions => return try allocator.dupe(u8, "error: --resume: no saved sessions in this directory."),
        .not_found => |nf| {
            const clean_query = try sanitizeTerminalDisplay(allocator, query);
            defer allocator.free(clean_query);
            return try std.fmt.allocPrint(
                allocator,
                "error: --resume: no session matching '{s}' ({d} sessions in this directory). Run --resume in a terminal to pick one.",
                .{ clean_query, nf.total },
            );
        },
        .ambiguous => |amb| {
            const clean_query = try sanitizeTerminalDisplay(allocator, query);
            defer allocator.free(clean_query);
            var aw: std.Io.Writer.Allocating = .init(allocator);
            errdefer aw.deinit();
            const w = &aw.writer;
            w.print("error: --resume: {d} sessions match '{s}':\n", .{ amb.total_matches, clean_query }) catch return error.OutOfMemory;
            const mixed_reason = hasMixedReasonCollision(amb.candidates);
            var all_same_second = amb.candidates.len > 0;
            for (amb.candidates) |cand| {
                const shares_second = candidateSharesSecond(amb.candidates, cand);
                if (!shares_second) all_same_second = false;
                const clean_label = try sanitizeTerminalDisplay(allocator, cand.display_label);
                defer allocator.free(clean_label);
                const shown_label = displayLabelOrUntitled(clean_label);
                w.writeAll("  ") catch return error.OutOfMemory;
                w.writeAll(shown_label) catch return error.OutOfMemory;
                if (amb.cross_source) {
                    const clean_source = try sanitizeTerminalDisplay(allocator, cand.source);
                    defer allocator.free(clean_source);
                    w.print(" [{s}]", .{clean_source}) catch return error.OutOfMemory;
                }
                if (shares_second) {
                    w.writeAll(" (same second \xe2\x80\x94 run /resume to pick or rename one)") catch return error.OutOfMemory;
                } else if (mixed_reason) {
                    if (cand.match_reason == .raw_title) {
                        w.writeAll(" (raw title)") catch return error.OutOfMemory;
                    } else if (cand.match_reason == .display_label) {
                        w.writeAll(" (timestamped)") catch return error.OutOfMemory;
                    }
                }
                w.writeByte('\n') catch return error.OutOfMemory;
            }
            if (amb.truncated_count > 0) {
                w.print("  ... and {d} more\n", .{amb.truncated_count}) catch return error.OutOfMemory;
            }
            if (mixed_reason and amb.same_second_collision) {
                w.writeAll("Some candidates share the same label; run `metacodes --resume` in a terminal to pick or rename one.") catch return error.OutOfMemory;
            } else if (mixed_reason) {
                w.writeAll("A raw session title collides with a timestamped label; run `metacodes --resume` in a terminal to pick or rename one.") catch return error.OutOfMemory;
            } else if (amb.same_second_collision and all_same_second) {
                w.writeAll("These sessions were created in the same second; run `metacodes --resume` in a terminal to pick or rename one.") catch return error.OutOfMemory;
            } else if (amb.same_second_collision) {
                w.writeAll("Copy an unambiguous line above to --resume \"<line>\", or run `metacodes --resume` in a terminal to pick or rename.") catch return error.OutOfMemory;
            } else {
                w.writeAll("Copy one line above to --resume \"<line>\", or run `metacodes --resume` in a terminal to pick or rename.") catch return error.OutOfMemory;
            }
            return try aw.toOwnedSlice();
        },
    }
}

pub fn formatResumingNotice(allocator: std.mem.Allocator, display_label: []const u8) error{OutOfMemory}![]u8 {
    const clean = try sanitizeTerminalDisplay(allocator, display_label);
    defer allocator.free(clean);
    const shown = displayLabelOrUntitled(clean);
    return std.fmt.allocPrint(allocator, "Resuming: {s}", .{shown});
}

pub const MatchMode = enum {
    picker,
    exact_or_substring,
};

pub const SortOrder = enum {
    updated_desc,
    created_desc,
};

pub const ListOptions = struct {
    query: []const u8 = "",
    match_mode: MatchMode = .picker,
    source: []const u8 = "all",
    sort: SortOrder = .updated_desc,
    include_archived: bool = false,
    only_archived: bool = false,
    time_context: ?TimeContext = null,
};

pub const ListedSession = struct {
    entry_index: usize,
    entry: transcript.SessionListEntry,
    display_label: []const u8,
    has_time_suffix: bool,
    source: []const u8,
    title_source: TitleSource,
};

pub fn freeListedSessions(allocator: std.mem.Allocator, items: []ListedSession) void {
    for (items) |item| allocator.free(item.display_label);
    allocator.free(items);
}

fn isSubsequenceUtf8(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    var h_iter = (std.unicode.Utf8View.init(haystack) catch return false).iterator();
    var n_iter = (std.unicode.Utf8View.init(needle) catch return false).iterator();
    var want = n_iter.nextCodepoint() orelse return true;
    while (h_iter.nextCodepoint()) |cp| {
        if (cp == want) {
            want = n_iter.nextCodepoint() orelse return true;
        }
    }
    return false;
}

const BucketedItem = struct {
    bucket: u8,
    item: PreparedItem,
};

fn classifyQueryBucket(item: PreparedItem, trimmed_query: []const u8, q_norm: []const u8, match_mode: MatchMode) ?u8 {
    if (trimmed_query.len == 0) return 0;
    if (SessionId.fromSlice(trimmed_query) != null and std.mem.eql(u8, item.entry.id, trimmed_query)) {
        return 0;
    }
    if (q_norm.len == 0) return null;
    if (std.mem.indexOf(u8, item.norm_display_label, q_norm) != null) return 1;
    if (item.has_time_suffix and std.mem.indexOf(u8, item.norm_space_label, q_norm) != null) return 1;
    if (std.mem.indexOf(u8, item.norm_title, q_norm) != null) return 2;
    if (match_mode == .picker and isSubsequenceUtf8(item.norm_title, q_norm)) return 3;
    return null;
}

pub fn list(
    allocator: std.mem.Allocator,
    entries: []const transcript.SessionListEntry,
    options: ListOptions,
) error{OutOfMemory}![]ListedSession {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const prepared = try buildPreparedItems(arena, entries, options.include_archived or options.only_archived, options.time_context);
    const trimmed_query = std.mem.trim(u8, options.query, " \t\r\n");
    const q_norm = if (trimmed_query.len > 0) try normalizeText(arena, trimmed_query) else "";
    const filter_source = options.source.len > 0 and !std.mem.eql(u8, options.source, "all");

    var bucketed = std.ArrayList(BucketedItem).empty;
    for (prepared) |item| {
        if (options.only_archived and !item.entry.archived) continue;
        if (filter_source and !std.mem.eql(u8, item.source, options.source)) continue;
        const bucket = classifyQueryBucket(item, trimmed_query, q_norm, options.match_mode) orelse continue;
        try bucketed.append(arena, .{ .bucket = bucket, .item = item });
    }

    std.sort.heap(BucketedItem, bucketed.items, options.sort, struct {
        fn lt(sort_order: SortOrder, a: BucketedItem, b: BucketedItem) bool {
            if (a.bucket != b.bucket) return a.bucket < b.bucket;
            return switch (sort_order) {
                .updated_desc => compareUpdatedDesc({}, a.item, b.item),
                .created_desc => compareCreatedDesc({}, a.item, b.item),
            };
        }
    }.lt);

    const out = try allocator.alloc(ListedSession, bucketed.items.len);
    var built: usize = 0;
    errdefer {
        for (out[0..built]) |item| allocator.free(item.display_label);
        allocator.free(out);
    }
    for (bucketed.items, 0..) |b_item, idx| {
        out[idx] = .{
            .entry_index = b_item.item.entry_index,
            .entry = b_item.item.entry,
            .display_label = try allocator.dupe(u8, b_item.item.display_label),
            .has_time_suffix = b_item.item.has_time_suffix,
            .source = b_item.item.source,
            .title_source = b_item.item.title_source,
        };
        built += 1;
    }
    return out;
}

fn readFixtureBytes(allocator: std.mem.Allocator, rel_path: [:0]const u8) ![]u8 {
    const fd = pfs.openReadShared(rel_path.ptr);
    if (fd < 0) return error.FileNotFound;
    defer _ = pfs.close(fd);
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(allocator);
    var buf: [4096]u8 = undefined;
    while (true) {
        const n = pfs.read(fd, &buf);
        if (n < 0) return error.ReadFailed;
        if (n == 0) break;
        try out.appendSlice(allocator, buf[0..@intCast(n)]);
    }
    return out.toOwnedSlice(allocator);
}

test "effectiveTitle priority user > auto > guess" {
    const t1 = effectiveTitle("custom", "auto", "guess");
    try std.testing.expectEqualStrings("custom", t1.text);
    try std.testing.expectEqual(TitleSource.user, t1.source);

    const t2 = effectiveTitle("", "auto", "guess");
    try std.testing.expectEqualStrings("auto", t2.text);
    try std.testing.expectEqual(TitleSource.auto, t2.source);

    const t3 = effectiveTitle("", "", "guess");
    try std.testing.expectEqualStrings("guess", t3.text);
    try std.testing.expectEqual(TitleSource.guess, t3.source);

    const t4 = effectiveTitle("", "", "");
    try std.testing.expectEqualStrings("", t4.text);
    try std.testing.expectEqual(TitleSource.guess, t4.source);
}

test "untitled sessions that collide get the untitled label before their time suffix" {
    const a = std.testing.allocator;
    const entries = [_]transcript.SessionListEntry{
        .{ .id = "000001a25100000000000301", .path = "a", .title = "", .last_modified_ns = 1, .message_count = 1, .model = "m", .created_at_ms = 1797670567000, .creator_product = "metacodes" },
        .{ .id = "000001a25100000000000302", .path = "b", .title = "", .last_modified_ns = 2, .message_count = 1, .model = "m", .created_at_ms = 1797674167000, .creator_product = "metacodes" },
    };
    const labels = try computeDisplayLabels(a, &entries, false, .{ .now_unix_seconds = 1797818400, .fixed_offset_minutes = 0 });
    defer freeDisplayLabels(a, labels);
    try std.testing.expectEqual(@as(usize, 2), labels.len);
    for (labels) |label| {
        try std.testing.expect(label.has_time_suffix);
        try std.testing.expect(std.mem.startsWith(u8, label.display_label, untitled_session_label ++ DISPLAY_SEPARATOR));
    }
    try std.testing.expect(!std.mem.eql(u8, labels[0].display_label, labels[1].display_label));
}

test "colliding untitled sessions in the current year are labelled MM-DD HH:MM" {
    const a = std.testing.allocator;
    const entries = [_]transcript.SessionListEntry{
        .{ .id = "000001a25100000000000311", .path = "a", .title = "", .last_modified_ns = 1, .message_count = 1, .model = "m", .created_at_ms = 1797670567000, .creator_product = "metacodes" },
        .{ .id = "000001a25100000000000312", .path = "b", .title = "", .last_modified_ns = 2, .message_count = 1, .model = "m", .created_at_ms = 1797674167000, .creator_product = "metacodes" },
    };
    const labels = try computeDisplayLabels(a, &entries, false, .{ .now_unix_seconds = 1797818400, .fixed_offset_minutes = 0 });
    defer freeDisplayLabels(a, labels);
    try std.testing.expectEqualStrings("(untitled session) \xc2\xb7 12-19 08:56", labels[0].display_label);
    try std.testing.expectEqualStrings("(untitled session) \xc2\xb7 12-19 09:56", labels[1].display_label);
}

test "colliding untitled sessions from another year are labelled YYYY-MM-DD HH:MM" {
    const a = std.testing.allocator;
    const entries = [_]transcript.SessionListEntry{
        .{ .id = "000001a25100000000000321", .path = "a", .title = "", .last_modified_ns = 1, .message_count = 1, .model = "m", .created_at_ms = 1767225600000, .creator_product = "metacodes" },
        .{ .id = "000001a25100000000000322", .path = "b", .title = "", .last_modified_ns = 2, .message_count = 1, .model = "m", .created_at_ms = 1797670567000, .creator_product = "metacodes" },
    };
    const labels = try computeDisplayLabels(a, &entries, false, .{ .now_unix_seconds = 1830297600, .fixed_offset_minutes = 0 });
    defer freeDisplayLabels(a, labels);
    try std.testing.expectEqualStrings("(untitled session) \xc2\xb7 2026-01-01 00:00", labels[0].display_label);
    try std.testing.expectEqualStrings("(untitled session) \xc2\xb7 2026-12-19 08:56", labels[1].display_label);
}

test "resume_resolve_vectors.json full suite" {
    const a = std.testing.allocator;
    const bytes = try readFixtureBytes(a, "tests/fixtures/resume_resolve_vectors.json");
    defer a.free(bytes);

    var parsed = try std.json.parseFromSlice(std.json.Value, a, bytes, .{});
    defer parsed.deinit();
    const root = parsed.value.object;
    const now_unix_s: i64 = @intCast(root.get("now_unix_s").?.integer);

    const dataset_arr = root.get("dataset").?.array.items;
    var entries = try a.alloc(transcript.SessionListEntry, dataset_arr.len);
    defer a.free(entries);
    var short_names = try a.alloc([]const u8, dataset_arr.len);
    defer a.free(short_names);

    for (dataset_arr, 0..) |item_v, idx| {
        const obj = item_v.object;
        short_names[idx] = obj.get("name").?.string;
        const title_guess = obj.get("title_guess").?.string;
        const auto_title = if (obj.get("auto_title")) |v| v.string else "";
        const custom_title = obj.get("custom_title").?.string;
        const eff = effectiveTitle(custom_title, auto_title, title_guess);
        entries[idx] = .{
            .id = obj.get("session_id").?.string,
            .path = obj.get("session_id").?.string,
            .title = eff.text,
            .title_guess = title_guess,
            .auto_title = auto_title,
            .custom_title = custom_title,
            .created_at_ms = @intCast(obj.get("created_at_ms").?.integer),
            .last_modified_ns = @as(i128, obj.get("updated_ns").?.integer),
            .message_count = 1,
            .model = "test-model",
            .creator_product = obj.get("creator_product").?.string,
            .writer_product = obj.get("writer_product").?.string,
            .archived = obj.get("archived").?.bool,
        };
    }

    const label_cases = root.get("display_label_vectors").?.array.items;
    for (label_cases) |case_v| {
        const obj = case_v.object;
        const tz_offset: i32 = @intCast(obj.get("tz_offset_minutes").?.integer);
        const include_archived = if (obj.get("include_archived")) |v| v.bool else false;
        const labels = try computeDisplayLabels(a, entries, include_archived, .{
            .now_unix_seconds = now_unix_s,
            .fixed_offset_minutes = tz_offset,
        });
        defer freeDisplayLabels(a, labels);

        const expectations = obj.get("expect").?.array.items;
        for (expectations) |exp_v| {
            const exp = exp_v.object;
            const target_name = exp.get("name").?.string;
            const want_label = exp.get("display_label").?.string;
            const want_suffix = exp.get("has_time_suffix").?.bool;
            var found = false;
            for (labels) |lbl| {
                if (std.mem.eql(u8, short_names[lbl.entry_index], target_name)) {
                    try std.testing.expectEqualStrings(want_label, lbl.display_label);
                    try std.testing.expectEqual(want_suffix, lbl.has_time_suffix);
                    found = true;
                    break;
                }
            }
            try std.testing.expect(found);
        }
    }

    const resolve_cases = root.get("resolve_vectors").?.array.items;
    for (resolve_cases) |case_v| {
        const obj = case_v.object;
        const tz_offset: i32 = @intCast(obj.get("tz_offset_minutes").?.integer);
        const empty_dataset = if (obj.get("empty_dataset")) |v| v.bool else false;
        const latest = if (obj.get("latest")) |v| v.bool else false;
        const query = if (obj.get("query")) |v| v.string else "";
        const include_archived = if (obj.get("include_archived")) |v| v.bool else false;
        const active_entries: []const transcript.SessionListEntry = if (empty_dataset) &.{} else entries;

        var res = try resolve(a, active_entries, .{
            .query = query,
            .latest = latest,
            .include_archived = include_archived,
            .time_context = .{
                .now_unix_seconds = now_unix_s,
                .fixed_offset_minutes = tz_offset,
            },
        });
        defer res.deinit(a);

        const expect_kind = obj.get("expect_kind").?.string;
        if (std.mem.eql(u8, expect_kind, "one")) {
            try std.testing.expect(res == .one);
            const want_name = obj.get("expect_name").?.string;
            try std.testing.expectEqualStrings(want_name, short_names[res.one.entry_index]);
        } else if (std.mem.eql(u8, expect_kind, "ambiguous")) {
            try std.testing.expect(res == .ambiguous);
            const want_names = obj.get("expect_names").?.array.items;
            try std.testing.expectEqual(want_names.len, res.ambiguous.candidates.len);
            for (want_names, 0..) |wn, i| {
                try std.testing.expectEqualStrings(wn.string, short_names[res.ambiguous.candidates[i].entry_index]);
            }
            if (obj.get("expect_cross_source")) |cs| {
                try std.testing.expectEqual(cs.bool, res.ambiguous.cross_source);
            }
            if (obj.get("expect_same_second")) |ss| {
                try std.testing.expectEqual(ss.bool, res.ambiguous.same_second_collision);
            }
            if (obj.get("expect_reasons")) |reasons_v| {
                const reasons = reasons_v.array.items;
                try std.testing.expectEqual(reasons.len, res.ambiguous.candidates.len);
                for (reasons, 0..) |r, i| {
                    try std.testing.expectEqualStrings(r.string, @tagName(res.ambiguous.candidates[i].match_reason));
                }
            }
            const formatted = (try formatResolveError(a, query, res)).?;
            defer a.free(formatted);
            for (entries) |e| {
                if (!std.mem.eql(u8, query, e.id)) {
                    try std.testing.expect(std.mem.indexOf(u8, formatted, e.id) == null);
                }
            }
            try std.testing.expect(std.mem.indexOf(u8, formatted, "1)") == null);
            try std.testing.expect(std.mem.indexOf(u8, formatted, "#1") == null);
            if (obj.get("expect_error_contains")) |sub_v| {
                for (sub_v.array.items) |sub| {
                    try std.testing.expect(std.mem.indexOf(u8, formatted, sub.string) != null);
                }
            }
        } else if (std.mem.eql(u8, expect_kind, "not_found")) {
            try std.testing.expect(res == .not_found);
            const want_total: usize = @intCast(obj.get("expect_total").?.integer);
            try std.testing.expectEqual(want_total, res.not_found.total);
            const formatted = (try formatResolveError(a, query, res)).?;
            defer a.free(formatted);
            for (entries) |e| {
                if (!std.mem.eql(u8, query, e.id)) {
                    try std.testing.expect(std.mem.indexOf(u8, formatted, e.id) == null);
                }
            }
        } else if (std.mem.eql(u8, expect_kind, "no_sessions")) {
            try std.testing.expect(res == .no_sessions);
            const formatted = (try formatResolveError(a, query, res)).?;
            defer a.free(formatted);
            try std.testing.expect(std.mem.indexOf(u8, formatted, "no saved sessions") != null);
        } else if (std.mem.eql(u8, expect_kind, "empty_query")) {
            try std.testing.expect(res == .empty_query);
            const formatted = (try formatResolveError(a, query, res)).?;
            defer a.free(formatted);
            try std.testing.expect(std.mem.indexOf(u8, formatted, "query must not be empty") != null);
        } else {
            return error.InvalidVectorKind;
        }
    }

    const list_cases = root.get("list_vectors").?.array.items;
    for (list_cases) |case_v| {
        const obj = case_v.object;
        const tz_offset: i32 = @intCast(obj.get("tz_offset_minutes").?.integer);
        const source = if (obj.get("source")) |v| v.string else "all";
        const query = if (obj.get("query")) |v| v.string else "";
        const sort_str = if (obj.get("sort")) |v| v.string else "updated_desc";
        const mode_str = if (obj.get("match_mode")) |v| v.string else "picker";
        const include_archived = if (obj.get("include_archived")) |v| v.bool else false;
        const sort_order: SortOrder = if (std.mem.eql(u8, sort_str, "created_desc")) .created_desc else .updated_desc;
        const match_mode: MatchMode = if (std.mem.eql(u8, mode_str, "exact_or_substring")) .exact_or_substring else .picker;

        const listed = try list(a, entries, .{
            .query = query,
            .source = source,
            .sort = sort_order,
            .match_mode = match_mode,
            .include_archived = include_archived,
            .time_context = .{
                .now_unix_seconds = now_unix_s,
                .fixed_offset_minutes = tz_offset,
            },
        });
        defer freeListedSessions(a, listed);

        const want_names = obj.get("expect_names").?.array.items;
        try std.testing.expectEqual(want_names.len, listed.len);
        for (want_names, 0..) |wn, i| {
            try std.testing.expectEqualStrings(wn.string, short_names[listed[i].entry_index]);
        }
    }

    const auto_cases = root.get("auto_title_vectors").?.array.items;
    for (auto_cases) |case_v| {
        const obj = case_v.object;
        const tz_offset: i32 = @intCast(obj.get("tz_offset_minutes").?.integer);
        const sub_dataset = obj.get("entries").?.array.items;
        var sub_entries = try a.alloc(transcript.SessionListEntry, sub_dataset.len);
        defer a.free(sub_entries);
        var sub_names = try a.alloc([]const u8, sub_dataset.len);
        defer a.free(sub_names);
        for (sub_dataset, 0..) |ev, idx| {
            const eo = ev.object;
            sub_names[idx] = eo.get("name").?.string;
            const tg = eo.get("title_guess").?.string;
            const at = eo.get("auto_title").?.string;
            const ct = eo.get("custom_title").?.string;
            const eff = effectiveTitle(ct, at, tg);
            sub_entries[idx] = .{
                .id = eo.get("session_id").?.string,
                .path = eo.get("session_id").?.string,
                .title = eff.text,
                .title_guess = tg,
                .auto_title = at,
                .custom_title = ct,
                .created_at_ms = @intCast(eo.get("created_at_ms").?.integer),
                .last_modified_ns = @as(i128, eo.get("updated_ns").?.integer),
                .message_count = 1,
                .model = "test-model",
                .creator_product = eo.get("creator_product").?.string,
                .writer_product = eo.get("writer_product").?.string,
                .archived = false,
            };
        }

        const labels = try computeDisplayLabels(a, sub_entries, false, .{
            .now_unix_seconds = now_unix_s,
            .fixed_offset_minutes = tz_offset,
        });
        defer freeDisplayLabels(a, labels);
        for (obj.get("expect_labels").?.array.items) |el| {
            const elo = el.object;
            const target = elo.get("name").?.string;
            var found = false;
            for (labels) |lbl| {
                if (std.mem.eql(u8, sub_names[lbl.entry_index], target)) {
                    try std.testing.expectEqualStrings(elo.get("display_label").?.string, lbl.display_label);
                    try std.testing.expectEqualStrings(elo.get("title_source").?.string, @tagName(lbl.title_source));
                    found = true;
                    break;
                }
            }
            try std.testing.expect(found);
        }

        for (obj.get("resolve_checks").?.array.items) |rc| {
            const rco = rc.object;
            var res = try resolve(a, sub_entries, .{
                .query = rco.get("query").?.string,
                .time_context = .{
                    .now_unix_seconds = now_unix_s,
                    .fixed_offset_minutes = tz_offset,
                },
            });
            defer res.deinit(a);
            const want_kind = rco.get("expect_kind").?.string;
            if (std.mem.eql(u8, want_kind, "one")) {
                try std.testing.expect(res == .one);
                try std.testing.expectEqualStrings(rco.get("expect_name").?.string, sub_names[res.one.entry_index]);
            } else if (std.mem.eql(u8, want_kind, "not_found")) {
                try std.testing.expect(res == .not_found);
            } else {
                return error.InvalidVectorKind;
            }
        }
    }
}

test "list defaults to showing all sources and never matches short id prefixes" {
    const a = std.testing.allocator;
    const entries = [_]transcript.SessionListEntry{
        .{
            .id = "000001a287d8000000000001",
            .path = "p1",
            .title = "alpha",
            .title_guess = "alpha",
            .last_modified_ns = 200,
            .created_at_ms = 1_797_670_567_000,
            .message_count = 2,
            .model = "m",
            .creator_product = "metacodes",
            .writer_product = "metacodes",
        },
        .{
            .id = "000001a287d8000000000002",
            .path = "p2",
            .title = "beta",
            .title_guess = "beta",
            .last_modified_ns = 100,
            .created_at_ms = 1_797_670_568_000,
            .message_count = 2,
            .model = "m",
            .creator_product = "metawork",
            .writer_product = "metawork",
        },
    };

    const all = try list(a, &entries, .{});
    defer freeListedSessions(a, all);
    try std.testing.expectEqual(@as(usize, 2), all.len);
    try std.testing.expectEqualStrings("metacodes", all[0].source);
    try std.testing.expectEqualStrings("metawork", all[1].source);

    const short_prefix = try list(a, &entries, .{ .query = "000001a287d8" });
    defer freeListedSessions(a, short_prefix);
    try std.testing.expectEqual(@as(usize, 0), short_prefix.len);

    const full_id = try list(a, &entries, .{ .query = "000001a287d8000000000002" });
    defer freeListedSessions(a, full_id);
    try std.testing.expectEqual(@as(usize, 1), full_id.len);
    try std.testing.expectEqualStrings("000001a287d8000000000002", full_id[0].entry.id);
}

test "resolve handles title ending with time pattern when duplicated" {
    const a = std.testing.allocator;
    const entries = [_]transcript.SessionListEntry{
        .{
            .id = "000001a287d8000000000001",
            .path = "p1",
            .title = "log 12-19 16:56",
            .title_guess = "log 12-19 16:56",
            .last_modified_ns = 200,
            .created_at_ms = 1_797_728_400_000,
            .message_count = 1,
            .model = "m",
            .creator_product = "metacodes",
            .writer_product = "metacodes",
        },
        .{
            .id = "000001a287d8000000000002",
            .path = "p2",
            .title = "log 12-19 16:56",
            .title_guess = "log 12-19 16:56",
            .last_modified_ns = 100,
            .created_at_ms = 1_797_732_000_000,
            .message_count = 1,
            .model = "m",
            .creator_product = "metacodes",
            .writer_product = "metacodes",
        },
    };
    const tc: TimeContext = .{ .now_unix_seconds = 1_797_818_400, .fixed_offset_minutes = 480 };

    var r1 = try resolve(a, &entries, .{ .query = "log 12-19 16:56 \xc2\xb7 12-20 09:00", .time_context = tc });
    defer r1.deinit(a);
    try std.testing.expect(r1 == .one);
    try std.testing.expectEqualStrings("000001a287d8000000000001", r1.one.entry.id);

    var r2 = try resolve(a, &entries, .{ .query = "log 12-19 16:56 12-20 09:00", .time_context = tc });
    defer r2.deinit(a);
    try std.testing.expect(r2 == .one);
    try std.testing.expectEqualStrings("000001a287d8000000000001", r2.one.entry.id);

    var r3 = try resolve(a, &entries, .{ .query = "log \xc2\xb7 12-19 16:56 \xc2\xb7 12-20 09:00", .time_context = tc });
    defer r3.deinit(a);
    try std.testing.expect(r3 == .not_found);
}

test "resume_resolve_vectors.json supplemental control-only empty_query vectors" {
    const a = std.testing.allocator;
    const bytes = try readFixtureBytes(a, "tests/fixtures/resume_resolve_vectors.json");
    defer a.free(bytes);

    var parsed = try std.json.parseFromSlice(std.json.Value, a, bytes, .{});
    defer parsed.deinit();
    const root = parsed.value.object;
    const now_unix_s: i64 = @intCast(root.get("now_unix_s").?.integer);

    const dataset_arr = root.get("dataset").?.array.items;
    var entries = try a.alloc(transcript.SessionListEntry, dataset_arr.len);
    defer a.free(entries);
    for (dataset_arr, 0..) |item_v, idx| {
        const obj = item_v.object;
        const title_guess = obj.get("title_guess").?.string;
        const auto_title = if (obj.get("auto_title")) |v| v.string else "";
        const custom_title = obj.get("custom_title").?.string;
        const eff = effectiveTitle(custom_title, auto_title, title_guess);
        entries[idx] = .{
            .id = obj.get("session_id").?.string,
            .path = obj.get("session_id").?.string,
            .title = eff.text,
            .title_guess = title_guess,
            .auto_title = auto_title,
            .custom_title = custom_title,
            .created_at_ms = @intCast(obj.get("created_at_ms").?.integer),
            .last_modified_ns = @as(i128, obj.get("updated_ns").?.integer),
            .message_count = 1,
            .model = "test-model",
            .creator_product = obj.get("creator_product").?.string,
            .writer_product = obj.get("writer_product").?.string,
            .archived = obj.get("archived").?.bool,
        };
    }

    const sup_cases = root.get("supplemental_resolve_vectors").?.array.items;
    try std.testing.expect(sup_cases.len >= 3);
    for (sup_cases) |case_v| {
        const obj = case_v.object;
        const tz_offset: i32 = @intCast(obj.get("tz_offset_minutes").?.integer);
        const query = obj.get("query").?.string;
        var res = try resolve(a, entries, .{
            .query = query,
            .time_context = .{
                .now_unix_seconds = now_unix_s,
                .fixed_offset_minutes = tz_offset,
            },
        });
        defer res.deinit(a);
        try std.testing.expectEqualStrings("empty_query", obj.get("expect_kind").?.string);
        try std.testing.expect(res == .empty_query);
        const formatted = (try formatResolveError(a, query, res)).?;
        defer a.free(formatted);
        try std.testing.expect(std.mem.indexOf(u8, formatted, "query must not be empty") != null);
    }
}

test "formatResolveError tailors guidance for normal, same-second, and mixed-reason collisions without IDs" {
    const a = std.testing.allocator;
    const tc: TimeContext = .{ .now_unix_seconds = 1_797_818_400, .fixed_offset_minutes = 480 };
    const entries = [_]transcript.SessionListEntry{
        .{
            .id = "000001a287d8000000000001",
            .path = "p1",
            .title = "deploy",
            .title_guess = "deploy",
            .last_modified_ns = 300,
            .created_at_ms = 1_797_784_200_000,
            .message_count = 1,
            .model = "m",
            .creator_product = "metacodes",
            .writer_product = "metacodes",
        },
        .{
            .id = "000001a287d8000000000002",
            .path = "p2",
            .title = "deploy",
            .title_guess = "deploy",
            .last_modified_ns = 290,
            .created_at_ms = 1_797_784_200_000,
            .message_count = 1,
            .model = "m",
            .creator_product = "metacodes",
            .writer_product = "metacodes",
        },
        .{
            .id = "000001a287d8000000000003",
            .path = "p3",
            .title = "meeting \xc2\xb7 12-19 16:56",
            .title_guess = "meeting \xc2\xb7 12-19 16:56",
            .last_modified_ns = 250,
            .created_at_ms = 1_797_728_400_000,
            .message_count = 1,
            .model = "m",
            .creator_product = "metacodes",
            .writer_product = "metacodes",
        },
        .{
            .id = "000001a287d8000000000004",
            .path = "p4",
            .title = "meeting",
            .title_guess = "meeting",
            .last_modified_ns = 240,
            .created_at_ms = 1_797_670_560_000,
            .message_count = 1,
            .model = "m",
            .creator_product = "metacodes",
            .writer_product = "metacodes",
        },
        .{
            .id = "000001a287d8000000000005",
            .path = "p5",
            .title = "meeting",
            .title_guess = "meeting",
            .last_modified_ns = 230,
            .created_at_ms = 1_797_671_400_000,
            .message_count = 1,
            .model = "m",
            .creator_product = "metacodes",
            .writer_product = "metacodes",
        },
    };

    var same_sec = try resolve(a, &entries, .{ .query = "deploy \xc2\xb7 12-21 00:30:00", .time_context = tc });
    defer same_sec.deinit(a);
    const same_sec_msg = (try formatResolveError(a, "deploy \xc2\xb7 12-21 00:30:00", same_sec)).?;
    defer a.free(same_sec_msg);
    try std.testing.expect(std.mem.indexOf(u8, same_sec_msg, "same second") != null);
    try std.testing.expect(std.mem.indexOf(u8, same_sec_msg, "Copy one line above") == null);
    try std.testing.expect(std.mem.indexOf(u8, same_sec_msg, "000001a287d8000000000001") == null);

    var mixed = try resolve(a, &entries, .{ .query = "meeting \xc2\xb7 12-19 16:56", .time_context = tc });
    defer mixed.deinit(a);
    const mixed_msg = (try formatResolveError(a, "meeting \xc2\xb7 12-19 16:56", mixed)).?;
    defer a.free(mixed_msg);
    try std.testing.expect(std.mem.indexOf(u8, mixed_msg, "(raw title)") != null);
    try std.testing.expect(std.mem.indexOf(u8, mixed_msg, "(timestamped)") != null);
    try std.testing.expect(std.mem.indexOf(u8, mixed_msg, "Copy one line above") == null);
    try std.testing.expect(std.mem.indexOf(u8, mixed_msg, "000001a287d8000000000003") == null);

    var normal = try resolve(a, &entries, .{ .query = "meeting", .time_context = tc });
    defer normal.deinit(a);
    const normal_msg = (try formatResolveError(a, "meeting", normal)).?;
    defer a.free(normal_msg);
    try std.testing.expect(std.mem.indexOf(u8, normal_msg, "Copy one line above") != null);
    try std.testing.expect(std.mem.indexOf(u8, normal_msg, "000001a287d8000000000004") == null);

    const partial_entries = [_]transcript.SessionListEntry{
        .{
            .id = "000001a287d8000000000011",
            .path = "pp1",
            .title = "deploy",
            .title_guess = "deploy",
            .last_modified_ns = 300,
            .created_at_ms = 1_797_784_200_000,
            .message_count = 1,
            .model = "m",
            .creator_product = "metacodes",
            .writer_product = "metacodes",
        },
        .{
            .id = "000001a287d8000000000012",
            .path = "pp2",
            .title = "deploy",
            .title_guess = "deploy",
            .last_modified_ns = 290,
            .created_at_ms = 1_797_784_200_000,
            .message_count = 1,
            .model = "m",
            .creator_product = "metacodes",
            .writer_product = "metacodes",
        },
        .{
            .id = "000001a287d8000000000013",
            .path = "pp3",
            .title = "deploy",
            .title_guess = "deploy",
            .last_modified_ns = 280,
            .created_at_ms = 1_797_784_500_000,
            .message_count = 1,
            .model = "m",
            .creator_product = "metacodes",
            .writer_product = "metacodes",
        },
    };
    var partial_sec = try resolve(a, &partial_entries, .{ .query = "deploy", .time_context = tc });
    defer partial_sec.deinit(a);
    const partial_sec_msg = (try formatResolveError(a, "deploy", partial_sec)).?;
    defer a.free(partial_sec_msg);
    try std.testing.expect(std.mem.indexOf(u8, partial_sec_msg, "Copy an unambiguous line above") != null);
    try std.testing.expect(std.mem.indexOf(u8, partial_sec_msg, "same second") != null);
    try std.testing.expect(std.mem.indexOf(u8, partial_sec_msg, "These sessions were created in the same second") == null);
    try std.testing.expect(std.mem.indexOf(u8, partial_sec_msg, "000001a287d8000000000011") == null);

    const mixed_sec_entries = [_]transcript.SessionListEntry{
        .{
            .id = "000001a287d8000000000021",
            .path = "ms1",
            .title = "meeting \xc2\xb7 12-19 16:56:00",
            .title_guess = "meeting \xc2\xb7 12-19 16:56:00",
            .last_modified_ns = 300,
            .created_at_ms = 1_797_728_400_000,
            .message_count = 1,
            .model = "m",
            .creator_product = "metacodes",
            .writer_product = "metacodes",
        },
        .{
            .id = "000001a287d8000000000022",
            .path = "ms2",
            .title = "meeting",
            .title_guess = "meeting",
            .last_modified_ns = 290,
            .created_at_ms = 1_797_670_560_000,
            .message_count = 1,
            .model = "m",
            .creator_product = "metacodes",
            .writer_product = "metacodes",
        },
        .{
            .id = "000001a287d8000000000023",
            .path = "ms3",
            .title = "meeting",
            .title_guess = "meeting",
            .last_modified_ns = 280,
            .created_at_ms = 1_797_670_560_000,
            .message_count = 1,
            .model = "m",
            .creator_product = "metacodes",
            .writer_product = "metacodes",
        },
    };
    var mixed_sec = try resolve(a, &mixed_sec_entries, .{ .query = "meeting \xc2\xb7 12-19 16:56:00", .time_context = tc });
    defer mixed_sec.deinit(a);
    const mixed_sec_msg = (try formatResolveError(a, "meeting \xc2\xb7 12-19 16:56:00", mixed_sec)).?;
    defer a.free(mixed_sec_msg);
    try std.testing.expect(std.mem.indexOf(u8, mixed_sec_msg, "Some candidates share the same label") != null);
    try std.testing.expect(std.mem.indexOf(u8, mixed_sec_msg, "(raw title)") != null);
    try std.testing.expect(std.mem.indexOf(u8, mixed_sec_msg, "same second") != null);
    try std.testing.expect(std.mem.indexOf(u8, mixed_sec_msg, "000001a287d8000000000021") == null);
}

test "resolve replaces findSession: full 24-hex id and latest succeed while short prefixes, empty, unknown, and overlong queries fail" {
    const a = std.testing.allocator;
    const entry = struct {
        fn of(id: []const u8, modified: i128) transcript.SessionListEntry {
            return .{
                .id = id,
                .path = id,
                .title = "",
                .last_modified_ns = modified,
                .message_count = 0,
                .model = "",
            };
        }
    }.of;
    const entries = [_]transcript.SessionListEntry{
        entry("019a2b3c4d5e6f7a8b9c0d1e", 300),
        entry("019a2b3c4d5e000000000000", 200),
        entry("0188ffffffffffffffffffff", 100),
    };

    var exact = try resolve(a, &entries, .{ .query = "0188ffffffffffffffffffff" });
    defer exact.deinit(a);
    try std.testing.expect(exact == .one);
    try std.testing.expectEqualStrings("0188ffffffffffffffffffff", exact.one.entry.id);
    try std.testing.expectEqual(MatchReason.session_id, exact.one.match_reason);

    var short_shared = try resolve(a, &entries, .{ .query = "019a2b3c4d5e" });
    defer short_shared.deinit(a);
    try std.testing.expect(short_shared == .not_found);
    try std.testing.expectEqual(@as(usize, 3), short_shared.not_found.total);

    var latest_res = try resolve(a, &entries, .{ .latest = true });
    defer latest_res.deinit(a);
    try std.testing.expect(latest_res == .one);
    try std.testing.expectEqualStrings("019a2b3c4d5e6f7a8b9c0d1e", latest_res.one.entry.id);

    var short_unique = try resolve(a, &entries, .{ .query = "019a2b3c4d5e0" });
    defer short_unique.deinit(a);
    try std.testing.expect(short_unique == .not_found);
    try std.testing.expectEqual(@as(usize, 3), short_unique.not_found.total);

    var exact_mid = try resolve(a, &entries, .{ .query = "019a2b3c4d5e000000000000" });
    defer exact_mid.deinit(a);
    try std.testing.expect(exact_mid == .one);
    try std.testing.expectEqualStrings("019a2b3c4d5e000000000000", exact_mid.one.entry.id);

    var empty_res = try resolve(a, &entries, .{ .query = "" });
    defer empty_res.deinit(a);
    try std.testing.expect(empty_res == .empty_query);

    var unknown_res = try resolve(a, &entries, .{ .query = "zzz" });
    defer unknown_res.deinit(a);
    try std.testing.expect(unknown_res == .not_found);
    try std.testing.expectEqual(@as(usize, 3), unknown_res.not_found.total);

    var overlong_res = try resolve(a, &entries, .{ .query = "0188ffffffffffffffffffff0" });
    defer overlong_res.deinit(a);
    try std.testing.expect(overlong_res == .not_found);
    try std.testing.expectEqual(@as(usize, 3), overlong_res.not_found.total);
}

test "B1 sanitizeTerminalDisplay matches terminal_title_sanitize_vectors.json across formatResumingNotice, formatResolveError, and resolve round-trip" {
    const a = std.testing.allocator;
    const bytes = try readFixtureBytes(a, "tests/fixtures/terminal_title_sanitize_vectors.json");
    defer a.free(bytes);

    var parsed = try std.json.parseFromSlice(std.json.Value, a, bytes, .{});
    defer parsed.deinit();
    const vectors = parsed.value.array.items;
    try std.testing.expect(vectors.len >= 20);

    const tc: TimeContext = .{ .now_unix_seconds = 1_797_818_400, .fixed_offset_minutes = 480 };

    for (vectors) |vec_v| {
        const obj = vec_v.object;
        const input = obj.get("input").?.string;
        const expected = obj.get("expected").?.string;

        const clean = try sanitizeTerminalDisplay(a, input);
        defer a.free(clean);
        try std.testing.expectEqualStrings(expected, clean);

        const notice = try formatResumingNotice(a, input);
        defer a.free(notice);
        const want_notice = try std.fmt.allocPrint(a, "Resuming: {s}", .{if (expected.len > 0) expected else "(untitled session)"});
        defer a.free(want_notice);
        try std.testing.expectEqualStrings(want_notice, notice);
        try std.testing.expect(std.mem.indexOfScalar(u8, notice, 0x1b) == null);
        try std.testing.expect(std.mem.indexOfScalar(u8, notice, 0x07) == null);

        const single = [_]transcript.SessionListEntry{.{
            .id = "000001a287d8000000000099",
            .path = "p99",
            .title = input,
            .title_guess = input,
            .last_modified_ns = 500,
            .created_at_ms = 1_797_728_400_000,
            .message_count = 1,
            .model = "m",
            .creator_product = "metacodes",
            .writer_product = "metacodes",
        }};
        if (expected.len > 0) {
            var rt = try resolve(a, &single, .{ .query = clean, .time_context = tc });
            defer rt.deinit(a);
            try std.testing.expect(rt == .one);
            try std.testing.expectEqualStrings("000001a287d8000000000099", rt.one.entry.id);
        }

        const nf_msg = (try formatResolveError(a, input, .{ .not_found = .{ .total = 1 } })).?;
        defer a.free(nf_msg);
        try std.testing.expect(std.mem.indexOfScalar(u8, nf_msg, 0x1b) == null);
        try std.testing.expect(std.mem.indexOfScalar(u8, nf_msg, 0x07) == null);
        try std.testing.expect(std.mem.indexOf(u8, nf_msg, expected) != null);
    }

    const colliding = [_]transcript.SessionListEntry{
        .{
            .id = "000001a287d80000000000a1",
            .path = "pa1",
            .title = "ok\x1b]0;pwned payload",
            .title_guess = "ok\x1b]0;pwned payload",
            .last_modified_ns = 400,
            .created_at_ms = 1_797_670_560_000,
            .message_count = 1,
            .model = "m",
            .creator_product = "metacodes",
            .writer_product = "metacodes",
        },
        .{
            .id = "000001a287d80000000000a2",
            .path = "pa2",
            .title = "ok\x1b[2J",
            .title_guess = "ok\x1b[2J",
            .last_modified_ns = 300,
            .created_at_ms = 1_797_671_400_000,
            .message_count = 1,
            .model = "m",
            .creator_product = "metacodes",
            .writer_product = "metacodes",
        },
    };
    var amb = try resolve(a, &colliding, .{ .query = "ok\x1b]0;pwn\x07", .time_context = tc });
    defer amb.deinit(a);
    try std.testing.expect(amb == .ambiguous);
    const amb_msg = (try formatResolveError(a, "ok\x1b]0;pwn\x07", amb)).?;
    defer a.free(amb_msg);
    try std.testing.expect(std.mem.indexOfScalar(u8, amb_msg, 0x1b) == null);
    try std.testing.expect(std.mem.indexOfScalar(u8, amb_msg, 0x07) == null);
    try std.testing.expect(std.mem.indexOf(u8, amb_msg, "ok \xc2\xb7 12-19 16:56") != null);
    try std.testing.expect(std.mem.indexOf(u8, amb_msg, "ok \xc2\xb7 12-19 17:10") != null);

    var rt_colliding = try resolve(a, &colliding, .{ .query = "ok \xc2\xb7 12-19 16:56", .time_context = tc });
    defer rt_colliding.deinit(a);
    try std.testing.expect(rt_colliding == .one);
    try std.testing.expectEqualStrings("000001a287d80000000000a1", rt_colliding.one.entry.id);

    const raw_cand = [_]Candidate{
        .{
            .entry_index = 0,
            .entry = colliding[0],
            .display_label = "a\x1b]0;pwn\x07b",
            .has_time_suffix = false,
            .source = "meta\x1b[31mcodes",
            .title_source = .guess,
            .match_reason = .raw_title,
        },
        .{
            .entry_index = 1,
            .entry = colliding[1],
            .display_label = "\x1b]0;only-escape\x07",
            .has_time_suffix = false,
            .source = "metawork",
            .title_source = .guess,
            .match_reason = .raw_title,
        },
    };
    const manual_msg = (try formatResolveError(a, "a\x1b]0;q\x07b", .{ .ambiguous = .{
        .candidates = @constCast(&raw_cand),
        .cross_source = true,
        .same_second_collision = false,
        .total_matches = 2,
        .truncated_count = 0,
        .total_sessions = 2,
    } })).?;
    defer a.free(manual_msg);
    try std.testing.expect(std.mem.indexOfScalar(u8, manual_msg, 0x1b) == null);
    try std.testing.expect(std.mem.indexOfScalar(u8, manual_msg, 0x07) == null);
    try std.testing.expect(std.mem.indexOf(u8, manual_msg, "  ab [metacodes]\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, manual_msg, "  (untitled session) [metawork]\n") != null);
}

test "resume_resolve_vectors.json supplemental R1 two-tier exact matching vectors" {
    const a = std.testing.allocator;
    const bytes = try readFixtureBytes(a, "tests/fixtures/resume_resolve_vectors.json");
    defer a.free(bytes);

    var parsed = try std.json.parseFromSlice(std.json.Value, a, bytes, .{});
    defer parsed.deinit();
    const root = parsed.value.object;
    const now_unix_s: i64 = @intCast(root.get("now_unix_s").?.integer);

    const groups = root.get("supplemental_r1_two_tier_vectors").?.array.items;
    try std.testing.expect(groups.len >= 4);

    for (groups) |group_v| {
        const gobj = group_v.object;
        const tz_offset: i32 = @intCast(gobj.get("tz_offset_minutes").?.integer);
        const dataset_arr = gobj.get("entries").?.array.items;
        var entries = try a.alloc(transcript.SessionListEntry, dataset_arr.len);
        defer a.free(entries);
        var names = try a.alloc([]const u8, dataset_arr.len);
        defer a.free(names);

        for (dataset_arr, 0..) |ev, idx| {
            const eo = ev.object;
            names[idx] = eo.get("name").?.string;
            const tg = eo.get("title_guess").?.string;
            const at = eo.get("auto_title").?.string;
            const ct = eo.get("custom_title").?.string;
            const eff = effectiveTitle(ct, at, tg);
            entries[idx] = .{
                .id = eo.get("session_id").?.string,
                .path = eo.get("session_id").?.string,
                .title = eff.text,
                .title_guess = tg,
                .auto_title = at,
                .custom_title = ct,
                .created_at_ms = @intCast(eo.get("created_at_ms").?.integer),
                .last_modified_ns = @as(i128, eo.get("updated_ns").?.integer),
                .message_count = 1,
                .model = "test-model",
                .creator_product = eo.get("creator_product").?.string,
                .writer_product = eo.get("writer_product").?.string,
                .archived = eo.get("archived").?.bool,
            };
        }

        for (gobj.get("checks").?.array.items) |cv| {
            const co = cv.object;
            const query = co.get("query").?.string;
            const include_archived = if (co.get("include_archived")) |v| v.bool else false;
            var res = try resolve(a, entries, .{
                .query = query,
                .include_archived = include_archived,
                .time_context = .{
                    .now_unix_seconds = now_unix_s,
                    .fixed_offset_minutes = tz_offset,
                },
            });
            defer res.deinit(a);

            const want_kind = co.get("expect_kind").?.string;
            if (std.mem.eql(u8, want_kind, "one")) {
                try std.testing.expect(res == .one);
                try std.testing.expectEqualStrings(co.get("expect_name").?.string, names[res.one.entry_index]);
            } else if (std.mem.eql(u8, want_kind, "ambiguous")) {
                try std.testing.expect(res == .ambiguous);
                const want_names = co.get("expect_names").?.array.items;
                try std.testing.expectEqual(want_names.len, res.ambiguous.candidates.len);
                for (want_names, 0..) |wn, i| {
                    try std.testing.expectEqualStrings(wn.string, names[res.ambiguous.candidates[i].entry_index]);
                }
                if (co.get("expect_cross_source")) |cs| {
                    try std.testing.expectEqual(cs.bool, res.ambiguous.cross_source);
                }
                const formatted = (try formatResolveError(a, query, res)).?;
                defer a.free(formatted);
                for (entries) |e| {
                    try std.testing.expect(std.mem.indexOf(u8, formatted, e.id) == null);
                }
                if (co.get("expect_error_contains")) |subs| {
                    for (subs.array.items) |sub| {
                        try std.testing.expect(std.mem.indexOf(u8, formatted, sub.string) != null);
                    }
                }
            } else if (std.mem.eql(u8, want_kind, "not_found")) {
                try std.testing.expect(res == .not_found);
            } else if (std.mem.eql(u8, want_kind, "empty_query")) {
                try std.testing.expect(res == .empty_query);
            } else {
                return error.InvalidVectorKind;
            }
        }
    }
}
