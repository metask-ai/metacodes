const std = @import("std");
const types = @import("metacodes-ai").types;
const pfs = @import("platform").fs;
const filesystem = @import("../sandbox/filesystem.zig");
const common = @import("metacodes-guard").tools.common;
const path_mod = @import("metacodes-base").util.path;
const read_state = @import("../core/read_state.zig");
const code_map = @import("code_map.zig");
const utf8 = @import("metacodes-base").util.utf8;
const util_json = @import("metacodes-base").util.json;
const json_depth = @import("metacodes-base").util.json_depth;
const symbol_provider = @import("symbol_provider.zig");
const ToolContext = @import("context.zig").ToolContext;
const tt = @import("metacodes-base").tools.test_tmp; // 测试 fixture 唯一路径(并发隔离)

/// 默认读取行数上限（对齐 TS：限制 200KB/2000 行用户无感截断）。
pub const DEFAULT_LIMIT_LINES: usize = 2000;

/// 整读(不带 offset/limit)的文件字节上限(对齐 Claude Code 256KB)。超出 → 拒读 + 提示用
/// offset/limit 或 Grep,防一次性把大文件灌进上下文。显式传 offset/limit 时不受此限(用户要精确范围)。
pub const MAX_FILE_BYTES: usize = 256 * 1024;

/// 单行字节上限:超长行(如压缩成一行的 minified 文件)截断到此 + 标记,防"1 行几 MB"撑爆。
pub const MAX_LINE_BYTES: usize = 2000;

/// 流式区间读门槛(对齐 cc readFileInRange FAST_PATH_MAX_SIZE=10MB):< 此值整读+内存切片(快);
/// ≥ 此值走流式 chunk 读——只累积区间内的行,区间外计数丢弃,**O(区间) 内存**,防巨型文件整读 OOM。
/// 只有显式 offset/limit 能到这(默认无参路径已被 MAX_FILE_BYTES=256KB 守卫拦)。
pub const STREAM_PATH_MIN_SIZE: u64 = 10 * 1024 * 1024;

/// 单次 Read 返回内容的字节上限(≈ cc 25K-token 后置封顶的字节代理:~4 字节/token × 25K ≈ 100KB)。
/// **为什么不是 256KB**:Read 豁免 50K 落盘兜底,返回内容直接进上下文;256KB≈64K token 对小窗口
/// 模型(glm-5.2 262K)一次吃 ~24% 窗口。100KB≈25K token 对齐 cc,占 glm ~10%,对主流窗口都安全。
/// 超出:截到最后完整行 + 带**精确续读行号**的提示(模型 Read(offset=续读行) 分页取剩余=三件套第③件)。
pub const MAX_READ_OUTPUT_BYTES: usize = 100 * 1024;

pub fn execute(ctx: *const ToolContext, args: []const u8) anyerror![]u8 {
    const allocator = ctx.allocator;
    // 兼容：优先 file_path（TS 原版），回退 path（历史）
    const path_raw = common.extractJsonArg(args, "file_path") orelse
        common.extractJsonArg(args, "path") orelse
        return error.MissingPath;
    if (path_raw.len == 0) return error.EmptyPath;
    const path_unescaped = try util_json.unescapeString(path_raw, allocator);
    defer allocator.free(path_unescaped);
    // 归一化(展开 ~、折叠、查 traversal)。execve 不经 shell,~ 必须自己展开;openat 同样不认 ~。
    const path = try path_mod.normalizeChecked(allocator, path_unescaped, .{
        .home = ctx.home_dir,
        .base_dir = ctx.cwd_abs,
        .resolve_relative = ctx.resolve_relative_paths,
    });
    defer allocator.free(path);
    try rejectDevicePath(path);

    // 图像文件：单独路径——不当文本读（会乱码 + 撑爆 token）。
    if (imageExtension(path)) |ext| {
        return try readImage(allocator, ctx, path, ext);
    }

    // outline 模式(opt-in):返回符号大纲(函数/类型/类 + 行号 + 签名)而非文件内容。
    // 三态处理(issue #17):有大纲 → 返大纲;能力在位但文件没符号 → 安静回退正常读;
    // **能力缺失 → 也回退,但把原因记下来,读完在结果末尾交代**——静默回退等于让模型
    // 以为"这文件没结构",和裸 `[]` 是同一类谎报。
    const want_outline = isTrue(common.extractJsonArg(args, "outline"));
    var outline_gap: ?symbol_provider.Unavailable = null;
    if (want_outline) {
        switch (symbol_provider.capabilityFor(ctx, path)) {
            .unavailable => |u| outline_gap = u,
            .available => switch (try readOutline(allocator, ctx, path)) {
                .text => |outline| return outline,
                .no_symbols => {},
                .unavailable => |u| outline_gap = u,
            },
        }
    }

    const has_offset = common.extractJsonArg(args, "offset") != null;
    const has_limit = common.extractJsonArg(args, "limit") != null;
    const offset_1based: usize = if (common.extractJsonArg(args, "offset")) |s|
        std.fmt.parseInt(usize, s, 10) catch 1
    else
        1;
    const limit: usize = if (common.extractJsonArg(args, "limit")) |s|
        std.fmt.parseInt(usize, s, 10) catch DEFAULT_LIMIT_LINES
    else
        DEFAULT_LIMIT_LINES;
    if (offset_1based == 0) return error.InvalidOffset;
    if (has_limit and limit == 0) {
        if (ctx.error_detail) |slot| slot.* = allocator.dupe(u8, "limit must be 1 or more: pass a positive limit or leave it out.") catch null;
        return error.InvalidLimit;
    }
    try filesystem.checkPathLength(ctx, path);

    const fd = filesystem.openRead(ctx, path) catch |err| {
        if (err == error.NotRegularFile or err == error.IsADirectory or err == error.PathTooLong or err == error.NameTooLong) return err;
        if (filesystem.enabled(ctx) and err != error.FileNotFound) return err;
        if (pfs.lastErrnoIs(.NAMETOOLONG)) return filesystem.refuseNameTooLong(ctx, path);
        if (pfs.lastErrnoIs(.ISDIR)) return filesystem.refuseDirectory(ctx, path, true);
        if (std.mem.indexOf(u8, path, "/.metacodes/tool-results/") != null) {
            return try allocator.dupe(u8, "{\"error\":\"This cached tool-result file no longer exists (expired by cache TTL or evicted by size limit). Re-run the original tool to regenerate its output.\"}");
        }
        return error.FileNotFound;
    };
    defer _ = pfs.close(fd);
    if (!filesystem.enabled(ctx)) {
        if (pfs.fileInfo(fd)) |info| {
            if (info.is_dir) return filesystem.refuseDirectory(ctx, path, true);
        } else |_| {}
    }

    const st = read_state.statFd(fd) catch null;

    var preloaded_full: ?[]u8 = null;
    defer if (preloaded_full) |bytes| allocator.free(bytes);
    var sanitized_notebook: ?NotebookSanitizeResult = null;
    defer if (sanitized_notebook) |nb| nb.deinit(allocator);

    if (!want_outline and isNotebookPath(path)) {
        if (st) |s| {
            if (s.size < STREAM_PATH_MIN_SIZE) {
                const raw = try common.readAllFromFd(fd, allocator);
                preloaded_full = raw;
                if (std.unicode.utf8ValidateSlice(raw)) {
                    if (try sanitizeNotebookJson(allocator, raw)) |nb| {
                        if (nb.elided_count > 0) {
                            sanitized_notebook = nb;
                        } else {
                            nb.deinit(allocator);
                        }
                    }
                }
            }
        }
    }

    // 大文件守卫:整读(未显式传 offset/limit)且 > MAX_FILE_BYTES → 不再死胡同报错;
    // 若该语言的 LSP server 可用,返回符号大纲 + 提示(用 offset/limit 读具体范围);
    // 否则维持原"too large"错误串(无 server 无法出大纲)。显式 offset/limit 放行。
    if (!has_offset and !has_limit and sanitized_notebook == null) {
        if (st) |s| {
            if (s.size > MAX_FILE_BYTES) {
                if (!filesystem.enabled(ctx) and symbol_provider.hasSymbolsFor(ctx, path)) {
                    switch (try readOutlineFromFd(allocator, ctx, path, fd)) {
                        .text => |outline| {
                            defer allocator.free(outline);
                            return try std.fmt.allocPrint(allocator, "File too large to show in full ({d} bytes, limit {d}). Outline below; Read a range with offset+limit for bodies.\n\n{s}", .{ s.size, MAX_FILE_BYTES, outline });
                        },
                        .no_symbols => {},
                        // 走到这里说明门禁刚判过 .available(hasSymbolsFor 与上面同一个谓词),
                        // 所以只有 server 在两次调用之间死掉才会命中——兜底,不是主路径。
                        .unavailable => |u| {
                            if (want_outline and outline_gap == null) outline_gap = u;
                        },
                    }
                }
                // 这条已经是终局提示,没有"末尾追加"的机会 → 显式请求过 outline 的话就地交代。
                if (outline_gap) |u| {
                    var why_buf: [symbol_provider.capability.WHY_BUF]u8 = undefined;
                    var out: std.Io.Writer.Allocating = .init(allocator);
                    defer out.deinit();
                    try out.writer.print("{{\"error\":\"file too large ({d} bytes, limit {d}). Read a range with offset+limit to inspect the lines you need. No outline was available: ", .{ s.size, MAX_FILE_BYTES });
                    try util_json.writeJsonString(&out.writer, u.why(&why_buf));
                    try out.writer.writeAll(".\"}");
                    return try out.toOwnedSlice();
                }
                return try std.fmt.allocPrint(allocator, "{{\"error\":\"file too large ({d} bytes, limit {d}). Read a range with offset+limit to inspect the lines you need.\"}}", .{ s.size, MAX_FILE_BYTES });
            }
        }
    }

    if (sanitized_notebook == null) {
        if (st) |s| {
            if (s.size >= STREAM_PATH_MIN_SIZE) {
                return try readRangeStreaming(allocator, ctx, path, fd, s, offset_1based, limit, !has_limit);
            }
        }
    }

    const full = preloaded_full orelse blk: {
        const loaded = try common.readAllFromFd(fd, allocator);
        preloaded_full = loaded;
        break :blk loaded;
    };

    if (sanitized_notebook) |nb| {
        return try renderSanitizedNotebook(allocator, ctx, path, st, full, nb, offset_1based, limit, has_limit, outline_gap);
    }

    var line_start: usize = 0;
    var line_idx: usize = 1;
    while (line_idx < offset_1based and line_start < full.len) : (line_idx += 1) {
        const nl = std.mem.indexOfScalarPos(u8, full, line_start, '\n') orelse {
            return try outOfRangeOrOutlineNote(allocator, outline_gap, offset_1based, wholeLines(full, true));
        };
        line_start = nl + 1;
    }
    if (line_start >= full.len) {
        if (full.len == 0 and offset_1based == 1) {
            if (ctx.read_state) |rs| {
                if (st) |s| rs.recordHashed(path, s.mtime_ns, 0, std.hash.Wyhash.hash(0, full)) catch {};
            }
            return try emptyBodyOrOutlineNote(allocator, outline_gap);
        }
        return try outOfRangeOrOutlineNote(allocator, outline_gap, offset_1based, wholeLines(full, true));
    }

    var end: usize = line_start;
    var count: usize = 0;
    while (count < limit and end < full.len) : (count += 1) {
        const nl = std.mem.indexOfScalarPos(u8, full, end, '\n') orelse {
            end = full.len;
            break;
        };
        end = nl + 1;
    }

    var selected = full[line_start..end];
    var repaired_selected: ?[]u8 = null;
    const not_utf8 = !std.unicode.utf8ValidateSlice(selected);
    if (not_utf8) {
        repaired_selected = try utf8.repairInvalidUtf8(allocator, selected);
        selected = repaired_selected.?;
    }
    defer if (repaired_selected) |bytes| allocator.free(bytes);
    const capd = capToLastLine(selected, MAX_READ_OUTPUT_BYTES);
    const lines_shown = wholeLines(capd.slice, !capd.truncated);
    const file_lines = wholeLines(full, true);
    if (ctx.read_state) |rs| {
        if (st) |s| rs.recordLines(path, s.mtime_ns, s.size, std.hash.Wyhash.hash(0, full), .{ .first = offset_1based, .end = offset_1based + lines_shown }, file_lines) catch {};
    }
    var rendered = try renderWithLineNumbers(capd.slice, offset_1based, allocator);
    if (!capd.truncated and !has_limit and offset_1based - 1 + lines_shown < file_lines) {
        const noted = try std.fmt.allocPrint(allocator, "{s}… [Showing lines {d}-{d} of {d}. To read the rest, call Read with offset={d}.]", .{ rendered, offset_1based, offset_1based + lines_shown - 1, file_lines, offset_1based + lines_shown });
        allocator.free(rendered);
        rendered = noted;
    }
    if (capd.truncated) {
        const noted = if (lines_shown > 0)
            try appendTruncNote(allocator, rendered, offset_1based + lines_shown)
        else
            try appendLongLineNote(allocator, rendered);
        allocator.free(rendered);
        rendered = noted;
    }
    if (not_utf8) {
        const noted = try appendNotUtf8Note(allocator, rendered);
        allocator.free(rendered);
        rendered = noted;
    }

    // 显式要过 outline 但能力缺失 → 在正常内容后交代原因(别让"回退正常读"看起来像"这文件没结构")。
    if (outline_gap) |u| {
        var why_buf: [symbol_provider.capability.WHY_BUF]u8 = undefined;
        const noted = try std.fmt.allocPrint(allocator, "{s}\n\n<system-reminder>Outline was requested but is unavailable: {s}. The file contents are shown above instead; this does NOT mean the file has no structure.</system-reminder>", .{ rendered, u.why(&why_buf) });
        allocator.free(rendered);
        rendered = noted;
    }

    // 弱提示(搭车):整读(无 offset/limit)一个**有 LSP server 的**大源码文件时,在结果末尾追加
    // system-reminder,引导"定位定义可用 CodeMap/FindSymbol 更快"。频控:同一文件本 session 只提
    // 一次(read_state.hinted)。触发(全满足):无 offset/limit + hasSymbolsFor(有 server)+ >150 行 +
    // 没提过。Y2 砍 tree-sitter 后不再廉价解析验"真有符号"(为 hint 起 LSP server 太浪费)——用
    // "有 server" 作 CodeMap/FindSymbol 可用的代理,过度提示的代价仅一句软提醒。
    // outline_gap != null 时不提:大纲刚因为能力缺失落空,再劝"用 CodeMap/FindSymbol 更快"
    // 是把模型往同一堵墙上引。
    // **判定顺序按成本排**:hasSymbolsFor 要扫一遍 PATH(30 段实测 36µs),而 Read 是高频工具;
    // 去重命中和小文件本来就不该提示,先用它们把绝大多数 Read 挡在 PATH 扫描之前。
    if (!has_offset and !has_limit and outline_gap == null) {
        const already = if (ctx.read_state) |rs| rs.wasHinted(path) else false;
        const total_lines = std.mem.count(u8, full, "\n") + 1;
        if (!already and total_lines > 150 and symbol_provider.hasSymbolsFor(ctx, path)) {
            if (ctx.read_state) |rs| rs.markHinted(path);
            defer allocator.free(rendered);
            return try std.fmt.allocPrint(allocator, "{s}\n\n<system-reminder>This is a {d}-line source file. If you only need to find where something is defined, request Read with outline=true to see symbol names and line numbers.</system-reminder>", .{ rendered, total_lines });
        }
    }
    return rendered;
}

const CapResult = struct { slice: []const u8, truncated: bool };
/// 截到 ≤max 内最后一个完整行(保留末尾 '\n');无换行则硬截到 max。
fn capToLastLine(content: []const u8, max: usize) CapResult {
    if (content.len <= max) return .{ .slice = content, .truncated = false };
    const nl = std.mem.lastIndexOfScalar(u8, content[0..max], '\n');
    const cut = if (nl) |i| i + 1 else blk: {
        const bounded = utf8.prefixEnd(content, max);
        break :blk if (bounded > 0) bounded else utf8.nextBoundary(content, 0);
    };
    return .{ .slice = content[0..cut], .truncated = true };
}

