//! NotebookEdit:修改 Jupyter notebook(.ipynb)cell。
//!
//! Schema:
//!   notebook_path:  必填,绝对路径
//!   new_source:     必填,新 cell 源代码
//!   cell_id:        可选;replace/delete 时定位目标;insert 时:在它后面插
//!                   insert 无 cell_id → 插入到 notebook 开头
//!   cell_type:      可选,"code" / "markdown";insert 必填
//!   edit_mode:      可选,"replace"(默认) / "insert" / "delete"
//!
//! 行为(对齐 Claude Code):
//!   - replace:覆盖 target cell 的 source(cell_type 可改)
//!   - insert:在 target cell 之后插入新 cell;cell_id 缺失 → 插入到开头
//!   - delete:删除 target cell(cell_id 必填)
//!
//! 实现:用 std.json 反/序列化,操作 cells 数组,回写。
//! 不做 must-read-first(notebook 通常不大,Read 单独读 cells)。

const std = @import("std");
const json_depth = @import("metacodes-base").util.json_depth;
const tt = @import("metacodes-base").tools.test_tmp; // 测试 fixture 唯一路径(并发隔离)
const pfs = @import("platform").fs;
const filesystem = @import("../sandbox/filesystem.zig");
const common = @import("metacodes-guard").tools.common;
const path_mod = @import("metacodes-base").util.path;
const ToolContext = @import("context.zig").ToolContext;
const util_json = @import("metacodes-base").util.json;

const EditMode = enum { replace, insert, delete };

const UTF8_BOM = "\xEF\xBB\xBF";

const Span = struct {
    start: usize,
    end: usize,
};

const TextEdit = struct {
    start: usize,
    end: usize,
    replacement: []const u8,
};

const CellSpan = struct {
    start: usize,
    end: usize,
    close_brace: usize,
    is_object: bool = false,
    has_any_field: bool = false,
    last_field_end: usize = 0,
    has_id_field: bool = false,
    id: ?[]const u8 = null,
    cell_type: ?[]const u8 = null,
    cell_type_span: ?Span = null,
    source_span: ?Span = null,
};

const NotebookScan = struct {
    cells_lbracket: usize,
    cells_rbracket: usize,
    cells: std.ArrayList(CellSpan) = .empty,
    nbformat: ?i64 = null,
    nbformat_minor: ?i64 = null,
    metadata_span: ?Span = null,
};

const ArrayStyle = struct {
    eol: []const u8,
    cell_indent: []const u8,
    closing_indent: []const u8,
    prop_indent: []const u8,
    compact_cell: bool,
    colon_sep: []const u8,
};

fn setDetail(ctx: *const ToolContext, allocator: std.mem.Allocator, comptime fmt: []const u8, args: anytype) void {
    if (ctx.error_detail) |slot| {
        slot.* = std.fmt.allocPrint(allocator, fmt, args) catch null;
    }
}

fn isJsonWs(b: u8) bool {
    return b == ' ' or b == '\t' or b == '\r' or b == '\n';
}

fn skipWs(bytes: []const u8, start: usize) usize {
    var i = start;
    while (i < bytes.len and isJsonWs(bytes[i])) : (i += 1) {}
    return i;
}

fn scanStringEnd(bytes: []const u8, start: usize) error{InvalidJson}!usize {
    if (start >= bytes.len or bytes[start] != '"') return error.InvalidJson;
    var i = start + 1;
    while (i < bytes.len) : (i += 1) {
        const c = bytes[i];
        if (c == '\\') {
            i += 1;
            if (i >= bytes.len) return error.InvalidJson;
            switch (bytes[i]) {
                '"', '\\', '/', 'b', 'f', 'n', 'r', 't' => {},
                'u' => {
                    if (i + 4 >= bytes.len) return error.InvalidJson;
                    for (bytes[i + 1 .. i + 5]) |h| {
                        if (!std.ascii.isHex(h)) return error.InvalidJson;
                    }
                    i += 4;
                },
                else => return error.InvalidJson,
            }
            continue;
        }
        if (c == '"') return i + 1;
        if (c < 0x20) return error.InvalidJson;
    }
    return error.InvalidJson;
}

fn scanNumberEnd(bytes: []const u8, start: usize) error{InvalidJson}!usize {
    var i = start;
    if (i < bytes.len and bytes[i] == '-') i += 1;
    if (i >= bytes.len) return error.InvalidJson;
    if (bytes[i] == '0') {
        i += 1;
    } else if (bytes[i] >= '1' and bytes[i] <= '9') {
        while (i < bytes.len and bytes[i] >= '0' and bytes[i] <= '9') : (i += 1) {}
    } else return error.InvalidJson;
    if (i < bytes.len and bytes[i] == '.') {
        i += 1;
        if (i >= bytes.len or bytes[i] < '0' or bytes[i] > '9') return error.InvalidJson;
        while (i < bytes.len and bytes[i] >= '0' and bytes[i] <= '9') : (i += 1) {}
    }
    if (i < bytes.len and (bytes[i] == 'e' or bytes[i] == 'E')) {
        i += 1;
        if (i < bytes.len and (bytes[i] == '+' or bytes[i] == '-')) i += 1;
        if (i >= bytes.len or bytes[i] < '0' or bytes[i] > '9') return error.InvalidJson;
        while (i < bytes.len and bytes[i] >= '0' and bytes[i] <= '9') : (i += 1) {}
    }
    return i;
}

fn scanLiteral(bytes: []const u8, start: usize, lit: []const u8) error{InvalidJson}!usize {
    if (start + lit.len > bytes.len) return error.InvalidJson;
    if (!std.mem.eql(u8, bytes[start .. start + lit.len], lit)) return error.InvalidJson;
    return start + lit.len;
}

fn scanValueEnd(arena: std.mem.Allocator, bytes: []const u8, start: usize) error{ InvalidJson, OutOfMemory }!usize {
    const Frame = struct {
        kind: enum { object, array },
        expect: enum { key_or_end, key, colon, value, comma_or_end },
    };
    var stack: std.ArrayList(Frame) = .empty;
    var i = skipWs(bytes, start);
    if (i >= bytes.len) return error.InvalidJson;
    while (true) {
        i = skipWs(bytes, i);
        if (i >= bytes.len) return error.InvalidJson;
        if (stack.items.len > 0) {
            const top = &stack.items[stack.items.len - 1];
            switch (top.kind) {
                .object => switch (top.expect) {
                    .key_or_end => {
                        if (bytes[i] == '}') {
                            _ = stack.pop();
                            i += 1;
                            if (stack.items.len == 0) return i;
                            stack.items[stack.items.len - 1].expect = .comma_or_end;
                            continue;
                        }
                        if (bytes[i] != '"') return error.InvalidJson;
                        i = try scanStringEnd(bytes, i);
                        top.expect = .colon;
                        continue;
                    },
                    .key => {
                        if (bytes[i] != '"') return error.InvalidJson;
                        i = try scanStringEnd(bytes, i);
                        top.expect = .colon;
                        continue;
                    },
                    .colon => {
                        if (bytes[i] != ':') return error.InvalidJson;
                        i += 1;
                        top.expect = .value;
                        continue;
                    },
                    .comma_or_end => {
                        if (bytes[i] == '}') {
                            _ = stack.pop();
                            i += 1;
                            if (stack.items.len == 0) return i;
                            stack.items[stack.items.len - 1].expect = .comma_or_end;
                            continue;
                        }
                        if (bytes[i] != ',') return error.InvalidJson;
                        i += 1;
                        top.expect = .key;
                        continue;
                    },
                    .value => {},
                },
                .array => switch (top.expect) {
                    .key_or_end, .key, .colon => unreachable,
                    .comma_or_end => {
                        if (bytes[i] == ']') {
                            _ = stack.pop();
                            i += 1;
                            if (stack.items.len == 0) return i;
                            stack.items[stack.items.len - 1].expect = .comma_or_end;
                            continue;
                        }
                        if (bytes[i] != ',') return error.InvalidJson;
                        i += 1;
                        top.expect = .value;
                        continue;
                    },
                    .value => {},
                },
            }
        }
        switch (bytes[i]) {
            '"' => i = try scanStringEnd(bytes, i),
            't' => i = try scanLiteral(bytes, i, "true"),
            'f' => i = try scanLiteral(bytes, i, "false"),
            'n' => i = try scanLiteral(bytes, i, "null"),
            '-', '0'...'9' => i = try scanNumberEnd(bytes, i),
            '{' => {
                try stack.append(arena, .{ .kind = .object, .expect = .key_or_end });
                i += 1;
                continue;
            },
            '[' => {
                const after = skipWs(bytes, i + 1);
                if (after >= bytes.len) return error.InvalidJson;
                if (bytes[after] == ']') {
                    i = after + 1;
                } else {
                    try stack.append(arena, .{ .kind = .array, .expect = .value });
                    i = after;
                    continue;
                }
            },
            else => return error.InvalidJson,
        }
        if (stack.items.len == 0) return i;
        stack.items[stack.items.len - 1].expect = .comma_or_end;
    }
}

fn decodeJsonString(arena: std.mem.Allocator, raw: []const u8) error{ InvalidJson, OutOfMemory }![]const u8 {
    return std.json.parseFromSliceLeaky([]const u8, arena, raw, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidJson,
    };
}

fn scanCell(arena: std.mem.Allocator, body: []const u8, start: usize) error{ InvalidJson, OutOfMemory }!CellSpan {
    const val_start = skipWs(body, start);
    if (val_start >= body.len) return error.InvalidJson;
    if (body[val_start] != '{') {
        const end = try scanValueEnd(arena, body, val_start);
        return .{ .start = val_start, .end = end, .close_brace = end, .is_object = false };
    }
    var cell: CellSpan = .{
        .start = val_start,
        .end = val_start,
        .close_brace = val_start,
        .is_object = true,
    };
    var i = skipWs(body, val_start + 1);
    if (i >= body.len) return error.InvalidJson;
    if (body[i] == '}') {
        cell.close_brace = i;
        cell.end = i + 1;
        return cell;
    }
    while (true) {
        i = skipWs(body, i);
        if (i >= body.len or body[i] != '"') return error.InvalidJson;
        const key_end = try scanStringEnd(body, i);
        const key = try decodeJsonString(arena, body[i..key_end]);
        i = skipWs(body, key_end);
        if (i >= body.len or body[i] != ':') return error.InvalidJson;
        const v_start = skipWs(body, i + 1);
        const v_end = try scanValueEnd(arena, body, v_start);
        cell.has_any_field = true;
        cell.last_field_end = v_end;
        if (std.mem.eql(u8, key, "id")) {
            cell.has_id_field = true;
            if (body[v_start] == '"') {
                cell.id = try decodeJsonString(arena, body[v_start..v_end]);
            } else {
                cell.id = null;
            }
        } else if (std.mem.eql(u8, key, "cell_type")) {
            cell.cell_type_span = .{ .start = v_start, .end = v_end };
            if (body[v_start] == '"') {
                cell.cell_type = try decodeJsonString(arena, body[v_start..v_end]);
            } else {
                cell.cell_type = null;
            }
        } else if (std.mem.eql(u8, key, "source")) {
            cell.source_span = .{ .start = v_start, .end = v_end };
        }
        i = skipWs(body, v_end);
        if (i >= body.len) return error.InvalidJson;
        if (body[i] == '}') {
            cell.close_brace = i;
            cell.end = i + 1;
            return cell;
        }
        if (body[i] != ',') return error.InvalidJson;
        i += 1;
    }
}

fn scanNotebook(arena: std.mem.Allocator, body: []const u8) anyerror!NotebookScan {
    var i = skipWs(body, 0);
    if (i >= body.len) return error.InvalidJson;
    if (body[i] != '{') {
        const end = try scanValueEnd(arena, body, i);
        if (skipWs(body, end) != body.len) return error.InvalidJson;
        return error.InvalidNotebook;
    }
    var scan: NotebookScan = .{ .cells_lbracket = 0, .cells_rbracket = 0 };
    var found_cells = false;
    var cells_is_array = false;
    i = skipWs(body, i + 1);
    if (i >= body.len) return error.InvalidJson;
    if (body[i] == '}') {
        if (skipWs(body, i + 1) != body.len) return error.InvalidJson;
        return error.MissingCellsField;
    }
    while (true) {
        i = skipWs(body, i);
        if (i >= body.len or body[i] != '"') return error.InvalidJson;
        const key_end = try scanStringEnd(body, i);
        const key = try decodeJsonString(arena, body[i..key_end]);
        i = skipWs(body, key_end);
        if (i >= body.len or body[i] != ':') return error.InvalidJson;
        const v_start = skipWs(body, i + 1);
        if (std.mem.eql(u8, key, "cells")) {
            found_cells = true;
            if (v_start >= body.len) return error.InvalidJson;
            if (body[v_start] != '[') {
                cells_is_array = false;
                const v_end = try scanValueEnd(arena, body, v_start);
                i = skipWs(body, v_end);
            } else {
                cells_is_array = true;
                scan.cells.clearRetainingCapacity();
                scan.cells_lbracket = v_start;
                var j = skipWs(body, v_start + 1);
                if (j >= body.len) return error.InvalidJson;
                if (body[j] == ']') {
                    scan.cells_rbracket = j;
                    i = skipWs(body, j + 1);
                } else {
                    while (true) {
                        const cell = try scanCell(arena, body, j);
                        try scan.cells.append(arena, cell);
                        j = skipWs(body, cell.end);
                        if (j >= body.len) return error.InvalidJson;
                        if (body[j] == ']') {
                            scan.cells_rbracket = j;
                            i = skipWs(body, j + 1);
                            break;
                        }
                        if (body[j] != ',') return error.InvalidJson;
                        j += 1;
                    }
                }
            }
        } else {
            const v_end = try scanValueEnd(arena, body, v_start);
            if (std.mem.eql(u8, key, "nbformat")) {
                scan.nbformat = std.fmt.parseInt(i64, body[v_start..v_end], 10) catch null;
            } else if (std.mem.eql(u8, key, "nbformat_minor")) {
                scan.nbformat_minor = std.fmt.parseInt(i64, body[v_start..v_end], 10) catch null;
            } else if (std.mem.eql(u8, key, "metadata")) {
                scan.metadata_span = .{ .start = v_start, .end = v_end };
            }
            i = skipWs(body, v_end);
        }
        if (i >= body.len) return error.InvalidJson;
        if (body[i] == '}') {
            if (skipWs(body, i + 1) != body.len) return error.InvalidJson;
            if (!found_cells) return error.MissingCellsField;
            if (!cells_is_array) return error.InvalidCellsField;
            return scan;
        }
        if (body[i] != ',') return error.InvalidJson;
        i += 1;
    }
}

fn leadingIndentAt(bytes: []const u8, pos: usize) []const u8 {
    var line_start = pos;
    while (line_start > 0 and bytes[line_start - 1] != '\n') : (line_start -= 1) {}
    const slice = bytes[line_start..pos];
    for (slice) |c| {
        if (c != ' ' and c != '\t') return "";
    }
    return slice;
}

fn detectArrayStyle(arena: std.mem.Allocator, body: []const u8, scan: NotebookScan) error{OutOfMemory}!ArrayStyle {
    const inner = body[scan.cells_lbracket + 1 .. scan.cells_rbracket];
    const body_no_trailing_eol = std.mem.trimEnd(u8, body, "\r\n");
    const eol: []const u8 = if (std.mem.indexOf(u8, inner, "\r\n") != null)
        "\r\n"
    else if (std.mem.indexOfScalar(u8, inner, '\n') != null)
        "\n"
    else if (std.mem.indexOf(u8, body_no_trailing_eol, "\r\n") != null)
        "\r\n"
    else if (std.mem.indexOfScalar(u8, body_no_trailing_eol, '\n') != null)
        "\n"
    else
        "";
    const closing_indent = leadingIndentAt(body, scan.cells_rbracket);
    const cell_indent: []const u8 = if (scan.cells.items.len > 0)
        leadingIndentAt(body, scan.cells.items[0].start)
    else if (eol.len > 0)
        "    "
    else
        "";
    var compact_cell = eol.len == 0;
    var prop_indent: []const u8 = "";
    var colon_sep: []const u8 = ":";
    if (scan.cells.items.len > 0) {
        const c0 = scan.cells.items[0];
        const cell_raw = body[c0.start..c0.end];
        compact_cell = std.mem.indexOfScalar(u8, cell_raw, '\n') == null;
        if (!compact_cell) {
            if (std.mem.indexOfScalar(u8, cell_raw, '"')) |q| {
                prop_indent = leadingIndentAt(body, c0.start + q);
            }
            colon_sep = ": ";
        } else if (std.mem.indexOf(u8, cell_raw, ": ") != null) {
            colon_sep = ": ";
        }
    } else if (!compact_cell) {
        prop_indent = try std.fmt.allocPrint(arena, "{s}  ", .{cell_indent});
        colon_sep = ": ";
    }
    return .{
        .eol = eol,
        .cell_indent = cell_indent,
        .closing_indent = closing_indent,
        .prop_indent = prop_indent,
        .compact_cell = compact_cell,
        .colon_sep = colon_sep,
    };
}

fn buildNewCellBytes(
    arena: std.mem.Allocator,
    cell_type: []const u8,
    source: []const u8,
    omit_id: bool,
    style: ArrayStyle,
) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(arena);
    errdefer aw.deinit();
    const w = &aw.writer;
    const writeFieldPrefix = struct {
        fn call(wr: *std.Io.Writer, st: ArrayStyle, first: bool) !void {
            if (!first) try wr.writeAll(",");
            if (!st.compact_cell) {
                try wr.writeAll(st.eol);
                try wr.writeAll(st.prop_indent);
            }
        }
    }.call;
    try w.writeByte('{');
    try writeFieldPrefix(w, style, true);
    try w.writeAll("\"cell_type\"");
    try w.writeAll(style.colon_sep);
    try util_json.writeJsonString(w, cell_type);
    if (!omit_id) {
        var id_buf: [16]u8 = undefined;
        const ns = @import("metacodes-base").util.time.nowNs();
        const id = try std.fmt.bufPrint(&id_buf, "new-{x}", .{@as(u32, @truncate(@as(u128, @intCast(ns))))});
        try writeFieldPrefix(w, style, false);
        try w.writeAll("\"id\"");
        try w.writeAll(style.colon_sep);
        try util_json.writeJsonString(w, id);
    }
    try writeFieldPrefix(w, style, false);
    try w.writeAll("\"metadata\"");
    try w.writeAll(style.colon_sep);
    try w.writeAll("{}");
    try writeFieldPrefix(w, style, false);
    try w.writeAll("\"source\"");
    try w.writeAll(style.colon_sep);
    try util_json.writeJsonString(w, source);
    if (std.mem.eql(u8, cell_type, "code")) {
        try writeFieldPrefix(w, style, false);
        try w.writeAll("\"outputs\"");
        try w.writeAll(style.colon_sep);
        try w.writeAll("[]");
        try writeFieldPrefix(w, style, false);
        try w.writeAll("\"execution_count\"");
        try w.writeAll(style.colon_sep);
        try w.writeAll("null");
    }
    if (!style.compact_cell) {
        try w.writeAll(style.eol);
        try w.writeAll(style.cell_indent);
    }
    try w.writeByte('}');
    return try aw.toOwnedSlice();
}