/// 内容为空时的返回值:没有待说明的 outline 缺失 → 空串(旧行为);有 → 只回一句说明。
fn outOfRangeOrOutlineNote(allocator: std.mem.Allocator, gap: ?symbol_provider.Unavailable, offset: usize, total_lines: usize) ![]u8 {
    const msg = if (total_lines == 0)
        try std.fmt.allocPrint(allocator, "[offset {d} is out of range: file has 0 lines (empty file). Call Read with offset=1.]", .{offset})
    else
        try std.fmt.allocPrint(allocator, "[offset {d} is out of range: file has {d} lines. Call Read with offset between 1 and {d}.]", .{ offset, total_lines, total_lines });
    const u = gap orelse return msg;
    defer allocator.free(msg);
    var why_buf: [symbol_provider.capability.WHY_BUF]u8 = undefined;
    return try std.fmt.allocPrint(allocator, "{s}\n<system-reminder>Outline was requested but is unavailable: {s}. The file (or the requested range) is empty.</system-reminder>", .{ msg, u.why(&why_buf) });
}

fn emptyBodyOrOutlineNote(allocator: std.mem.Allocator, gap: ?symbol_provider.Unavailable) ![]u8 {
    const u = gap orelse return try allocator.dupe(u8, "");
    var why_buf: [symbol_provider.capability.WHY_BUF]u8 = undefined;
    return try std.fmt.allocPrint(allocator, "<system-reminder>Outline was requested but is unavailable: {s}. The file (or the requested range) is empty.</system-reminder>", .{u.why(&why_buf)});
}

/// 截断提示带**精确续读行号**(三件套第③件:分页导引)。resume_line = 已展示的最后一行的下一行,
/// 模型 `Read(offset=resume_line)` 即从截断处无缝续读。比"narrow the range"猜测式提示精确得多。
fn appendTruncNote(allocator: std.mem.Allocator, rendered: []const u8, resume_line: usize) ![]u8 {
    return std.fmt.allocPrint(
        allocator,
        "{s}\n… [output truncated at {d} bytes to protect the context window. To continue, Read this file again with offset={d} (and an optional limit).]",
        .{ rendered, MAX_READ_OUTPUT_BYTES, resume_line },
    );
}

fn appendNotUtf8Note(allocator: std.mem.Allocator, rendered: []const u8) ![]u8 {
    return std.fmt.allocPrint(
        allocator,
        "{s}\n\n<system-reminder>This file is not valid UTF-8 (it may use GBK, Latin-1 or another encoding). Bytes that are not UTF-8 are shown as U+FFFD and cannot be written back: change only the lines you need with Edit, which keeps the other bytes, and do not rewrite the whole file with Write.</system-reminder>",
        .{rendered},
    );
}

/// 数一段内容里的行数(\n 数),用于算续读行号。
fn countLines(s: []const u8) usize {
    return std.mem.count(u8, s, "\n");
}

fn wholeLines(s: []const u8, ends_at_eof: bool) usize {
    const unterminated = ends_at_eof and s.len > 0 and s[s.len - 1] != '\n';
    return countLines(s) + @intFromBool(unterminated);
}

/// 单行超 cap(无完整行边界)的截断提示:**不给 offset**(续读行号不前进 → 模型死循环)。改引导 Grep。
fn appendLongLineNote(allocator: std.mem.Allocator, rendered: []const u8) ![]u8 {
    return std.fmt.allocPrint(
        allocator,
        "{s}\n… [output truncated: this content is a single line longer than {d} bytes (each line is also per-line-truncated). offset paging can't advance within one line — use a workspace text search if available.]",
        .{ rendered, MAX_READ_OUTPUT_BYTES },
    );
}

/// 大文件(≥10MB)流式区间读:chunk 读,只累积 [offset, offset+limit) 行,区间外计数丢弃(**O(区间)
/// 内存**,不整读)。输出封顶 MAX_READ_OUTPUT_BYTES。ReadState content_hash=0(未读全文件 → mtime
/// staleness 兜底,保守)。对齐 cc readFileInRange 的 createReadStream 流式路径。
fn readRangeStreaming(
    allocator: std.mem.Allocator,
    ctx: *const ToolContext,
    path: []const u8,
    fd: pfs.Fd,
    st: read_state.StatInfo,
    offset_1based: usize,
    limit: usize,
    default_limit: bool,
) ![]u8 {
    var chunk: [65536]u8 = undefined;
    var out = std.ArrayList(u8).empty;
    defer out.deinit(allocator);
    var line_no: usize = 1;
    const end_line = offset_1based +| limit; // saturating:limit 巨大不溢出
    var capped = false;
    var at_eof = false;
    var last_byte: u8 = '\n';
    stream: while (true) {
        const n = pfs.readZ(fd, &chunk) catch return error.ReadError;
        if (n == 0) {
            at_eof = true;
            break;
        }
        last_byte = chunk[@as(usize, @intCast(n)) - 1];
        for (chunk[0..@intCast(n)]) |b| {
            if (line_no >= offset_1based and line_no < end_line) {
                if (out.items.len < MAX_READ_OUTPUT_BYTES) {
                    try out.append(allocator, b);
                } else {
                    capped = true;
                }
            }
            if (b == '\n') {
                line_no += 1;
                if (line_no >= end_line) break :stream;
            }
        }
        if (capped) break;
    }
    if (out.items.len == 0) {
        const total_lines = line_no - 1 + @intFromBool(at_eof and st.size > 0 and last_byte != '\n');
        if (st.size == 0 and offset_1based == 1) {
            if (ctx.read_state) |rs| rs.recordHashed(path, st.mtime_ns, st.size, std.hash.Wyhash.hash(0, "")) catch {};
            return try allocator.dupe(u8, "");
        }
        return try outOfRangeOrOutlineNote(allocator, null, offset_1based, total_lines);
    }
    // 字节封顶可能停在半行——对齐 fast path 的 capToLastLine:有完整行则裁回最后一个 '\n'(半行不
    // 伪装成完整行、续读行号精确);无 '\n'(单行超 cap)保留,交 renderWithLineNumbers 的 MAX_LINE_BYTES。
    if (capped) {
        if (std.mem.lastIndexOfScalar(u8, out.items, '\n')) |nl| out.items.len = nl + 1;
    }
    const lines_shown = wholeLines(out.items, at_eof and !capped);
    const total_lines: ?usize = if (at_eof and !capped) line_no - 1 + @intFromBool(last_byte != '\n') else null;
    // 流式未读全文件 → content_hash=0(保守:mtime 变即 stale,强制重读)。
    if (ctx.read_state) |rs| rs.recordLines(path, st.mtime_ns, st.size, 0, .{ .first = offset_1based, .end = offset_1based + lines_shown }, total_lines) catch {};
    const not_utf8 = !std.unicode.utf8ValidateSlice(out.items);
    if (not_utf8) {
        const repaired = try utf8.repairInvalidUtf8(allocator, out.items);
        out.clearRetainingCapacity();
        try out.appendSlice(allocator, repaired);
        allocator.free(repaired);
    }
    var rendered = try renderWithLineNumbers(out.items, offset_1based, allocator);
    if (default_limit and !capped and !at_eof and lines_shown > 0) {
        const noted = try std.fmt.allocPrint(allocator, "{s}… [Showing lines {d}-{d}; the file goes on. To read the rest, call Read with offset={d}.]", .{ rendered, offset_1based, offset_1based + lines_shown - 1, offset_1based + lines_shown });
        allocator.free(rendered);
        rendered = noted;
    }
    if (capped) {
        const noted = if (lines_shown > 0)
            try appendTruncNote(allocator, rendered, offset_1based + lines_shown)
        else
            try appendLongLineNote(allocator, rendered);
        allocator.free(rendered);
        rendered = noted;
    }
    if (not_utf8) {
        const noted = try appendNotUtf8Note(allocator, rendered);
        allocator.free(rendered);
        rendered = noted;
    }
    return rendered;
}

fn isTrue(s: ?[]const u8) bool {
    return s != null and std.mem.eql(u8, s.?, "true");
}

/// outline 模式:打开文件、读全量、渲染符号大纲。三态见 `code_map.Outline`(调用方按态分流)。
fn readOutline(allocator: std.mem.Allocator, ctx: *const ToolContext, path: []const u8) !code_map.Outline {
    const fd = filesystem.openRead(ctx, path) catch |err| {
        if (err == error.NotRegularFile or filesystem.enabled(ctx)) return err;
        return error.FileNotFound;
    };
    defer _ = pfs.close(fd);
    // LSP servers are long-lived unsandboxed processes and can reopen a path
    // after authorization. Until they have a confined execution path, fail
    // closed rather than letting outline bypass the native open boundary.
    if (filesystem.enabled(ctx)) return error.SandboxOutlineUnavailable;
    return try readOutlineFromFd(allocator, ctx, path, fd);
}

/// 已有 fd 时渲染大纲(大文件守卫路径复用,避免重开)。三态见 `code_map.Outline`。
fn readOutlineFromFd(allocator: std.mem.Allocator, ctx: *const ToolContext, path: []const u8, fd: pfs.Fd) !code_map.Outline {
    const source = try common.readAllFromFd(fd, allocator);
    defer allocator.free(source);
    return try code_map.renderOutlineForSource(ctx, allocator, path, source);
}

/// 把切片按行加 "%6d\t" 前缀（对齐 TS cat -n）。
/// 输入 slice 可能以 \n 结尾或不以 \n 结尾；尾行不足时仍带前缀，尾部不强制补 \n。
/// 行号从 start_line 开始递增。空切片返回空串。
fn renderWithLineNumbers(slice: []const u8, start_line: usize, allocator: std.mem.Allocator) ![]u8 {
    if (slice.len == 0) return try allocator.dupe(u8, "");

    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(allocator);

    var line_no = start_line;
    var pos: usize = 0;
    while (pos < slice.len) {
        const nl = std.mem.indexOfScalarPos(u8, slice, pos, '\n');
        const line_end = nl orelse slice.len;
        var buf: [16]u8 = undefined;
        const prefix = try std.fmt.bufPrint(&buf, "{d: >6}\t", .{line_no});
        try out.appendSlice(allocator, prefix);
        const raw_line = slice[pos..line_end];
        try writeMaybeTruncatedLine(&out, allocator, raw_line);
        if (nl) |i| {
            try out.append(allocator, '\n');
            pos = i + 1;
        } else {
            pos = slice.len;
        }
        line_no += 1;
    }
    return try out.toOwnedSlice(allocator);
}

fn writeMaybeTruncatedLine(out: *std.ArrayList(u8), allocator: std.mem.Allocator, raw_line: []const u8) !void {
    if (raw_line.len > MAX_LINE_BYTES) {
        var cut = utf8.prefixEnd(raw_line, MAX_LINE_BYTES);
        if (cut == 0) cut = utf8.nextBoundary(raw_line, 0);
        try out.appendSlice(allocator, raw_line[0..cut]);
        try out.appendSlice(allocator, " … [line truncated]");
    } else {
        try out.appendSlice(allocator, raw_line);
    }
}

fn testCtx() ToolContext {
    return ToolContext.simple(std.testing.allocator);
}

/// 阻塞/无限设备路径黑名单——读这些会 hang 或无限流。
const DEVICE_PATHS = [_][]const u8{
    "/dev/zero",  "/dev/random", "/dev/urandom", "/dev/null",
    "/dev/stdin", "/dev/stdout", "/dev/stderr",  "/dev/full",
    "/dev/tty",   "/dev/ptmx",
};

fn rejectDevicePath(path: []const u8) !void {
    for (DEVICE_PATHS) |dp| {
        if (std.mem.eql(u8, path, dp)) return error.DevicePathBlocked;
    }
    // /dev/fd/* 与 /proc/*/fd/* 也容易 hang
    if (std.mem.startsWith(u8, path, "/dev/fd/")) return error.DevicePathBlocked;
}

/// 按扩展名判定图像 media_type；非图像返 null。
/// pub:headless --image 入口复用同一 MIME 白名单(png/jpg/jpeg/gif/webp)。
const ImageExtension = struct {
    suffix: []const u8,
    mt: []const u8,
};

fn imageExtension(path: []const u8) ?ImageExtension {
    const table = [_]ImageExtension{
        .{ .suffix = ".png", .mt = "image/png" },
        .{ .suffix = ".jpg", .mt = "image/jpeg" },
        .{ .suffix = ".jpeg", .mt = "image/jpeg" },
        .{ .suffix = ".gif", .mt = "image/gif" },
        .{ .suffix = ".webp", .mt = "image/webp" },
    };
    comptime {
        for (table) |e| {
            if (!types.isSupportedImageMediaType(e.mt)) @compileError("Read image extension maps to an unsupported media type: " ++ e.mt);
        }
    }
    for (table) |e| {
        if (endsWithIgnoreCase(path, e.suffix)) return e;
    }
    return null;
}

pub fn imageMediaType(path: []const u8) ?[]const u8 {
    return if (imageExtension(path)) |ext| ext.mt else null;
}

fn endsWithIgnoreCase(s: []const u8, suffix: []const u8) bool {
    if (s.len < suffix.len) return false;
    const tail = s[s.len - suffix.len ..];
    for (tail, suffix) |a, b| {
        if (std.ascii.toLower(a) != std.ascii.toLower(b)) return false;
    }
    return true;
}

/// 图像读取上限（base64 前的原始字节）。定义在 types.MAX_IMAGE_BYTES(单一真相):
/// headless --image 入口、AgentCore RunInput 图像 part、tool_result 图像判定共用。
pub const MAX_IMAGE_BYTES: usize = types.MAX_IMAGE_BYTES;

/// 读图像 → base64 → 返回结构化 JSON：{"type":"image","media_type":"...","data":"<b64>"}。
/// api/request.zig 的 serializeContent 检测到此形态会发成真正的 image content block。
fn readImage(allocator: std.mem.Allocator, ctx: *const ToolContext, path: []const u8, ext: ImageExtension) ![]u8 {
    const fd = filesystem.openRead(ctx, path) catch |err| {
        if (err == error.NotRegularFile or filesystem.enabled(ctx)) return err;
        return error.FileNotFound;
    };
    defer _ = pfs.close(fd);

    const st = read_state.statFd(fd) catch null;
    if (st) |s| {
        if (s.size > MAX_IMAGE_BYTES) return error.ImageTooLarge;
    }

    // 执行期能力门控(宿主按 model_override 算好塞进 ctx):活动模型收不了图就不读盘、
    // 不 base64、不往 transcript 塞几十 KB——直接把"为什么不行、谁行、怎么办"告诉模型。
    // 文件存在性/大小检查在前:文件不存在时 file_not_found 比能力错误更准。
    if (ctx.image_input_supported == false) {
        try rejectImageForTextModel(allocator, ctx, ext.mt, if (st) |s| s.size else null);
        unreachable;
    }

    const raw = try common.readAllFromFd(fd, allocator);
    defer allocator.free(raw);
    if (raw.len > MAX_IMAGE_BYTES) return error.ImageTooLarge;

    const actual_media_type = types.sniffImageMediaType(raw) orelse {
        const what = try types.describeNonImageContent(allocator, raw);
        defer allocator.free(what);
        common.setErrorDetail(
            ctx.error_detail,
            allocator,
            "{s} has a {s} extension but is not a {s} image: {s}. Nothing was sent as an image. Do not retry Read on this file; if you need its contents, inspect it with a shell command such as `file` or `head`.",
            .{ path, ext.suffix, types.imageFormatLabel(ext.mt), what },
        );
        return error.ImageContentMismatch;
    };

    // base64 编码
    const enc = std.base64.standard.Encoder;
    const b64_len = enc.calcSize(raw.len);
    const b64 = try allocator.alloc(u8, b64_len);
    defer allocator.free(b64);
    _ = enc.encode(b64, raw);

    // 记录 ReadState（图像也算"读过"，后续 Write 才放行）
    if (ctx.read_state) |rs| {
        if (st) |s| rs.recordHashed(path, s.mtime_ns, s.size, std.hash.Wyhash.hash(0, raw)) catch {};
    }

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try out.writer.writeAll("{\"type\":\"image\",\"media_type\":");
    try util_json.writeJsonString(&out.writer, actual_media_type);
    try out.writer.writeAll(",\"data\":");
    try util_json.writeJsonString(&out.writer, b64);
    try out.writer.writeByte('}');
    return try out.toOwnedSlice();
}

const NOTEBOOK_IMAGE_ELIDE_BYTES: usize = 1024;
const UTF8_BOM = "\xEF\xBB\xBF";

const LineJump = struct {
    sanitized_line: usize,
    skipped_raw_lines: usize,
};

const NotebookSanitizeResult = struct {
    bytes: []u8,
    line_jumps: []LineJump,
    elided_count: usize,

    fn deinit(self: NotebookSanitizeResult, allocator: std.mem.Allocator) void {
        if (self.bytes.len > 0) allocator.free(self.bytes);
        if (self.line_jumps.len > 0) allocator.free(self.line_jumps);
    }
};