fn parseStrictCellIndex(text: []const u8, len: usize) ?usize {
    if (text.len == 0 or len == 0) return null;
    for (text) |c| {
        if (c < '0' or c > '9') return null;
    }
    const idx = std.fmt.parseInt(usize, text, 10) catch return null;
    if (idx >= len) return null;
    return idx;
}

fn findCellSpanById(cells: []const CellSpan, id: []const u8) ?usize {
    for (cells, 0..) |c, i| {
        if (!c.is_object) continue;
        const cid = c.id orelse continue;
        if (std.mem.eql(u8, cid, id)) return i;
    }
    return null;
}

fn anyCellHasId(cells: []const CellSpan) bool {
    for (cells) |c| {
        if (c.is_object and c.has_id_field) return true;
    }
    return false;
}

fn resolveCellIndex(
    ctx: *const ToolContext,
    allocator: std.mem.Allocator,
    cells: []const CellSpan,
    has_ids: bool,
    cell_id: []const u8,
) error{CellNotFound}!usize {
    if (has_ids) {
        return findCellSpanById(cells, cell_id) orelse error.CellNotFound;
    }
    if (cells.len == 0) return error.CellNotFound;
    return parseStrictCellIndex(cell_id, cells.len) orelse {
        setDetail(ctx, allocator, "cells in this notebook have no ids: pass the cell's position as cell_id, 0 to {d}.", .{cells.len - 1});
        return error.CellNotFound;
    };
}

fn readCellSourceFromSpan(arena: std.mem.Allocator, out_alloc: std.mem.Allocator, body: []const u8, span: ?Span) ![]const u8 {
    const s = span orelse return try out_alloc.dupe(u8, "");
    const val = std.json.parseFromSliceLeaky(std.json.Value, arena, body[s.start..s.end], .{ .duplicate_field_behavior = .use_last }) catch {
        return try out_alloc.dupe(u8, "");
    };
    return switch (val) {
        .string => |str| try out_alloc.dupe(u8, str),
        .array => |arr| blk: {
            var buf: std.ArrayList(u8) = .empty;
            errdefer buf.deinit(out_alloc);
            for (arr.items) |item| {
                if (item == .string) try buf.appendSlice(out_alloc, item.string);
            }
            break :blk try buf.toOwnedSlice(out_alloc);
        },
        else => try out_alloc.dupe(u8, ""),
    };
}

fn notebookLangFromSpan(arena: std.mem.Allocator, body: []const u8, span: ?Span) []const u8 {
    const s = span orelse return "python";
    const meta = std.json.parseFromSliceLeaky(std.json.Value, arena, body[s.start..s.end], .{ .duplicate_field_behavior = .use_last }) catch return "python";
    return notebookLangValue(meta);
}

fn notebookLangValue(meta: std.json.Value) []const u8 {
    if (meta != .object) return "python";
    const li = meta.object.get("language_info") orelse return "python";
    if (li != .object) return "python";
    const name = li.object.get("name") orelse return "python";
    if (name != .string or name.string.len == 0) return "python";
    return name.string;
}

fn applyTextEdits(allocator: std.mem.Allocator, has_bom: bool, body: []const u8, edits: []TextEdit) ![]u8 {
    std.mem.sort(TextEdit, edits, {}, struct {
        fn lt(_: void, a: TextEdit, b: TextEdit) bool {
            return a.start < b.start;
        }
    }.lt);
    var total_len: usize = if (has_bom) UTF8_BOM.len else 0;
    total_len += body.len;
    for (edits) |e| {
        total_len = total_len - (e.end - e.start) + e.replacement.len;
    }
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(allocator);
    try out.ensureTotalCapacity(allocator, total_len);
    if (has_bom) try out.appendSlice(allocator, UTF8_BOM);
    var pos: usize = 0;
    for (edits) |e| {
        try out.appendSlice(allocator, body[pos..e.start]);
        try out.appendSlice(allocator, e.replacement);
        pos = e.end;
    }
    try out.appendSlice(allocator, body[pos..]);
    return try out.toOwnedSlice(allocator);
}

fn encodeJsonStringAlloc(arena: std.mem.Allocator, s: []const u8) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(arena);
    errdefer aw.deinit();
    try util_json.writeJsonString(&aw.writer, s);
    return try aw.toOwnedSlice();
}

var corrupt_output_for_test: ?*const fn (std.mem.Allocator, []u8) error{OutOfMemory}![]u8 = null;

fn verifyNotebookEdit(
    backing_allocator: std.mem.Allocator,
    has_bom: bool,
    old_body: []const u8,
    old_scan: NotebookScan,
    out_bytes: []const u8,
    mode: EditMode,
    target_idx: usize,
) bool {
    const out_has_bom = std.mem.startsWith(u8, out_bytes, UTF8_BOM);
    if (out_has_bom != has_bom) return false;
    const out_body = if (has_bom) out_bytes[UTF8_BOM.len..] else out_bytes;
    json_depth.check(out_body) catch return false;

    var check_arena_inst = std.heap.ArenaAllocator.init(backing_allocator);
    defer check_arena_inst.deinit();
    const check_arena = check_arena_inst.allocator();

    var parsed = std.json.parseFromSlice(std.json.Value, check_arena, out_body, .{ .duplicate_field_behavior = .use_last }) catch return false;
    defer parsed.deinit();
    if (parsed.value != .object) return false;
    const parsed_cells = parsed.value.object.get("cells") orelse return false;
    if (parsed_cells != .array) return false;

    const new_scan = scanNotebook(check_arena, out_body) catch return false;
    const old_cells = old_scan.cells.items;
    const new_cells = new_scan.cells.items;
    if (new_cells.len != parsed_cells.array.items.len) return false;

    if (!std.mem.eql(u8, out_body[0 .. new_scan.cells_lbracket + 1], old_body[0 .. old_scan.cells_lbracket + 1])) return false;
    if (!std.mem.eql(u8, out_body[new_scan.cells_rbracket..], old_body[old_scan.cells_rbracket..])) return false;

    switch (mode) {
        .replace => {
            if (new_cells.len != old_cells.len) return false;
            for (old_cells, new_cells, 0..) |old_c, new_c, i| {
                if (i == target_idx) continue;
                if (!std.mem.eql(u8, old_body[old_c.start..old_c.end], out_body[new_c.start..new_c.end])) return false;
            }
        },
        .insert => {
            if (new_cells.len != old_cells.len + 1) return false;
            if (target_idx > old_cells.len) return false;
            for (old_cells, 0..) |old_c, i| {
                const new_i = if (i < target_idx) i else i + 1;
                if (!std.mem.eql(u8, old_body[old_c.start..old_c.end], out_body[new_cells[new_i].start..new_cells[new_i].end])) return false;
            }
        },
        .delete => {
            if (old_cells.len == 0 or new_cells.len != old_cells.len - 1) return false;
            for (old_cells, 0..) |old_c, i| {
                if (i == target_idx) continue;
                const new_i = if (i < target_idx) i else i - 1;
                if (!std.mem.eql(u8, old_body[old_c.start..old_c.end], out_body[new_cells[new_i].start..new_cells[new_i].end])) return false;
            }
        },
    }
    return true;
}

pub fn execute(ctx: *const ToolContext, args: []const u8) anyerror![]u8 {
    const a = ctx.allocator;
    const path_raw = common.extractJsonArg(args, "notebook_path") orelse return error.MissingNotebookPath;
    if (path_raw.len == 0) return error.EmptyNotebookPath;
    const path_arg = try util_json.unescapeString(path_raw, a);
    defer a.free(path_arg);
    // 归一化(展开 ~、折叠、查 traversal)。openat 不认 ~。
    const path = try path_mod.normalizeChecked(a, path_arg, .{ .home = ctx.home_dir, .base_dir = ctx.cwd_abs, .resolve_relative = ctx.resolve_relative_paths });
    defer a.free(path);
    if (!std.mem.endsWith(u8, path, ".ipynb")) return error.NotANotebook;

    const new_source_raw = common.extractJsonArg(args, "new_source") orelse "";
    const new_source = try util_json.unescapeString(new_source_raw, a);
    defer a.free(new_source);

    const cell_id_raw = common.extractJsonArg(args, "cell_id");
    const cell_id = if (cell_id_raw) |raw| try util_json.unescapeString(raw, a) else null;
    defer if (cell_id) |value| a.free(value);
    const cell_type_raw = common.extractJsonArg(args, "cell_type");
    const cell_type = if (cell_type_raw) |raw| try util_json.unescapeString(raw, a) else "code";
    defer if (cell_type_raw != null) a.free(cell_type);
    if (!std.mem.eql(u8, cell_type, "code") and !std.mem.eql(u8, cell_type, "markdown")) {
        return error.InvalidCellType;
    }

    const edit_mode_raw = common.extractJsonArg(args, "edit_mode");
    const edit_mode_str = if (edit_mode_raw) |raw| try util_json.unescapeString(raw, a) else "replace";
    defer if (edit_mode_raw != null) a.free(edit_mode_str);
    const mode: EditMode = if (std.mem.eql(u8, edit_mode_str, "replace"))
        .replace
    else if (std.mem.eql(u8, edit_mode_str, "insert"))
        .insert
    else if (std.mem.eql(u8, edit_mode_str, "delete"))
        .delete
    else
        return error.InvalidEditMode;

    // 读 notebook
    const content = try readFile(ctx, a, path);
    defer a.free(content);

    const has_bom = std.mem.startsWith(u8, content, UTF8_BOM);
    const body = if (has_bom) content[UTF8_BOM.len..] else content;
    json_depth.check(body) catch return error.NotebookTooDeep;

    var arena_inst = std.heap.ArenaAllocator.init(a);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();

    const scan = scanNotebook(arena, body) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.InvalidNotebook => error.InvalidNotebook,
        error.MissingCellsField => error.MissingCellsField,
        error.InvalidCellsField => error.InvalidCellsField,
        else => error.InvalidJson,
    };
    const cells = scan.cells.items;
    const has_ids = anyCellHasId(cells);

    if ((mode == .replace or mode == .delete) and (cell_id == null or cell_id.?.len == 0)) {
        if (!has_ids and cells.len > 0) {
            setDetail(ctx, a, "cells in this notebook have no ids: pass the cell's position as cell_id, 0 to {d}.", .{cells.len - 1});
        }
        return error.MissingCellId;
    }

    var old_src: []const u8 = "";
    var new_src: []const u8 = "";
    var is_markdown = std.mem.eql(u8, cell_type, "markdown");
    var was_code = false;
    var is_code = std.mem.eql(u8, cell_type, "code");
    var cells_after: usize = cells.len;
    var target_idx: usize = 0;
    var edits: std.ArrayList(TextEdit) = .empty;
    const style = try detectArrayStyle(arena, body, scan);

    switch (mode) {
        .replace => {
            const idx = try resolveCellIndex(ctx, a, cells, has_ids, cell_id.?);
            target_idx = idx;
            const cell = cells[idx];
            if (!cell.is_object) return error.InvalidCell;
            old_src = try readCellSourceFromSpan(arena, a, body, cell.source_span);
            was_code = if (cell.cell_type) |ct| std.mem.eql(u8, ct, "code") else false;
            if (cell_type_raw == null) {
                is_markdown = if (cell.cell_type) |ct| std.mem.eql(u8, ct, "markdown") else false;
                is_code = was_code;
            }
            const encoded_source = try encodeJsonStringAlloc(arena, new_source);
            if (cell.source_span) |sp| {
                try edits.append(arena, .{ .start = sp.start, .end = sp.end, .replacement = encoded_source });
                if (cell_type_raw != null) {
                    const encoded_type = try encodeJsonStringAlloc(arena, cell_type);
                    if (cell.cell_type_span) |tsp| {
                        try edits.append(arena, .{ .start = tsp.start, .end = tsp.end, .replacement = encoded_type });
                    } else {
                        const repl = try std.fmt.allocPrint(arena, ",\"cell_type\":{s}", .{encoded_type});
                        try edits.append(arena, .{ .start = cell.close_brace, .end = cell.close_brace, .replacement = repl });
                    }
                }
            } else if (cell_type_raw != null and cell.cell_type_span == null) {
                const encoded_type = try encodeJsonStringAlloc(arena, cell_type);
                const prefix = if (cell.has_any_field) "," else "";
                const repl = try std.fmt.allocPrint(arena, "{s}\"source\":{s},\"cell_type\":{s}", .{ prefix, encoded_source, encoded_type });
                try edits.append(arena, .{ .start = cell.close_brace, .end = cell.close_brace, .replacement = repl });
            } else {
                const prefix = if (cell.has_any_field) ",\"source\":" else "\"source\":";
                const repl = try std.fmt.allocPrint(arena, "{s}{s}", .{ prefix, encoded_source });
                try edits.append(arena, .{ .start = cell.close_brace, .end = cell.close_brace, .replacement = repl });
                if (cell_type_raw != null) {
                    const encoded_type = try encodeJsonStringAlloc(arena, cell_type);
                    const tsp = cell.cell_type_span.?;
                    try edits.append(arena, .{ .start = tsp.start, .end = tsp.end, .replacement = encoded_type });
                }
            }
            new_src = new_source;
        },
        .insert => {
            const omit_id = (scan.nbformat == 4 and scan.nbformat_minor != null and scan.nbformat_minor.? <= 4) or
                (!has_ids and (scan.nbformat_minor == null or scan.nbformat_minor.? <= 4));
            const new_cell = try buildNewCellBytes(arena, cell_type, new_source, omit_id, style);
            if (cells.len == 0) {
                if (cell_id != null) return error.CellNotFound;
                target_idx = 0;
                const repl = if (style.eol.len == 0)
                    new_cell
                else
                    try std.fmt.allocPrint(arena, "{s}{s}{s}{s}{s}", .{ style.eol, style.cell_indent, new_cell, style.eol, style.closing_indent });
                try edits.append(arena, .{ .start = scan.cells_lbracket + 1, .end = scan.cells_rbracket, .replacement = repl });
            } else if (cell_id) |cid| {
                const idx = try resolveCellIndex(ctx, a, cells, has_ids, cid);
                target_idx = idx + 1;
                const sep = if (idx > 0)
                    body[cells[idx - 1].end..cells[idx].start]
                else if (idx + 1 < cells.len)
                    body[cells[idx].end..cells[idx + 1].start]
                else if (style.eol.len > 0)
                    try std.fmt.allocPrint(arena, ",{s}{s}", .{ style.eol, style.cell_indent })
                else
                    ",";
                const repl = try std.fmt.allocPrint(arena, "{s}{s}", .{ sep, new_cell });
                try edits.append(arena, .{ .start = cells[idx].end, .end = cells[idx].end, .replacement = repl });
            } else {
                target_idx = 0;
                const sep = body[scan.cells_lbracket + 1 .. cells[0].start];
                const repl = try std.fmt.allocPrint(arena, "{s},{s}", .{ new_cell, sep });
                try edits.append(arena, .{ .start = cells[0].start, .end = cells[0].start, .replacement = repl });
            }
            cells_after = cells.len + 1;
            new_src = new_source;
        },
        .delete => {
            const idx = try resolveCellIndex(ctx, a, cells, has_ids, cell_id.?);
            target_idx = idx;
            const cell = cells[idx];
            old_src = try readCellSourceFromSpan(arena, a, body, cell.source_span);
            is_markdown = if (cell.cell_type) |ct| std.mem.eql(u8, ct, "markdown") else false;
            if (cells.len == 1) {
                try edits.append(arena, .{ .start = scan.cells_lbracket + 1, .end = scan.cells_rbracket, .replacement = "" });
            } else if (idx + 1 < cells.len) {
                try edits.append(arena, .{ .start = cell.start, .end = cells[idx + 1].start, .replacement = "" });
            } else {
                try edits.append(arena, .{ .start = cells[idx - 1].end, .end = cell.end, .replacement = "" });
            }
            cells_after = cells.len - 1;
        },
    }
    defer if (old_src.len > 0) a.free(old_src);

    const lang: []const u8 = if (is_markdown) "" else notebookLangFromSpan(arena, body, scan.metadata_span);
    if (is_code) try @import("comment_check.zig").checkCell(ctx, path, lang, if (was_code) old_src else "", new_src);
    var out_json = try applyTextEdits(a, has_bom, body, edits.items);
    defer a.free(out_json);
    if (@import("builtin").is_test) {
        if (corrupt_output_for_test) |hook| {
            const corrupted = try hook(a, out_json);
            a.free(out_json);
            out_json = corrupted;
        }
    }
    if (!verifyNotebookEdit(a, has_bom, body, scan, out_json, mode, target_idx)) {
        setDetail(ctx, a, "notebook edit self-check failed; file was not modified.", .{});
        return error.NotebookEditSelfCheckFailed;
    }
    try writeFile(ctx, path, out_json);

    // 产 gitDiff(供工具卡 diff 渲染)。失败则退回简单摘要(不阻断)。
    const patch_mod = @import("../core/patch.zig");
    const git_diff: ?[]u8 = blk: {
        var patch = patch_mod.compute(a, old_src, new_src) catch break :blk null;
        defer patch.deinit(a);
        break :blk patch_mod.toGitDiff(a, path, patch.hunks) catch null;
    };
    defer if (git_diff) |g| a.free(g);

    // 稳定文件修改契约:notebook 整文件被重写,diff 描述被改动的 cell(与工具卡展示同源)。
    // 无 diff(cell 内容算不出 patch)时明确标 incomplete,不让消费者把"没 diff"读成"没改"。
    ctx.reportFileChange(.{
        .path = path,
        .kind = .modified,
        .status = if (std.mem.eql(u8, content, out_json)) .no_change else .applied,
        .before_bytes = content.len,
        .after_bytes = out_json.len,
        .unified_diff = git_diff,
        .diff_complete = git_diff != null,
    });

    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    try out.writer.writeAll("{\"success\":true,\"path\":");
    try util_json.writeJsonString(&out.writer, path);
    try out.writer.writeAll(",\"mode\":");
    try util_json.writeJsonString(&out.writer, edit_mode_str);
    try out.writer.print(",\"cells_after\":{d}", .{cells_after});
    if (lang.len > 0) {
        try out.writer.writeAll(",\"lang\":");
        try util_json.writeJsonString(&out.writer, lang);
    }
    if (git_diff) |g| {
        try out.writer.writeAll(",\"gitDiff\":");
        try util_json.writeJsonString(&out.writer, g);
    }
    try out.writer.writeByte('}');
    return try out.toOwnedSlice();
}