fn renderSanitizedNotebook(
    allocator: std.mem.Allocator,
    ctx: *const ToolContext,
    path: []const u8,
    st: ?read_state.StatInfo,
    full: []const u8,
    nb: NotebookSanitizeResult,
    offset_1based: usize,
    limit: usize,
    has_limit: bool,
    outline_gap: ?symbol_provider.Unavailable,
) ![]u8 {
    const raw_total = wholeLines(full, true);
    const raw_limit_end = offset_1based +| limit;
    var out = std.ArrayList(u8).empty;
    defer out.deinit(allocator);

    var pos: usize = 0;
    var s_line: usize = 1;
    var raw_line: usize = 1;
    var jump_idx: usize = 0;
    var shown_lines: usize = 0;
    var raw_bytes_used: usize = 0;
    var first_raw: usize = 0;
    var end_raw: usize = 0;
    var truncated = false;
    var single_long_line = false;

    while (pos < nb.bytes.len) {
        const nl = std.mem.indexOfScalarPos(u8, nb.bytes, pos, '\n');
        const line_end = nl orelse nb.bytes.len;
        const has_nl = nl != null;
        var skipped: usize = 0;
        if (jump_idx < nb.line_jumps.len and nb.line_jumps[jump_idx].sanitized_line == s_line) {
            skipped = nb.line_jumps[jump_idx].skipped_raw_lines;
            jump_idx += 1;
        }
        const raw_first = raw_line;
        const raw_end = raw_line + 1 + skipped;
        const next_pos = if (has_nl) line_end + 1 else nb.bytes.len;

        if (raw_end > offset_1based) {
            const at_limit = if (has_limit) raw_first >= raw_limit_end else shown_lines >= limit;
            if (at_limit) break;

            const raw_line_bytes = (line_end - pos) + @intFromBool(has_nl);
            if (raw_bytes_used + raw_line_bytes > MAX_READ_OUTPUT_BYTES) {
                truncated = true;
                if (shown_lines == 0) {
                    var buf: [16]u8 = undefined;
                    const prefix = try std.fmt.bufPrint(&buf, "{d: >6}\t", .{raw_first});
                    try out.appendSlice(allocator, prefix);
                    try writeMaybeTruncatedLine(&out, allocator, nb.bytes[pos..line_end]);
                    first_raw = raw_first;
                    end_raw = raw_first;
                    single_long_line = true;
                }
                break;
            }

            var buf: [16]u8 = undefined;
            const prefix = try std.fmt.bufPrint(&buf, "{d: >6}\t", .{raw_first});
            try out.appendSlice(allocator, prefix);
            try writeMaybeTruncatedLine(&out, allocator, nb.bytes[pos..line_end]);
            if (has_nl) try out.append(allocator, '\n');
            if (shown_lines == 0) first_raw = raw_first;
            end_raw = raw_end;
            shown_lines += 1;
            raw_bytes_used += raw_line_bytes;
        }

        pos = next_pos;
        s_line += 1;
        raw_line = raw_end;
    }

    if (shown_lines == 0 and !single_long_line) {
        return try outOfRangeOrOutlineNote(allocator, outline_gap, offset_1based, raw_total);
    }

    if (ctx.read_state) |rs| {
        if (st) |s| {
            rs.recordLines(path, s.mtime_ns, s.size, std.hash.Wyhash.hash(0, full), .{ .first = first_raw, .end = if (single_long_line) first_raw else end_raw }, raw_total) catch {};
        }
    }

    var rendered = try out.toOwnedSlice(allocator);
    defer allocator.free(rendered);
    if (!truncated and !has_limit and end_raw - 1 < raw_total) {
        const noted = try std.fmt.allocPrint(allocator, "{s}… [Showing lines {d}-{d} of {d}. To read the rest, call Read with offset={d}.]", .{ rendered, first_raw, end_raw - 1, raw_total, end_raw });
        allocator.free(rendered);
        rendered = noted;
    }
    if (truncated) {
        const noted = if (shown_lines > 0)
            try appendTruncNote(allocator, rendered, end_raw)
        else
            try appendLongLineNote(allocator, rendered);
        allocator.free(rendered);
        rendered = noted;
    }
    return try std.fmt.allocPrint(allocator, "{s}\n\n<system-reminder>{d} inline image payload(s) were omitted from this .ipynb output to keep it readable. The file on disk is unchanged; use NotebookEdit to modify cells while preserving outputs.</system-reminder>", .{ rendered, nb.elided_count });
}

fn isNotebookPath(path: []const u8) bool {
    return endsWithIgnoreCase(path, ".ipynb");
}

fn isJsonWs(b: u8) bool {
    return b == ' ' or b == '\t' or b == '\r' or b == '\n';
}

fn skipJsonWs(bytes: []const u8, start: usize) usize {
    var i = start;
    while (i < bytes.len and isJsonWs(bytes[i])) : (i += 1) {}
    return i;
}

fn scanJsonStringEnd(bytes: []const u8, start: usize) ?usize {
    if (start >= bytes.len or bytes[start] != '"') return null;
    var i = start + 1;
    while (i < bytes.len) : (i += 1) {
        const c = bytes[i];
        if (c == '\\') {
            i += 1;
            if (i >= bytes.len) return null;
            switch (bytes[i]) {
                '"', '\\', '/', 'b', 'f', 'n', 'r', 't' => {},
                'u' => {
                    if (i + 4 >= bytes.len) return null;
                    for (bytes[i + 1 .. i + 5]) |h| {
                        if (!std.ascii.isHex(h)) return null;
                    }
                    i += 4;
                },
                else => return null,
            }
            continue;
        }
        if (c == '"') return i + 1;
        if (c < 0x20) return null;
    }
    return null;
}

fn scanJsonNumberEnd(bytes: []const u8, start: usize) ?usize {
    var i = start;
    if (i < bytes.len and bytes[i] == '-') i += 1;
    if (i >= bytes.len) return null;
    if (bytes[i] == '0') {
        i += 1;
    } else if (bytes[i] >= '1' and bytes[i] <= '9') {
        while (i < bytes.len and bytes[i] >= '0' and bytes[i] <= '9') : (i += 1) {}
    } else return null;
    if (i < bytes.len and bytes[i] == '.') {
        i += 1;
        if (i >= bytes.len or bytes[i] < '0' or bytes[i] > '9') return null;
        while (i < bytes.len and bytes[i] >= '0' and bytes[i] <= '9') : (i += 1) {}
    }
    if (i < bytes.len and (bytes[i] == 'e' or bytes[i] == 'E')) {
        i += 1;
        if (i < bytes.len and (bytes[i] == '+' or bytes[i] == '-')) i += 1;
        if (i >= bytes.len or bytes[i] < '0' or bytes[i] > '9') return null;
        while (i < bytes.len and bytes[i] >= '0' and bytes[i] <= '9') : (i += 1) {}
    }
    return i;
}

fn scanJsonLiteral(bytes: []const u8, start: usize, lit: []const u8) ?usize {
    if (start + lit.len > bytes.len) return null;
    if (!std.mem.eql(u8, bytes[start .. start + lit.len], lit)) return null;
    return start + lit.len;
}

fn isBase64DataChar(c: u8) bool {
    return (c >= 'A' and c <= 'Z') or
        (c >= 'a' and c <= 'z') or
        (c >= '0' and c <= '9') or
        c == '+' or
        c == '/';
}

fn isMimeSubtypeChar(c: u8) bool {
    return (c >= 'A' and c <= 'Z') or
        (c >= 'a' and c <= 'z') or
        (c >= '0' and c <= '9') or
        c == '.' or
        c == '+' or
        c == '-';
}

const ImagePayloadStats = struct {
    raw_bytes: usize = 0,
    b64_chars: usize = 0,
    eq_count: usize = 0,
    seen_eq: bool = false,
    all_base64: bool = true,

    fn feedJsonInner(self: *ImagePayloadStats, inner: []const u8) void {
        var i: usize = 0;
        while (i < inner.len) {
            const c = inner[i];
            if (c == '\\' and i + 1 < inner.len) {
                const esc = inner[i + 1];
                i += 2;
                self.raw_bytes += 1;
                switch (esc) {
                    'n', 'r', 't' => {},
                    '/' => {
                        if (self.seen_eq) {
                            self.all_base64 = false;
                        } else {
                            self.b64_chars += 1;
                        }
                    },
                    'u' => {
                        i = @min(i + 4, inner.len);
                        self.all_base64 = false;
                    },
                    else => self.all_base64 = false,
                }
                continue;
            }
            i += 1;
            self.raw_bytes += 1;
            if (isJsonWs(c)) continue;
            if (c == '=') {
                self.b64_chars += 1;
                self.eq_count += 1;
                self.seen_eq = true;
                if (self.eq_count > 2) self.all_base64 = false;
            } else if (isBase64DataChar(c)) {
                self.b64_chars += 1;
                if (self.seen_eq) self.all_base64 = false;
            } else {
                self.all_base64 = false;
            }
        }
    }

    fn decodedBytes(self: ImagePayloadStats) usize {
        return ((self.b64_chars * 3) / 4) -| self.eq_count;
    }

    fn writePlaceholderJson(self: ImagePayloadStats, writer: *std.Io.Writer, arena: std.mem.Allocator, mime: []const u8) !void {
        const msg = if (self.all_base64 and self.b64_chars >= 4)
            try std.fmt.allocPrint(arena, "[omitted {s}: {d} bytes decoded ({d} base64 chars)]", .{ mime, self.decodedBytes(), self.b64_chars })
        else
            try std.fmt.allocPrint(arena, "[omitted {s}: {d} bytes]", .{ mime, self.raw_bytes });
        try util_json.writeJsonString(writer, msg);
    }

    fn writePlaceholderJsonRange(self: ImagePayloadStats, writer: *std.Io.Writer, arena: std.mem.Allocator, mime: []const u8, first_line: usize, last_line: usize) !void {
        const msg = if (self.all_base64 and self.b64_chars >= 4)
            try std.fmt.allocPrint(arena, "[omitted {s}: {d} bytes decoded ({d} base64 chars), lines {d}-{d}]", .{ mime, self.decodedBytes(), self.b64_chars, first_line, last_line })
        else
            try std.fmt.allocPrint(arena, "[omitted {s}: {d} bytes, lines {d}-{d}]", .{ mime, self.raw_bytes, first_line, last_line });
        try util_json.writeJsonString(writer, msg);
    }
};

fn scanJsonStringArrayStats(bytes: []const u8, start: usize) ?struct { end: usize, stats: ImagePayloadStats } {
    if (start >= bytes.len or bytes[start] != '[') return null;
    var i = skipJsonWs(bytes, start + 1);
    var stats: ImagePayloadStats = .{};
    var count: usize = 0;
    while (i < bytes.len) {
        if (bytes[i] == ']') return .{ .end = i + 1, .stats = stats };
        if (bytes[i] != '"') return null;
        const s_end = scanJsonStringEnd(bytes, i) orelse return null;
        stats.feedJsonInner(bytes[i + 1 .. s_end - 1]);
        count += 1;
        i = skipJsonWs(bytes, s_end);
        if (i >= bytes.len) return null;
        if (bytes[i] == ',') {
            i = skipJsonWs(bytes, i + 1);
            continue;
        }
        if (bytes[i] == ']') return .{ .end = i + 1, .stats = stats };
        return null;
    }
    return null;
}

fn matchDataImagePrefix(inner: []const u8, start: usize) ?usize {
    const prefix = "data:image";
    if (!std.mem.startsWith(u8, inner[start..], prefix)) return null;
    var i = start + prefix.len;
    if (i < inner.len and inner[i] == '/') {
        i += 1;
    } else if (i + 1 < inner.len and inner[i] == '\\' and inner[i + 1] == '/') {
        i += 2;
    } else return null;
    const sub_start = i;
    while (i < inner.len and isMimeSubtypeChar(inner[i])) : (i += 1) {}
    if (i == sub_start) return null;
    const b64_marker = ";base64,";
    if (i + b64_marker.len > inner.len) return null;
    if (!std.ascii.eqlIgnoreCase(inner[i .. i + b64_marker.len], b64_marker)) return null;
    return i + b64_marker.len;
}

fn scanAndElideDataUrls(
    out: *std.Io.Writer.Allocating,
    inner: []const u8,
) !usize {
    var pos: usize = 0;
    var elided: usize = 0;
    var emitted: usize = 0;
    while (std.mem.indexOfPos(u8, inner, pos, "data:image")) |hit| {
        const payload_start = matchDataImagePrefix(inner, hit) orelse {
            pos = hit + 1;
            continue;
        };
        var i = payload_start;
        var b64_chars: usize = 0;
        var eq_count: usize = 0;
        var seen_eq = false;
        while (i < inner.len) {
            const c = inner[i];
            if (c == '\\') {
                if (i + 1 >= inner.len) break;
                const esc = inner[i + 1];
                if (esc == '/') {
                    if (seen_eq) break;
                    b64_chars += 1;
                    i += 2;
                    continue;
                }
                if (esc == 'n' or esc == 'r' or esc == 't') {
                    i += 2;
                    continue;
                }
                break;
            }
            if (isJsonWs(c)) {
                i += 1;
                continue;
            }
            if (c == '=') {
                if (eq_count >= 2) break;
                eq_count += 1;
                b64_chars += 1;
                seen_eq = true;
                i += 1;
                continue;
            }
            if (isBase64DataChar(c)) {
                if (seen_eq) break;
                b64_chars += 1;
                i += 1;
                continue;
            }
            break;
        }
        if (b64_chars > NOTEBOOK_IMAGE_ELIDE_BYTES) {
            const decoded = ((b64_chars * 3) / 4) -| eq_count;
            try out.writer.writeAll(inner[emitted..payload_start]);
            try out.writer.print("[omitted: {d} bytes decoded ({d} base64 chars)]", .{ decoded, b64_chars });
            emitted = i;
            elided += 1;
        }
        pos = @max(i, hit + 1);
    }
    if (elided > 0) {
        try out.writer.writeAll(inner[emitted..]);
    }
    return elided;
}