/// notebook 整读上限(轴A):notebook 必须整读进内存解析 JSON(std.json 再翻倍),巨型必 OOM →
/// 超此值拒绝(readAllFromFdCapped 返 error.FileTooLarge)。50MB 对任何真实 notebook 都绰绰,只堵病态巨型。
const MAX_NOTEBOOK_SIZE: usize = 50 * 1024 * 1024;

/// 走轴A统一入口 readAllFromFdCapped(消除各工具本地裸读绕过守卫)。
fn readFile(ctx: *const ToolContext, allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    try filesystem.checkPathLength(ctx, path);
    try filesystem.expectRegularOrMissing(ctx, path);
    const fd = filesystem.openReadForWrite(ctx, path) catch |err| {
        if (err == error.NotRegularFile or err == error.IsADirectory or err == error.PathTooLong or err == error.NameTooLong or filesystem.enabled(ctx)) return err;
        if (pfs.lastErrnoIs(.NAMETOOLONG)) return filesystem.refuseNameTooLong(ctx, path);
        if (pfs.lastErrnoIs(.ISDIR)) return filesystem.refuseDirectory(ctx, path, false);
        return error.FileNotFound;
    };
    defer _ = pfs.close(fd);
    if (!filesystem.enabled(ctx)) {
        if (pfs.fileInfo(fd)) |info| {
            if (info.is_dir) return filesystem.refuseDirectory(ctx, path, false);
        } else |_| {}
    }
    return try @import("metacodes-guard").tools.common.readAllFromFdCapped(fd, allocator, MAX_NOTEBOOK_SIZE);
}

fn writeFile(ctx: *const ToolContext, path: []const u8, content: []const u8) !void {
    try filesystem.checkPathLength(ctx, path);
    const fd = filesystem.openForReplace(ctx, "NotebookEdit", path, .{ .ACCMODE = .RDWR, .CREAT = true }, 0o644, false) catch |err| {
        if (err == error.IsADirectory or err == error.PathTooLong or err == error.NameTooLong) return err;
        if (filesystem.enabled(ctx) or err == error.PermissionDenied) return err;
        const errno_raw = pfs.lastErrno();
        if (pfs.lastErrnoIs(.NAMETOOLONG)) return filesystem.refuseNameTooLong(ctx, path);
        if (pfs.lastErrnoIs(.ISDIR)) return filesystem.refuseDirectory(ctx, path, false);
        _ = filesystem.formatWriteErrnoDetail(ctx, path, errno_raw);
        return error.WriteError;
    };
    defer _ = pfs.close(fd);
    try filesystem.replaceContents(ctx, path, fd, content);
}

// ============================================================================
// Tests
// ============================================================================

const testing = std.testing;

const SAMPLE_NB =
    \\{
    \\  "cells": [
    \\    {"cell_type":"code","id":"c1","metadata":{},"source":"x = 1","outputs":[],"execution_count":null},
    \\    {"cell_type":"markdown","id":"m1","metadata":{},"source":"## Title"}
    \\  ],
    \\  "metadata":{"language_info":{"name":"python"}},
    \\  "nbformat":4,"nbformat_minor":5
    \\}
;

fn writeNb(path: []const u8, body: []const u8) !void {
    const path_z = try testing.allocator.dupeZ(u8, path);
    defer testing.allocator.free(path_z);
    const fd = pfs.open(path_z, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, @as(std.c.mode_t, 0o644));
    _ = pfs.write(fd, body);
    _ = pfs.close(fd);
}

test "comment preview checks notebook code and preserves markdown headings" {
    const a = testing.allocator;
    var path_buf: [512]u8 = undefined;
    const path = tt.path(&path_buf, "comment-preview.ipynb");
    defer pfs.unlinkPath(path.ptr) catch {};
    try writeNb(path, SAMPLE_NB);
    const ctx: ToolContext = .{ .allocator = a, .preview = .all };
    for ([_][]const u8{ "c1", "m1" }) |id| {
        const args = try std.json.Stringify.valueAlloc(a, .{ .notebook_path = path, .cell_id = id, .new_source = "# heading" }, .{});
        defer a.free(args);
        if (std.mem.eql(u8, id, "c1")) {
            try testing.expectError(error.AddedCodeComment, execute(&ctx, args));
            const unchanged = try readFile(&ctx, a, path);
            defer a.free(unchanged);
            try testing.expectEqualStrings(SAMPLE_NB, unchanged);
        } else {
            a.free(try execute(&ctx, args));
        }
    }
}

test "NotebookEdit: missing path" {
    const ctx = ToolContext.simple(testing.allocator);
    try testing.expectError(error.MissingNotebookPath, execute(&ctx, "{\"new_source\":\"y\"}"));
}

test "NotebookEdit: not .ipynb errors" {
    const ctx = ToolContext.simple(testing.allocator);
    try testing.expectError(error.NotANotebook, execute(&ctx, "{\"notebook_path\":\"/tmp/foo.txt\",\"new_source\":\"y\"}"));
}

test "NotebookEdit: invalid edit_mode" {
    const ctx = ToolContext.simple(testing.allocator);
    try testing.expectError(error.InvalidEditMode, execute(&ctx, "{\"notebook_path\":\"/tmp/x.ipynb\",\"new_source\":\"y\",\"edit_mode\":\"bogus\"}"));
}

test "NotebookEdit: replace cell source" {
    const a = testing.allocator;
    var p_buf: [512]u8 = undefined;
    const p = tt.path(&p_buf, "nbedit-replace.ipynb");
    var args_buf: [1024]u8 = undefined;
    defer pfs.unlinkPath(p.ptr) catch {};
    try writeNb(p, SAMPLE_NB);

    const ctx = ToolContext.simple(a);
    const out = try execute(&ctx, try std.fmt.bufPrint(&args_buf, "{{\"notebook_path\":\"{s}\",\"cell_id\":\"c1\",\"new_source\":\"x = 42\"}}", .{p}));
    defer a.free(out);
    try testing.expect(std.mem.indexOf(u8, out, "\"success\":true") != null);

    // 验证文件含 x = 42
    const content = try readFile(&ctx, a, p);
    defer a.free(content);
    try testing.expect(std.mem.indexOf(u8, content, "x = 42") != null);
    try testing.expect(std.mem.indexOf(u8, content, "x = 1") == null);
}

test "NotebookEdit: insert cell at start" {
    const a = testing.allocator;
    var p_buf: [512]u8 = undefined;
    const p = tt.path(&p_buf, "nbedit-insert-start.ipynb");
    var args_buf: [1024]u8 = undefined;
    defer pfs.unlinkPath(p.ptr) catch {};
    try writeNb(p, SAMPLE_NB);

    const ctx = ToolContext.simple(a);
    const out = try execute(&ctx, try std.fmt.bufPrint(&args_buf, "{{\"notebook_path\":\"{s}\",\"edit_mode\":\"insert\",\"new_source\":\"import numpy as np\",\"cell_type\":\"code\"}}", .{p}));
    defer a.free(out);
    try testing.expect(std.mem.indexOf(u8, out, "\"cells_after\":3") != null);

    const content = try readFile(&ctx, a, p);
    defer a.free(content);
    try testing.expect(std.mem.indexOf(u8, content, "numpy") != null);
}

test "NotebookEdit: insert cell after cell_id" {
    const a = testing.allocator;
    var p_buf: [512]u8 = undefined;
    const p = tt.path(&p_buf, "nbedit-insert-after.ipynb");
    var args_buf: [1024]u8 = undefined;
    defer pfs.unlinkPath(p.ptr) catch {};
    try writeNb(p, SAMPLE_NB);

    const ctx = ToolContext.simple(a);
    const out = try execute(&ctx, try std.fmt.bufPrint(&args_buf, "{{\"notebook_path\":\"{s}\",\"cell_id\":\"c1\",\"edit_mode\":\"insert\",\"new_source\":\"y = 2\",\"cell_type\":\"code\"}}", .{p}));
    defer a.free(out);
    try testing.expect(std.mem.indexOf(u8, out, "\"cells_after\":3") != null);
}