fn sanitizeNotebookJson(allocator: std.mem.Allocator, full: []const u8) !?NotebookSanitizeResult {
    const has_bom = std.mem.startsWith(u8, full, UTF8_BOM);
    const body = if (has_bom) full[UTF8_BOM.len..] else full;
    json_depth.check(body) catch return null;

    var arena_inst = std.heap.ArenaAllocator.init(allocator);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();

    const ObjectRole = enum {
        other,
        root,
        cell,
        output,
        data,
        attachments,
        attachment_entry,
    };
    const ArrayRole = enum {
        other,
        cells,
        outputs,
    };
    const PendingRole = enum {
        none,
        cells,
        outputs,
        data,
        attachments,
        attachment_entry,
        image_value,
    };
    const Frame = struct {
        kind: enum { object, array },
        obj_role: ObjectRole = .other,
        arr_role: ArrayRole = .other,
        expect: enum { key_or_end, key, colon, value, comma_or_end },
        pending: PendingRole = .none,
        pending_mime: []const u8 = "",
    };

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    var jumps: std.ArrayList(LineJump) = .empty;
    defer jumps.deinit(allocator);
    if (has_bom) try out.writer.writeAll(UTF8_BOM);

    var stack: std.ArrayList(Frame) = .empty;
    var i = skipJsonWs(body, 0);
    if (i >= body.len or body[i] != '{') return null;

    var emitted: usize = 0;
    var elided_count: usize = 0;
    var raw_counted_pos: usize = 0;
    var cur_raw_line: usize = 1;
    var san_counted_len: usize = 0;
    var cur_san_line: usize = 1;
    try stack.append(arena, .{ .kind = .object, .obj_role = .root, .expect = .key_or_end });
    i += 1;

    while (stack.items.len > 0) {
        i = skipJsonWs(body, i);
        if (i >= body.len) return null;
        const top = &stack.items[stack.items.len - 1];
        switch (top.kind) {
            .object => switch (top.expect) {
                .key_or_end => {
                    if (body[i] == '}') {
                        _ = stack.pop();
                        i += 1;
                        if (stack.items.len > 0) stack.items[stack.items.len - 1].expect = .comma_or_end;
                        continue;
                    }
                    top.expect = .key;
                    continue;
                },
                .key => {
                    if (body[i] != '"') return null;
                    const k_end = scanJsonStringEnd(body, i) orelse return null;
                    const raw_key = body[i + 1 .. k_end - 1];
                    const key = if (std.mem.indexOfScalar(u8, raw_key, '\\') != null)
                        util_json.unescapeString(raw_key, arena) catch return null
                    else
                        raw_key;
                    top.pending = .none;
                    top.pending_mime = "";
                    switch (top.obj_role) {
                        .root => if (std.mem.eql(u8, key, "cells")) {
                            top.pending = .cells;
                        },
                        .cell => {
                            if (std.mem.eql(u8, key, "outputs")) {
                                top.pending = .outputs;
                            } else if (std.mem.eql(u8, key, "attachments")) {
                                top.pending = .attachments;
                            }
                        },
                        .output => if (std.mem.eql(u8, key, "data")) {
                            top.pending = .data;
                        },
                        .attachments => top.pending = .attachment_entry,
                        .data, .attachment_entry => if (std.mem.startsWith(u8, key, "image/")) {
                            top.pending = .image_value;
                            top.pending_mime = key;
                        },
                        .other => {},
                    }
                    i = k_end;
                    top.expect = .colon;
                    continue;
                },
                .colon => {
                    if (body[i] != ':') return null;
                    i += 1;
                    top.expect = .value;
                    continue;
                },
                .comma_or_end => {
                    if (body[i] == '}') {
                        _ = stack.pop();
                        i += 1;
                        if (stack.items.len > 0) stack.items[stack.items.len - 1].expect = .comma_or_end;
                        continue;
                    }
                    if (body[i] != ',') return null;
                    i += 1;
                    top.expect = .key;
                    continue;
                },
                .value => {},
            },
            .array => switch (top.expect) {
                .key_or_end => {
                    if (body[i] == ']') {
                        _ = stack.pop();
                        i += 1;
                        if (stack.items.len > 0) stack.items[stack.items.len - 1].expect = .comma_or_end;
                        continue;
                    }
                    top.expect = .value;
                },
                .comma_or_end => {
                    if (body[i] == ']') {
                        _ = stack.pop();
                        i += 1;
                        if (stack.items.len > 0) stack.items[stack.items.len - 1].expect = .comma_or_end;
                        continue;
                    }
                    if (body[i] != ',') return null;
                    i += 1;
                    top.expect = .value;
                    continue;
                },
                .value => {},
                .key, .colon => unreachable,
            },
        }

        const pending = if (top.kind == .object) top.pending else .none;
        const pending_mime = if (top.kind == .object) top.pending_mime else "";
        if (top.kind == .object) {
            top.pending = .none;
            top.pending_mime = "";
        }

        if (pending == .image_value) {
            if (body[i] == '"') {
                const s_end = scanJsonStringEnd(body, i) orelse return null;
                var stats: ImagePayloadStats = .{};
                stats.feedJsonInner(body[i + 1 .. s_end - 1]);
                if (stats.raw_bytes > NOTEBOOK_IMAGE_ELIDE_BYTES) {
                    try out.writer.writeAll(body[emitted..i]);
                    try stats.writePlaceholderJson(&out.writer, arena, pending_mime);
                    emitted = s_end;
                    elided_count += 1;
                }
                i = s_end;
                top.expect = .comma_or_end;
                continue;
            } else if (body[i] == '[') {
                if (scanJsonStringArrayStats(body, i)) |arr| {
                    if (arr.stats.raw_bytes > NOTEBOOK_IMAGE_ELIDE_BYTES) {
                        const arr_nl_count = std.mem.count(u8, body[i..arr.end], "\n");
                        try out.writer.writeAll(body[emitted..i]);
                        cur_raw_line += countLines(body[raw_counted_pos..i]);
                        raw_counted_pos = i;
                        cur_san_line += countLines(out.written()[san_counted_len..]);
                        san_counted_len = out.written().len;
                        if (arr_nl_count > 0) {
                            try arr.stats.writePlaceholderJsonRange(&out.writer, arena, pending_mime, cur_raw_line, cur_raw_line + arr_nl_count);
                            if (jumps.items.len > 0 and jumps.items[jumps.items.len - 1].sanitized_line == cur_san_line) {
                                jumps.items[jumps.items.len - 1].skipped_raw_lines += arr_nl_count;
                            } else {
                                try jumps.append(allocator, .{ .sanitized_line = cur_san_line, .skipped_raw_lines = arr_nl_count });
                            }
                        } else {
                            try arr.stats.writePlaceholderJson(&out.writer, arena, pending_mime);
                        }
                        emitted = arr.end;
                        cur_raw_line += arr_nl_count;
                        raw_counted_pos = arr.end;
                        elided_count += 1;
                    }
                    i = arr.end;
                    top.expect = .comma_or_end;
                    continue;
                }
            }
        }

        switch (body[i]) {
            '"' => {
                const s_end = scanJsonStringEnd(body, i) orelse return null;
                const inner = body[i + 1 .. s_end - 1];
                if (inner.len > NOTEBOOK_IMAGE_ELIDE_BYTES and std.mem.indexOf(u8, inner, "data:image") != null) {
                    var str_out: std.Io.Writer.Allocating = .init(arena);
                    const n = try scanAndElideDataUrls(&str_out, inner);
                    if (n > 0) {
                        try out.writer.writeAll(body[emitted .. i + 1]);
                        try out.writer.writeAll(str_out.written());
                        emitted = s_end - 1;
                        elided_count += n;
                    }
                }
                i = s_end;
                top.expect = .comma_or_end;
            },
            't' => {
                i = scanJsonLiteral(body, i, "true") orelse return null;
                top.expect = .comma_or_end;
            },
            'f' => {
                i = scanJsonLiteral(body, i, "false") orelse return null;
                top.expect = .comma_or_end;
            },
            'n' => {
                i = scanJsonLiteral(body, i, "null") orelse return null;
                top.expect = .comma_or_end;
            },
            '-', '0'...'9' => {
                i = scanJsonNumberEnd(body, i) orelse return null;
                top.expect = .comma_or_end;
            },
            '{' => {
                const next_role: ObjectRole = if (top.kind == .object) switch (pending) {
                    .data => .data,
                    .attachments => .attachments,
                    .attachment_entry => .attachment_entry,
                    else => .other,
                } else switch (top.arr_role) {
                    .cells => .cell,
                    .outputs => .output,
                    else => .other,
                };
                try stack.append(arena, .{ .kind = .object, .obj_role = next_role, .expect = .key_or_end });
                i += 1;
            },
            '[' => {
                const next_role: ArrayRole = switch (pending) {
                    .cells => .cells,
                    .outputs => .outputs,
                    else => .other,
                };
                try stack.append(arena, .{ .kind = .array, .arr_role = next_role, .expect = .key_or_end });
                i += 1;
            },
            else => return null,
        }
    }

    i = skipJsonWs(body, i);
    if (i != body.len) return null;

    if (elided_count == 0) {
        return .{ .bytes = &.{}, .line_jumps = &.{}, .elided_count = 0 };
    }
    try out.writer.writeAll(body[emitted..]);
    const bytes = try out.toOwnedSlice();
    errdefer allocator.free(bytes);
    const line_jumps = try jumps.toOwnedSlice(allocator);
    return .{
        .bytes = bytes,
        .line_jumps = line_jumps,
        .elided_count = elided_count,
    };
}

/// 非 vision 活动模型读图:返回 error.ImageInputUnsupported(tool_error 映射为
/// capability_unsupported / recoverable),detail 点名活动模型、本路由目录里能看图的模型、
/// 以及不看图的替代路径。候选来自 provider 的目录(`Provider.visionModels`),没有目录
/// 就如实说"本路由没有模型声明 image_input",绝不编造模型名。
fn rejectImageForTextModel(allocator: std.mem.Allocator, ctx: *const ToolContext, media_type: []const u8, size: ?u64) !noreturn {
    const vision_owned: ?[]const []const u8 = if (ctx.provider) |p| (p.visionModels(allocator) catch null) else null;
    defer if (vision_owned) |v| allocator.free(v);
    const vision: []const []const u8 = vision_owned orelse &.{};

    var names: std.ArrayList(u8) = .empty;
    defer names.deinit(allocator);
    const max_listed: usize = 8;
    for (vision, 0..) |name, i| {
        if (i >= max_listed) {
            try names.print(allocator, ", … ({d} more)", .{vision.len - max_listed});
            break;
        }
        if (i > 0) try names.appendSlice(allocator, ", ");
        try names.appendSlice(allocator, name);
    }

    var size_text: std.ArrayList(u8) = .empty;
    defer size_text.deinit(allocator);
    if (size) |n| try size_text.print(allocator, ", {d} bytes", .{n});

    const model_label: []const u8 = if (ctx.active_model.len > 0) ctx.active_model else "the active model";
    if (names.items.len > 0) {
        common.setErrorDetail(ctx.error_detail, allocator, "Image file exists ({s}{s}) but model \"{s}\" cannot receive images on this route (image_input=false). Models on this route that declare image input: {s}. Switch with /model <id> and read the file again, or extract what you need without viewing it (OCR / metadata / dimensions via a script). Do not retry this Read with the same model.", .{ media_type, size_text.items, model_label, names.items });
    } else {
        common.setErrorDetail(ctx.error_detail, allocator, "Image file exists ({s}{s}) but model \"{s}\" cannot receive images on this route (image_input=false), and no model on this route declares image input. Extract what you need without viewing it (OCR / metadata / dimensions via a script), or ask the user to switch to a vision-capable provider. Do not retry this Read with the same model.", .{ media_type, size_text.items, model_label });
    }
    return error.ImageInputUnsupported;
}

test "imageMediaType detects extensions" {
    try std.testing.expectEqualStrings("image/png", imageMediaType("/x/y.png").?);
    try std.testing.expectEqualStrings("image/jpeg", imageMediaType("a.JPG").?);
    try std.testing.expectEqualStrings("image/webp", imageMediaType("z.webp").?);
    try std.testing.expect(imageMediaType("foo.txt") == null);
    try std.testing.expect(imageMediaType("noext") == null);
}

test "rejectDevicePath blocks devices" {
    try std.testing.expectError(error.DevicePathBlocked, rejectDevicePath("/dev/zero"));
    try std.testing.expectError(error.DevicePathBlocked, rejectDevicePath("/dev/fd/3"));
    try rejectDevicePath("/tmp/normal.txt"); // 不报错
}

test "ReadTool device path blocked via execute" {
    const ctx = testCtx();
    try std.testing.expectError(error.DevicePathBlocked, execute(&ctx, "{\"file_path\":\"/dev/zero\"}"));
}

test "ReadTool image: 活动模型不收图 → capability 错误,不读盘不编码,detail 点名替代路径" {
    const a = std.testing.allocator;
    var path_buf: [512]u8 = undefined;
    const path = tt.path(&path_buf, "read-img-gate-test.png");
    const fd = pfs.open(path.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o644);
    try std.testing.expect(fd >= 0);
    _ = pfs.write(fd, "\x89PNG\r\n\x1a\n");
    _ = pfs.close(fd);
    defer pfs.unlinkPath(path) catch {};

    var detail: ?[]const u8 = null;
    defer if (detail) |d| a.free(d);
    var rs = read_state.ReadState.init(a);
    defer rs.deinit();
    const ctx = ToolContext{
        .allocator = a,
        .read_state = &rs,
        .error_detail = &detail,
        .active_model = "GLM-5.2",
        .image_input_supported = false,
    };
    var args_buf: [1024]u8 = undefined;
    try std.testing.expectError(error.ImageInputUnsupported, execute(&ctx, try std.fmt.bufPrint(&args_buf, "{{\"file_path\":\"{s}\"}}", .{path})));
    const d = detail orelse return error.TestExpectedDetail;
    try std.testing.expect(std.mem.indexOf(u8, d, "\"GLM-5.2\" cannot receive images") != null);
    try std.testing.expect(std.mem.indexOf(u8, d, "image/png, 8 bytes") != null);
    // 没有 provider 目录 → 如实说没有候选,不编造模型名。
    try std.testing.expect(std.mem.indexOf(u8, d, "no model on this route declares image input") != null);
    // 门控在读盘之前:read_state 没有记录这次读取。
    try std.testing.expect(rs.get(path) == null);

    // 文件不存在时优先报 file_not_found(能力错误不遮蔽更准的原因)。
    try std.testing.expectError(error.FileNotFound, execute(&ctx, "{\"file_path\":\"/tmp/cc-zig-read-img-gate-missing.png\"}"));

    // null(宿主没告知)与 true 都不门控。
    const ungated = ToolContext{ .allocator = a, .read_state = &rs, .active_model = "x" };
    const r = try execute(&ungated, try std.fmt.bufPrint(&args_buf, "{{\"file_path\":\"{s}\"}}", .{path}));
    defer a.free(r);
    try std.testing.expect(std.mem.indexOf(u8, r, "\"type\":\"image\"") != null);
}

test "ReadTool image returns structured json" {
    const ctx = testCtx();
    var path_buf: [512]u8 = undefined;
    const path = tt.path(&path_buf, "read-img-test.png");
    var args_buf: [1024]u8 = undefined;
    const fd = pfs.open(path.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, @as(std.c.mode_t, 0o644));
    try std.testing.expect(fd >= 0);
    const bytes = "\x89PNG\r\n\x1a\n";
    _ = pfs.write(fd, bytes);
    _ = pfs.close(fd);
    defer pfs.unlinkPath(path.ptr) catch {};

    const r = try execute(&ctx, try std.fmt.bufPrint(&args_buf, "{{\"file_path\":\"{s}\"}}", .{path}));
    defer std.testing.allocator.free(r);
    try std.testing.expect(std.mem.indexOf(u8, r, "\"type\":\"image\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, r, "\"media_type\":\"image/png\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, r, "iVBORw0KGgo=") != null);
}

test "ReadTool rejects text, empty, and unknown-binary files with image extensions without recording ReadState" {
    const a = std.testing.allocator;
    const sample_text = "Preview unavailable. This is a synthetic test placeholder.\n";

    var text_path_buf: [512]u8 = undefined;
    const text_path = tt.path(&text_path_buf, "read-img-text-mismatch.png");
    {
        const fd = pfs.open(text_path.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o644);
        try std.testing.expect(fd >= 0);
        _ = pfs.write(fd, sample_text);
        _ = pfs.close(fd);
    }
    defer pfs.unlinkPath(text_path) catch {};

    var empty_path_buf: [512]u8 = undefined;
    const empty_path = tt.path(&empty_path_buf, "read-img-empty-mismatch.JPG");
    {
        const fd = pfs.open(empty_path.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o644);
        try std.testing.expect(fd >= 0);
        _ = pfs.close(fd);
    }
    defer pfs.unlinkPath(empty_path) catch {};

    var bin_path_buf: [512]u8 = undefined;
    const bin_path = tt.path(&bin_path_buf, "read-img-bin-mismatch.webp");
    {
        const fd = pfs.open(bin_path.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o644);
        try std.testing.expect(fd >= 0);
        _ = pfs.write(fd, &[_]u8{ 0x89, 0x50, 0x4E, 0x47, 0x00, 0x01, 0x02, 0x03, 0x04, 0x05 });
        _ = pfs.close(fd);
    }
    defer pfs.unlinkPath(bin_path) catch {};

    var rs = read_state.ReadState.init(a);
    defer rs.deinit();
    var args_buf: [1024]u8 = undefined;

    {
        var detail: ?[]const u8 = null;
        defer if (detail) |d| a.free(d);
        const ctx = ToolContext{ .allocator = a, .read_state = &rs, .error_detail = &detail };
        try std.testing.expectError(
            error.ImageContentMismatch,
            execute(&ctx, try std.fmt.bufPrint(&args_buf, "{{\"file_path\":\"{s}\"}}", .{text_path})),
        );
        const expected = try std.fmt.allocPrint(
            a,
            "{s} has a .png extension but is not a PNG image: it looks like UTF-8 text (59 bytes, starts with \"Preview unavailable. This is a s…\"). Nothing was sent as an image. Do not retry Read on this file; if you need its contents, inspect it with a shell command such as `file` or `head`.",
            .{text_path},
        );
        defer a.free(expected);
        try std.testing.expectEqualStrings(expected, detail.?);
        try std.testing.expect(rs.get(text_path) == null);
    }

    {
        var detail: ?[]const u8 = null;
        defer if (detail) |d| a.free(d);
        const ctx = ToolContext{ .allocator = a, .read_state = &rs, .error_detail = &detail };
        try std.testing.expectError(
            error.ImageContentMismatch,
            execute(&ctx, try std.fmt.bufPrint(&args_buf, "{{\"file_path\":\"{s}\"}}", .{empty_path})),
        );
        const expected = try std.fmt.allocPrint(
            a,
            "{s} has a .jpg extension but is not a JPEG image: the file is empty. Nothing was sent as an image. Do not retry Read on this file; if you need its contents, inspect it with a shell command such as `file` or `head`.",
            .{empty_path},
        );
        defer a.free(expected);
        try std.testing.expectEqualStrings(expected, detail.?);
        try std.testing.expect(rs.get(empty_path) == null);
    }

    {
        var detail: ?[]const u8 = null;
        defer if (detail) |d| a.free(d);
        const ctx = ToolContext{ .allocator = a, .read_state = &rs, .error_detail = &detail };
        try std.testing.expectError(
            error.ImageContentMismatch,
            execute(&ctx, try std.fmt.bufPrint(&args_buf, "{{\"file_path\":\"{s}\"}}", .{bin_path})),
        );
        const expected = try std.fmt.allocPrint(
            a,
            "{s} has a .webp extension but is not a WebP image: its first bytes are 89 50 4E 47 00 01 02 03, which match no supported image format (PNG, JPEG, GIF, WebP). Nothing was sent as an image. Do not retry Read on this file; if you need its contents, inspect it with a shell command such as `file` or `head`.",
            .{bin_path},
        );
        defer a.free(expected);
        try std.testing.expectEqualStrings(expected, detail.?);
        try std.testing.expect(rs.get(bin_path) == null);
    }
}

test "ReadTool relabels JPEG bytes named .png as image/jpeg" {
    const a = std.testing.allocator;
    var path_buf: [512]u8 = undefined;
    const path = tt.path(&path_buf, "read-img-jpeg-in-png.png");
    const jpeg = [_]u8{ 0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10 };
    {
        const fd = pfs.open(path.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o644);
        try std.testing.expect(fd >= 0);
        _ = pfs.write(fd, &jpeg);
        _ = pfs.close(fd);
    }
    defer pfs.unlinkPath(path) catch {};

    var rs = read_state.ReadState.init(a);
    defer rs.deinit();
    const ctx = ToolContext{ .allocator = a, .read_state = &rs };
    var args_buf: [1024]u8 = undefined;
    const r = try execute(&ctx, try std.fmt.bufPrint(&args_buf, "{{\"file_path\":\"{s}\"}}", .{path}));
    defer a.free(r);
    try std.testing.expect(std.mem.indexOf(u8, r, "\"media_type\":\"image/jpeg\"") != null);
    try std.testing.expect(rs.get(path) != null);
}

test "ReadTool missing path" {
    const ctx = testCtx();
    try std.testing.expectError(error.MissingPath, execute(&ctx, "{\"content\":\"x\"}"));
}

test "ReadTool path traversal blocked (file_path)" {
    const ctx = testCtx();
    try std.testing.expectError(error.PathTraversal, execute(&ctx, "{\"file_path\":\"../../etc/passwd\"}"));
}

test "ReadTool read /etc/hosts via file_path" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest; // POSIX 专属:读 /etc/hosts 系统文件 / inline shell 执行
    const ctx = testCtx();
    const r = try execute(&ctx, "{\"file_path\":\"/etc/hosts\"}");
    defer std.testing.allocator.free(r);
    try std.testing.expect(r.len > 0);
}

test "ReadTool read /etc/hosts via legacy path" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest; // POSIX 专属:读 /etc/hosts 系统文件 / inline shell 执行
    const ctx = testCtx();
    const r = try execute(&ctx, "{\"path\":\"/etc/hosts\"}");
    defer std.testing.allocator.free(r);
    try std.testing.expect(r.len > 0);
}