test "NotebookEdit: delete cell" {
    const a = testing.allocator;
    var p_buf: [512]u8 = undefined;
    const p = tt.path(&p_buf, "nbedit-delete.ipynb");
    var args_buf: [1024]u8 = undefined;
    defer pfs.unlinkPath(p.ptr) catch {};
    try writeNb(p, SAMPLE_NB);

    const ctx = ToolContext.simple(a);
    const out = try execute(&ctx, try std.fmt.bufPrint(&args_buf, "{{\"notebook_path\":\"{s}\",\"cell_id\":\"m1\",\"edit_mode\":\"delete\",\"new_source\":\"\"}}", .{p}));
    defer a.free(out);
    try testing.expect(std.mem.indexOf(u8, out, "\"cells_after\":1") != null);

    const content = try readFile(&ctx, a, p);
    defer a.free(content);
    try testing.expect(std.mem.indexOf(u8, content, "## Title") == null);
    try testing.expect(std.mem.indexOf(u8, content, "x = 1") != null);
}

test "NotebookEdit: a notebook nested 300 levels deep is refused and left as it was" {
    const a = testing.allocator;
    var p_buf: [512]u8 = undefined;
    const p = tt.path(&p_buf, "nbedit-deep.ipynb");
    var args_buf: [1024]u8 = undefined;
    defer pfs.unlinkPath(p.ptr) catch {};
    const deep = try json_depth.nested(a, "{\"cells\":[{\"cell_type\":\"code\",\"id\":\"c1\",\"metadata\":{},\"source\":\"x = 1\",\"outputs\":", 300, ",\"execution_count\":null}],\"metadata\":{},\"nbformat\":4,\"nbformat_minor\":5}");
    defer a.free(deep);
    try writeNb(p, deep);

    const ctx = ToolContext.simple(a);
    try testing.expectError(error.NotebookTooDeep, execute(&ctx, try std.fmt.bufPrint(&args_buf, "{{\"notebook_path\":\"{s}\",\"cell_id\":\"c1\",\"new_source\":\"y\"}}", .{p})));
    const content = try readFile(&ctx, a, p);
    defer a.free(content);
    try testing.expectEqualStrings(deep, content);
}

test "NotebookEdit: cell_id not found errors" {
    const a = testing.allocator;
    var p_buf: [512]u8 = undefined;
    const p = tt.path(&p_buf, "nbedit-notfound.ipynb");
    var args_buf: [1024]u8 = undefined;
    defer pfs.unlinkPath(p.ptr) catch {};
    try writeNb(p, SAMPLE_NB);

    const ctx = ToolContext.simple(a);
    try testing.expectError(error.CellNotFound, execute(&ctx, try std.fmt.bufPrint(&args_buf, "{{\"notebook_path\":\"{s}\",\"cell_id\":\"nope\",\"new_source\":\"y\"}}", .{p})));
}

test "NotebookEdit of a FIFO returns an error at once" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];
    const fifo = try std.fs.path.joinZ(a, &.{ root, "pipe.ipynb" });
    defer a.free(fifo);
    try testing.expectEqual(@as(c_int, 0), pfs.makeFifo(fifo.ptr, 0o600));
    var detail: ?[]const u8 = null;
    defer if (detail) |d| a.free(d);
    const ctx: ToolContext = .{ .allocator = a, .cwd_abs = root, .resolve_relative_paths = true, .error_detail = &detail };
    try testing.expectError(error.NotRegularFile, execute(&ctx, "{\"notebook_path\":\"pipe.ipynb\",\"cell_id\":\"c1\",\"new_source\":\"y\"}"));
    try testing.expect(std.mem.indexOf(u8, detail.?, "FIFO") != null);
}

test "NotebookEdit: preserves untouched bytes, scientific notation, key order, indentation, CRLF, and trailing newline" {
    const a = testing.allocator;
    var p_buf: [512]u8 = undefined;
    const p = tt.path(&p_buf, "nbedit-preserve.ipynb");
    defer pfs.unlinkPath(p.ptr) catch {};
    const orig = "{\r\n    \"nbformat\": 4,\r\n    \"nbformat_minor\": 5,\r\n    \"metadata\": { \"tol\": 1e-07, \"zeta\": 1.00, \"alpha\": \"keep\" },\r\n    \"cells\": [\r\n        {\"source\": \"x = 1\", \"cell_type\": \"code\", \"id\": \"c1\", \"metadata\": {}, \"outputs\": [{\"val\": 1e-07}], \"execution_count\": null},\r\n        {\"cell_type\": \"markdown\", \"id\": \"m1\", \"metadata\": {}, \"source\": \"## Stay\"}\r\n    ]\r\n}";
    try writeNb(p, orig);

    const ctx = ToolContext.simple(a);
    const args = try std.json.Stringify.valueAlloc(a, .{ .notebook_path = p, .cell_id = "c1", .new_source = "x = 2" }, .{});
    defer a.free(args);
    a.free(try execute(&ctx, args));

    const expected = "{\r\n    \"nbformat\": 4,\r\n    \"nbformat_minor\": 5,\r\n    \"metadata\": { \"tol\": 1e-07, \"zeta\": 1.00, \"alpha\": \"keep\" },\r\n    \"cells\": [\r\n        {\"source\": \"x = 2\", \"cell_type\": \"code\", \"id\": \"c1\", \"metadata\": {}, \"outputs\": [{\"val\": 1e-07}], \"execution_count\": null},\r\n        {\"cell_type\": \"markdown\", \"id\": \"m1\", \"metadata\": {}, \"source\": \"## Stay\"}\r\n    ]\r\n}";
    const after = try readFile(&ctx, a, p);
    defer a.free(after);
    try testing.expectEqualStrings(expected, after);
}

test "NotebookEdit: compact single-line notebook stays compact on insert and delete" {
    const a = testing.allocator;
    var p_buf: [512]u8 = undefined;
    const p = tt.path(&p_buf, "nbedit-compact.ipynb");
    defer pfs.unlinkPath(p.ptr) catch {};
    const orig = "{\"cells\":[{\"cell_type\":\"code\",\"id\":\"a\",\"metadata\":{},\"source\":\"x=1\",\"outputs\":[],\"execution_count\":null}],\"metadata\":{\"v\":1e-07},\"nbformat\":4,\"nbformat_minor\":5}\n";
    try writeNb(p, orig);

    const ctx = ToolContext.simple(a);
    const del_args = try std.json.Stringify.valueAlloc(a, .{ .notebook_path = p, .cell_id = "a", .edit_mode = "delete", .new_source = "" }, .{});
    defer a.free(del_args);
    a.free(try execute(&ctx, del_args));
    const after_del = try readFile(&ctx, a, p);
    defer a.free(after_del);
    try testing.expectEqualStrings("{\"cells\":[],\"metadata\":{\"v\":1e-07},\"nbformat\":4,\"nbformat_minor\":5}\n", after_del);

    const ins_args = try std.json.Stringify.valueAlloc(a, .{ .notebook_path = p, .edit_mode = "insert", .cell_type = "markdown", .new_source = "hi" }, .{});
    defer a.free(ins_args);
    a.free(try execute(&ctx, ins_args));
    const after_ins = try readFile(&ctx, a, p);
    defer a.free(after_ins);
    try testing.expect(std.mem.indexOfScalar(u8, after_ins, '\n') == after_ins.len - 1);
    try testing.expect(std.mem.indexOf(u8, after_ins, "\"metadata\":{\"v\":1e-07}") != null);
}

test "NotebookEdit: legacy notebook without ids accepts positions, reports valid range, and omits id on insert" {
    const a = testing.allocator;
    var p_buf: [512]u8 = undefined;
    const p = tt.path(&p_buf, "nbedit-legacy.ipynb");
    defer pfs.unlinkPath(p.ptr) catch {};
    const orig =
        \\{
        \\  "cells": [
        \\    {"cell_type": "code", "metadata": {}, "source": "a = 1", "outputs": [], "execution_count": null},
        \\    {"cell_type": "markdown", "metadata": {}, "source": "note"}
        \\  ],
        \\  "metadata": {},
        \\  "nbformat": 4,
        \\  "nbformat_minor": 4
        \\}
    ;
    try writeNb(p, orig);

    var detail: ?[]const u8 = null;
    defer if (detail) |d| a.free(d);
    const ctx: ToolContext = .{ .allocator = a, .error_detail = &detail };

    const bad_args = try std.json.Stringify.valueAlloc(a, .{ .notebook_path = p, .cell_id = "2", .new_source = "x" }, .{});
    defer a.free(bad_args);
    try testing.expectError(error.CellNotFound, execute(&ctx, bad_args));
    try testing.expect(detail != null);
    try testing.expect(std.mem.indexOf(u8, detail.?, "cells in this notebook have no ids: pass the cell's position as cell_id, 0 to 1.") != null);

    const rep_args = try std.json.Stringify.valueAlloc(a, .{ .notebook_path = p, .cell_id = "1", .new_source = "updated" }, .{});
    defer a.free(rep_args);
    a.free(try execute(&ctx, rep_args));
    const after_rep = try readFile(&ctx, a, p);
    defer a.free(after_rep);
    try testing.expect(std.mem.indexOf(u8, after_rep, "\"source\": \"updated\"") != null);

    const ins_args = try std.json.Stringify.valueAlloc(a, .{ .notebook_path = p, .cell_id = "0", .edit_mode = "insert", .cell_type = "code", .new_source = "b = 2" }, .{});
    defer a.free(ins_args);
    a.free(try execute(&ctx, ins_args));
    const after_ins = try readFile(&ctx, a, p);
    defer a.free(after_ins);
    try testing.expect(std.mem.indexOf(u8, after_ins, "\"source\": \"b = 2\"") != null);
    try testing.expect(std.mem.indexOf(u8, after_ins, "\"id\"") == null);
}

test "NotebookEdit: empty legacy notebook does not underflow on invalid cell_id" {
    const a = testing.allocator;
    var p_buf: [512]u8 = undefined;
    const p = tt.path(&p_buf, "nbedit-empty-legacy.ipynb");
    defer pfs.unlinkPath(p.ptr) catch {};
    try writeNb(p, "{\"cells\":[],\"metadata\":{},\"nbformat\":4,\"nbformat_minor\":4}");
    const ctx = ToolContext.simple(a);
    const args = try std.json.Stringify.valueAlloc(a, .{ .notebook_path = p, .cell_id = "0", .new_source = "x" }, .{});
    defer a.free(args);
    try testing.expectError(error.CellNotFound, execute(&ctx, args));
}

test "NotebookEdit: notebook with any id never falls back to positions and duplicate ids edit the first" {
    const a = testing.allocator;
    var p_buf: [512]u8 = undefined;
    const p = tt.path(&p_buf, "nbedit-mixed-id.ipynb");
    defer pfs.unlinkPath(p.ptr) catch {};
    const orig =
        \\{
        \\  "cells": [
        \\    {"cell_type": "code", "metadata": {}, "source": "first", "outputs": [], "execution_count": null},
        \\    {"cell_type": "code", "id": "dup", "metadata": {}, "source": "second", "outputs": [], "execution_count": null},
        \\    {"cell_type": "code", "id": "dup", "metadata": {}, "source": "third", "outputs": [], "execution_count": null}
        \\  ],
        \\  "metadata": {},
        \\  "nbformat": 4,
        \\  "nbformat_minor": 5
        \\}
    ;
    try writeNb(p, orig);
    const ctx = ToolContext.simple(a);

    const pos_args = try std.json.Stringify.valueAlloc(a, .{ .notebook_path = p, .cell_id = "0", .new_source = "nope" }, .{});
    defer a.free(pos_args);
    try testing.expectError(error.CellNotFound, execute(&ctx, pos_args));

    const dup_args = try std.json.Stringify.valueAlloc(a, .{ .notebook_path = p, .cell_id = "dup", .new_source = "edited" }, .{});
    defer a.free(dup_args);
    a.free(try execute(&ctx, dup_args));
    const after = try readFile(&ctx, a, p);
    defer a.free(after);
    try testing.expect(std.mem.indexOf(u8, after, "\"source\": \"edited\"") != null);
    try testing.expect(std.mem.indexOf(u8, after, "\"source\": \"second\"") == null);
    try testing.expect(std.mem.indexOf(u8, after, "\"source\": \"third\"") != null);
}

test "NotebookEdit: preserves UTF-8 BOM and tolerates duplicate keys" {
    const a = testing.allocator;
    var p_buf: [512]u8 = undefined;
    const p = tt.path(&p_buf, "nbedit-bom-dup.ipynb");
    defer pfs.unlinkPath(p.ptr) catch {};
    const orig = "\xEF\xBB\xBF{\"cells\":[{\"cell_type\":\"code\",\"id\":\"c1\",\"metadata\":{\"k\":1,\"k\":2},\"source\":\"old1\",\"source\":\"old2\",\"outputs\":[],\"execution_count\":null}],\"metadata\":{},\"nbformat\":4,\"nbformat_minor\":5}\n";
    try writeNb(p, orig);
    const ctx = ToolContext.simple(a);

    const args = try std.json.Stringify.valueAlloc(a, .{ .notebook_path = p, .cell_id = "c1", .new_source = "new" }, .{});
    defer a.free(args);
    a.free(try execute(&ctx, args));
    const after = try readFile(&ctx, a, p);
    defer a.free(after);
    const expected = "\xEF\xBB\xBF{\"cells\":[{\"cell_type\":\"code\",\"id\":\"c1\",\"metadata\":{\"k\":1,\"k\":2},\"source\":\"old1\",\"source\":\"new\",\"outputs\":[],\"execution_count\":null}],\"metadata\":{},\"nbformat\":4,\"nbformat_minor\":5}\n";
    try testing.expectEqualStrings(expected, after);
}