test "ReadTool offset beyond file returns empty" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "three.txt", .data = "a\nb\nc\n" });
    const path = try tmpFilePath(a, tmp.dir, "three.txt");
    defer a.free(path);
    var rs = read_state.ReadState.init(a);
    defer rs.deinit();
    const ctx = ToolContext{ .allocator = a, .read_state = &rs };
    const args = try readArgs(a, path, 1000, null);
    defer a.free(args);
    const r = try execute(&ctx, args);
    defer a.free(r);
    try std.testing.expectEqualStrings(
        "[offset 1000 is out of range: file has 3 lines. Call Read with offset between 1 and 3.]",
        r,
    );
    try std.testing.expect(rs.get(path) == null);
}

test "ReadTool offset=0 is invalid" {
    const ctx = testCtx();
    try std.testing.expectError(error.InvalidOffset, execute(&ctx, "{\"file_path\":\"/etc/hosts\",\"offset\":0}"));
}

test "ReadTool offset/limit extracts correct slice" {
    const ctx = testCtx();
    // 直接用 libc 写一个 10 行的文件（绕过 write 工具的 JSON 转义差异）
    var path_cstr_buf: [512]u8 = undefined;
    const path_cstr = tt.path(&path_cstr_buf, "read-offset-test.txt");
    var args_buf: [1024]u8 = undefined;
    const fd = pfs.open(path_cstr.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, @as(std.c.mode_t, 0o644));
    try std.testing.expect(fd >= 0);
    const text = "line1\nline2\nline3\nline4\nline5\nline6\nline7\nline8\nline9\nline10\n";
    _ = pfs.write(fd, text);
    _ = pfs.close(fd);
    defer pfs.unlinkPath(path_cstr.ptr) catch {};

    // offset=3, limit=2 → 带 cat -n 前缀，行号从 3 开始
    const r = try execute(&ctx, try std.fmt.bufPrint(&args_buf, "{{\"file_path\":\"{s}\",\"offset\":3,\"limit\":2}}", .{path_cstr}));
    defer std.testing.allocator.free(r);
    try std.testing.expectEqualStrings("     3\tline3\n     4\tline4\n", r);
}

test "ReadTool says when a file is not valid UTF-8 and leaves a UTF-8 file unmarked" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const gbk = "# \xc5\xe4\xd6\xc3\xce\xc4\xbc\xfe\nname = \"\xd5\xc5\xc8\xfd\"\nvalue = 1\ncity = \xb1\xb1\xbe\xa9\n";
    try tmp.dir.writeFile(io, .{ .sub_path = "conf.ini", .data = gbk });
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = tt.normalizeSlashes(root_buf[0..try tmp.dir.realPath(io, &root_buf)]);
    try tmp.dir.writeFile(io, .{ .sub_path = "utf8.ini", .data = "city = \u{5317}\u{4eac}\n" });
    const ctx = ToolContext.simple(a);

    const gbk_args = try std.fmt.allocPrint(a, "{{\"file_path\":\"{s}/conf.ini\"}}", .{root});
    defer a.free(gbk_args);
    const gbk_out = try execute(&ctx, gbk_args);
    defer a.free(gbk_out);
    try std.testing.expect(std.mem.indexOf(u8, gbk_out, "value = 1") != null);
    try std.testing.expect(std.mem.indexOf(u8, gbk_out, "not valid UTF-8") != null);

    const utf8_args = try std.fmt.allocPrint(a, "{{\"file_path\":\"{s}/utf8.ini\"}}", .{root});
    defer a.free(utf8_args);
    const utf8_out = try execute(&ctx, utf8_args);
    defer a.free(utf8_out);
    try std.testing.expect(std.mem.indexOf(u8, utf8_out, "not valid UTF-8") == null);
}

test "ReadTool first line has line-number prefix 1" {
    const ctx = testCtx();
    var path_cstr_buf: [512]u8 = undefined;
    const path_cstr = tt.path(&path_cstr_buf, "read-ln1-test.txt");
    var args_buf: [1024]u8 = undefined;
    const fd = pfs.open(path_cstr.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, @as(std.c.mode_t, 0o644));
    try std.testing.expect(fd >= 0);
    const text = "hello\nworld\n";
    _ = pfs.write(fd, text);
    _ = pfs.close(fd);
    defer pfs.unlinkPath(path_cstr.ptr) catch {};

    const r = try execute(&ctx, try std.fmt.bufPrint(&args_buf, "{{\"file_path\":\"{s}\"}}", .{path_cstr}));
    defer std.testing.allocator.free(r);
    try std.testing.expectEqualStrings("     1\thello\n     2\tworld\n", r);
}

test "ReadTool file without trailing newline still gets prefix" {
    const ctx = testCtx();
    var path_cstr_buf: [512]u8 = undefined;
    const path_cstr = tt.path(&path_cstr_buf, "read-noeol-test.txt");
    var args_buf: [1024]u8 = undefined;
    const fd = pfs.open(path_cstr.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, @as(std.c.mode_t, 0o644));
    try std.testing.expect(fd >= 0);
    const text = "noeol";
    _ = pfs.write(fd, text);
    _ = pfs.close(fd);
    defer pfs.unlinkPath(path_cstr.ptr) catch {};

    const r = try execute(&ctx, try std.fmt.bufPrint(&args_buf, "{{\"file_path\":\"{s}\"}}", .{path_cstr}));
    defer std.testing.allocator.free(r);
    try std.testing.expectEqualStrings("     1\tnoeol", r);
}

test "ReadTool limit caps very large file" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest; // POSIX 专属:读 /etc/hosts 系统文件 / inline shell 执行
    const ctx = testCtx();
    // /etc/hosts 一般 1 行；limit=10000 不会报错
    const r = try execute(&ctx, "{\"file_path\":\"/etc/hosts\",\"limit\":10000}");
    defer std.testing.allocator.free(r);
    try std.testing.expect(r.len > 0);
}

test "ReadTool default limit reads at least first line" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest; // POSIX 专属:读 /etc/hosts 系统文件 / inline shell 执行
    const ctx = testCtx();
    const r = try execute(&ctx, "{\"file_path\":\"/etc/hosts\"}");
    defer std.testing.allocator.free(r);
    try std.testing.expect(r.len > 0);
}

test "ReadTool 大文件整读被拒(防撑爆);带 offset/limit 放行" {
    const ctx = testCtx();
    var path_buf: [512]u8 = undefined;
    const path = tt.path(&path_buf, "read-toobig.txt");
    var args_buf: [1024]u8 = undefined;
    const fd = pfs.open(path.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, @as(std.c.mode_t, 0o644));
    try std.testing.expect(fd >= 0);
    // 写 > 256KB(每行短,行数也多)。
    const line = "abcdefghij\n"; // 11 bytes
    var i: usize = 0;
    while (i < 30000) : (i += 1) _ = pfs.write(fd, line); // ~330KB
    _ = pfs.close(fd);
    defer pfs.unlinkPath(path.ptr) catch {};

    // 整读(无 offset/limit)→ 拒读 + too large 提示。
    const r1 = try execute(&ctx, try std.fmt.bufPrint(&args_buf, "{{\"file_path\":\"{s}\"}}", .{path}));
    defer std.testing.allocator.free(r1);
    try std.testing.expect(std.mem.indexOf(u8, r1, "too large") != null);

    // 带 limit → 放行(读前 N 行)。
    const r2 = try execute(&ctx, try std.fmt.bufPrint(&args_buf, "{{\"file_path\":\"{s}\",\"limit\":5}}", .{path}));
    defer std.testing.allocator.free(r2);
    try std.testing.expect(std.mem.indexOf(u8, r2, "too large") == null);
    try std.testing.expect(std.mem.indexOf(u8, r2, "abcdefghij") != null);
}

test "ReadTool 超长单行被截断 + 标记" {
    const ctx = testCtx();
    var path_buf: [512]u8 = undefined;
    const path = tt.path(&path_buf, "read-longline.txt");
    var args_buf: [1024]u8 = undefined;
    const fd = pfs.open(path.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, @as(std.c.mode_t, 0o644));
    try std.testing.expect(fd >= 0);
    // 一行 5000 个 'x'(超过 MAX_LINE_BYTES=2000),文件总字节 < 256KB 不触发大文件守卫。
    const big_line = "x" ** 5000;
    _ = pfs.write(fd, big_line);
    _ = pfs.write(fd, "\n");
    _ = pfs.close(fd);
    defer pfs.unlinkPath(path.ptr) catch {};

    const r = try execute(&ctx, try std.fmt.bufPrint(&args_buf, "{{\"file_path\":\"{s}\"}}", .{path}));
    defer std.testing.allocator.free(r);
    try std.testing.expect(std.mem.indexOf(u8, r, "line truncated") != null);
    // 截断后该行的 x 数应 ≤ MAX_LINE_BYTES。
    var xcount: usize = 0;
    for (r) |c| {
        if (c == 'x') xcount += 1;
    }
    try std.testing.expect(xcount <= MAX_LINE_BYTES);
}

test "Read 缓存失效提示:tool-results 下不存在的 path → 可操作提示,非裸 FileNotFound" {
    const ctx = testCtx();
    // tool-results 缓存被 TTL/LRU 清理后的旧 path → 提示重跑原工具(非神秘 FileNotFound)。
    const r = try execute(&ctx, "{\"file_path\":\"/tmp/nope-xyz/.metacodes/tool-results/deadbeef.txt\"}");
    defer std.testing.allocator.free(r);
    try std.testing.expect(std.mem.indexOf(u8, r, "no longer exists") != null);
    try std.testing.expect(std.mem.indexOf(u8, r, "Re-run") != null);
    // 普通不存在路径(不在 tool-results 下)仍是 FileNotFound。
    try std.testing.expectError(error.FileNotFound, execute(&ctx, "{\"file_path\":\"/tmp/nope-xyz/regular-missing.txt\"}"));
}

test "Read 输出封顶:显式 limit=huge 在 <10MB 文件上超 256KB → 截到最后完整行 + 提示" {
    const a = std.testing.allocator;
    const ctx = testCtx();
    var path_buf: [512]u8 = undefined;
    const path = tt.path(&path_buf, "read-outcap.txt");
    var args_buf: [1024]u8 = undefined;
    const fd = pfs.open(path.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, @as(std.c.mode_t, 0o644));
    try std.testing.expect(fd >= 0);
    // 写 ~320KB(8000 行 × 40 字节,编号可区分),<10MB 走 fast path。显式 limit 绕过 256KB 整读守卫。
    // 每行 = "L" + 6 位编号 + 32 个 '.' + '\n' = 40 字节。
    var lbuf: [40]u8 = undefined;
    var i: usize = 0;
    while (i < 8000) : (i += 1) {
        _ = std.fmt.bufPrint(&lbuf, "L{d:0>6}", .{i}) catch unreachable; // "L000000"
        @memset(lbuf[7..39], '.');
        lbuf[39] = '\n';
        _ = pfs.write(fd, &lbuf);
    }
    _ = pfs.close(fd);
    defer pfs.unlinkPath(path.ptr) catch {};

    const r = try execute(&ctx, try std.fmt.bufPrint(&args_buf, "{{\"file_path\":\"{s}\",\"limit\":999999}}", .{path}));
    defer a.free(r);
    // 封顶:输出被截 + 精确续读提示。100KB/40 ≈ 2560 行 → 早行在、晚行被截掉。
    try std.testing.expect(std.mem.indexOf(u8, r, "output truncated") != null);
    // 精确续读行号:100KB/40字节=2560 行整除 → 展示 1..2560 → 续读 offset=2561(pin 死数值防 render 改动漂移)。
    try std.testing.expect(std.mem.indexOf(u8, r, "offset=2561") != null);
    try std.testing.expect(std.mem.indexOf(u8, r, "L000100") != null); // 早行在
    try std.testing.expect(std.mem.indexOf(u8, r, "L003000") == null); // 晚行被截(第 3000 行 > 2560)
}

test "Read 输出封顶:单行 >100KB → 长行提示不给 offset(防死循环)" {
    const a = std.testing.allocator;
    const ctx = testCtx();
    var path_buf: [512]u8 = undefined;
    const path = tt.path(&path_buf, "read-longline-cap.txt");
    var args_buf: [1024]u8 = undefined;
    const fd = pfs.open(path.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, @as(std.c.mode_t, 0o644));
    try std.testing.expect(fd >= 0);
    // 一整行 150KB(无 '\n',>MAX_READ_OUTPUT_BYTES=100KB),<256KB 不触发大文件守卫。
    var payload: [150 * 1024]u8 = undefined;
    @memset(&payload, 'q');
    _ = pfs.write(fd, &payload);
    _ = pfs.close(fd);
    defer pfs.unlinkPath(path.ptr) catch {};

    const r = try execute(&ctx, try std.fmt.bufPrint(&args_buf, "{{\"file_path\":\"{s}\"}}", .{path}));
    defer a.free(r);
    // capToLastLine 无 '\n' → countLines=0 → 走长行提示:引导 Grep,**绝不**给 offset(否则模型死循环)。
    try std.testing.expect(std.mem.indexOf(u8, r, "single line longer") != null);
    try std.testing.expect(std.mem.indexOf(u8, r, "offset=") == null); // 无 offset 续读指引
}