test "NotebookEdit: random notebooks property test preserves non-target cells and JSON semantics" {
    const a = testing.allocator;
    const seed: u64 = 0x1790_2026_1229;
    var prng = std.Random.DefaultPrng.init(seed);
    const rng = prng.random();
    var p_buf: [512]u8 = undefined;
    const p = tt.path(&p_buf, "nbedit-random.ipynb");
    defer pfs.unlinkPath(p.ptr) catch {};

    const Helpers = struct {
        fn findCellSlices(alloc: std.mem.Allocator, body: []const u8) ![][]const u8 {
            const marker = "\"cells\":";
            const key_pos = std.mem.indexOf(u8, body, marker) orelse return error.TestUnexpectedResult;
            var i = key_pos + marker.len;
            while (i < body.len and (body[i] == ' ' or body[i] == '\t' or body[i] == '\r' or body[i] == '\n')) : (i += 1) {}
            if (i >= body.len or body[i] != '[') return error.TestUnexpectedResult;
            i += 1;
            var list: std.ArrayList([]const u8) = .empty;
            while (i < body.len) {
                while (i < body.len and (body[i] == ' ' or body[i] == '\t' or body[i] == '\r' or body[i] == '\n' or body[i] == ',')) : (i += 1) {}
                if (i >= body.len or body[i] == ']') break;
                const start = i;
                var depth: usize = 0;
                var in_str = false;
                var esc = false;
                while (i < body.len) : (i += 1) {
                    const c = body[i];
                    if (in_str) {
                        if (esc) {
                            esc = false;
                        } else if (c == '\\') {
                            esc = true;
                        } else if (c == '"') {
                            in_str = false;
                        }
                        continue;
                    }
                    if (c == '"') {
                        in_str = true;
                    } else if (c == '{' or c == '[') {
                        depth += 1;
                    } else if (c == '}' or c == ']') {
                        depth -= 1;
                        if (depth == 0) {
                            i += 1;
                            break;
                        }
                    }
                }
                try list.append(alloc, body[start..i]);
            }
            return try list.toOwnedSlice(alloc);
        }

        fn valueToSource(alloc: std.mem.Allocator, cell: std.json.Value) ![]const u8 {
            const src = cell.object.get("source") orelse return "";
            return switch (src) {
                .string => |s| s,
                .array => |arr| blk: {
                    var buf: std.ArrayList(u8) = .empty;
                    for (arr.items) |it| {
                        if (it == .string) try buf.appendSlice(alloc, it.string);
                    }
                    break :blk try buf.toOwnedSlice(alloc);
                },
                else => "",
            };
        }
    };

    var iter_arena_inst = std.heap.ArenaAllocator.init(a);
    defer iter_arena_inst.deinit();

    var case_idx: usize = 0;
    while (case_idx < 300) : (case_idx += 1) {
        errdefer std.debug.print("random notebook test failed: seed=0x{x} case={d}\n", .{ seed, case_idx });
        _ = iter_arena_inst.reset(.retain_capacity);
        const arena = iter_arena_inst.allocator();

        const has_bom = rng.boolean();
        const style_idx = rng.intRangeAtMost(u8, 0, 4);
        const eol: []const u8 = if (rng.boolean()) "\r\n" else "\n";
        const has_trailing_nl = rng.boolean();
        const compact = style_idx <= 1;
        const indent: []const u8 = switch (style_idx) {
            2 => "  ",
            3 => "    ",
            4 => "\t",
            else => "",
        };
        const colon: []const u8 = if (compact) ":" else ": ";
        const minor: i64 = if (rng.intRangeAtMost(u8, 0, 2) == 0)
            @as(i64, rng.intRangeAtMost(u8, 0, 4))
        else
            5;
        const legacy_no_id = minor <= 4 and rng.boolean();
        const dup_id_mode = !legacy_no_id and rng.intRangeAtMost(u8, 0, 4) == 0;
        const n_cells: usize = if (rng.intRangeAtMost(u8, 0, 9) == 0) 0 else rng.intRangeAtMost(usize, 1, 5);
        const num_lit: []const u8 = if (rng.boolean()) "1e-07" else "-2.5E+10";
        const rich_src = "\"q\" \\ / \n\t \u{00E9} \u{4E2D}";
        const dup_meta = rng.boolean();

        var aw: std.Io.Writer.Allocating = .init(arena);
        const w = &aw.writer;
        if (has_bom) try w.writeAll("\xEF\xBB\xBF");
        try w.writeByte('{');
        if (!compact) try w.print("{s}{s}", .{ eol, indent });
        try w.print("\"metadata\"{s}{{\"tol\"{s}{s}", .{ colon, colon, num_lit });
        if (dup_meta) try w.print(",\"tol\"{s}1", .{colon});
        try w.print(",\"nested\"{s}{{\"arr\"{s}[1,{{\"x\"{s}\"\\u0041\"}}]}}}}", .{ colon, colon, colon });
        try w.writeByte(',');
        if (!compact) try w.print("{s}{s}", .{ eol, indent });
        try w.print("\"nbformat\"{s}4,", .{colon});
        if (!compact) try w.print("{s}{s}", .{ eol, indent });
        try w.print("\"nbformat_minor\"{s}{d},", .{ colon, minor });
        if (!compact) try w.print("{s}{s}", .{ eol, indent });
        try w.print("\"cells\"{s}[", .{colon});

        const cell_ids = try arena.alloc([]const u8, n_cells);
        for (0..n_cells) |ci| {
            if (ci > 0) try w.writeByte(',');
            if (!compact) try w.print("{s}{s}{s}", .{ eol, indent, indent });
            const ctype: []const u8 = if (rng.boolean()) "code" else "markdown";
            const cid = if (dup_id_mode and (ci == 0 or ci == 1))
                "dup-id"
            else
                try std.fmt.allocPrint(arena, "cell-{d}", .{ci});
            cell_ids[ci] = cid;
            try w.print("{{\"cell_type\"{s}\"{s}\"", .{ colon, ctype });
            if (!legacy_no_id) try w.print(",\"id\"{s}\"{s}\"", .{ colon, cid });
            if (rng.boolean()) {
                try w.print(",\"metadata\"{s}{{\"k\"{s}1,\"k\"{s}2}}", .{ colon, colon, colon });
            } else {
                try w.print(",\"metadata\"{s}{{}}", .{colon});
            }
            if (rng.boolean()) {
                try w.print(",\"source\"{s}", .{colon});
                try util_json.writeJsonString(w, rich_src);
            } else {
                try w.print(",\"source\"{s}[\"a\\n\",\"b\"]", .{colon});
            }
            if (std.mem.eql(u8, ctype, "code")) {
                try w.print(",\"outputs\"{s}[{{\"val\"{s}{s}}}],\"execution_count\"{s}{d}", .{ colon, colon, num_lit, colon, ci + 1 });
            }
            if (rng.boolean()) {
                try w.print(",\"source\"{s}\"last-{d}\"", .{ colon, ci });
            }
            try w.writeByte('}');
        }
        if (n_cells > 0 and !compact) try w.print("{s}{s}", .{ eol, indent });
        try w.writeByte(']');
        if (!compact) try w.writeAll(eol);
        try w.writeByte('}');
        if (has_trailing_nl) try w.writeAll(eol);

        const orig = aw.written();
        const orig_body = if (has_bom) orig[3..] else orig;
        try writeNb(p, orig);

        const mode_pick: u8 = if (n_cells == 0) 1 else rng.intRangeAtMost(u8, 0, 2);
        const raw_idx: usize = if (n_cells == 0) 0 else rng.intRangeAtMost(usize, 0, n_cells - 1);
        var expected_target_idx = raw_idx;
        if (dup_id_mode and mode_pick != 1 and std.mem.eql(u8, cell_ids[raw_idx], "dup-id")) {
            expected_target_idx = 0;
        }
        const new_src = try std.fmt.allocPrint(arena, "new-{d}\n\"q\"", .{case_idx});
        const new_ctype: []const u8 = if (rng.boolean()) "code" else "markdown";
        const pass_ctype = rng.boolean();

        const args = switch (mode_pick) {
            0 => blk: {
                const cid_arg = if (legacy_no_id) try std.fmt.allocPrint(arena, "{d}", .{raw_idx}) else cell_ids[raw_idx];
                break :blk if (pass_ctype)
                    try std.json.Stringify.valueAlloc(arena, .{ .notebook_path = p, .cell_id = cid_arg, .cell_type = new_ctype, .new_source = new_src }, .{})
                else
                    try std.json.Stringify.valueAlloc(arena, .{ .notebook_path = p, .cell_id = cid_arg, .new_source = new_src }, .{});
            },
            1 => blk: {
                if (n_cells == 0 or rng.boolean()) {
                    expected_target_idx = 0;
                    break :blk try std.json.Stringify.valueAlloc(arena, .{ .notebook_path = p, .edit_mode = "insert", .cell_type = new_ctype, .new_source = new_src }, .{});
                }
                const cid_arg = if (legacy_no_id) try std.fmt.allocPrint(arena, "{d}", .{raw_idx}) else cell_ids[raw_idx];
                expected_target_idx = if (dup_id_mode and std.mem.eql(u8, cell_ids[raw_idx], "dup-id")) 1 else raw_idx + 1;
                break :blk try std.json.Stringify.valueAlloc(arena, .{ .notebook_path = p, .cell_id = cid_arg, .edit_mode = "insert", .cell_type = new_ctype, .new_source = new_src }, .{});
            },
            else => blk: {
                const cid_arg = if (legacy_no_id) try std.fmt.allocPrint(arena, "{d}", .{raw_idx}) else cell_ids[raw_idx];
                break :blk try std.json.Stringify.valueAlloc(arena, .{ .notebook_path = p, .cell_id = cid_arg, .edit_mode = "delete", .new_source = "" }, .{});
            },
        };

        const ctx = ToolContext.simple(a);
        const res = try execute(&ctx, args);
        a.free(res);

        const after = try readFile(&ctx, a, p);
        defer a.free(after);
        try testing.expectEqual(has_bom, std.mem.startsWith(u8, after, "\xEF\xBB\xBF"));
        const after_body = if (has_bom) after[3..] else after;

        const orig_parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, orig_body, .{ .duplicate_field_behavior = .use_last });
        const after_parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, after_body, .{ .duplicate_field_behavior = .use_last });
        const old_dom = orig_parsed.object.get("cells").?.array.items;
        const new_dom = after_parsed.object.get("cells").?.array.items;
        const old_slices = try Helpers.findCellSlices(arena, orig_body);
        const new_slices = try Helpers.findCellSlices(arena, after_body);

        switch (mode_pick) {
            0 => {
                try testing.expectEqual(n_cells, new_dom.len);
                try testing.expectEqual(n_cells, new_slices.len);
                for (0..n_cells) |i| {
                    if (i == expected_target_idx) {
                        try testing.expectEqualStrings(new_src, try Helpers.valueToSource(arena, new_dom[i]));
                        const want_type = if (pass_ctype) new_ctype else old_dom[i].object.get("cell_type").?.string;
                        try testing.expectEqualStrings(want_type, new_dom[i].object.get("cell_type").?.string);
                        try testing.expectEqual(old_dom[i].object.get("outputs") != null, new_dom[i].object.get("outputs") != null);
                        try testing.expectEqual(old_dom[i].object.get("execution_count") != null, new_dom[i].object.get("execution_count") != null);
                    } else {
                        try testing.expectEqualStrings(old_slices[i], new_slices[i]);
                    }
                }
            },
            1 => {
                try testing.expectEqual(n_cells + 1, new_dom.len);
                try testing.expectEqual(n_cells + 1, new_slices.len);
                try testing.expectEqualStrings(new_src, try Helpers.valueToSource(arena, new_dom[expected_target_idx]));
                try testing.expectEqualStrings(new_ctype, new_dom[expected_target_idx].object.get("cell_type").?.string);
                if (minor <= 4) {
                    try testing.expect(new_dom[expected_target_idx].object.get("id") == null);
                } else {
                    try testing.expect(new_dom[expected_target_idx].object.get("id") != null);
                }
                for (0..n_cells) |i| {
                    const ni = if (i < expected_target_idx) i else i + 1;
                    try testing.expectEqualStrings(old_slices[i], new_slices[ni]);
                }
            },
            else => {
                try testing.expectEqual(n_cells - 1, new_dom.len);
                try testing.expectEqual(n_cells - 1, new_slices.len);
                for (0..n_cells) |i| {
                    if (i == expected_target_idx) continue;
                    const ni = if (i < expected_target_idx) i else i - 1;
                    try testing.expectEqualStrings(old_slices[i], new_slices[ni]);
                }
            },
        }
    }
}

fn corruptInvalidJson(alloc: std.mem.Allocator, bytes: []u8) error{OutOfMemory}![]u8 {
    _ = bytes;
    return alloc.dupe(u8, "{not valid json");
}

fn corruptOtherCell(alloc: std.mem.Allocator, bytes: []u8) error{OutOfMemory}![]u8 {
    const out = try alloc.dupe(u8, bytes);
    const pos = std.mem.indexOf(u8, out, "## Title") orelse return out;
    out[pos] = 'X';
    return out;
}

test "NotebookEdit: self-check rejects corrupted output without modifying original file" {
    const a = testing.allocator;
    var p_buf: [512]u8 = undefined;
    const p = tt.path(&p_buf, "nbedit-selfcheck.ipynb");
    defer pfs.unlinkPath(p.ptr) catch {};
    try writeNb(p, SAMPLE_NB);

    const args = try std.json.Stringify.valueAlloc(a, .{ .notebook_path = p, .cell_id = "c1", .new_source = "x = 99" }, .{});
    defer a.free(args);

    for ([_]*const fn (std.mem.Allocator, []u8) error{OutOfMemory}![]u8{ corruptInvalidJson, corruptOtherCell }) |hook| {
        var detail: ?[]const u8 = null;
        defer if (detail) |d| a.free(d);
        const ctx: ToolContext = .{ .allocator = a, .error_detail = &detail };
        corrupt_output_for_test = hook;
        defer corrupt_output_for_test = null;
        try testing.expectError(error.NotebookEditSelfCheckFailed, execute(&ctx, args));
        try testing.expect(detail != null);
        try testing.expect(std.mem.indexOf(u8, detail.?, "file was not modified") != null);
        const unchanged = try readFile(&ctx, a, p);
        defer a.free(unchanged);
        try testing.expectEqualStrings(SAMPLE_NB, unchanged);
    }
}