test "Read 流式:≥10MB 文件读中间区间不 OOM,返回正确的中间行" {
    const a = std.testing.allocator;
    const ctx = testCtx();
    var path_buf: [512]u8 = undefined;
    const path = tt.path(&path_buf, "read-stream.txt");
    var args_buf: [1024]u8 = undefined;
    const fd = pfs.open(path.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, @as(std.c.mode_t, 0o644));
    try std.testing.expect(fd >= 0);
    // 写 ~11MB(>10MB 触发流式路径):每行 "L<编号>\n"。用 1000 行/块的缓冲减少 syscall。
    var buf: [64 * 1024]u8 = undefined;
    var n_lines: usize = 0;
    while (n_lines < 400_000) { // 400k 行 × ~28 字节 ≈ 11MB
        var w: usize = 0;
        while (w < buf.len - 32 and n_lines < 400_000) {
            const s = std.fmt.bufPrint(buf[w..], "L{d}\n", .{n_lines}) catch break;
            w += s.len;
            n_lines += 1;
        }
        _ = pfs.write(fd, buf[0..w]);
    }
    _ = pfs.close(fd);
    defer pfs.unlinkPath(path.ptr) catch {};

    // 读中间:offset=200000, limit=3 → 应返回 L199999/L200000/L200001(1-based offset=200000 = 第 200000 行)。
    const r = try execute(&ctx, try std.fmt.bufPrint(&args_buf, "{{\"file_path\":\"{s}\",\"offset\":200000,\"limit\":3}}", .{path}));
    defer a.free(r);
    // 第 200000 行内容是 "L199999"(0-based 编号,1-based 行号差 1)。
    try std.testing.expect(std.mem.indexOf(u8, r, "L199999") != null);
    try std.testing.expect(std.mem.indexOf(u8, r, "L200001") != null);
    // 不应含开头/结尾行(证明只读了中间区间,没整读)。
    try std.testing.expect(std.mem.indexOf(u8, r, "L0\n") == null);
    try std.testing.expect(std.mem.indexOf(u8, r, "L399999") == null);
}

test "Read 流式:≥10MB 大范围触发 100KB 封顶 → 裁到完整行 + 精确续读 offset" {
    const a = std.testing.allocator;
    const ctx = testCtx();
    var path_buf: [512]u8 = undefined;
    const path = tt.path(&path_buf, "read-stream-cap.txt");
    var args_buf: [1024]u8 = undefined;
    const fd = pfs.open(path.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, @as(std.c.mode_t, 0o644));
    try std.testing.expect(fd >= 0);
    // ~11MB(>10MB 流式);读大范围 → 累积到 100KB 封顶。行 "R<6位>....\n" = 40 字节。
    var buf: [64 * 1024]u8 = undefined;
    var n: usize = 0;
    while (n < 300_000) {
        var w: usize = 0;
        while (w + 40 <= buf.len and n < 300_000) {
            var lb: [40]u8 = undefined;
            _ = std.fmt.bufPrint(&lb, "R{d:0>6}", .{n}) catch unreachable;
            @memset(lb[7..39], '.');
            lb[39] = '\n';
            @memcpy(buf[w .. w + 40], &lb);
            w += 40;
            n += 1;
        }
        _ = pfs.write(fd, buf[0..w]);
    }
    _ = pfs.close(fd);
    defer pfs.unlinkPath(path.ptr) catch {};

    // offset=1 大 limit → 流式从头累积到 100KB(2560 行)封顶。
    const r = try execute(&ctx, try std.fmt.bufPrint(&args_buf, "{{\"file_path\":\"{s}\",\"offset\":1,\"limit\":9999999}}", .{path}));
    defer a.free(r);
    try std.testing.expect(std.mem.indexOf(u8, r, "output truncated") != null);
    try std.testing.expect(std.mem.indexOf(u8, r, "offset=2561") != null); // 裁到完整行 → 续读精确
    try std.testing.expect(std.mem.indexOf(u8, r, "R000010") != null); // 早行在
    try std.testing.expect(std.mem.indexOf(u8, r, "R003000") == null); // 封顶后不在
    // 裁到完整行 → 末尾不是半行(不含伪装成完整行的半行)。
    try std.testing.expect(std.mem.indexOf(u8, r, "line truncated") == null);
}

test "Read 流式:offset 超文件行数 → 空" {
    const a = std.testing.allocator;
    var rs = read_state.ReadState.init(a);
    defer rs.deinit();
    const ctx = ToolContext{ .allocator = a, .read_state = &rs };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buf);
    const root = tt.normalizeSlashes(root_buf[0..root_len]);
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrintZ(&path_buf, "{s}/read-stream-eof.txt", .{root});
    const fd = pfs.open(path.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, @as(std.c.mode_t, 0o644));
    try std.testing.expect(fd >= 0);
    var buf: [64 * 1024]u8 = undefined;
    @memset(&buf, 'a');
    buf[buf.len - 1] = '\n';
    var w: usize = 0;
    while (w < 176) : (w += 1) _ = pfs.write(fd, &buf);
    _ = pfs.close(fd);

    const args = try std.fmt.allocPrint(a, "{{\"file_path\":\"{s}\",\"offset\":9999999,\"limit\":5}}", .{path});
    defer a.free(args);
    const r = try execute(&ctx, args);
    defer a.free(r);
    try std.testing.expectEqualStrings(
        "[offset 9999999 is out of range: file has 176 lines. Call Read with offset between 1 and 176.]",
        r,
    );
    try std.testing.expect(rs.get(path) == null);
}

/// hint 的门禁自 issue #17 起包含"那个 server 的二进制真的装了",所以断言必须**跟着机器变**:
/// 装了 zls → 该提;没装 → 不该提(CodeMap/FindSymbol 那时也用不了,提了是误导)。
/// 刻意不写成"没装就 SkipZigTest"——被 skip 掉的正是这个 bug 当初藏身的那一侧。
fn zlsInstalled() bool {
    var buf: [@import("platform").exe_lookup.max_exe_path_bytes]u8 = undefined;
    return @import("metacodes-lsp").servers.resolveBinary("zls", &buf) == .launchable;
}

test "Read 弱提示:LSP 在位 + >150行 + zls 真装了 → CodeMap reminder;小文件/非源码/无 LSP/没装 server 不追加" {
    const a = std.testing.allocator;
    // Y2 砍 tree-sitter 后:hint 由 hasSymbolsFor gate(ctx.lsp 开 + 该扩展名有注册 server +
    // 该 server 二进制可解析)。
    const Service = @import("metacodes-lsp").service.Service;
    var svc = Service.create(a, "/tmp", null) catch return;
    defer svc.shutdown();
    var ctx = testCtx();
    ctx.lsp = svc;

    // 大源码文件(200 行 .zig)→ 装了 zls 才带 reminder
    const want_hint = zlsInstalled();
    {
        var path_buf: [512]u8 = undefined;
        const path = tt.path(&path_buf, "read-hint-big.zig");
        var args_buf: [1024]u8 = undefined;
        const fd = pfs.open(path.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, @as(std.c.mode_t, 0o644));
        try std.testing.expect(fd >= 0);
        var i: usize = 0;
        while (i < 200) : (i += 1) {
            const line = "const x = 1;\n";
            _ = pfs.write(fd, line);
        }
        _ = pfs.close(fd);
        defer pfs.unlinkPath(path.ptr) catch {};

        const r = try execute(&ctx, try std.fmt.bufPrint(&args_buf, "{{\"path\":\"{s}\"}}", .{path}));
        defer a.free(r);
        try std.testing.expectEqual(want_hint, std.mem.indexOf(u8, r, "<system-reminder>") != null);
        try std.testing.expectEqual(want_hint, std.mem.indexOf(u8, r, "outline=true") != null);
    }
    // 小源码文件(10 行)→ 不带 reminder
    {
        var path_buf: [512]u8 = undefined;
        const path = tt.path(&path_buf, "read-hint-small.zig");
        var args_buf: [1024]u8 = undefined;
        const fd = pfs.open(path.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, @as(std.c.mode_t, 0o644));
        try std.testing.expect(fd >= 0);
        const text = "const a = 1;\nconst b = 2;\n";
        _ = pfs.write(fd, text);
        _ = pfs.close(fd);
        defer pfs.unlinkPath(path.ptr) catch {};

        const r = try execute(&ctx, try std.fmt.bufPrint(&args_buf, "{{\"path\":\"{s}\"}}", .{path}));
        defer a.free(r);
        try std.testing.expect(std.mem.indexOf(u8, r, "<system-reminder>") == null);
    }
    // 大的非源码文件(.txt 200 行,无 server)→ 不带 reminder
    {
        var path_buf: [512]u8 = undefined;
        const path = tt.path(&path_buf, "read-hint-big.txt");
        var args_buf: [1024]u8 = undefined;
        const fd = pfs.open(path.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, @as(std.c.mode_t, 0o644));
        try std.testing.expect(fd >= 0);
        var i: usize = 0;
        while (i < 200) : (i += 1) {
            const line = "plain text line\n";
            _ = pfs.write(fd, line);
        }
        _ = pfs.close(fd);
        defer pfs.unlinkPath(path.ptr) catch {};

        const r = try execute(&ctx, try std.fmt.bufPrint(&args_buf, "{{\"path\":\"{s}\"}}", .{path}));
        defer a.free(r);
        try std.testing.expect(std.mem.indexOf(u8, r, "<system-reminder>") == null);
    }
    // **无 LSP 服务**(ctx.lsp==null,如 --no-lsp 或 subagent):即便大源码文件也不 hint。
    {
        const noctx = testCtx();
        var path_buf: [512]u8 = undefined;
        const path = tt.path(&path_buf, "read-hint-nolsp.zig");
        var args_buf: [1024]u8 = undefined;
        const fd = pfs.open(path.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, @as(std.c.mode_t, 0o644));
        try std.testing.expect(fd >= 0);
        var i: usize = 0;
        while (i < 200) : (i += 1) {
            const line = "const x = 1;\n";
            _ = pfs.write(fd, line);
        }
        _ = pfs.close(fd);
        defer pfs.unlinkPath(path.ptr) catch {};

        const r = try execute(&noctx, try std.fmt.bufPrint(&args_buf, "{{\"path\":\"{s}\"}}", .{path}));
        defer a.free(r);
        try std.testing.expect(std.mem.indexOf(u8, r, "<system-reminder>") == null);
    }
}

test "Read 弱提示:同 session 同文件只提一次(dedup);没装 server 则一次都不提" {
    // Y2 砍 tree-sitter 后 hint 不再廉价验"真有符号"(为 hint 起 LSP server 太浪费),简化为
    // hasSymbolsFor(有 server 且装了)+ >150 行——纯注释源码也会提(轻微 over-hint,登记的取舍)。
    const a = std.testing.allocator;
    const Service = @import("metacodes-lsp").service.Service;
    var svc = Service.create(a, "/tmp", null) catch return;
    defer svc.shutdown();

    // 带真 ReadState 的 ctx:同一文件读两次,只有第一次带 reminder(session 去重)
    {
        var rs = read_state.ReadState.init(a);
        defer rs.deinit();
        var ctx = testCtx();
        ctx.read_state = &rs;
        ctx.lsp = svc;

        var path_buf: [512]u8 = undefined;
        const path = tt.path(&path_buf, "read-hint-dedup.zig");
        var args_buf: [1024]u8 = undefined;
        const fd = pfs.open(path.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, @as(std.c.mode_t, 0o644));
        try std.testing.expect(fd >= 0);
        var i: usize = 0;
        while (i < 200) : (i += 1) {
            const line = "pub fn f() void {}\n";
            _ = pfs.write(fd, line);
        }
        _ = pfs.close(fd);
        defer pfs.unlinkPath(path.ptr) catch {};

        const r1 = try execute(&ctx, try std.fmt.bufPrint(&args_buf, "{{\"path\":\"{s}\"}}", .{path}));
        defer a.free(r1);
        // 装了 zls:第一次提。没装:两次都不提(能力缺失时提 CodeMap 是误导)。
        try std.testing.expectEqual(zlsInstalled(), std.mem.indexOf(u8, r1, "<system-reminder>") != null);

        const r2 = try execute(&ctx, try std.fmt.bufPrint(&args_buf, "{{\"path\":\"{s}\"}}", .{path}));
        defer a.free(r2);
        try std.testing.expect(std.mem.indexOf(u8, r2, "<system-reminder>") == null); // 第二次一律不提
    }
}

test "ReadTool ~ 展开端到端(主 bug 回归)" {
    // 原始 bug:~/foo 不展开 → openat 找字面 ~ 目录 → FileNotFound。
    // 写 fixture 到 tmpdir,把 home_dir 注入为 tmpdir,Read `~/fixture` 应展开并读到内容。
    const a = std.testing.allocator;
    var pbuf: [256]u8 = undefined;
    const fpath = tt.path(&pbuf, "tilde-expand-read.txt");
    const fd = pfs.open(fpath.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, @as(std.c.mode_t, 0o644));
    try std.testing.expect(fd >= 0);
    const text = "tilde-needle-content";
    _ = pfs.write(fd, text);
    _ = pfs.close(fd);
    defer pfs.unlinkPath(fpath.ptr) catch {};

    // home_dir = per-pid 临时目录(可移植);故 ~/tilde-expand-read.txt 展开到 fixture。
    var hbuf: [512]u8 = undefined;
    const home = tt.dir(&hbuf);
    var ctx = ToolContext.simple(a);
    ctx.home_dir = home;

    const r = try execute(&ctx, "{\"file_path\":\"~/tilde-expand-read.txt\"}");
    defer a.free(r);
    try std.testing.expect(std.mem.indexOf(u8, r, "tilde-needle-content") != null);
}

test "ReadTool 含 .. 的合法文件名不被误杀" {
    // 旧 indexOf("..") 会误杀;新 containsTraversal 只匹配路径段 .. → 这个文件名应放行。
    const a = std.testing.allocator;
    var pbuf: [256]u8 = undefined;
    const fpath = tt.path(&pbuf, "my..legit..file.txt");
    const fd = pfs.open(fpath.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, @as(std.c.mode_t, 0o644));
    try std.testing.expect(fd >= 0);
    _ = pfs.write(fd, "ok");
    _ = pfs.close(fd);
    defer pfs.unlinkPath(fpath.ptr) catch {};

    var abuf: [320]u8 = undefined;
    const args = std.fmt.bufPrint(&abuf, "{{\"file_path\":\"{s}\"}}", .{fpath}) catch unreachable;
    const ctx = testCtx();
    const r = try execute(&ctx, args); // 不应 PathTraversal
    defer a.free(r);
    try std.testing.expect(std.mem.indexOf(u8, r, "ok") != null);
}

test "Read outline e2e: 真 zls documentSymbol → 大纲(需装 zls)" {
    const a = std.testing.allocator;
    const lsp_servers = @import("metacodes-lsp").servers;
    var zbuf: [@import("platform").exe_lookup.max_exe_path_bytes]u8 = undefined;
    if (lsp_servers.resolveBinary("zls", &zbuf) != .launchable) return error.SkipZigTest;

    var base_buf: [512]u8 = undefined;
    const base = a.dupe(u8, @import("metacodes-base").util.fs.testing.perPidDir(&base_buf, "cc-zig-lsp-read")) catch return;
    defer a.free(base);
    e2eMkdir(base);
    const gitdir = std.fmt.allocPrint(a, "{s}/.git", .{base}) catch return;
    defer a.free(gitdir);
    e2eMkdir(gitdir);
    const file = std.fmt.allocPrint(a, "{s}/mod.zig", .{base}) catch return;
    defer a.free(file);
    e2eWrite(file,
        \\pub const Widget = struct {
        \\    id: u32,
        \\};
        \\
        \\pub fn build() Widget {
        \\    return .{ .id = 0 };
        \\}
        \\
    );

    const Service = @import("metacodes-lsp").service.Service;
    var svc = Service.create(a, base, null) catch return;
    defer svc.shutdown();

    var ctx = ToolContext.simple(a);
    ctx.lsp = svc;
    ctx.cwd_abs = base;

    var abuf: [512]u8 = undefined;
    const args = std.fmt.bufPrint(&abuf, "{{\"file_path\":\"{s}\",\"outline\":true}}", .{file}) catch unreachable;
    const r = try execute(&ctx, args);
    defer a.free(r);

    // 大纲应含 zls 报出的 Widget 与 build 符号(证 read→provider→LSP→真 zls 全链)。
    try std.testing.expect(std.mem.indexOf(u8, r, "Widget") != null);
    try std.testing.expect(std.mem.indexOf(u8, r, "build") != null);
}

fn e2eMkdir(path: []const u8) void {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const z = std.fmt.bufPrintZ(&buf, "{s}", .{path}) catch return;
    _ = pfs.mkdir(z.ptr, 0o755);
}
fn e2eWrite(path: []const u8, content: []const u8) void {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const z = std.fmt.bufPrintZ(&buf, "{s}", .{path}) catch return;
    const fd = pfs.open(z.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, @as(std.c.mode_t, 0o644));
    if (fd < 0) return;
    defer _ = pfs.close(fd);
    _ = pfs.write(fd, content);
}

fn writeNumberedLines(dir: std.Io.Dir, sub_path: []const u8, count: usize) !void {
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(std.testing.allocator);
    for (1..count + 1) |i| try body.print(std.testing.allocator, "r{d}\n", .{i});
    try dir.writeFile(std.testing.io, .{ .sub_path = sub_path, .data = body.items });
}

fn tmpFilePath(a: std.mem.Allocator, dir: std.Io.Dir, name: []const u8) ![]u8 {
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try dir.realPath(std.testing.io, &root_buf)];
    return std.fs.path.join(a, &.{ root, name });
}

fn readArgs(a: std.mem.Allocator, path: []const u8, offset: ?usize, limit: ?usize) ![]u8 {
    return std.json.Stringify.valueAlloc(a, .{ .file_path = path, .offset = offset, .limit = limit }, .{ .emit_null_optional_fields = false });
}

test "Read output without a range stops at 2000 lines and ends with the lines it showed, the total and the offset to read on" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeNumberedLines(tmp.dir, "long.txt", 3000);
    const path = try tmpFilePath(a, tmp.dir, "long.txt");
    defer a.free(path);
    const ctx = testCtx();

    const args = try readArgs(a, path, null, null);
    defer a.free(args);
    const shown = try execute(&ctx, args);
    defer a.free(shown);
    try std.testing.expect(std.mem.indexOf(u8, shown, "  2000\tr2000\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, shown, "r2001") == null);
    try std.testing.expect(std.mem.endsWith(u8, shown, "  2000\tr2000\n… [Showing lines 1-2000 of 3000. To read the rest, call Read with offset=2001.]"));

    const rest_args = try readArgs(a, path, 2001, null);
    defer a.free(rest_args);
    const rest = try execute(&ctx, rest_args);
    defer a.free(rest);
    try std.testing.expect(std.mem.startsWith(u8, rest, "  2001\tr2001\n"));
    try std.testing.expect(std.mem.endsWith(u8, rest, "  3000\tr3000\n"));
}

test "Read output of a file it shows to the end is unchanged" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeNumberedLines(tmp.dir, "exact.txt", 2000);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "short.txt", .data = "alpha\nbeta\ngamma" });
    const exact = try tmpFilePath(a, tmp.dir, "exact.txt");
    defer a.free(exact);
    const short = try tmpFilePath(a, tmp.dir, "short.txt");
    defer a.free(short);
    const ctx = testCtx();

    const exact_args = try readArgs(a, exact, null, null);
    defer a.free(exact_args);
    const whole = try execute(&ctx, exact_args);
    defer a.free(whole);
    try std.testing.expect(std.mem.endsWith(u8, whole, "  1999\tr1999\n  2000\tr2000\n"));

    const short_args = try readArgs(a, short, null, null);
    defer a.free(short_args);
    const small = try execute(&ctx, short_args);
    defer a.free(small);
    try std.testing.expectEqualStrings("     1\talpha\n     2\tbeta\n     3\tgamma", small);

    const range_args = try readArgs(a, exact, 10, 2);
    defer a.free(range_args);
    const range = try execute(&ctx, range_args);
    defer a.free(range);
    try std.testing.expectEqualStrings("    10\tr10\n    11\tr11\n", range);
}

test "Read refuses a link to a character device and an image-named link to one" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.symLink(std.testing.io, "/dev/null", "null.txt", .{});
    try tmp.dir.symLink(std.testing.io, "/dev/null", "null.png", .{});
    var rs = read_state.ReadState.init(a);
    defer rs.deinit();
    for ([_][]const u8{ "null.txt", "null.png" }) |name| {
        const path = try tmpFilePath(a, tmp.dir, name);
        defer a.free(path);
        var detail: ?[]const u8 = null;
        defer if (detail) |d| a.free(d);
        const ctx = ToolContext{ .allocator = a, .read_state = &rs, .error_detail = &detail };
        const args = try readArgs(a, path, null, null);
        defer a.free(args);
        try std.testing.expectError(error.NotRegularFile, execute(&ctx, args));
        try std.testing.expect(std.mem.indexOf(u8, detail.?, "character device") != null);
        try std.testing.expect(rs.get(path) == null);
    }
}

test "Read refuses a link to /dev/zero before reading a byte" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.symLink(std.testing.io, "/dev/zero", "zero", .{});
    const path = try tmpFilePath(a, tmp.dir, "zero");
    defer a.free(path);
    const ctx = testCtx();
    const args = try readArgs(a, path, null, null);
    defer a.free(args);
    try std.testing.expectError(error.NotRegularFile, execute(&ctx, args));
    const ranged = try readArgs(a, path, 1, 10);
    defer a.free(ranged);
    try std.testing.expectError(error.NotRegularFile, execute(&ctx, ranged));
}

test "Read of a FIFO with no writer returns an error at once" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmpFilePath(a, tmp.dir, "pipe");
    defer a.free(path);
    const path_z = try a.dupeZ(u8, path);
    defer a.free(path_z);
    try std.testing.expectEqual(@as(c_int, 0), pfs.makeFifo(path_z.ptr, 0o600));
    var detail: ?[]const u8 = null;
    defer if (detail) |d| a.free(d);
    const ctx = ToolContext{ .allocator = a, .error_detail = &detail };
    const args = try readArgs(a, path, null, null);
    defer a.free(args);
    try std.testing.expectError(error.NotRegularFile, execute(&ctx, args));
    try std.testing.expect(std.mem.indexOf(u8, detail.?, "FIFO") != null);
}

test "Read limit zero returns InvalidLimit without recording read state" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "a.txt", .data = "one\ntwo\n" });
    const path = try tmpFilePath(a, tmp.dir, "a.txt");
    defer a.free(path);
    var rs = read_state.ReadState.init(a);
    defer rs.deinit();
    var detail: ?[]const u8 = null;
    defer if (detail) |d| a.free(d);
    const ctx = ToolContext{ .allocator = a, .read_state = &rs, .error_detail = &detail };
    const args = try readArgs(a, path, 1, 0);
    defer a.free(args);
    try std.testing.expectError(error.InvalidLimit, execute(&ctx, args));
    try std.testing.expectEqualStrings(
        "limit must be 1 or more: pass a positive limit or leave it out.",
        detail.?,
    );
    try std.testing.expect(rs.get(path) == null);
}

test "Read empty file at offset 1 returns empty string and offset greater than 1 reports 0 lines" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "empty.txt", .data = "" });
    const path = try tmpFilePath(a, tmp.dir, "empty.txt");
    defer a.free(path);
    var rs = read_state.ReadState.init(a);
    defer rs.deinit();
    const ctx = ToolContext{ .allocator = a, .read_state = &rs };
    const args_one = try readArgs(a, path, null, null);
    defer a.free(args_one);
    const r_one = try execute(&ctx, args_one);
    defer a.free(r_one);
    try std.testing.expectEqualStrings("", r_one);
    const entry_before = rs.get(path) orelse return error.TestExpectedEqual;
    try std.testing.expect(entry_before.seen == .whole);
    const args_past = try readArgs(a, path, 5, null);
    defer a.free(args_past);
    const r_past = try execute(&ctx, args_past);
    defer a.free(r_past);
    try std.testing.expectEqualStrings(
        "[offset 5 is out of range: file has 0 lines (empty file). Call Read with offset=1.]",
        r_past,
    );
    const entry_after = rs.get(path) orelse return error.TestExpectedEqual;
    try std.testing.expect(entry_after.seen == .whole);
}

test "Read empty file at offset 1 allows subsequent Write across plain and outline fallback paths" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "empty.txt", .data = "" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "empty.zig", .data = "" });
    const plain_path = try tmpFilePath(a, tmp.dir, "empty.txt");
    defer a.free(plain_path);
    const source_path = try tmpFilePath(a, tmp.dir, "empty.zig");
    defer a.free(source_path);

    var rs = read_state.ReadState.init(a);
    defer rs.deinit();
    const ctx = ToolContext{ .allocator = a, .read_state = &rs };

    const plain_read_args = try readArgs(a, plain_path, null, null);
    defer a.free(plain_read_args);
    const plain_out = try execute(&ctx, plain_read_args);
    defer a.free(plain_out);
    try std.testing.expectEqualStrings("", plain_out);
    const plain_entry = rs.get(plain_path) orelse return error.TestExpectedEqual;
    try std.testing.expect(plain_entry.seen == .whole);
    const plain_write_args = try std.json.Stringify.valueAlloc(a, .{ .file_path = plain_path, .content = "filled\n" }, .{});
    defer a.free(plain_write_args);
    a.free(try @import("write.zig").execute(&ctx, plain_write_args));

    const outline_read_args = try std.json.Stringify.valueAlloc(a, .{ .file_path = source_path, .outline = true }, .{});
    defer a.free(outline_read_args);
    const outline_out = try execute(&ctx, outline_read_args);
    defer a.free(outline_out);
    try std.testing.expect(std.mem.indexOf(u8, outline_out, "Outline was requested but is unavailable") != null);
    const outline_entry = rs.get(source_path) orelse return error.TestExpectedEqual;
    try std.testing.expect(outline_entry.seen == .whole);
    const outline_write_args = try std.json.Stringify.valueAlloc(a, .{ .file_path = source_path, .content = "pub fn main() void {}\n" }, .{});
    defer a.free(outline_write_args);
    a.free(try @import("write.zig").execute(&ctx, outline_write_args));

    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "empty_stale.txt", .data = "" });
    if (@import("builtin").os.tag != .windows) {
        const f = try tmp.dir.openFile(std.testing.io, "empty_stale.txt", .{ .mode = .read_write });
        defer f.close(std.testing.io);
        const ts: std.c.timespec = .{ .sec = 1_700_000_000, .nsec = 0 };
        try std.testing.expectEqual(@as(c_int, 0), std.c.futimens(f.handle, &.{ ts, ts }));
    }
    const stale_path = try tmpFilePath(a, tmp.dir, "empty_stale.txt");
    defer a.free(stale_path);
    const stale_read_args = try readArgs(a, stale_path, null, null);
    defer a.free(stale_read_args);
    a.free(try execute(&ctx, stale_read_args));
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "empty_stale.txt", .data = "external\n" });
    if (@import("builtin").os.tag != .windows) {
        const stale_write_args = try std.json.Stringify.valueAlloc(a, .{ .file_path = stale_path, .content = "overwrite\n" }, .{});
        defer a.free(stale_write_args);
        if (@import("write.zig").execute(&ctx, stale_write_args)) |res| {
            a.free(res);
            return error.TestExpectedError;
        } else |err| {
            try std.testing.expectEqual(error.StaleFile, err);
        }
    }
}

test "Write to unread or out-of-range-read empty file is rejected with NotRead" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "unread_empty.txt", .data = "" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "past_empty.txt", .data = "" });
    const unread_path = try tmpFilePath(a, tmp.dir, "unread_empty.txt");
    defer a.free(unread_path);
    const past_path = try tmpFilePath(a, tmp.dir, "past_empty.txt");
    defer a.free(past_path);

    var rs = read_state.ReadState.init(a);
    defer rs.deinit();
    const ctx = ToolContext{ .allocator = a, .read_state = &rs };

    const unread_write = try std.json.Stringify.valueAlloc(a, .{ .file_path = unread_path, .content = "nope\n" }, .{});
    defer a.free(unread_write);
    try std.testing.expectError(error.NotRead, @import("write.zig").execute(&ctx, unread_write));

    const past_read = try readArgs(a, past_path, 5, null);
    defer a.free(past_read);
    const past_out = try execute(&ctx, past_read);
    defer a.free(past_out);
    try std.testing.expectEqualStrings(
        "[offset 5 is out of range: file has 0 lines (empty file). Call Read with offset=1.]",
        past_out,
    );
    try std.testing.expect(rs.get(past_path) == null);
    const past_write = try std.json.Stringify.valueAlloc(a, .{ .file_path = past_path, .content = "nope\n" }, .{});
    defer a.free(past_write);
    try std.testing.expectError(error.NotRead, @import("write.zig").execute(&ctx, past_write));
}

test "Read of a directory reports directory error" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "subdir");
    const path = try tmpFilePath(a, tmp.dir, "subdir");
    defer a.free(path);
    var detail: ?[]const u8 = null;
    defer if (detail) |d| a.free(d);
    const ctx = ToolContext{ .allocator = a, .error_detail = &detail };
    const args = try readArgs(a, path, null, null);
    defer a.free(args);
    try std.testing.expectError(error.IsADirectory, execute(&ctx, args));
    const expected = try std.fmt.allocPrint(a, "'{s}' is a directory, not a file: list it, then Read a file in it.", .{path});
    defer a.free(expected);
    try std.testing.expectEqualStrings(expected, detail.?);
}

test "Read reports NameTooLong for an overlong filename component" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];
    const long_name = "a" ** 300;
    const path = try std.fs.path.join(a, &.{ root, long_name });
    defer a.free(path);
    var detail: ?[]const u8 = null;
    defer if (detail) |d| a.free(d);
    const ctx = ToolContext{ .allocator = a, .error_detail = &detail };
    const args = try readArgs(a, path, null, null);
    defer a.free(args);
    try std.testing.expectError(error.NameTooLong, execute(&ctx, args));
    try std.testing.expect(std.mem.indexOf(u8, detail.?, "ENAMETOOLONG") != null);
}

test "Read large .ipynb elides inline image/png base64 output, records full ReadState, and allows NotebookEdit" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const raw_len = 210 * 1024;
    const raw_img = try a.alloc(u8, raw_len);
    defer a.free(raw_img);
    @memset(raw_img, 'X');
    const enc = std.base64.standard.Encoder;
    const b64 = try a.alloc(u8, enc.calcSize(raw_img.len));
    defer a.free(b64);
    _ = enc.encode(b64, raw_img);

    const nb = try std.fmt.allocPrint(
        a,
        "{{\n" ++
            "  \"cells\": [\n" ++
            "    {{\n" ++
            "      \"cell_type\": \"markdown\",\n" ++
            "      \"id\": \"m1\",\n" ++
            "      \"metadata\": {{\"tags\": [\"intro\"]}},\n" ++
            "      \"source\": [\"# Report\\n\"]\n" ++
            "    }},\n" ++
            "    {{\n" ++
            "      \"cell_type\": \"code\",\n" ++
            "      \"id\": \"c1\",\n" ++
            "      \"execution_count\": 1,\n" ++
            "      \"metadata\": {{\"scrolled\": false}},\n" ++
            "      \"outputs\": [\n" ++
            "        {{\n" ++
            "          \"output_type\": \"display_data\",\n" ++
            "          \"metadata\": {{}},\n" ++
            "          \"data\": {{\n" ++
            "            \"image/png\": \"{s}\",\n" ++
            "            \"text/plain\": [\"<Figure size 640x480>\"]\n" ++
            "          }}\n" ++
            "        }}\n" ++
            "      ],\n" ++
            "      \"source\": [\"x = 1\\n\"]\n" ++
            "    }}\n" ++
            "  ],\n" ++
            "  \"metadata\": {{\"kernelspec\": {{\"name\": \"python3\"}}}},\n" ++
            "  \"nbformat\": 4,\n" ++
            "  \"nbformat_minor\": 5\n" ++
            "}}\n",
        .{b64},
    );
    defer a.free(nb);
    try std.testing.expect(nb.len > MAX_FILE_BYTES);

    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "plot.ipynb", .data = nb });
    const path = try tmpFilePath(a, tmp.dir, "plot.ipynb");
    defer a.free(path);

    var rs = read_state.ReadState.init(a);
    defer rs.deinit();
    const ctx = ToolContext{ .allocator = a, .read_state = &rs };

    const args = try readArgs(a, path, null, null);
    defer a.free(args);
    const out = try execute(&ctx, args);
    defer a.free(out);

    try std.testing.expect(out.len < MAX_READ_OUTPUT_BYTES);
    try std.testing.expect(std.mem.indexOf(u8, out, "image/png") != null);
    const expected_bytes = try std.fmt.allocPrint(a, "{d} bytes decoded", .{raw_len});
    defer a.free(expected_bytes);
    try std.testing.expect(std.mem.indexOf(u8, out, expected_bytes) != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "\"id\": \"m1\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "\"id\": \"c1\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "\"# Report\\n\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "\"x = 1\\n\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "<Figure size 640x480>") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "\"scrolled\": false") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "1 inline image payload(s) were omitted") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, b64[0..128]) == null);

    const entry = rs.get(path) orelse return error.TestExpectedEqual;
    try std.testing.expect(entry.seen == .whole);
    try std.testing.expectEqual(@as(u64, nb.len), entry.byte_size);
    try std.testing.expectEqual(std.hash.Wyhash.hash(0, nb), entry.content_hash);

    const nb_edit_args = try std.json.Stringify.valueAlloc(a, .{
        .notebook_path = path,
        .cell_id = "c1",
        .new_source = "x = 2\n",
    }, .{});
    defer a.free(nb_edit_args);
    const edit_out = try @import("notebook_edit.zig").execute(&ctx, nb_edit_args);
    defer a.free(edit_out);

    const after = try tmp.dir.readFileAlloc(std.testing.io, "plot.ipynb", a, .limited(2 * 1024 * 1024));
    defer a.free(after);
    try std.testing.expect(std.mem.indexOf(u8, after, "x = 2\\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, after, b64) != null);
}

test "Read large .ipynb elides string-array image/png, wrapped escapes, attachments, and data URLs" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const chunk = "QUFB" ** 32;
    const chunks = try a.alloc(u8, (chunk.len + 2) * 1000);
    defer a.free(chunks);
    var w: std.Io.Writer = .fixed(chunks);
    for (0..1000) |_| {
        try w.writeAll(chunk);
        try w.writeAll("\\n");
    }
    const wrapped_b64 = w.buffered();
    const arr_b64 = "QUFB" ** 700;

    const nb = try std.fmt.allocPrint(
        a,
        "{{\n" ++
            "  \"cells\": [\n" ++
            "    {{\n" ++
            "      \"cell_type\": \"code\",\n" ++
            "      \"id\": \"c1\",\n" ++
            "      \"metadata\": {{}},\n" ++
            "      \"source\": [\"plot()\"],\n" ++
            "      \"outputs\": [\n" ++
            "        {{\"output_type\": \"display_data\", \"metadata\": {{}}, \"data\": {{\"image/png\": [\"{s}\", \"{s}\"]}}}},\n" ++
            "        {{\"output_type\": \"display_data\", \"metadata\": {{}}, \"data\": {{\"text/html\": [\"<img src=\\\"data:image/jpeg;base64,{s}\\\" alt=\\\"ok\\\"/>\"]}}}}\n" ++
            "      ]\n" ++
            "    }},\n" ++
            "    {{\n" ++
            "      \"cell_type\": \"markdown\",\n" ++
            "      \"id\": \"m1\",\n" ++
            "      \"metadata\": {{}},\n" ++
            "      \"source\": [\"![fig](attachment:a.png)\"],\n" ++
            "      \"attachments\": {{\"a.png\": {{\"image/webp\": \"{s}\"}}}}\n" ++
            "    }}\n" ++
            "  ],\n" ++
            "  \"metadata\": {{}},\n" ++
            "  \"nbformat\": 4,\n" ++
            "  \"nbformat_minor\": 5\n" ++
            "}}\n",
        .{ arr_b64, arr_b64, arr_b64, wrapped_b64 },
    );
    defer a.free(nb);
    try std.testing.expect(nb.len < MAX_FILE_BYTES);

    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "multi.ipynb", .data = nb });
    const path = try tmpFilePath(a, tmp.dir, "multi.ipynb");
    defer a.free(path);

    const ctx = testCtx();
    const args = try readArgs(a, path, null, null);
    defer a.free(args);
    const out = try execute(&ctx, args);
    defer a.free(out);

    try std.testing.expect(std.mem.indexOf(u8, out, "[omitted image/png:") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "data:image/jpeg;base64,[omitted:") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "alt=\\\"ok\\\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "[omitted image/webp:") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "3 inline image payload(s) were omitted") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, arr_b64[0..64]) == null);
    try std.testing.expect(std.mem.indexOf(u8, out, "line truncated") == null);
}

test "Read large .ipynb without images stays rejected and small .ipynb without images stays verbatim" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const big_src = "a" ** (MAX_FILE_BYTES + 1024);
    const big_nb = try std.fmt.allocPrint(
        a,
        "{{\"cells\":[{{\"cell_type\":\"code\",\"id\":\"c1\",\"metadata\":{{}},\"outputs\":[],\"source\":[\"{s}\"]}}],\"metadata\":{{}},\"nbformat\":4,\"nbformat_minor\":5}}\n",
        .{big_src},
    );
    defer a.free(big_nb);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "big-noimg.ipynb", .data = big_nb });
    const big_path = try tmpFilePath(a, tmp.dir, "big-noimg.ipynb");
    defer a.free(big_path);

    const ctx = testCtx();
    const big_args = try readArgs(a, big_path, null, null);
    defer a.free(big_args);
    const big_out = try execute(&ctx, big_args);
    defer a.free(big_out);
    try std.testing.expect(std.mem.indexOf(u8, big_out, "\"error\":\"file too large") != null);

    const small_nb = "{\"cells\":[{\"cell_type\":\"code\",\"id\":\"c1\",\"metadata\":{},\"outputs\":[],\"source\":[\"x=1\"]}],\"metadata\":{},\"nbformat\":4,\"nbformat_minor\":5}\n";
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "small.ipynb", .data = small_nb });
    const small_path = try tmpFilePath(a, tmp.dir, "small.ipynb");
    defer a.free(small_path);
    const small_args = try readArgs(a, small_path, null, null);
    defer a.free(small_args);
    const small_out = try execute(&ctx, small_args);
    defer a.free(small_out);
    try std.testing.expect(std.mem.indexOf(u8, small_out, "inline image payload") == null);
    try std.testing.expect(std.mem.indexOf(u8, small_out, small_nb[0 .. small_nb.len - 1]) != null);
}

test "Read large .ipynb still paginates at MAX_READ_OUTPUT_BYTES after image elision" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const b64 = "QUFB" ** 70000;
    var buf: std.Io.Writer.Allocating = .init(a);
    defer buf.deinit();
    try buf.writer.writeAll("{\n  \"cells\": [\n    {\"cell_type\": \"code\", \"id\": \"c0\", \"metadata\": {}, \"source\": [");
    for (0..2600) |idx| {
        if (idx > 0) try buf.writer.writeAll(",\n      ");
        try buf.writer.print("\"line_{d:0>4}_padding_text_to_grow_notebook_past_max_read_output_bytes_123456\\n\"", .{idx});
    }
    try buf.writer.print("], \"outputs\": [{{\"output_type\": \"display_data\", \"metadata\": {{}}, \"data\": {{\"image/png\": \"{s}\"}}}}]}}\n  ],\n  \"metadata\": {{}},\n  \"nbformat\": 4,\n  \"nbformat_minor\": 5\n}}\n", .{b64});
    const nb = try buf.toOwnedSlice();
    defer a.free(nb);
    try std.testing.expect(nb.len > MAX_FILE_BYTES);

    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "paged.ipynb", .data = nb });
    const path = try tmpFilePath(a, tmp.dir, "paged.ipynb");
    defer a.free(path);

    const ctx = testCtx();
    const args = try readArgs(a, path, null, null);
    defer a.free(args);
    const out = try execute(&ctx, args);
    defer a.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "output truncated") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "1 inline image payload(s) were omitted") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, b64[0..64]) == null);

    const marker = "offset=";
    const pos = std.mem.indexOf(u8, out, marker) orelse return error.TestExpectedEqual;
    const num_start = pos + marker.len;
    var num_end = num_start;
    while (num_end < out.len and std.ascii.isDigit(out[num_end])) : (num_end += 1) {}
    const next_offset = try std.fmt.parseInt(usize, out[num_start..num_end], 10);
    try std.testing.expect(next_offset > 1);
    const page2_args = try readArgs(a, path, next_offset, 20);
    defer a.free(page2_args);
    const page2_out = try execute(&ctx, page2_args);
    defer a.free(page2_out);
    const expected_line = try std.fmt.allocPrint(a, "line_{d:0>4}_padding_text", .{next_offset - 3});
    defer a.free(expected_line);
    try std.testing.expect(std.mem.indexOf(u8, page2_out, expected_line) != null);
    try std.testing.expect(std.mem.indexOf(u8, page2_out, b64[0..64]) == null);
}

test "Read malformed and deeply nested large .ipynb falls back to file-too-large guard" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const bad = "{" ++ ("x" ** (MAX_FILE_BYTES + 10));
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "bad.ipynb", .data = bad });
    const bad_path = try tmpFilePath(a, tmp.dir, "bad.ipynb");
    defer a.free(bad_path);

    const deep = try json_depth.nested(a, "{\"cells\":[", 200, "]}" ++ (" " ** (MAX_FILE_BYTES + 10)));
    defer a.free(deep);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "deep.ipynb", .data = deep });
    const deep_path = try tmpFilePath(a, tmp.dir, "deep.ipynb");
    defer a.free(deep_path);

    const ctx = testCtx();
    const bad_args = try readArgs(a, bad_path, null, null);
    defer a.free(bad_args);
    const bad_out = try execute(&ctx, bad_args);
    defer a.free(bad_out);
    try std.testing.expect(std.mem.indexOf(u8, bad_out, "\"error\":\"file too large") != null);

    const deep_args = try readArgs(a, deep_path, null, null);
    defer a.free(deep_args);
    const deep_out = try execute(&ctx, deep_args);
    defer a.free(deep_out);
    try std.testing.expect(std.mem.indexOf(u8, deep_out, "\"error\":\"file too large") != null);
}

test "Read large .ipynb multiline image array preserves raw line numbers for offset, ReadState, and NotebookEdit" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const chunk = "QUFB" ** 32;
    const arr_lines: usize = 2200;
    var buf: std.Io.Writer.Allocating = .init(a);
    defer buf.deinit();
    try buf.writer.writeAll(
        "{\n" ++
            "  \"cells\": [\n" ++
            "    {\n" ++
            "      \"cell_type\": \"code\",\n" ++
            "      \"id\": \"c1\",\n" ++
            "      \"metadata\": {},\n" ++
            "      \"source\": [\"plot()\\n\"],\n" ++
            "      \"outputs\": [\n" ++
            "        {\n" ++
            "          \"output_type\": \"display_data\",\n" ++
            "          \"metadata\": {},\n" ++
            "          \"data\": {\n" ++
            "            \"image/png\": [\n",
    );
    for (0..arr_lines) |idx| {
        try buf.writer.print("              \"{s}\"{s}\n", .{ chunk, if (idx + 1 < arr_lines) "," else "" });
    }
    try buf.writer.writeAll(
        "            ],\n" ++
            "            \"text/plain\": [\"AFTER_IMAGE_LINE\"]\n" ++
            "          }\n" ++
            "        }\n" ++
            "      ]\n" ++
            "    }\n" ++
            "  ],\n" ++
            "  \"metadata\": {},\n" ++
            "  \"nbformat\": 4,\n" ++
            "  \"nbformat_minor\": 5\n" ++
            "}\n",
    );
    const nb = try buf.toOwnedSlice();
    defer a.free(nb);
    try std.testing.expect(nb.len > MAX_FILE_BYTES);

    const raw_total = wholeLines(nb, true);
    const arr_first: usize = 13;
    const arr_last: usize = arr_first + arr_lines + 1;
    const after_line: usize = arr_last + 1;

    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "multiline.ipynb", .data = nb });
    const path = try tmpFilePath(a, tmp.dir, "multiline.ipynb");
    defer a.free(path);

    var rs = read_state.ReadState.init(a);
    defer rs.deinit();
    const ctx = ToolContext{ .allocator = a, .read_state = &rs };

    const after_args = try readArgs(a, path, after_line, 2);
    defer a.free(after_args);
    const after_out = try execute(&ctx, after_args);
    defer a.free(after_out);
    const expected_after = try std.fmt.allocPrint(a, "{d: >6}\t            \"text/plain\": [\"AFTER_IMAGE_LINE\"]\n{d: >6}\t          }}", .{ after_line, after_line + 1 });
    defer a.free(expected_after);
    try std.testing.expect(std.mem.indexOf(u8, after_out, expected_after) != null);
    try std.testing.expect(std.mem.indexOf(u8, after_out, "[omitted image/png:") == null);
    const partial_entry = rs.get(path) orelse return error.TestExpectedEqual;
    switch (partial_entry.seen) {
        .lines => |set| {
            try std.testing.expectEqual(@as(?u64, raw_total), set.total);
            try std.testing.expectEqual(@as(usize, 1), set.items().len);
            try std.testing.expectEqual(@as(u64, after_line), set.items()[0].first);
            try std.testing.expectEqual(@as(u64, after_line + 2), set.items()[0].end);
        },
        .whole => return error.TestUnexpectedResult,
    }

    const inside_args = try readArgs(a, path, arr_first + 100, 1);
    defer a.free(inside_args);
    const inside_out = try execute(&ctx, inside_args);
    defer a.free(inside_out);
    const expected_range = try std.fmt.allocPrint(a, "lines {d}-{d}", .{ arr_first, arr_last });
    defer a.free(expected_range);
    const expected_arr_prefix = try std.fmt.allocPrint(a, "{d: >6}\t            \"image/png\": \"[omitted image/png:", .{arr_first});
    defer a.free(expected_arr_prefix);
    try std.testing.expect(std.mem.indexOf(u8, inside_out, expected_arr_prefix) != null);
    try std.testing.expect(std.mem.indexOf(u8, inside_out, expected_range) != null);
    try std.testing.expect(std.mem.indexOf(u8, inside_out, "AFTER_IMAGE_LINE") == null);

    const oob_args = try readArgs(a, path, raw_total + 1, 1);
    defer a.free(oob_args);
    const oob_out = try execute(&ctx, oob_args);
    defer a.free(oob_out);
    const expected_oob = try std.fmt.allocPrint(a, "file has {d} lines", .{raw_total});
    defer a.free(expected_oob);
    try std.testing.expect(std.mem.indexOf(u8, oob_out, expected_oob) != null);

    const full_args = try readArgs(a, path, null, null);
    defer a.free(full_args);
    const full_out = try execute(&ctx, full_args);
    defer a.free(full_out);
    try std.testing.expect(std.mem.indexOf(u8, full_out, expected_range) != null);
    try std.testing.expect(std.mem.indexOf(u8, full_out, expected_after) != null);
    try std.testing.expect(std.mem.indexOf(u8, full_out, chunk) == null);
    const whole_entry = rs.get(path) orelse return error.TestExpectedEqual;
    try std.testing.expect(whole_entry.seen == .whole);
    try std.testing.expectEqual(@as(u64, nb.len), whole_entry.byte_size);
    try std.testing.expectEqual(std.hash.Wyhash.hash(0, nb), whole_entry.content_hash);

    const edit_args = try std.json.Stringify.valueAlloc(a, .{
        .notebook_path = path,
        .cell_id = "c1",
        .new_source = "plot(2)\n",
    }, .{});
    defer a.free(edit_args);
    a.free(try @import("notebook_edit.zig").execute(&ctx, edit_args));
    const after_disk = try tmp.dir.readFileAlloc(std.testing.io, "multiline.ipynb", a, .limited(2 * 1024 * 1024));
    defer a.free(after_disk);
    try std.testing.expect(std.mem.indexOf(u8, after_disk, "plot(2)\\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, after_disk, chunk) != null);
}

test "Read large .ipynb sanitize and render handle allocation failures without leaks or double-free" {
    const Case = struct {
        fn run(allocator: std.mem.Allocator) !void {
            const payload = "A" ** 1400;
            const nb =
                "{\n" ++
                "  \"cells\": [\n" ++
                "    {\n" ++
                "      \"cell_type\": \"code\",\n" ++
                "      \"id\": \"c1\",\n" ++
                "      \"metadata\": {},\n" ++
                "      \"source\": [\"x = 1\\n\"],\n" ++
                "      \"outputs\": [\n" ++
                "        {\n" ++
                "          \"output_type\": \"display_data\",\n" ++
                "          \"data\": {\n" ++
                "            \"image/png\": [\n" ++
                "              \"" ++ payload ++ "\",\n" ++
                "              \"" ++ payload ++ "\"\n" ++
                "            ]\n" ++
                "          }\n" ++
                "        }\n" ++
                "      ]\n" ++
                "    }\n" ++
                "  ],\n" ++
                "  \"metadata\": {},\n" ++
                "  \"nbformat\": 4,\n" ++
                "  \"nbformat_minor\": 5\n" ++
                "}\n";
            var san = (sanitizeNotebookJson(allocator, nb) catch |err| switch (err) {
                error.OutOfMemory, error.WriteFailed => return error.OutOfMemory,
            }) orelse return error.TestUnexpectedResult;
            defer san.deinit(allocator);
            const ctx = ToolContext{
                .allocator = allocator,
                .cwd_abs = "/",
                .home_dir = "/",
                .read_state = null,
            };
            const rendered = try renderSanitizedNotebook(allocator, &ctx, "/nb.ipynb", null, nb, san, 1, 5, true, null);
            defer allocator.free(rendered);
            const oob = try renderSanitizedNotebook(allocator, &ctx, "/nb.ipynb", null, nb, san, 9999, 1, true, null);
            defer allocator.free(oob);
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Case.run, .{});
}
