const std = @import("std");
const util_json = @import("metacodes-base").util.json;
const AbortSignal = @import("metacodes-base").util.abort.AbortSignal;
const log = @import("metacodes-base").util.log;
const util_time = @import("metacodes-base").util.time;
const error_class = @import("error_class.zig");
const model_error = @import("model_error.zig");
const reasoning_item = @import("request.zig").reasoning_item;

/// Maximum accepted SSE line size. Tool input deltas can legitimately be much
/// larger than the transport reader buffer, but a peer-controlled line must
/// still have a hard bound so a missing newline cannot grow memory forever.
pub const MAX_SSE_LINE_BYTES: usize = 16 * 1024 * 1024;

/// SSE 行解析：提取 `data:` 之后的 JSON payload；非 data 行与空 payload 返回 null。
pub const SseParser = struct {
    pub fn parseLine(_: *SseParser, line: []const u8) ?[]const u8 {
        const trimmed = std.mem.trim(u8, line, " \r\n");
        const value = fieldValue(trimmed, "data") orelse return null;
        return if (value.len == 0) null else value;
    }

    fn fieldValue(line: []const u8, name: []const u8) ?[]const u8 {
        if (line.len <= name.len or !std.mem.startsWith(u8, line, name) or line[name.len] != ':') return null;
        const value = line[name.len + 1 ..];
        return if (std.mem.startsWith(u8, value, " ")) value[1..] else value;
    }
};

pub fn takeSseLine(
    allocator: std.mem.Allocator,
    reader: *std.Io.Reader,
    overflow: *std.ArrayList(u8),
) error{ StreamTooLong, ReadFailed, OutOfMemory }!?[]const u8 {
    const short = reader.takeDelimiter('\n') catch |err| switch (err) {
        error.ReadFailed => return error.ReadFailed,
        error.StreamTooLong => {
            overflow.clearRetainingCapacity();
            var writer: std.Io.Writer.Allocating = .fromArrayList(allocator, overflow);
            const streamed = reader.streamDelimiterLimit(&writer.writer, '\n', .limited(MAX_SSE_LINE_BYTES + 1));
            overflow.* = writer.toArrayList();
            const len = streamed catch |stream_err| return switch (stream_err) {
                error.StreamTooLong => error.StreamTooLong,
                error.ReadFailed => error.ReadFailed,
                error.WriteFailed => error.OutOfMemory,
            };
            if (reader.bufferedLen() > 0) reader.toss(1);
            if (len > MAX_SSE_LINE_BYTES) return error.StreamTooLong;
            return overflow.items;
        },
    };
    const line = short orelse return null;
    if (line.len > MAX_SSE_LINE_BYTES) return error.StreamTooLong;
    return line;
}

pub const SseEventAssembler = struct {
    buffer: std.ArrayList(u8) = .empty,
    nesting: JsonNesting = .{},
    delivered: bool = false,

    pub fn deinit(self: *SseEventAssembler, allocator: std.mem.Allocator) void {
        self.buffer.deinit(allocator);
    }

    pub fn push(
        self: *SseEventAssembler,
        allocator: std.mem.Allocator,
        line: []const u8,
    ) error{ StreamTooLong, OutOfMemory }!?[]const u8 {
        if (self.delivered) {
            self.buffer.clearRetainingCapacity();
            self.delivered = false;
        }
        if (std.mem.trim(u8, line, " \r\n").len == 0) return self.deliver();
        const value = dataValue(line) orelse return null;
        if (self.buffer.items.len == 0) {
            const single = std.mem.trim(u8, value, " ");
            if (single.len == 0) return null;
            if (single[0] != '{' and single[0] != '[') return single;
            self.nesting = .{};
            self.nesting.feed(value);
            if (self.nesting.closed) return single;
            try self.buffer.appendSlice(allocator, value);
            return null;
        }
        if (self.buffer.items.len + 1 + value.len > MAX_SSE_LINE_BYTES) return error.StreamTooLong;
        const start = self.buffer.items.len;
        try self.buffer.ensureUnusedCapacity(allocator, 1 + value.len);
        self.buffer.appendAssumeCapacity('\n');
        self.buffer.appendSliceAssumeCapacity(value);
        self.nesting.feed(self.buffer.items[start..]);
        return if (self.nesting.closed) self.deliver() else null;
    }

    fn deliver(self: *SseEventAssembler) ?[]const u8 {
        if (self.buffer.items.len == 0) return null;
        self.delivered = true;
        return self.buffer.items;
    }

    fn dataValue(line: []const u8) ?[]const u8 {
        const field = std.mem.trimEnd(u8, std.mem.trimStart(u8, line, " \r"), "\r\n");
        if (!std.mem.startsWith(u8, field, "data:")) return null;
        const value = field["data:".len..];
        return if (std.mem.startsWith(u8, value, " ")) value[1..] else value;
    }
};

const JsonNesting = struct {
    depth: usize = 0,
    in_string: bool = false,
    escaped: bool = false,
    closed: bool = false,

    fn feed(self: *JsonNesting, bytes: []const u8) void {
        for (bytes) |byte| {
            if (self.escaped) {
                self.escaped = false;
                continue;
            }
            if (self.in_string) {
                switch (byte) {
                    '\\' => self.escaped = true,
                    '"' => self.in_string = false,
                    else => {},
                }
                continue;
            }
            switch (byte) {
                '"' => self.in_string = true,
                '{', '[' => self.depth += 1,
                '}', ']' => {
                    self.depth -|= 1;
                    if (self.depth == 0) {
                        self.closed = true;
                        return;
                    }
                },
                else => {},
            }
        }
    }
};

pub const SseEventType = enum {
    message_start,
    content_block_start,
    content_block_delta,
    content_block_stop,
    message_delta,
    message_stop,
    ping,
    error_event,
    unknown,
};

/// 从 SSE data 行的 JSON 字符串中推断事件类型。
///
/// 真正解析 top-level 的 `"type"` 字段——跳过 nested object/array。
/// 原因：不同实现的 Anthropic proxy 返回的字段顺序不同：
///   - 官方：`{"type":"message_start","message":{...}}` —— type 在前
///   - napi 代理：`{"message":{"type":"message",...},"type":"message_start"}` —— type 在后
///   - content_block_start：`{"type":"content_block_start","content_block":{"type":"tool_use"}}` —— nested 同名
/// 用"找第一个"或"找最后一个"都会在某些情况出错，必须做真 depth-aware 解析。
pub fn parseEventType(data: []const u8) SseEventType {
    const type_value = findTopLevelStringField(data, "type") orelse return .unknown;
    if (std.mem.eql(u8, type_value, "message_start")) return .message_start;
    if (std.mem.eql(u8, type_value, "content_block_start")) return .content_block_start;
    if (std.mem.eql(u8, type_value, "content_block_delta")) return .content_block_delta;
    if (std.mem.eql(u8, type_value, "content_block_stop")) return .content_block_stop;
    if (std.mem.eql(u8, type_value, "message_delta")) return .message_delta;
    if (std.mem.eql(u8, type_value, "message_stop")) return .message_stop;
    if (std.mem.eql(u8, type_value, "ping")) return .ping;
    // Anthropic 错误以 data 帧形式到达:{"type":"error","error":{"type":"overloaded_error",...}}
    // 识别为 error_event,由 EventIterator 上抛明确 error(不再静默归 .unknown 跳过)。
    if (std.mem.eql(u8, type_value, "error")) return .error_event;
    return .unknown;
}

/// Return the closing quote for a JSON string whose content starts at
/// `content_start`. A quote closes the string only when preceded by an even
/// run of backslashes; the escaped-state machine implements that parity
/// without repeatedly scanning backwards.
fn jsonStringEnd(data: []const u8, content_start: usize) ?usize {
    var i = content_start;
    var escaped = false;
    while (i < data.len) : (i += 1) {
        const c = data[i];
        if (escaped) {
            escaped = false;
            continue;
        }
        if (c == '\\') {
            escaped = true;
            continue;
        }
        if (c == '"') return i;
    }
    return null;
}

fn isWhitespace(byte: u8) bool {
    return byte == ' ' or byte == '\t' or byte == '\n' or byte == '\r';
}

fn skipWhitespace(data: []const u8, from: usize) usize {
    var i = from;
    while (i < data.len and isWhitespace(data[i])) : (i += 1) {}
    return i;
}

/// 在 top-level object 中查找指定字段的 string 值。跳过嵌套 object/array 和字符串内部。
/// data 应以 `{` 开头；本函数只查 depth==1 的 key:value。
fn findTopLevelStringField(data: []const u8, field: []const u8) ?[]const u8 {
    var i = skipWhitespace(data, 0);
    if (i >= data.len or data[i] != '{') return null;
    i += 1;

    while (i < data.len) {
        // 跳空白 / 逗号
        while (i < data.len and (isWhitespace(data[i]) or data[i] == ',')) : (i += 1) {}
        if (i >= data.len or data[i] == '}') return null;

        // key：必须是字符串
        if (data[i] != '"') return null;
        i += 1;
        const key_start = i;
        i = jsonStringEnd(data, i) orelse return null;
        const key = data[key_start..i];
        i += 1; // 跳 closing "

        // 跳 : 和空白
        while (i < data.len and (isWhitespace(data[i]) or data[i] == ':')) : (i += 1) {}
        if (i >= data.len) return null;

        const is_target = std.mem.eql(u8, key, field);

        // value：四种可能——string / object / array / scalar(number/bool/null)
        switch (data[i]) {
            '"' => {
                i += 1;
                const v_start = i;
                i = jsonStringEnd(data, i) orelse return null;
                if (is_target) return data[v_start..i];
                i += 1;
            },
            '{', '[' => {
                if (is_target) return null; // 非 string value
                // 深度配对跳过
                const open = data[i];
                const close: u8 = if (open == '{') '}' else ']';
                var depth: i32 = 0;
                var in_str = false;
                var esc = false;
                while (i < data.len) : (i += 1) {
                    const c = data[i];
                    if (esc) {
                        esc = false;
                        continue;
                    }
                    if (c == '\\') {
                        esc = true;
                        continue;
                    }
                    if (c == '"') {
                        in_str = !in_str;
                        continue;
                    }
                    if (in_str) continue;
                    if (c == open) depth += 1;
                    if (c == close) {
                        depth -= 1;
                        if (depth == 0) {
                            i += 1;
                            break;
                        }
                    }
                }
            },
            else => {
                // scalar：读到 , 或 } 为止
                const v_start = i;
                while (i < data.len and data[i] != ',' and data[i] != '}') : (i += 1) {}
                if (is_target) return std.mem.trim(u8, data[v_start..i], " \t\r\n");
            },
        }
    }
    return null;
}

/// 工具调用的解析结果（id + name + partial input_json 片段）。
pub const ToolUseResult = struct {
    id: []const u8,
    name: []const u8,
    input_json: []const u8,
};

/// 从 content_block_delta 中提取文本增量（反转义后的 owned bytes，caller free）。
pub fn extractTextDelta(data: []const u8, allocator: std.mem.Allocator) !?[]u8 {
    return try util_json.unescapeString(rawTextDelta(data) orelse return null, allocator);
}

fn rawTextDelta(data: []const u8) ?[]const u8 {
    if (parseEventType(data) != .content_block_delta) return null;
    const delta_obj = findTopLevelObjectField(data, "delta") orelse return null;
    // Some older compatible providers omit delta.type. Preserve that accepted
    // shape when a top-level text field exists, while explicitly rejecting
    // typed thinking/input deltas.
    if (findTopLevelStringField(delta_obj, "type")) |delta_type| {
        if (!std.mem.eql(u8, delta_type, "text_delta")) return null;
    }
    return findTopLevelStringField(delta_obj, "text");
}

/// 从 content_block_delta 中提取 thinking 增量(Anthropic thinking_delta)。
/// 返回反转义后的 owned bytes(caller free)。非 thinking_delta → null。
pub fn extractThinkingDelta(data: []const u8, allocator: std.mem.Allocator) !?[]u8 {
    return try util_json.unescapeString(rawThinkingDelta(data) orelse return null, allocator);
}

fn rawThinkingDelta(data: []const u8) ?[]const u8 {
    if (parseEventType(data) != .content_block_delta) return null;
    const delta_obj = findTopLevelObjectField(data, "delta") orelse return null;
    const delta_type = findTopLevelStringField(delta_obj, "type") orelse return null;
    if (!std.mem.eql(u8, delta_type, "thinking_delta")) return null;
    return findTopLevelStringField(delta_obj, "thinking");
}

/// 从 content_block_delta 中提取 tool_use 的 input_json_delta.partial_json 片段。
/// partial_json 是 JSON 字符串内部的原始转义形态（可能半个 key / 半个 value）；返回
/// 借 data 的 slice（不 allocate，不 unescape）；调用方累加到 buffer 最后再一起反转义/解析。
pub fn extractInputJsonDelta(data: []const u8) ?[]const u8 {
    if (parseEventType(data) != .content_block_delta) return null;
    const delta_obj = findTopLevelObjectField(data, "delta") orelse return null;
    const delta_type = findTopLevelStringField(delta_obj, "type") orelse return null;
    if (!std.mem.eql(u8, delta_type, "input_json_delta")) return null;
    return findTopLevelStringField(delta_obj, "partial_json");
}
///
/// 真解析：先用 `findTopLevelObjectField` 拿 outer 的 `content_block` 对象（不依赖字段顺序），
/// 再在其中查 type/id/name/input。这样 napi 代理之类字段乱序的返回也能 parse。
pub fn extractToolUse(data: []const u8) ?ToolUseResult {
    if (parseEventType(data) != .content_block_start) return null;

    const block = findTopLevelObjectField(data, "content_block") orelse return null;

    // content_block.type 必须是 "tool_use"
    const block_type = findTopLevelStringField(block, "type") orelse return null;
    if (!std.mem.eql(u8, block_type, "tool_use")) return null;

    const id = findTopLevelStringField(block, "id") orelse return null;
    const name = findTopLevelStringField(block, "name") orelse return null;

    // input 是 object（初始通常空 {}，真实参数通过后续 input_json_delta 累加）。
    // 这里返回的是 content_block 内的 `input` object 片段；消费方通过
    // input_json_delta 事件拼出真正的参数 JSON。
    const input_json = findTopLevelObjectFieldRaw(block, "input") orelse "{}";

    return ToolUseResult{ .id = id, .name = name, .input_json = input_json };
}

/// 服务端工具调用（web_search 等）的初始块。Anthropic 的 server tool 由 API 侧执行，
/// 我们只需把"模型发起搜索"这件事让本地知道——比如让 transcript / UI 显示。
/// 区别于 tool_use：server_tool_use 的 input 在 content_block_start 就已完整（无 input_json_delta）。
pub const ServerToolUseInfo = struct { name: []const u8, query: []const u8 };

pub fn extractServerToolUse(data: []const u8) ?ServerToolUseInfo {
    if (parseEventType(data) != .content_block_start) return null;
    const block = findTopLevelObjectField(data, "content_block") orelse return null;
    const block_type = findTopLevelStringField(block, "type") orelse return null;
    if (!std.mem.eql(u8, block_type, "server_tool_use")) return null;
    const name = findTopLevelStringField(block, "name") orelse return null;
    const input = findTopLevelObjectFieldRaw(block, "input") orelse "{}";
    const query = findTopLevelStringField(input, "query") orelse "";
    return .{ .name = name, .query = query };
}

/// 服务端工具结果块（web_search_tool_result）。content 是结果数组。
/// 返回 raw content array 字符串(借用 data)；调用方按需解析 title/url。
pub const ServerToolResultInfo = struct { content_array_raw: []const u8 };

pub fn extractServerToolResult(data: []const u8) ?ServerToolResultInfo {
    if (parseEventType(data) != .content_block_start) return null;
    const block = findTopLevelObjectField(data, "content_block") orelse return null;
    const block_type = findTopLevelStringField(block, "type") orelse return null;
    if (!std.mem.eql(u8, block_type, "web_search_tool_result")) return null;
    // content 可能是 array 或 error object；我们只处理 array 形态
    const arr = findTopLevelArrayFieldRaw(block, "content") orelse return null;
    return .{ .content_array_raw = arr };
}

/// 把 web_search_tool_result 的 content 数组渲染成可读多行文本。
/// 输入是 `[{"type":"web_search_result","title":"...","url":"..."}, ...]`。
/// 返回 owned text 形如 `\n[Web search: 3 results]\n  • Title — https://...\n...`。
/// 不严格 parse JSON——按字段名 scan,容错性优先。
pub fn renderWebSearchResults(allocator: std.mem.Allocator, content_array: []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    var count: usize = 0;

    // 遍历数组里的每个 object。findTopLevelObjectFieldRaw 不适用（不是 object）；
    // 用简单状态机找每个 top-level {...}。
    var depth: i32 = 0;
    var in_str = false;
    var escaped = false;
    var obj_start: ?usize = null;
    var i: usize = 0;
    var items_buf: std.ArrayList(u8) = .empty;
    defer items_buf.deinit(allocator);

    while (i < content_array.len) : (i += 1) {
        const c = content_array[i];
        if (escaped) {
            escaped = false;
            continue;
        }
        if (c == '\\') {
            escaped = true;
            continue;
        }
        if (c == '"') {
            in_str = !in_str;
            continue;
        }
        if (in_str) continue;
        if (c == '{') {
            if (depth == 0) obj_start = i;
            depth += 1;
        } else if (c == '}') {
            depth -= 1;
            if (depth == 0) {
                const obj = content_array[obj_start.? .. i + 1];
                const title = findTopLevelStringField(obj, "title") orelse "(no title)";
                const url = findTopLevelStringField(obj, "url") orelse "(no url)";
                var line_buf: [2048]u8 = undefined;
                const line = std.fmt.bufPrint(&line_buf, "  - {s} — {s}\n", .{ title, url }) catch "  - (line too long)\n";
                try items_buf.appendSlice(allocator, line);
                count += 1;
                obj_start = null;
            }
        }
    }

    // count==0:后端(代理)只把结果喂给模型、不透传原始数组(content:[])——此时
    // 渲染 "0 results" 是误导(实际有结果,模型据此作答)。直接返回空,不打噪音行。
    if (count == 0) return try allocator.dupe(u8, "");

    try out.writer.print("\n[Web search: {d} result{s}]\n", .{ count, if (count == 1) @as([]const u8, "") else @as([]const u8, "s") });
    try out.writer.writeAll(items_buf.items);
    return try out.toOwnedSlice();
}

/// 同 findTopLevelObjectFieldRaw 但找 array `[...]`。
fn findTopLevelArrayFieldRaw(data: []const u8, field: []const u8) ?[]const u8 {
    var i = skipWhitespace(data, 0);
    if (i >= data.len or data[i] != '{') return null;
    i += 1;
    while (i < data.len) {
        while (i < data.len and (isWhitespace(data[i]) or data[i] == ',')) : (i += 1) {}
        if (i >= data.len or data[i] == '}') return null;
        if (data[i] != '"') return null;
        i += 1;
        const k_start = i;
        i = jsonStringEnd(data, i) orelse return null;
        const k = data[k_start..i];
        i += 1;
        while (i < data.len and (isWhitespace(data[i]) or data[i] == ':')) : (i += 1) {}
        if (i >= data.len) return null;
        const match = std.mem.eql(u8, k, field);
        if (data[i] == '[' and match) {
            // 找匹配的 ]
            const start = i;
            var depth: i32 = 0;
            var in_str = false;
            var escaped = false;
            while (i < data.len) : (i += 1) {
                const c = data[i];
                if (escaped) {
                    escaped = false;
                    continue;
                }
                if (c == '\\') {
                    escaped = true;
                    continue;
                }
                if (c == '"') {
                    in_str = !in_str;
                    continue;
                }
                if (in_str) continue;
                if (c == '[') depth += 1;
                if (c == ']') {
                    depth -= 1;
                    if (depth == 0) return data[start .. i + 1];
                }
            }
            return null;
        }
        // skip value（字符串 / 对象 / 数组 / 字面量）
        i = skipJsonValue(data, i);
    }
    return null;
}

fn skipJsonValue(data: []const u8, start: usize) usize {
    var i = start;
    if (i >= data.len) return i;
    const c = data[i];
    if (c == '"') {
        i += 1;
        const end = jsonStringEnd(data, i) orelse return data.len;
        return end + 1;
    }
    if (c == '{' or c == '[') {
        const open = c;
        const close: u8 = if (open == '{') '}' else ']';
        var depth: i32 = 1;
        i += 1;
        var in_str = false;
        var escaped = false;
        while (i < data.len and depth > 0) : (i += 1) {
            const ch = data[i];
            if (escaped) {
                escaped = false;
                continue;
            }
            if (ch == '\\') {
                escaped = true;
                continue;
            }
            if (ch == '"') {
                in_str = !in_str;
                continue;
            }
            if (in_str) continue;
            if (ch == open) depth += 1;
            if (ch == close) depth -= 1;
        }
        return i;
    }
    // literal / number
    while (i < data.len and data[i] != ',' and data[i] != '}' and data[i] != ']') : (i += 1) {}
    return i;
}

/// 找 top-level 字段的 object value，返回完整 `{...}` 片段（借 data）；非 object 返 null。
fn findTopLevelObjectField(data: []const u8, field: []const u8) ?[]const u8 {
    return findTopLevelObjectFieldRaw(data, field);
}

fn findTopLevelObjectFieldRaw(data: []const u8, field: []const u8) ?[]const u8 {
    var i = skipWhitespace(data, 0);
    if (i >= data.len or data[i] != '{') return null;
    i += 1;

    while (i < data.len) {
        while (i < data.len and (isWhitespace(data[i]) or data[i] == ',')) : (i += 1) {}
        if (i >= data.len or data[i] == '}') return null;

        if (data[i] != '"') return null;
        i += 1;
        const key_start = i;
        i = jsonStringEnd(data, i) orelse return null;
        const key = data[key_start..i];
        i += 1;

        while (i < data.len and (isWhitespace(data[i]) or data[i] == ':')) : (i += 1) {}
        if (i >= data.len) return null;

        const is_target = std.mem.eql(u8, key, field);

        switch (data[i]) {
            '{', '[' => {
                const open = data[i];
                const close: u8 = if (open == '{') '}' else ']';
                const v_start = i;
                var depth: i32 = 0;
                var in_str = false;
                var esc = false;
                while (i < data.len) : (i += 1) {
                    const c = data[i];
                    if (esc) {
                        esc = false;
                        continue;
                    }
                    if (c == '\\') {
                        esc = true;
                        continue;
                    }
                    if (c == '"') {
                        in_str = !in_str;
                        continue;
                    }
                    if (in_str) continue;
                    if (c == open) depth += 1;
                    if (c == close) {
                        depth -= 1;
                        if (depth == 0) {
                            i += 1;
                            break;
                        }
                    }
                }
                if (is_target) return data[v_start..i];
            },
            '"' => {
                // 不匹配（本函数只返回 object/array 值）——跳过这个 string
                i += 1;
                i = (jsonStringEnd(data, i) orelse return null) + 1;
            },
            else => {
                // scalar — 跳
                while (i < data.len and data[i] != ',' and data[i] != '}') : (i += 1) {}
            },
        }
    }
    return null;
}

test "SseParser.parseLine valid" {
    var p = SseParser{};
    try std.testing.expectEqualStrings("{}", p.parseLine("data: {}").?);
    try std.testing.expectEqualStrings("{\"x\":1}", p.parseLine("data: {\"x\":1}").?);
}

test "SseParser.parseLine non-data returns null" {
    var p = SseParser{};
    try std.testing.expect(p.parseLine("event: foo") == null);
    try std.testing.expect(p.parseLine("not data") == null);
}

test "SseParser.parseLine empty data returns null" {
    var p = SseParser{};
    try std.testing.expect(p.parseLine("data: ") == null);
}

test "SseParser.parseLine accepts data without a space after the colon" {
    var p = SseParser{};
    try std.testing.expectEqualStrings("{}", p.parseLine("data:{}").?);
    try std.testing.expectEqualStrings("{\"x\":1}", p.parseLine("data:{\"x\":1}\r\n").?);
    try std.testing.expectEqualStrings(" {}", p.parseLine("data:  {}").?);
    try std.testing.expect(p.parseLine("data:") == null);
    try std.testing.expect(p.parseLine("data") == null);
    try std.testing.expect(p.parseLine("database: {}") == null);
}

test "parseEventType message_start" {
    try std.testing.expect(parseEventType("{\"type\":\"message_start\"}") == .message_start);
}

test "parseEventType content_block_delta" {
    try std.testing.expect(parseEventType("{\"type\":\"content_block_delta\",\"text\":\"hi\"}") == .content_block_delta);
}

test "parseEventType ping" {
    try std.testing.expect(parseEventType("{\"type\":\"ping\"}") == .ping);
}

test "parseEventType unknown" {
    try std.testing.expect(parseEventType("{\"type\":\"foo\"}") == .unknown);
}

test "extractTextDelta basic" {
    const data = "{\"type\":\"content_block_delta\",\"delta\":{\"type\":\"text_delta\",\"text\":\"hello\"}}";
    const r = (try extractTextDelta(data, std.testing.allocator)).?;
    defer std.testing.allocator.free(r);
    try std.testing.expectEqualStrings("hello", r);
}

test "extractTextDelta with escape" {
    const data = "{\"type\":\"content_block_delta\",\"delta\":{\"type\":\"text_delta\",\"text\":\"a\\nb\"}}";
    const r = (try extractTextDelta(data, std.testing.allocator)).?;
    defer std.testing.allocator.free(r);
    try std.testing.expectEqualStrings("a\nb", r);
}

test "JSON string scanner handles backslash parity and escaped quotes" {
    const cases = [_]struct { encoded: []const u8, expected: []const u8 }{
        .{
            .encoded =
            \\{"type":"content_block_delta","delta":{"type":"text_delta","text":"tail\\"}}
            ,
            .expected = "tail\\",
        },
        .{
            .encoded =
            \\{"type":"content_block_delta","delta":{"type":"text_delta","text":"tail\\\\"}}
            ,
            .expected = "tail\\\\",
        },
        .{
            .encoded =
            \\{"type":"content_block_delta","delta":{"type":"text_delta","text":"C:\\temp\\"}}
            ,
            .expected = "C:\\temp\\",
        },
        .{
            .encoded =
            \\{"type":"content_block_delta","delta":{"type":"text_delta","text":"say \"hi\""}}
            ,
            .expected = "say \"hi\"",
        },
    };
    for (cases) |case| {
        const actual = (try extractTextDelta(case.encoded, std.testing.allocator)).?;
        defer std.testing.allocator.free(actual);
        try std.testing.expectEqualStrings(case.expected, actual);
    }
}

test "input_json_delta chunk may end with a backslash" {
    const data =
        \\{"type":"content_block_delta","delta":{"type":"input_json_delta","partial_json":"tail\\"}}
    ;
    try std.testing.expectEqualStrings("tail\\\\", extractInputJsonDelta(data).?);
}

test "extractTextDelta accepts proxy whitespace and reordered fields" {
    const data = "{\"delta\": {\"text\": \"proxy text\", \"type\": \"text_delta\"}, \"index\": 2, \"type\": \"content_block_delta\"}";
    const r = (try extractTextDelta(data, std.testing.allocator)).?;
    defer std.testing.allocator.free(r);
    try std.testing.expectEqualStrings("proxy text", r);
}

test "extractTextDelta rejects thinking_delta" {
    const data = "{\"type\": \"content_block_delta\", \"delta\": {\"type\": \"thinking_delta\", \"thinking\": \"secret\"}}";
    try std.testing.expect(try extractTextDelta(data, std.testing.allocator) == null);
}

test "extractTextDelta no delta returns null" {
    try std.testing.expect(try extractTextDelta("{\"type\":\"message_stop\"}", std.testing.allocator) == null);
}

test "extractToolUse basic" {
    const data = "{\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"tool_use\",\"id\":\"tool_1\",\"name\":\"bash\",\"input\":{\"cmd\":\"ls\"}}}";
    const tu = extractToolUse(data).?;
    try std.testing.expectEqualStrings("tool_1", tu.id);
    try std.testing.expectEqualStrings("bash", tu.name);
}

test "extractToolUse non-tool-use returns null" {
    try std.testing.expect(extractToolUse("{\"type\":\"message_start\"}") == null);
}

test "SseParser handles multiple data lines" {
    var p = SseParser{};
    try std.testing.expectEqualStrings("{\"a\":1}", p.parseLine("data: {\"a\":1}\n").?);
    try std.testing.expectEqualStrings("{\"b\":2}", p.parseLine("data: {\"b\":2}").?);
}

test "parseEventType with multi-field JSON (outer type first)" {
    // Anthropic SSE: outer type 在 object 开头
    try std.testing.expect(parseEventType("{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"text\":\"hi\"}}") == .content_block_delta);
}

test "parseEventType content_block_start with nested tool_use" {
    // 嵌套 content_block.type=tool_use 不应影响外层事件类型识别
    try std.testing.expect(parseEventType("{\"type\":\"content_block_start\",\"content_block\":{\"type\":\"tool_use\",\"id\":\"t1\"}}") == .content_block_start);
}

test "parseEventType message_start with nested message.type (outer at end)" {
    // napi 代理返回：outer type 在末尾，nested message.type 在前
    const data = "{\"message\":{\"content\":[],\"id\":\"x\",\"model\":\"y\",\"role\":\"assistant\",\"type\":\"message\"},\"type\":\"message_start\"}";
    try std.testing.expect(parseEventType(data) == .message_start);
}

test "parseEventType content_block_delta with nested delta.type" {
    // content_block_delta 的 delta 对象里 type=text_delta 不应干扰
    const data = "{\"delta\":{\"text\":\"hi\",\"type\":\"text_delta\"},\"index\":0,\"type\":\"content_block_delta\"}";
    try std.testing.expect(parseEventType(data) == .content_block_delta);
}

test "parseEventType official-style content_block_delta (outer at front)" {
    const data = "{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"x\"}}";
    try std.testing.expect(parseEventType(data) == .content_block_delta);
}

test "parseEventType on malformed JSON returns unknown" {
    try std.testing.expect(parseEventType("garbage") == .unknown);
    try std.testing.expect(parseEventType("{}") == .unknown);
}

test "extractTextDelta on empty text" {
    const data = "{\"type\":\"content_block_delta\",\"delta\":{\"type\":\"text_delta\",\"text\":\"\"}}";
    const r = (try extractTextDelta(data, std.testing.allocator)).?;
    defer std.testing.allocator.free(r);
    try std.testing.expectEqualStrings("", r);
}

test "extractToolUse preserves input JSON structure" {
    const data = "{\"type\":\"content_block_start\",\"content_block\":{\"type\":\"tool_use\",\"id\":\"t1\",\"name\":\"Bash\",\"input\":{\"command\":\"ls\",\"timeout\":100}}}";
    const tu = extractToolUse(data).?;
    try std.testing.expectEqualStrings("t1", tu.id);
    try std.testing.expectEqualStrings("Bash", tu.name);
    try std.testing.expect(std.mem.indexOf(u8, tu.input_json, "\"command\"") != null);
}

// ============================================================================
// EventIterator — 真流式 SSE 事件解析器（M1.3）
//
// 基于 std.Io.Reader.takeDelimiter('\n') 逐行消费，不需要手工 line buffer。
// 每次 next() 检查 abort；message_stop 返回 .done，之后返回 null。EOF 只有在流已报告
// stop_reason 时才算收尾(返回 null)，否则是 error.StreamIncomplete(见 next 的 EOF 分支)。
//
// 调用方负责 Event.deinit 释放 text_delta 之类的分配结果。
// ============================================================================

pub const Event = union(enum) {
    /// 来自 content_block_delta 的文本增量；owned bytes（caller free）
    text_delta: []u8,
    /// 来自 content_block_delta 的思考增量(Anthropic thinking_delta);owned bytes(caller free)
    thinking_delta: []u8,
    /// 来自 content_block_start 的工具调用初始信息；内部字段借用自 reader buffer
    /// —— 调用方若要跨 next() 保留，必须 dupe
    tool_use_start: ToolUseResult,
    /// web_search_tool_result 块(server tool 两阶段的第二段)。
    /// - ui_text:`⏺ Web Search(...) ⎿ Did 1 search` UI 装饰(主对话直接打印,对齐 cc TUI)。
    /// - content_json:web_search_tool_result 的原始 content 数组(title/url);
    ///   子请求(web_search.zig)据此做结构化解析。注:metask 后端常 `[]`(不透传)。
    /// 两字段都 owned，caller free。
    web_search_result: WebSearchResultEvent,
    /// web_search 的 server_tool_use 阶段:query 解析完成(对齐 cc query_update)。
    /// 子请求(web_search.zig)据此 reportProgress(.query_update) 刷新 TUI 第二行
    /// `Searching: <query>`。owned,caller free。
    web_search_query: []u8,
    reasoning_item: []u8,
    /// 用量统计（来自 message_start 或 message_delta 的 usage 字段）；数值不拥有资源
    usage: UsageDelta,
    /// 结束信号
    done: void,

    pub fn deinit(self: Event, allocator: std.mem.Allocator) void {
        switch (self) {
            .text_delta, .thinking_delta => |b| allocator.free(b),
            .tool_use_start => |tu| {
                allocator.free(tu.id);
                allocator.free(tu.name);
                allocator.free(tu.input_json);
            },
            .web_search_result => |w| {
                allocator.free(w.ui_text);
                allocator.free(w.content_json);
            },
            .web_search_query => |q| allocator.free(q),
            .reasoning_item => |json| allocator.free(json),
            .usage, .done => {},
        }
    }
};

pub const WebSearchResultEvent = struct {
    ui_text: []u8, // owned
    content_json: []u8, // owned(原始 content 数组字符串,可能为 "[]")
};

pub const UsageDelta = @import("metacodes-base").util.token_counts.UsageDelta;

pub const UsageReport = struct {
    input_tokens: u64 = 0,
    output_tokens: u64 = 0,
    cache_read_input_tokens: u64 = 0,
    cache_creation_input_tokens: u64 = 0,
};

pub const UsagePatch = struct {
    input_tokens: ?u64 = null,
    output_tokens: ?u64 = null,
    cache_read_input_tokens: ?u64 = null,
    cache_creation_input_tokens: ?u64 = null,
};

pub const UsageReportCursor = struct {
    seen: UsageReport = .{},
    reported: bool = false,
    emitted: bool = false,

    pub fn record(self: *UsageReportCursor, report: UsageReport) void {
        self.seen = report;
        self.reported = true;
    }

    pub fn merge(self: *UsageReportCursor, patch: UsagePatch) void {
        if (patch.input_tokens) |v| self.seen.input_tokens = v;
        if (patch.output_tokens) |v| self.seen.output_tokens = v;
        if (patch.cache_read_input_tokens) |v| self.seen.cache_read_input_tokens = v;
        if (patch.cache_creation_input_tokens) |v| self.seen.cache_creation_input_tokens = v;
        self.reported = true;
    }

    pub fn finish(self: *UsageReportCursor) ?UsageDelta {
        if (!self.reported or self.emitted) return null;
        self.emitted = true;
        return .{
            .input_tokens = self.seen.input_tokens,
            .output_tokens = self.seen.output_tokens,
            .cache_read_input_tokens = self.seen.cache_read_input_tokens,
            .cache_creation_input_tokens = self.seen.cache_creation_input_tokens,
        };
    }
};

fn parseOptionalIntField(obj: []const u8, field: []const u8) ?u64 {
    const raw = util_json.topLevelField(obj, field) orelse return null;
    return std.fmt.parseInt(u64, raw, 10) catch null;
}

fn parseUsagePatch(obj: []const u8) UsagePatch {
    return .{
        .input_tokens = parseOptionalIntField(obj, "input_tokens"),
        .output_tokens = parseOptionalIntField(obj, "output_tokens"),
        .cache_read_input_tokens = parseOptionalIntField(obj, "cache_read_input_tokens"),
        .cache_creation_input_tokens = parseOptionalIntField(obj, "cache_creation_input_tokens"),
    };
}

/// API 报告的 stop_reason(message_delta.delta.stop_reason)。
pub const StopReason = enum {
    unknown,
    end_turn,
    tool_use,
    max_tokens,
    stop_sequence,
    pause_turn,
    refusal,
    content_filtered,
    context_window_exceeded,
    malformed_tool_call,
    cancelled,
    malformed_output,

    pub fn fromStr(s: []const u8) StopReason {
        if (std.mem.eql(u8, s, "end_turn")) return .end_turn;
        if (std.mem.eql(u8, s, "tool_use")) return .tool_use;
        if (std.mem.eql(u8, s, "max_tokens")) return .max_tokens;
        if (std.mem.eql(u8, s, "stop_sequence")) return .stop_sequence;
        if (std.mem.eql(u8, s, "pause_turn")) return .pause_turn;
        if (std.mem.eql(u8, s, "refusal")) return .refusal;
        if (std.mem.eql(u8, s, "content_filter") or std.mem.eql(u8, s, "content_filtered")) return .content_filtered;
        if (std.mem.eql(u8, s, "model_context_window_exceeded")) return .context_window_exceeded;
        return .unknown;
    }

    pub fn isAbnormalTerminal(self: StopReason) bool {
        return switch (self) {
            .pause_turn,
            .refusal,
            .content_filtered,
            .context_window_exceeded,
            .malformed_tool_call,
            .cancelled,
            .malformed_output,
            => true,
            .unknown, .end_turn, .tool_use, .max_tokens, .stop_sequence => false,
        };
    }
};

// ── 中立流式响应契约(多 Provider 重构)──────────────────────────────────────
// 这些类型从 client.zig 下沉到中立层(api/stream.zig),让 provider.zig 只 import 本文件
// (叶子,无循环依赖)即可定义非 generic 的 Provider 接口。client.zig re-export 它们保持兼容。

/// 流式事件(provider 无关)。各 provider 的解析路径把自家 SSE 翻译成它。
/// 注:与内部 Event 同形,差别仅 text 字段名(StreamResponse.next 做 text_delta→text 映射)。
pub const StreamEvent = union(enum) {
    text: []u8,
    /// 思考过程内容(Anthropic thinking_delta / OpenAI reasoning_content)。
    /// 与 text 分离:不混入最终回答,UI 可折叠显示;多轮 preserved thinking 回传需要它。
    thinking: []u8,
    tool_use_start: ToolUseResult,
    web_search_result: WebSearchResultEvent,
    web_search_query: []u8,
    /// Provider 私有的推理续传项(issue #23):OpenAI Responses 的 `reasoning`
    /// output item,原样 JSON。**不是可展示文本**——消费者只负责按序存进
    /// assistant 消息,供下一次同模型请求逐字节回传。owned,消费者释放。
    reasoning_item: []u8,
    usage: UsageDelta,
    done: void,
};

/// 非流式响应(provider 无关)。
pub const ToolCallResult = struct {
    id: []const u8 = "",
    name: []const u8 = "",
    input: []const u8 = "",
};
pub const ApiResponse = struct {
    content: []const u8 = "",
    stop_reason: ?[]const u8 = null,
    tool_calls: []const ToolCallResult = &.{},
    /// Provider-assigned request id, borrowed from the response metadata.
    server_request_id: []const u8 = "",
};

/// 中立的流式响应句柄(type-erased vtable)。Provider.sendStream 返回它——接口里**不出现**
/// 任何 provider 具体类型,故 Provider 无需 generic、无循环依赖。各 provider 的具体 StreamResponse
/// (Anthropic 的 EventIterator / 未来 OpenAI 的解析器)各自实现 handle()→StreamHandle。
///
/// **借用契约**:handle 的 ctx 借用底层 StreamResponse;底层必须比 handle 活得久(同步消费)。
pub const StreamHandle = struct {
    ctx: *anyopaque,
    /// 本次请求里以**占位文本**发出(模型看不到图)的图像 tool_result 的 tool_use_id——
    /// 序列化器的实际报告,由具体客户端在序列化的同一时刻填写,agent_loop 的送达水位只认它,
    /// 绝不事后重算能力(运行时方言覆盖、并发 setModel、按 MIME 部分拒绝都只有序列化器知道)。
    /// null = 不知道(测试桩/未接线的包装器)→ 所有配对图片按未送达保守处理;空切片 = 全部
    /// 原生发出。切片由流对象拥有、随其 deinit 释放;元素借用请求消息里的 id 字节,只在
    /// agent_loop 紧接请求之后做送达判断时读取。
    image_placeholder_ids: ?[]const []const u8 = null,
    signed_thinking_sent: bool = false,
    nextFn: *const fn (ctx: *anyopaque) anyerror!?StreamEvent,
    deinitFn: *const fn (ctx: *anyopaque) void,
    stopReasonFn: *const fn (ctx: *anyopaque) StopReason,
    /// 本次请求的 RequestId(日志串联用)。**契约:每个 provider 实现必须在建连时生成一个有效
    /// RequestId 并经此暴露**——不可返回未初始化值(否则跨 provider 日志串联静默错乱)。
    requestIdFn: *const fn (ctx: *anyopaque) @import("metacodes-base").util.log.RequestId,
    /// Provider-assigned request id (for example Metask's
    /// `X-Metask-Request-Id`). Empty when a provider did not return one.
    serverRequestIdFn: *const fn (ctx: *anyopaque) []const u8 = emptyServerRequestId,
    httpStatusFn: *const fn (ctx: *anyopaque) u16 = emptyHttpStatus,
    retryAttemptFn: *const fn (ctx: *anyopaque) u32 = emptyRetryAttempt,
    contextWindowNumbersFn: *const fn (ctx: *anyopaque) error_class.ContextWindowNumbers = emptyContextWindowNumbers,
    /// Whether the response has begun a tool call, complete or not (#461).
    /// A tool call's arguments stream in pieces and reach the loop as one
    /// `tool_use_start` only when the block closes, so a stream that breaks
    /// off mid-arguments shows the loop nothing; only the parser knows the
    /// call had started. The default answers false: it suits a handle whose
    /// tool calls arrive whole (or never), which the loop sees itself.
    toolCallStartedFn: *const fn (ctx: *anyopaque) bool = noToolCallStarted,

    pub inline fn next(self: StreamHandle) anyerror!?StreamEvent {
        return self.nextFn(self.ctx);
    }
    pub inline fn deinit(self: StreamHandle) void {
        self.deinitFn(self.ctx);
    }
    pub inline fn stopReason(self: StreamHandle) StopReason {
        return self.stopReasonFn(self.ctx);
    }
    pub inline fn requestId(self: StreamHandle) @import("metacodes-base").util.log.RequestId {
        return self.requestIdFn(self.ctx);
    }
    pub inline fn serverRequestId(self: StreamHandle) []const u8 {
        return self.serverRequestIdFn(self.ctx);
    }
    pub inline fn httpStatus(self: StreamHandle) u16 {
        return self.httpStatusFn(self.ctx);
    }
    pub inline fn retryAttempt(self: StreamHandle) u32 {
        return self.retryAttemptFn(self.ctx);
    }
    /// Numbers carried by a mid-stream context-window-exceeded error frame.
    /// Empty for handles that never saw one (and for transports that do not
    /// implement the hook): the agent loop then falls back to observed sizes.
    pub inline fn contextWindowNumbers(self: StreamHandle) error_class.ContextWindowNumbers {
        return self.contextWindowNumbersFn(self.ctx);
    }
    pub inline fn toolCallStarted(self: StreamHandle) bool {
        return self.toolCallStartedFn(self.ctx);
    }
};

fn noToolCallStarted(_: *anyopaque) bool {
    return false;
}

fn emptyContextWindowNumbers(_: *anyopaque) error_class.ContextWindowNumbers {
    return .{};
}
fn emptyServerRequestId(_: *anyopaque) []const u8 {
    return "";
}
fn emptyHttpStatus(_: *anyopaque) u16 {
    return 0;
}
fn emptyRetryAttempt(_: *anyopaque) u32 {
    return 0;
}

/// Provider-neutral connect-retry boundary. Failure is reported immediately,
/// while the next intent is committed only after the delay and immediately
/// before the next physical request.
pub const RetryReporter = struct {
    state: *anyopaque,
    failedFn: *const fn (state: *anyopaque, attempt: u32, max: u32, delay_ms: u64) bool,
    beforeAttemptFn: *const fn (state: *anyopaque, attempt: u32, max: u32) bool,
    attempts_before: u32 = 0,
    physical_attempts_before: u32 = 0,
    failureFn: ?*const fn (state: *anyopaque, failure: []const u8) void = null,
    connect_budget_enabled: bool = false,
    connect_not_sent_failures_out: ?*u32 = null,

    pub fn failed(self: RetryReporter, attempt: u32, max: u32, delay_ms: u64) bool {
        return self.failedFn(self.state, attempt, max, delay_ms);
    }

    pub fn noteFailure(self: RetryReporter, failure: []const u8) void {
        if (self.failureFn) |note| note(self.state, failure);
    }

    pub fn beforeAttempt(self: RetryReporter, attempt: u32, max: u32) bool {
        return self.beforeAttemptFn(self.state, attempt, max);
    }
};

/// SSE 保活行:证明"网关连接活着",不证明"模型在产出"。空行/纯空白是帧分隔;`:` 开头是
/// SSE 规范的注释行(各类代理的 keep-alive);`event: ping` 与 `data: {"type":"ping"}` 是
/// Anthropic 风格的 ping(napi 网关每 15 秒一条)。别的任何行——尤其是 tool_use 参数的
/// `input_json_delta` 帧——都是进展。正文空闲时钟只由进展续命(见 liveness_reader.zig)。
pub fn isKeepaliveLine(line: []const u8) bool {
    return classifyLine(line) != .progress;
}

/// 流中途错误的名字约定(三个 provider client 共用,agent_loop 据此决定零产出兜底重发):
/// - `RequestFailed`:**只**表示连接在流中途断了(读失败,且不是取消、不是 stall 判定);
/// - `ApiError`:服务端在流里声明的失败(错误帧 / 顶层 `error` 对象 / `response.failed`);
/// - `StreamStalled` / `StreamIncomplete` / `ContextWindowExceeded` / `Aborted`:各有专名;
/// - 本地或解析类错误(`StreamTooLong`、`InvalidJson`、`OutOfMemory`…)保留原名。
/// 本函数把传输层读失败折成 `RequestFailed`,其余原样返回;调用方先排除取消与 stall。
pub fn midStreamReadError(err: anyerror) anyerror {
    return if (err == error.ReadFailed) error.RequestFailed else err;
}

test "midStreamReadError: a transport read failure is RequestFailed, a local failure keeps its name" {
    try std.testing.expectEqual(@as(anyerror, error.RequestFailed), midStreamReadError(error.ReadFailed));
    try std.testing.expectEqual(@as(anyerror, error.StreamTooLong), midStreamReadError(error.StreamTooLong));
    try std.testing.expectEqual(@as(anyerror, error.OutOfMemory), midStreamReadError(error.OutOfMemory));
}

/// What one SSE line says about the stream's liveness. A blank line only closes
/// a frame; a keepalive line is the peer speaking up without model output; any
/// other line is progress. The distinction between the first two matters to the
/// registry's keepalive learning: a frame separator follows every event, so
/// counting it as a keepalive would make every endpoint look like a pinger.
pub const LineKind = enum { separator, keepalive, progress };

pub fn classifyLine(line: []const u8) LineKind {
    const t = std.mem.trim(u8, line, " \t\r\n");
    if (t.len == 0) return .separator;
    if (t[0] == ':') return .keepalive;
    if (std.mem.startsWith(u8, t, "event:")) {
        return if (std.mem.eql(u8, std.mem.trim(u8, t["event:".len..], " \t"), "ping")) .keepalive else .progress;
    }
    if (std.mem.startsWith(u8, t, "data:")) {
        const payload = std.mem.trim(u8, t["data:".len..], " \t");
        return if (payload.len > 0 and payload[0] == '{' and parseEventType(payload) == .ping) .keepalive else .progress;
    }
    return .progress;
}

test "classifyLine: a blank line is a frame separator, not a keepalive" {
    try std.testing.expectEqual(LineKind.separator, classifyLine(""));
    try std.testing.expectEqual(LineKind.separator, classifyLine(" \r"));
    try std.testing.expectEqual(LineKind.keepalive, classifyLine(": keep-alive"));
    try std.testing.expectEqual(LineKind.keepalive, classifyLine("event: ping"));
    try std.testing.expectEqual(LineKind.keepalive, classifyLine("data: {\"type\": \"ping\"}"));
    try std.testing.expectEqual(LineKind.progress, classifyLine("data: {\"type\":\"message_start\"}"));
    try std.testing.expectEqual(LineKind.progress, classifyLine("event: message_start"));
}

test "isKeepaliveLine: pings and comments are keepalive, every data-bearing line is progress" {
    try std.testing.expect(isKeepaliveLine(""));
    try std.testing.expect(isKeepaliveLine("   \r"));
    try std.testing.expect(isKeepaliveLine(": keep-alive"));
    try std.testing.expect(isKeepaliveLine(": OPENROUTER PROCESSING"));
    try std.testing.expect(isKeepaliveLine("event: ping"));
    try std.testing.expect(isKeepaliveLine("event:ping"));
    try std.testing.expect(isKeepaliveLine("data: {\"type\":\"ping\"}"));
    try std.testing.expect(isKeepaliveLine("data: {\"type\": \"ping\"}"));
    // Progress: every other event line, tool-argument frames, OpenAI chunks, [DONE].
    try std.testing.expect(!isKeepaliveLine("event: content_block_delta"));
    try std.testing.expect(!isKeepaliveLine("data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"x\"}}"));
    try std.testing.expect(!isKeepaliveLine("data: {\"type\":\"message_start\"}"));
    try std.testing.expect(!isKeepaliveLine("data: {\"choices\":[{\"delta\":{\"content\":\"hi\"}}]}"));
    try std.testing.expect(!isKeepaliveLine("data: [DONE]"));
    try std.testing.expect(!isKeepaliveLine("garbage"));
}

/// 进展回调(见 `setProgressHook`):迭代器每拿到一条非保活 SSE 行就调一次 `call`;
/// 拿到一条保活行(ping / 注释,不含空行帧分隔)时调 `keepalive`(可选),供注册表学习
/// 该端点在沉默期间多久发一次保活(见 `RequestAbortRegistry.touchKeepalive`)。
pub const ProgressHook = struct {
    ctx: *anyopaque,
    call: *const fn (*anyopaque) void,
    keepalive: ?*const fn (*anyopaque) void = null,
};

pub const reasoning_capture = struct {
    const SignedThinking = struct {
        prefix: reasoning_item.Digest,
        recorder: reasoning_item.AnthropicRecorder,
        block: Block = .none,
        text: std.ArrayList(u8) = .empty,
        signature: std.ArrayList(u8) = .empty,

        const Block = enum { none, thinking, text };

        pub fn init(allocator: std.mem.Allocator, prefix: reasoning_item.Digest) SignedThinking {
            return .{ .prefix = prefix, .recorder = .init(allocator) };
        }

        pub fn deinit(self: *SignedThinking) void {
            const allocator = self.recorder.allocator;
            self.recorder.deinit();
            self.text.deinit(allocator);
            self.signature.deinit(allocator);
        }

        pub fn blockStart(self: *SignedThinking, data: []const u8) !void {
            try self.closeBlock();
            const block = util_json.topLevelObjectField(data, "content_block") orelse return self.recorder.otherBlock();
            const kind = util_json.topLevelStringField(block, "type") orelse return self.recorder.otherBlock();
            if (std.mem.eql(u8, kind, "thinking")) {
                self.block = .thinking;
                try self.append(&self.text, util_json.topLevelStringField(block, "thinking"));
                try self.append(&self.signature, util_json.topLevelStringField(block, "signature"));
            } else if (std.mem.eql(u8, kind, "redacted_thinking")) {
                const allocator = self.recorder.allocator;
                const payload = try util_json.unescapeString(util_json.topLevelStringField(block, "data") orelse "", allocator);
                defer allocator.free(payload);
                try self.recorder.redactedThinking(payload);
            } else if (std.mem.eql(u8, kind, "text")) {
                const opening = util_json.topLevelStringField(block, "text") orelse "";
                if (opening.len > 0) self.recorder.otherBlock();
                self.block = .text;
            } else if (!std.mem.eql(u8, kind, "tool_use")) {
                self.recorder.otherBlock();
            }
        }

        pub fn blockDelta(self: *SignedThinking, data: []const u8) !void {
            const delta = util_json.topLevelObjectField(data, "delta") orelse return;
            const kind = util_json.topLevelStringField(delta, "type") orelse "text_delta";
            switch (self.block) {
                .none => {},
                .thinking => if (std.mem.eql(u8, kind, "thinking_delta")) {
                    try self.append(&self.text, util_json.topLevelStringField(delta, "thinking"));
                } else if (std.mem.eql(u8, kind, "signature_delta")) {
                    try self.append(&self.signature, util_json.topLevelStringField(delta, "signature"));
                },
                .text => if (std.mem.eql(u8, kind, "text_delta")) {
                    try self.append(&self.text, util_json.topLevelStringField(delta, "text"));
                },
            }
        }

        pub fn closeBlock(self: *SignedThinking) !void {
            const allocator = self.recorder.allocator;
            const block = self.block;
            self.block = .none;
            defer {
                self.text.clearRetainingCapacity();
                self.signature.clearRetainingCapacity();
            }
            if (block == .none) return;
            const text = try util_json.unescapeString(self.text.items, allocator);
            defer allocator.free(text);
            switch (block) {
                .none => unreachable,
                .text => try self.recorder.text(text),
                .thinking => {
                    const signature = try util_json.unescapeString(self.signature.items, allocator);
                    defer allocator.free(signature);
                    try self.recorder.thinking(text, signature);
                },
            }
        }

        pub fn toolUse(self: *SignedThinking, id: []const u8, name: []const u8, input: []const u8) !void {
            try self.recorder.toolUse(id, name, input);
        }

        pub fn finish(self: *SignedThinking) !?[]u8 {
            try self.closeBlock();
            return self.recorder.finish(self.prefix);
        }

        fn append(self: *SignedThinking, buffer: *std.ArrayList(u8), raw: ?[]const u8) !void {
            if (raw) |bytes| try buffer.appendSlice(self.recorder.allocator, bytes);
        }
    };

    pub const ReasoningDetails = struct {
        prefix: reasoning_item.Digest,
        arena: std.heap.ArenaAllocator,
        details: std.ArrayList(Detail) = .empty,

        const Kind = enum { text, summary, encrypted, other };
        const Member = struct { key: []const u8, value: std.ArrayList(u8) };
        const Detail = struct {
            kind: Kind,
            members: std.ArrayList(Member) = .empty,

            fn get(self: *const Detail, key: []const u8) ?*Member {
                for (self.members.items) |*member| if (std.mem.eql(u8, member.key, key)) return member;
                return null;
            }

            fn stringValue(self: *const Detail, key: []const u8) []const u8 {
                const member = self.get(key) orelse return "";
                const raw = member.value.items;
                return if (raw.len >= 2 and raw[0] == '"') raw[1 .. raw.len - 1] else "";
            }
        };

        pub fn init(allocator: std.mem.Allocator, prefix: reasoning_item.Digest) ReasoningDetails {
            return .{ .prefix = prefix, .arena = .init(allocator) };
        }

        pub fn deinit(self: *ReasoningDetails) void {
            self.arena.deinit();
        }

        pub fn observe(self: *ReasoningDetails, delta: []const u8) !void {
            const list = util_json.topLevelField(delta, "reasoning_details") orelse return;
            var elements = util_json.arrayElements(list);
            while (elements.next()) |element| try self.add(element);
        }

        fn add(self: *ReasoningDetails, element: []const u8) !void {
            const kind = kindOf(element) orelse return;
            const detail = self.openDetail(kind, element) orelse blk: {
                try self.details.append(self.arena.allocator(), .{ .kind = kind });
                break :blk &self.details.items[self.details.items.len - 1];
            };
            var members = util_json.objectMembers(element);
            while (members.next()) |member| try self.merge(detail, member.key, member.value);
        }

        fn kindOf(element: []const u8) ?Kind {
            const name = util_json.topLevelStringField(element, "type") orelse return null;
            if (std.mem.eql(u8, name, "reasoning.text")) return .text;
            if (std.mem.eql(u8, name, "reasoning.summary")) return .summary;
            if (std.mem.eql(u8, name, "reasoning.encrypted")) return .encrypted;
            return .other;
        }

        fn openDetail(self: *ReasoningDetails, kind: Kind, element: []const u8) ?*Detail {
            if (kind != .text and kind != .summary) return null;
            const index = util_json.topLevelField(element, "index");
            const id = util_json.topLevelStringField(element, "id") orelse "";
            var i = self.details.items.len;
            while (i > 0) {
                i -= 1;
                const detail = &self.details.items[i];
                const other = if (detail.get("index")) |member| member.value.items else null;
                const same_index = index == null or other == null or std.mem.eql(u8, index.?, other.?);
                if (!same_index) continue;
                const known_id = detail.stringValue("id");
                const same_id = id.len == 0 or known_id.len == 0 or std.mem.eql(u8, id, known_id);
                const open = detail.kind == kind and same_id and detail.stringValue("signature").len == 0;
                return if (open) detail else null;
            }
            return null;
        }

        fn merge(self: *ReasoningDetails, detail: *Detail, key: []const u8, value: []const u8) !void {
            const a = self.arena.allocator();
            const existing = detail.get(key) orelse {
                var owned: std.ArrayList(u8) = .empty;
                try owned.appendSlice(a, value);
                try detail.members.append(a, .{ .key = try a.dupe(u8, key), .value = owned });
                return;
            };
            if (std.mem.eql(u8, existing.value.items, "null")) {
                existing.value.clearRetainingCapacity();
                return existing.value.appendSlice(a, value);
            }
            const prose = switch (detail.kind) {
                .text => "text",
                .summary => "summary",
                .encrypted, .other => return,
            };
            if (std.mem.eql(u8, key, prose)) {
                if (value.len < 2 or value[0] != '"' or existing.value.items[0] != '"') return;
                _ = existing.value.pop();
                return existing.value.appendSlice(a, value[1..]);
            }
            if (std.mem.eql(u8, key, "signature") and detail.stringValue("signature").len == 0) {
                existing.value.clearRetainingCapacity();
                try existing.value.appendSlice(a, value);
            }
        }

        fn replayable(self: *const ReasoningDetails) bool {
            var signed: usize = 0;
            var unsigned: usize = 0;
            var encrypted: usize = 0;
            for (self.details.items) |*detail| switch (detail.kind) {
                .text => if (detail.stringValue("signature").len > 0) {
                    signed += 1;
                } else {
                    unsigned += 1;
                },
                .encrypted => {
                    const data = detail.stringValue("data");
                    if (data.len == 0 or std.mem.eql(u8, data, "[REDACTED]")) return false;
                    encrypted += 1;
                },
                .summary, .other => {},
            };
            if (signed > 0 and unsigned > 0) return false;
            return signed + encrypted > 0;
        }

        pub fn finish(self: *ReasoningDetails) !?[]u8 {
            if (!self.replayable()) return null;
            const a = self.arena.allocator();
            var out: std.ArrayList(u8) = .empty;
            try out.append(a, '[');
            for (self.details.items, 0..) |detail, i| {
                try out.appendSlice(a, if (i == 0) "{" else ",{");
                for (detail.members.items, 0..) |member, j| {
                    try out.appendSlice(a, if (j == 0) "\"" else ",\"");
                    try out.appendSlice(a, member.key);
                    try out.appendSlice(a, "\":");
                    try out.appendSlice(a, member.value.items);
                }
                try out.append(a, '}');
            }
            try out.append(a, ']');
            return try reasoning_item.wrapReasoningDetails(self.arena.child_allocator, self.prefix, out.items);
        }
    };
};

pub const EventIterator = struct {
    reader: *std.Io.Reader,
    abort: ?*const AbortSignal = null,
    done_flag: bool = false,
    /// 正文空闲时钟的续命点:每条非保活行(含被 `continue` 掉的 input_json_delta / unknown 事件)
    /// 调一次。ping / 注释行不算——它们只证明网关活着(client 层经 LivenessReader.transport_only
    /// 另行记账)。null = 不记账(纯解析用、测试用)。
    progress: ?ProgressHook = null,
    /// Numbers parsed from a context-window-exceeded error frame (best effort,
    /// see error_class.parseContextWindowNumbers). Set together with
    /// error.ContextWindowExceededEvent so the client can hand them upward.
    context_window_numbers: error_class.ContextWindowNumbers = .{},
    /// 本次 SSE 流对应的 request_id（client 层设置）。用来把 stream 事件日志和
    /// 更上游的 HTTP 请求/下游 agent turn 串起来。未设置时日志无 id 上下文。
    req_id: ?log.RequestId = null,
    /// What an error frame must not repeat (set by the client layer). Null = the
    /// iterator is only parsing, with no request behind it.
    credential: ?model_error.SecretPrint = null,
    /// 最后一次 message_delta 报告的 stop_reason(枚举化,避免 owned 字符串)。
    /// agent_loop drain 完后读它判断是否 max_tokens 续写。
    last_stop_reason: StopReason = .unknown,
    /// 某个 message_delta 报告过 stop_reason(含本枚举不认识的值),或只报过 null 而 message_stop 已到。与 last_stop_reason
    /// 分开:`.unknown` 既可能是"报了个新值",也可能是"根本没报",而流是否完整只看后者。
    /// 没有它的 EOF 不是收尾——丢的那几个字节可能正是 `max_tokens`(issue #269)。
    stop_reported: bool = false,
    null_stop_seen: bool = false,
    usage_reports: UsageReportCursor = .{},
    pending_done: bool = false,

    /// 跨多个 SSE 事件累加的 tool_use 状态。
    /// `content_block_start`(tool_use) 时填入 id/name，input_buf 清空。
    /// 后续 `content_block_delta`(input_json_delta) 持续 append partial_json 的原始转义字节到 input_buf。
    /// `content_block_stop` 时一次反转义,整体 emit 为 `.tool_use_start`（带完整 input_json）并清空。
    pending_tool: ?PendingTool = null,
    /// A `tool_use` block has opened in this stream, whether or not it closed
    /// (#461, `StreamHandle.toolCallStarted`).
    tool_call_started: bool = false,

    /// 单行 SSE 超出 reader buffer(8KB)时的溢出累积缓冲。
    /// 正常短行走 takeDelimiter 快路径,不碰这里;只有大 input_json_delta(写大文件
    /// 时模型把整块 JSON 作为一条 >8KB 的 data 行推送)才走 streamDelimiterEnding 累积到此。
    /// 复用同一 ArrayList,每次清空再用;deinit 时释放。修复 StreamTooLong bug。
    line_overflow: std.ArrayList(u8) = .empty,
    events: SseEventAssembler = .{},
    replay: ?[]const u8 = null,
    text_decoder: util_json.FragmentDecoder = .{},
    thinking_decoder: util_json.FragmentDecoder = .{},
    request_prefix: ?reasoning_item.Digest = null,
    signed_thinking: ?reasoning_capture.SignedThinking = null,

    /// web_search per-search 渲染状态(对齐 cc 真实表现:每次搜索两行一组)。
    /// cc 真实输出形如:
    ///   ⏺ Web Search("<query>")
    ///     ⎿  Did 1 search in 20s
    /// 每个 server_tool_use(web_search)→ web_search_tool_result 是一次搜索,独立成组(不累计)。
    /// query 来自 input_json_delta(content_block_start 的 query 是占位符);本代理后端 query
    /// 也是占位符,但用户要求照 cc 格式显示(即便占位)。
    ws_start_ms: ?i64 = null, // 本次搜索开始时间(server_tool_use 时记)
    ws_query: std.ArrayList(u8) = .empty, // 本次搜索 query 的原始转义片段(input_json_delta 累积,provider 给的常是占位符)
    ws_in_server_tool: bool = false, // 当前在 web_search server_tool_use 块内(delta 路由到 ws_query)
    /// 本轮用户原始输入(borrowed)。对齐 mecode web_search.rs:provider 返回的 query 常被
    /// 改写成占位符("web search"/"searching the web"),**优先显示用户原始输入**,
    /// 仅当无用户输入时回退到 provider query。client 层经 setUserQuery 注入。
    ws_user_query: []const u8 = "",

    const PendingTool = struct {
        id: []u8, // owned by iterator's allocator (从 next() 传入)
        name: []u8,
        input_buf: std.ArrayList(u8),
    };

    /// 构造：仅引用 reader 和 abort，不拥有。
    pub fn init(reader: *std.Io.Reader) EventIterator {
        return .{ .reader = reader };
    }

    pub fn initWithAbort(reader: *std.Io.Reader, abort: *const AbortSignal) EventIterator {
        return .{ .reader = reader, .abort = abort };
    }

    /// 绑定 request_id，让后续所有 event 日志带上同一 id。
    pub fn setRequestId(self: *EventIterator, id: log.RequestId) void {
        self.req_id = id;
    }

    /// 绑定本次请求携带的凭据指纹,错误帧写日志和现场前按它掩码。
    pub fn setCredential(self: *EventIterator, credential: ?model_error.SecretPrint) void {
        self.credential = credential;
    }

    /// 注入本轮用户原始输入(borrowed),供 web_search 显示真实 query(对齐 mecode)。
    pub fn setUserQuery(self: *EventIterator, q: []const u8) void {
        self.ws_user_query = q;
    }

    /// 绑定进展回调(client 层把它接到 RequestAbortRegistry.touch)。
    pub fn setProgressHook(self: *EventIterator, hook: ProgressHook) void {
        self.progress = hook;
    }

    /// 清理未 emit 的 pending_tool（通常在 error 或提前 drop 时调用）。
    /// 正常流程下 content_block_stop 已经消费掉 pending，无需手动 deinit。
    pub fn deinit(self: *EventIterator, allocator: std.mem.Allocator) void {
        if (self.pending_tool) |*pt| {
            allocator.free(pt.id);
            allocator.free(pt.name);
            pt.input_buf.deinit(allocator);
            self.pending_tool = null;
        }
        if (self.signed_thinking) |*capture| capture.deinit();
        self.signed_thinking = null;
        self.line_overflow.deinit(allocator);
        self.events.deinit(allocator);
        self.ws_query.deinit(allocator);
    }

    pub fn captureSignedThinking(self: *EventIterator, request_prefix: reasoning_item.Digest) void {
        self.request_prefix = request_prefix;
    }

    fn observeThinking(self: *EventIterator, allocator: std.mem.Allocator, ev_type: SseEventType, data: []const u8) !void {
        const prefix = self.request_prefix orelse return;
        if (self.signed_thinking == null) self.signed_thinking = .init(allocator, prefix);
        const capture = &self.signed_thinking.?;
        switch (ev_type) {
            .content_block_start => try capture.blockStart(data),
            .content_block_delta => try capture.blockDelta(data),
            .content_block_stop => try capture.closeBlock(),
            else => {},
        }
    }

    fn messageEnd(self: *EventIterator) Event {
        if (self.usage_reports.finish()) |usage| {
            self.pending_done = true;
            return .{ .usage = usage };
        }
        self.pending_done = false;
        self.done_flag = true;
        return .{ .done = {} };
    }

    fn takeSignedThinking(self: *EventIterator) !?Event {
        if (!self.finished()) return null;
        if (self.signed_thinking) |*capture| {
            const item = if (self.last_stop_reason.isAbnormalTerminal()) null else try capture.finish();
            capture.deinit();
            self.signed_thinking = null;
            self.request_prefix = null;
            if (item) |json| return Event{ .reasoning_item = json };
        }
        return null;
    }

    /// UTF-8 安全截断:超过 max 字节则截到 max 内最后一个完整 codepoint + "…"。
    fn truncateUtf8(s: []const u8, max: usize) []const u8 {
        if (s.len <= max) return s;
        var end = max;
        // 回退到 UTF-8 起始字节(非 0b10xxxxxx 续接字节)。
        while (end > 0 and (s[end] & 0xC0) == 0x80) : (end -= 1) {}
        return s[0..end];
    }

    /// 一次 web_search 的两行组(对齐 cc):
    ///   ⏺ Web Search("<query>")
    ///     ⎿  Did 1 search in Xs
    /// 在 web_search_tool_result 时调用(本次搜索结束)。owned text,caller free。
    fn webSearchGroup(self: *EventIterator, allocator: std.mem.Allocator) ![]u8 {
        const dur_ms: i64 = if (self.ws_start_ms) |s| @max(0, util_time.nowMs() - s) else 0;
        const time_str = if (dur_ms >= 1000)
            try std.fmt.allocPrint(allocator, "{d}s", .{@divTrunc(dur_ms + 500, 1000)})
        else
            try std.fmt.allocPrint(allocator, "{d}ms", .{dur_ms});
        defer allocator.free(time_str);
        // query 显示(对齐 mecode web_search.rs):优先用户原始输入(provider 的 query 常是
        // 占位符 "web search"/"searching the web");用户输入为空才回退 provider query。
        const provider_input = try util_json.unescapeString(self.ws_query.items, allocator);
        defer allocator.free(provider_input);
        const provider_q = util_json.extractStringField(provider_input, "query") orelse "";
        const raw_q: []const u8 = if (self.ws_user_query.len > 0) self.ws_user_query else provider_q;
        // 截断显示(过长 query 折行难看);按字节 60,UTF-8 边界对齐避免切半个字。
        const q = truncateUtf8(raw_q, 60);
        return try std.fmt.allocPrint(allocator, "\n⏺ Web Search(\"{s}\")\n  ⎿  Did 1 search in {s}\n", .{ q, time_str });
    }

    /// 读一行(到 '\n',不含)。
    /// 快路径:reader.takeDelimiter 直接借 reader buffer 里的 slice(短行,无分配)。
    /// 慢路径:行超出 reader buffer(8KB)→ takeDelimiter 报 StreamTooLong,改用
    ///   streamDelimiterLimit 把整行累积到 line_overflow,并在读取过程中执行硬上限。
    /// 返回借用 slice(指向 reader buffer 或 self.line_overflow);null = EOF。
    /// 修复:大 input_json_delta(写大文件)曾因 8KB 上限直接 StreamTooLong→RequestFailed。
    fn takeLine(self: *EventIterator, allocator: std.mem.Allocator) !?[]const u8 {
        return takeSseLine(allocator, self.reader, &self.line_overflow);
    }

    fn nextPayload(self: *EventIterator, allocator: std.mem.Allocator) !?[]const u8 {
        if (self.replay) |payload| {
            self.replay = null;
            return payload;
        }
        while (true) {
            if (self.abort) |a| try a.throwIfAborted();

            const line = self.takeLine(allocator) catch |err| {
                // A read/limit failure can leave the transport positioned in
                // the middle of a line. Make the iterator terminal so callers
                // cannot accidentally parse the suffix as a fresh SSE frame.
                self.done_flag = true;
                self.logWarn("takeLine failed: {s}", .{@errorName(err)});
                return err;
            } orelse return null;

            // 进展记账:非保活行才续正文空闲时钟(包括下面会被 continue 掉的 input_json_delta /
            // unknown 事件)。ping / 注释行不续——网关在上游沉默期间照样发它们;它们只交给
            // 保活学习。
            if (self.progress) |hook| switch (classifyLine(line)) {
                .progress => hook.call(hook.ctx),
                .keepalive => if (hook.keepalive) |keepalive| keepalive(hook.ctx),
                .separator => {},
            };

            // record/replay(Stage 7):录原始 SSE 行(保留 data: 帧 + 空行框架)。no-op 当未录制。
            @import("../core/recorder.zig").recordSseLine(line);

            const payload = self.events.push(allocator, line) catch |err| {
                self.done_flag = true;
                self.logWarn("SSE event assembly failed: {s}", .{@errorName(err)});
                return err;
            };
            if (payload) |data| return data;
        }
    }

    fn settleHeldText(self: *EventIterator, allocator: std.mem.Allocator, ev_type: SseEventType, data: []const u8) !?Event {
        if (!self.text_decoder.holding() and !self.thinking_decoder.holding()) return null;
        const delta = ev_type == .content_block_delta;
        switch (ev_type) {
            .content_block_start, .content_block_delta, .content_block_stop, .message_delta, .message_stop => {},
            else => return null,
        }
        if (!delta or rawTextDelta(data) == null) if (try self.text_decoder.finish(allocator)) |text| {
            self.replay = data;
            return Event{ .text_delta = text };
        };
        if (!delta or rawThinkingDelta(data) == null) if (try self.thinking_decoder.finish(allocator)) |thinking| {
            self.replay = data;
            return Event{ .thinking_delta = thinking };
        };
        return null;
    }

    /// 读到下一个有语义的事件。跳过 ping / unknown / 空行 / 非 data 行。
    /// 遇到 message_stop 返回 .done（同时标记 done_flag）。之后所有调用返回 null。
    pub fn next(self: *EventIterator, allocator: std.mem.Allocator) !?Event {
        if (self.pending_done) return self.messageEnd();
        if (self.done_flag) return null;
        if (self.abort) |a| try a.throwIfAborted();

        while (true) {
            const data = (try self.nextPayload(allocator)) orelse {
                @import("../core/recorder.zig").finishSse();
                self.done_flag = true;
                // message_stop 是 Anthropic 流的终止事件,但它不携带数据:stop_reason 在它之前
                // 的 message_delta 里,之后协议上只剩 message_stop。所以"报告过 stop_reason 且
                // 没有半截 tool_use 块"的 EOF 只丢了帧尾,回答本身完整。除此之外的 EOF 都是流
                // 在说完之前断了——不能当收尾交上去:丢的那几个字节可能正是 max_tokens,续写
                // 安全网就此失效(issue #269)。调用方据 StreamIncomplete 走流内失败的重试路径。
                if (self.finished()) {
                    self.logWarn("EOF after stop_reason={s} without message_stop; answer is complete", .{@tagName(self.last_stop_reason)});
                    if (self.usage_reports.finish()) |usage| return Event{ .usage = usage };
                    return null;
                }
                self.logWarn("EOF before the stream finished (stop_reason reported={}, tool_use block open={})", .{ self.stop_reported, self.pending_tool != null });
                return error.StreamIncomplete;
            };
            const ev_type = parseEventType(data);
            self.logDebug("event: {s} payload_len={d} data={s}", .{ @tagName(ev_type), data.len, data });
            if (try self.settleHeldText(allocator, ev_type, data)) |ev| return ev;
            try self.observeThinking(allocator, ev_type, data);
            switch (ev_type) {
                .content_block_start => {
                    // 检查是不是 tool_use block
                    if (extractToolUse(data)) |tu| {
                        // 清掉任何残留的 pending
                        if (self.pending_tool) |*old| {
                            allocator.free(old.id);
                            allocator.free(old.name);
                            old.input_buf.deinit(allocator);
                        }
                        self.pending_tool = null;
                        const id = try allocator.dupe(u8, tu.id);
                        errdefer allocator.free(id);
                        const name = try allocator.dupe(u8, tu.name);
                        self.pending_tool = .{ .id = id, .name = name, .input_buf = .empty };
                        self.tool_call_started = true;
                        self.logInfo("tool_use_start id={s} name={s}", .{ tu.id, tu.name });
                        // tool_use 的参数通过后续 input_json_delta 累加——不立即 emit
                        continue;
                    }
                    // 服务端工具调用（web_search）：开始一次搜索。记开始时间 + 准备累积 query。
                    // 不在此处 emit——等本次 web_search_tool_result 时出完整两行组(对齐 cc)。
                    if (extractServerToolUse(data)) |stu| {
                        self.logInfo("server_tool_use name={s} query={s}", .{ stu.name, stu.query });
                        self.ws_start_ms = util_time.nowMs();
                        self.ws_in_server_tool = true;
                        self.ws_query.clearRetainingCapacity();
                        continue;
                    }
                    // 服务端工具结果（web_search_tool_result）：本次搜索结束 → emit
                    // web_search_result 事件:ui_text(⏺ Web Search 装饰,主对话照打,TUI 不变)
                    // + content_json(原始结果数组,子请求据此结构化解析;metask 常 `[]`)。
                    if (extractServerToolResult(data)) |str| {
                        self.logInfo("web_search_tool_result content_len={d}", .{str.content_array_raw.len});
                        self.ws_in_server_tool = false;
                        const group = try self.webSearchGroup(allocator);
                        errdefer allocator.free(group);
                        const content = try allocator.dupe(u8, str.content_array_raw);
                        return Event{ .web_search_result = .{ .ui_text = group, .content_json = content } };
                    }
                    // 其它 content_block_start（text block 等）——跳过
                    continue;
                },
                .content_block_delta => {
                    // 区分 text_delta 和 input_json_delta
                    if (extractInputJsonDelta(data)) |partial| {
                        if (self.ws_in_server_tool) {
                            // web_search 的真实 query 经此累积(content_block_start 是占位符)。
                            try self.ws_query.appendSlice(allocator, partial);
                        } else if (self.pending_tool) |*pt| {
                            try pt.input_buf.appendSlice(allocator, partial);
                            self.logDebug("input_json_delta partial={s}", .{partial});
                        }
                        continue;
                    }
                    if (rawTextDelta(data)) |raw| {
                        const text = try self.text_decoder.decode(raw, allocator);
                        if (text.len == 0 and raw.len != 0) {
                            allocator.free(text);
                            continue;
                        }
                        self.logDebug("text_delta bytes={d}", .{text.len});
                        return Event{ .text_delta = text };
                    }
                    if (rawThinkingDelta(data)) |raw| {
                        const think = try self.thinking_decoder.decode(raw, allocator);
                        if (think.len == 0 and raw.len != 0) {
                            allocator.free(think);
                            continue;
                        }
                        self.logDebug("thinking_delta bytes={d}", .{think.len});
                        return Event{ .thinking_delta = think };
                    }
                    continue;
                },
                .content_block_stop => {
                    // 若有 pending tool，这就是 emit 时机
                    if (self.pending_tool) |*pt| {
                        // 收齐的 input_buf 应是合法 JSON object；若累加结果为空，用 "{}" fallback。
                        // 非法 input 不在此修——agent_loop 收 tool_use_start 时统一 repair(覆盖所有
                        // provider,单一 choke point,见 message_repair.repairToolArgs)。此处仅记录。
                        const full_input = if (pt.input_buf.items.len == 0)
                            try allocator.dupe(u8, "{}")
                        else
                            try util_json.unescapeString(pt.input_buf.items, allocator);
                        errdefer allocator.free(full_input);

                        validateJsonObject(full_input) catch {
                            self.logWarn("tool input invalid JSON (emitted anyway, repaired downstream): {s}", .{full_input});
                        };

                        if (self.signed_thinking) |*capture| try capture.toolUse(pt.id, pt.name, full_input);

                        const id = pt.id;
                        const name = pt.name;
                        self.logInfo("tool_use complete id={s} name={s} input_bytes={d}", .{ id, name, full_input.len });
                        self.logDebug("tool_use input_json={s}", .{full_input});
                        pt.input_buf.deinit(allocator);
                        self.pending_tool = null;
                        return Event{ .tool_use_start = .{
                            .id = id,
                            .name = name,
                            .input_json = full_input,
                        } };
                    }
                    // server_tool_use(web_search)块结束:query 已累积齐 → emit web_search_query
                    // (对齐 cc query_update)。优先用户原始 query(ws_user_query)——provider 的
                    // query 常是占位符("web search"/"searching the web",见 webSearchGroup 同款逻辑);
                    // 无用户 query 才回退 provider 累积值。
                    if (self.ws_in_server_tool) {
                        const provider_input = try util_json.unescapeString(self.ws_query.items, allocator);
                        defer allocator.free(provider_input);
                        const provider_q = util_json.extractStringField(provider_input, "query") orelse "";
                        const q: []const u8 = if (self.ws_user_query.len > 0) self.ws_user_query else provider_q;
                        if (q.len > 0) {
                            const owned = try allocator.dupe(u8, q);
                            return Event{ .web_search_query = owned };
                        }
                    }
                    continue;
                },
                .message_stop => {
                    @import("../core/recorder.zig").finishSse();
                    if (self.null_stop_seen and self.pending_tool == null) self.stop_reported = true;
                    if (!self.finished()) {
                        self.done_flag = true;
                        self.logWarn("message_stop before the stream finished (stop_reason reported={}, tool_use block open={})", .{ self.stop_reported, self.pending_tool != null });
                        return error.StreamIncomplete;
                    }
                    self.logInfo("message_stop", .{});
                    if (try self.takeSignedThinking()) |ev| {
                        self.pending_done = true;
                        return ev;
                    }
                    return self.messageEnd();
                },
                .message_delta => {
                    if (findTopLevelObjectField(data, "delta")) |delta_obj| {
                        if (util_json.topLevelStringField(delta_obj, "stop_reason")) |sr| {
                            self.last_stop_reason = StopReason.fromStr(sr);
                            if (sr.len > 0) self.stop_reported = true;
                            if (self.last_stop_reason.isAbnormalTerminal()) {
                                const explanation = try stopExplanation(allocator, delta_obj);
                                defer if (explanation) |text| allocator.free(text);
                                model_error.noteAbnormalStop(
                                    if (self.last_stop_reason == .context_window_exceeded) .context_window else .unknown,
                                    sr,
                                    explanation orelse "",
                                );
                            }
                            if (std.mem.eql(u8, sr, "max_tokens")) {
                                self.logWarn("response hit max_tokens limit — increase max_tokens in request to get longer replies", .{});
                            } else {
                                self.logInfo("stop_reason: {s}", .{sr});
                            }
                        } else if (util_json.topLevelField(delta_obj, "stop_reason")) |value| {
                            if (std.mem.eql(u8, value, "null")) self.null_stop_seen = true;
                        }
                    }
                    if (findTopLevelObjectField(data, "usage")) |usage_obj| {
                        self.usage_reports.merge(parseUsagePatch(usage_obj));
                    }
                    if (try self.takeSignedThinking()) |ev| return ev;
                    continue;
                },
                .message_start => {
                    self.logInfo("message_start", .{});
                    if (findTopLevelObjectField(data, "message")) |msg_obj| {
                        if (findTopLevelObjectField(msg_obj, "usage")) |usage_obj| {
                            self.usage_reports.merge(parseUsagePatch(usage_obj));
                        }
                    }
                    continue;
                },
                .error_event => {
                    // Anthropic 错误帧:{"type":"error","error":{"type":"overloaded_error","message":"..."}}
                    // 不再静默归 .unknown 跳过——打 err 日志并上抛明确 error,让上游区分
                    // "API 主动报错" vs "网络/解析失败"(避免三类错误塌缩成 RequestFailed)。
                    const err_obj = findTopLevelObjectField(data, "error") orelse data;
                    var masked: model_error.MaskedFailure = .{};
                    const shown = model_error.maskFailure(&masked, err_obj, self.credential);
                    self.logWarn("API error event: {s}", .{shown});
                    @import("last_error.zig").recordNamed("API error frame", shown);
                    // The whole frame: its top-level `request_id` is outside `error`.
                    model_error.noteStreamError(data);
                    self.done_flag = true;
                    if (error_class.isContextWindowExceeded(err_obj)) {
                        self.context_window_numbers = error_class.parseContextWindowNumbers(err_obj);
                        return error.ContextWindowExceededEvent;
                    }
                    if (model_error.isOverloaded(err_obj)) return error.OverloadedEvent;
                    return error.ApiErrorEvent;
                },
                // ping / unknown → 跳过
                else => continue,
            }
        }
    }

    /// 流已说完:报告过 stop_reason,且没有半截的 tool_use 块(它的参数可能残缺,而它是
    /// 要在本地执行的;异常终止时不执行工具,故不拦)。其它没收到 content_block_stop 的块不拦:stop_reason 只在所有内容
    /// 之后出现,文本已经完整;server_tool_use 在服务端执行,以它收尾而无结果块正是合法的
    /// `pause_turn` 形态。部分翻译代理也不发 text 块的 content_block_stop。
    fn finished(self: *const EventIterator) bool {
        return self.stop_reported and (self.pending_tool == null or self.last_stop_reason.isAbnormalTerminal());
    }

    // --- 内部日志 helper：带 req_id 时用 *Id 变体，否则普通 ---
    fn logDebug(self: *const EventIterator, comptime fmt: []const u8, args: anytype) void {
        if (self.req_id) |id| log.debugId("stream", id, fmt, args) else log.debug("stream", fmt, args);
    }
    fn logInfo(self: *const EventIterator, comptime fmt: []const u8, args: anytype) void {
        if (self.req_id) |id| log.infoId("stream", id, fmt, args) else log.info("stream", fmt, args);
    }
    fn logWarn(self: *const EventIterator, comptime fmt: []const u8, args: anytype) void {
        if (self.req_id) |id| log.warnId("stream", id, fmt, args) else log.warn("stream", fmt, args);
    }
};

fn stopExplanation(allocator: std.mem.Allocator, delta: []const u8) !?[]u8 {
    const details = findTopLevelObjectField(delta, "stop_details") orelse return null;
    const raw = util_json.topLevelStringField(details, "explanation") orelse return null;
    return try util_json.unescapeString(raw, allocator);
}

/// 用 std.json.Scanner 校验累加后的 input_json 是否是合法 JSON object。
/// 成功返 void；失败返 error.InvalidJson。用 Scanner 而不是 parseFromSlice 是因为
/// 它只做语法检查不 allocate 中间数据结构。
fn validateJsonObject(data: []const u8) !void {
    var scanner = std.json.Scanner.initCompleteInput(std.heap.page_allocator, data);
    defer scanner.deinit();
    while (true) {
        const tok = scanner.next() catch return error.InvalidJson;
        if (tok == .end_of_document) return;
    }
}

test "EventIterator: text_delta event" {
    const sse = "data: {\"type\":\"content_block_delta\",\"delta\":{\"text\":\"hi\"}}\n";
    var reader = std.Io.Reader.fixed(sse);
    var it = EventIterator.init(&reader);
    const ev = (try it.next(std.testing.allocator)).?;
    defer ev.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("hi", ev.text_delta);
}

test "EventIterator: web_search_tool_result → web_search_result 事件(含 content)" {
    const a = std.testing.allocator;
    // content_block_start 携带 web_search_tool_result + 非空 content 数组(title/url)。
    const sse = "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"web_search_tool_result\",\"tool_use_id\":\"srv_1\",\"content\":[{\"type\":\"web_search_result\",\"title\":\"Zig\",\"url\":\"https://ziglang.org\"}]}}\n";
    var reader = std.Io.Reader.fixed(sse);
    var it = EventIterator.init(&reader);
    defer it.deinit(a);
    const ev = (try it.next(a)).?;
    defer ev.deinit(a);
    // 是 web_search_result 变体,不是 text_delta。
    try std.testing.expect(ev == .web_search_result);
    const w = ev.web_search_result;
    // ui_text:UI 装饰(⏺ Web Search),主对话照打。
    try std.testing.expect(std.mem.indexOf(u8, w.ui_text, "Web Search") != null);
    // content_json:原始结果数组,含 title/url(子请求据此结构化解析)。
    try std.testing.expect(std.mem.indexOf(u8, w.content_json, "ziglang.org") != null);
    // renderWebSearchResults 能从 content_json 渲染出结果行。
    const rendered = try renderWebSearchResults(a, w.content_json);
    defer a.free(rendered);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "Zig") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "https://ziglang.org") != null);
}

test "EventIterator: 超长 SSE 行(> reader buffer)不再 StreamTooLong" {
    // 修复 Bug 3:大 input_json_delta/大 text 把一整条 data 行推成 >buffer。
    // 用 Limited reader 给一个很小的 buffer(64B),构造一条远超它的行,
    // 验证走 streamDelimiterEnding 累积路径、能完整读出、不报 StreamTooLong。
    const a = std.testing.allocator;
    const big = "x" ** 5000; // 5KB 文本,远超 64B buffer
    const sse = "data: {\"type\":\"content_block_delta\",\"delta\":{\"text\":\"" ++ big ++ "\"}}\n";

    var src = std.Io.Reader.fixed(sse);
    var small_buf: [64]u8 = undefined;
    var limited = std.Io.Reader.limited(&src, .unlimited, &small_buf);

    var it = EventIterator.init(&limited.interface);
    defer it.deinit(a);
    const ev = (try it.next(a)).?;
    defer ev.deinit(a);
    // text_delta 应完整拿到 5000 个 'x'
    try std.testing.expectEqual(@as(usize, 5000), ev.text_delta.len);
    try std.testing.expect(std.mem.indexOfNone(u8, ev.text_delta, "x") == null);
}

test "EventIterator: SSE line hard limit prevents unbounded allocation" {
    const a = std.testing.allocator;
    const oversized = try a.alloc(u8, MAX_SSE_LINE_BYTES + 2);
    defer a.free(oversized);
    @memset(oversized, 'x');
    oversized[oversized.len - 1] = '\n';

    // Force the overflow path used by network readers rather than letting the
    // fixed source expose the complete line as one enormous reader buffer.
    var src = std.Io.Reader.fixed(oversized);
    var small_buf: [64]u8 = undefined;
    var limited = std.Io.Reader.limited(&src, .unlimited, &small_buf);

    var it = EventIterator.init(&limited.interface);
    defer it.deinit(a);
    try std.testing.expectError(error.StreamTooLong, it.next(a));
    try std.testing.expect(it.line_overflow.items.len <= MAX_SSE_LINE_BYTES + 1);
    // The failed line was only partially consumed; continuing would treat its
    // suffix as a new frame, so the iterator must remain terminal.
    try std.testing.expect((try it.next(a)) == null);
}

test "EventIterator: tool_use_start emitted on content_block_stop" {
    // 新语义：content_block_start 记 pending，content_block_stop 才 emit tool_use_start
    const sse =
        "data: {\"type\":\"content_block_start\",\"content_block\":{\"type\":\"tool_use\",\"id\":\"t1\",\"name\":\"Bash\",\"input\":{}}}\n" ++
        "data: {\"type\":\"content_block_delta\",\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"{\\\"cmd\\\":\\\"ls\\\"}\"}}\n" ++
        "data: {\"type\":\"content_block_stop\"}\n";
    var reader = std.Io.Reader.fixed(sse);
    var it = EventIterator.init(&reader);
    defer it.deinit(std.testing.allocator);
    const ev = (try it.next(std.testing.allocator)).?;
    defer ev.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("t1", ev.tool_use_start.id);
    try std.testing.expectEqualStrings("Bash", ev.tool_use_start.name);
    // 累加后的 input_json 应该是完整的 {"cmd":"ls"}
    try std.testing.expectEqualStrings("{\"cmd\":\"ls\"}", ev.tool_use_start.input_json);
}

test "EventIterator: web_search 优先显示用户原始 query(对齐 mecode,provider 占位符回退)" {
    // provider 在 delta 里给占位符 query;setUserQuery 注入用户原话 → 显示用户原话。
    const sse =
        "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"server_tool_use\",\"id\":\"x\",\"name\":\"web_search\",\"input\":{\"query\":\"web search\"}}}\n" ++
        "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"{\\\"query\\\":\\\"searching the web\\\"}\"}}\n" ++
        "data: {\"type\":\"content_block_start\",\"index\":1,\"content_block\":{\"type\":\"web_search_tool_result\",\"tool_use_id\":\"x\",\"content\":[]}}\n" ++
        "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"}}\n" ++
        "data: {\"type\":\"message_stop\"}\n";
    var reader = std.Io.Reader.fixed(sse);
    var it = EventIterator.init(&reader);
    it.setUserQuery("今天美国排名前十的新闻");
    defer it.deinit(std.testing.allocator);
    var all: std.ArrayList(u8) = .empty;
    defer all.deinit(std.testing.allocator);
    while (try it.next(std.testing.allocator)) |ev| {
        defer ev.deinit(std.testing.allocator);
        if (ev == .text_delta) try all.appendSlice(std.testing.allocator, ev.text_delta);
        if (ev == .web_search_result) try all.appendSlice(std.testing.allocator, ev.web_search_result.ui_text);
        if (ev == .done) break;
    }
    const s = all.items;
    // 显示用户原话,不是 provider 占位符
    try std.testing.expect(std.mem.indexOf(u8, s, "今天美国排名前十的新闻") != null);
    try std.testing.expect(std.mem.indexOf(u8, s, "searching the web") == null);
    try std.testing.expect(std.mem.indexOf(u8, s, "\"web search\"") == null);
}

test "EventIterator: web_search per-search 组(对齐 cc:⏺ Web Search + ⎿ Did 1 search)" {
    // server_tool_use → (input_json_delta query) → web_search_tool_result → text。
    // 对齐 cc:本次搜索结束 emit 一组 ⏺ Web Search("query") / ⎿ Did 1 search in Xms。
    const sse =
        "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"server_tool_use\",\"id\":\"srvtoolu_abc\",\"name\":\"web_search\",\"input\":{\"query\":\"web search\"}}}\n" ++
        "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"{\\\"query\\\":\\\"zig version\\\"}\"}}\n" ++
        "data: {\"type\":\"content_block_stop\",\"index\":0}\n" ++
        "data: {\"type\":\"content_block_start\",\"index\":1,\"content_block\":{\"type\":\"web_search_tool_result\",\"tool_use_id\":\"srvtoolu_abc\",\"content\":[]}}\n" ++
        "data: {\"type\":\"content_block_stop\",\"index\":1}\n" ++
        "data: {\"type\":\"content_block_start\",\"index\":2,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n" ++
        "data: {\"type\":\"content_block_delta\",\"index\":2,\"delta\":{\"text\":\"Zig is 0.16.\"}}\n" ++
        "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"}}\n" ++
        "data: {\"type\":\"message_stop\"}\n";
    var reader = std.Io.Reader.fixed(sse);
    var it = EventIterator.init(&reader);
    defer it.deinit(std.testing.allocator);

    var all: std.ArrayList(u8) = .empty;
    defer all.deinit(std.testing.allocator);
    while (try it.next(std.testing.allocator)) |ev| {
        defer ev.deinit(std.testing.allocator);
        if (ev == .text_delta) try all.appendSlice(std.testing.allocator, ev.text_delta);
        if (ev == .web_search_result) try all.appendSlice(std.testing.allocator, ev.web_search_result.ui_text);
        if (ev == .done) break;
    }
    const s = all.items;
    // 工具调用行 + 结果行(对齐 cc 格式)。query 用 delta 里的(本例 "zig version")。
    try std.testing.expect(std.mem.indexOf(u8, s, "⏺ Web Search(\"zig version\")") != null);
    try std.testing.expect(std.mem.indexOf(u8, s, "⎿  Did 1 search in") != null);
    // 不出现噪音
    try std.testing.expect(std.mem.indexOf(u8, s, "0 results") == null);
    // 模型回答透传
    try std.testing.expect(std.mem.indexOf(u8, s, "Zig is 0.16.") != null);
}

test "EventIterator: 两次搜索 → 两组各 Did 1 search(per-search 不累计)" {
    const sse =
        "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"server_tool_use\",\"id\":\"a\",\"name\":\"web_search\",\"input\":{\"query\":\"x\"}}}\n" ++
        "data: {\"type\":\"content_block_start\",\"index\":1,\"content_block\":{\"type\":\"web_search_tool_result\",\"tool_use_id\":\"a\",\"content\":[]}}\n" ++
        "data: {\"type\":\"content_block_start\",\"index\":2,\"content_block\":{\"type\":\"server_tool_use\",\"id\":\"b\",\"name\":\"web_search\",\"input\":{\"query\":\"y\"}}}\n" ++
        "data: {\"type\":\"content_block_start\",\"index\":3,\"content_block\":{\"type\":\"web_search_tool_result\",\"tool_use_id\":\"b\",\"content\":[]}}\n" ++
        "data: {\"type\":\"content_block_start\",\"index\":4,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n" ++
        "data: {\"type\":\"content_block_delta\",\"index\":4,\"delta\":{\"text\":\"ans\"}}\n" ++
        "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"}}\n" ++
        "data: {\"type\":\"message_stop\"}\n";
    var reader = std.Io.Reader.fixed(sse);
    var it = EventIterator.init(&reader);
    defer it.deinit(std.testing.allocator);
    var all: std.ArrayList(u8) = .empty;
    defer all.deinit(std.testing.allocator);
    while (try it.next(std.testing.allocator)) |ev| {
        defer ev.deinit(std.testing.allocator);
        if (ev == .text_delta) try all.appendSlice(std.testing.allocator, ev.text_delta);
        if (ev == .web_search_result) try all.appendSlice(std.testing.allocator, ev.web_search_result.ui_text);
        if (ev == .done) break;
    }
    // 两组 ⏺ Web Search + 两个 Did 1 search(per-search,不合并成 Did 2)
    const s = all.items;
    var web_count: usize = 0;
    var pos: usize = 0;
    while (std.mem.indexOfPos(u8, s, pos, "⏺ Web Search")) |idx| : (pos = idx + 1) web_count += 1;
    try std.testing.expectEqual(@as(usize, 2), web_count);
    try std.testing.expect(std.mem.indexOf(u8, s, "Did 2 search") == null); // 不累计
}

test "EventIterator: skips ping and empty lines" {
    const sse =
        "data: {\"type\":\"ping\"}\n" ++
        "\n" ++
        "event: whatever\n" ++
        "data: {\"type\":\"content_block_delta\",\"delta\":{\"text\":\"x\"}}\n";
    var reader = std.Io.Reader.fixed(sse);
    var it = EventIterator.init(&reader);
    const ev = (try it.next(std.testing.allocator)).?;
    defer ev.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("x", ev.text_delta);
}

test "EventIterator: multiple events in sequence" {
    const sse =
        "data: {\"type\":\"content_block_delta\",\"delta\":{\"text\":\"a\"}}\n" ++
        "data: {\"type\":\"content_block_delta\",\"delta\":{\"text\":\"b\"}}\n" ++
        "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"}}\n" ++
        "data: {\"type\":\"message_stop\"}\n";
    var reader = std.Io.Reader.fixed(sse);
    var it = EventIterator.init(&reader);
    const e1 = (try it.next(std.testing.allocator)).?;
    defer e1.deinit(std.testing.allocator);
    const e2 = (try it.next(std.testing.allocator)).?;
    defer e2.deinit(std.testing.allocator);
    const e3 = (try it.next(std.testing.allocator)).?;
    defer e3.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("a", e1.text_delta);
    try std.testing.expectEqualStrings("b", e2.text_delta);
    try std.testing.expect(@as(std.meta.Tag(Event), e3) == .done);
}

fn issue1218Sse(comptime gap: []const u8) []const u8 {
    return "event: message_start\n" ++
        "data:" ++ gap ++ "{\"type\":\"message_start\",\"message\":{\"id\":\"msg_fixture\",\"type\":\"message\",\"role\":\"assistant\",\"model\":\"kimi-k3.1-pro\",\"content\":[],\"stop_reason\":null,\"stop_sequence\":null,\"usage\":{\"input_tokens\":8,\"output_tokens\":0}}}\n\n" ++
        "event: content_block_start\n" ++
        "data:" ++ gap ++ "{\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n" ++
        "event: content_block_delta\n" ++
        "data:" ++ gap ++ "{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"42\"}}\n\n" ++
        "event: content_block_stop\n" ++
        "data:" ++ gap ++ "{\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
        "event: message_delta\n" ++
        "data:" ++ gap ++ "{\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\",\"stop_sequence\":null},\"usage\":{\"output_tokens\":1}}\n\n" ++
        "event: message_stop\n" ++
        "data:" ++ gap ++ "{\"type\":\"message_stop\"}\n\n";
}

test "EventIterator: issue #1218 data lines with and without a space after the colon both finish with end_turn" {
    const a = std.testing.allocator;
    inline for (.{ "", " " }) |gap| {
        var reader = std.Io.Reader.fixed(issue1218Sse(gap));
        var it = EventIterator.init(&reader);
        defer it.deinit(a);
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(a);
        var done = false;
        while (try it.next(a)) |ev| {
            defer ev.deinit(a);
            switch (ev) {
                .text_delta => |t| try text.appendSlice(a, t),
                .done => done = true,
                else => {},
            }
        }
        try std.testing.expectEqualStrings("42", text.items);
        try std.testing.expect(done);
        try std.testing.expectEqual(StopReason.end_turn, it.last_stop_reason);
    }
}

test "EventIterator: after done returns null" {
    const sse = "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"}}\n" ++
        "data: {\"type\":\"message_stop\"}\n";
    var reader = std.Io.Reader.fixed(sse);
    var it = EventIterator.init(&reader);
    const done = (try it.next(std.testing.allocator)).?;
    defer done.deinit(std.testing.allocator);
    try std.testing.expect(@as(std.meta.Tag(Event), done) == .done);
    try std.testing.expect(try it.next(std.testing.allocator) == null);
}

test "EventIterator: EOF before any stop_reason is StreamIncomplete, then terminal" {
    // issue #269: content arrived, then the connection closed cleanly before
    // message_delta. The answer may have been cut anywhere — including right
    // where `max_tokens` would have been reported — so it is not a finish.
    const sse = "data: {\"type\":\"content_block_delta\",\"delta\":{\"text\":\"x\"}}\n";
    var reader = std.Io.Reader.fixed(sse);
    var it = EventIterator.init(&reader);
    const e1 = (try it.next(std.testing.allocator)).?;
    defer e1.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("x", e1.text_delta);
    try std.testing.expectError(error.StreamIncomplete, it.next(std.testing.allocator));
    // Fail-terminal: no later call reads past the failure.
    try std.testing.expect(try it.next(std.testing.allocator) == null);
}

test "EventIterator: EOF after message_delta.stop_reason but before message_stop is a complete answer" {
    // message_stop carries no data and nothing but it may follow message_delta,
    // so losing only the frame tail loses nothing the loop acts on.
    const sse =
        "data: {\"type\":\"content_block_delta\",\"delta\":{\"text\":\"x\"}}\n\n" ++
        "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"max_tokens\"},\"usage\":{\"output_tokens\":5}}\n\n";
    var reader = std.Io.Reader.fixed(sse);
    var it = EventIterator.init(&reader);
    const e1 = (try it.next(std.testing.allocator)).?;
    defer e1.deinit(std.testing.allocator);
    const e2 = (try it.next(std.testing.allocator)).?;
    defer e2.deinit(std.testing.allocator);
    try std.testing.expect(@as(std.meta.Tag(Event), e2) == .usage);
    try std.testing.expect(try it.next(std.testing.allocator) == null);
    // The reported stop survives, so a max_tokens truncation still continues.
    try std.testing.expect(it.last_stop_reason == .max_tokens);
}

test "UsageReportCursor: merges patches and settles once per response" {
    var cursor = UsageReportCursor{};
    try std.testing.expect(cursor.finish() == null);

    cursor.merge(.{ .input_tokens = 8607, .output_tokens = 0, .cache_read_input_tokens = 0 });
    cursor.merge(.{ .input_tokens = 1434, .output_tokens = 65, .cache_read_input_tokens = 16000 });
    try std.testing.expectEqual(
        UsageDelta{ .input_tokens = 1434, .output_tokens = 65, .cache_read_input_tokens = 16000 },
        cursor.finish().?,
    );
    try std.testing.expect(cursor.finish() == null);

    var partial = UsageReportCursor{};
    partial.merge(.{ .input_tokens = 25, .output_tokens = 1, .cache_read_input_tokens = 100 });
    partial.merge(.{ .output_tokens = 15 });
    try std.testing.expectEqual(
        UsageDelta{ .input_tokens = 25, .output_tokens = 15, .cache_read_input_tokens = 100 },
        partial.finish().?,
    );

    var zero_revision = UsageReportCursor{};
    zero_revision.merge(.{ .input_tokens = 5000, .output_tokens = 0 });
    zero_revision.merge(.{ .input_tokens = 0, .output_tokens = 40, .cache_read_input_tokens = 5000 });
    try std.testing.expectEqual(
        UsageDelta{ .input_tokens = 0, .output_tokens = 40, .cache_read_input_tokens = 5000 },
        zero_revision.finish().?,
    );

    var recorded = UsageReportCursor{};
    recorded.record(.{ .input_tokens = 10000, .output_tokens = 1 });
    recorded.record(.{ .input_tokens = 1000, .output_tokens = 50, .cache_read_input_tokens = 9000 });
    try std.testing.expectEqual(
        UsageDelta{ .input_tokens = 1000, .output_tokens = 50, .cache_read_input_tokens = 9000 },
        recorded.finish().?,
    );
}

fn replayUsageEvents(sse: []const u8, out: []UsageDelta) ![]UsageDelta {
    var reader = std.Io.Reader.fixed(sse);
    var it = EventIterator.init(&reader);
    defer it.deinit(std.testing.allocator);
    var n: usize = 0;
    while (try it.next(std.testing.allocator)) |ev| {
        defer ev.deinit(std.testing.allocator);
        switch (ev) {
            .usage => |u| {
                out[n] = u;
                n += 1;
            },
            else => {},
        }
    }
    return out[0..n];
}

const usage_sse_text_block =
    "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n" ++
    "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"Hello\"}}\n\n" ++
    "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n";

test "EventIterator: message_delta usage is cumulative and settles once at message_stop" {
    const sse =
        "data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_1\",\"usage\":{\"input_tokens\":25,\"output_tokens\":1}}}\n\n" ++
        usage_sse_text_block ++
        "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":15}}\n\n" ++
        "data: {\"type\":\"message_stop\"}\n\n";
    var buf: [4]UsageDelta = undefined;
    try std.testing.expectEqualSlices(UsageDelta, &.{
        .{ .input_tokens = 25, .output_tokens = 15 },
    }, try replayUsageEvents(sse, &buf));
}

test "EventIterator: several cumulative message_deltas with input and cache counters settle once" {
    const sse =
        "data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_2\",\"usage\":{\"input_tokens\":2679,\"cache_read_input_tokens\":120,\"output_tokens\":3}}}\n\n" ++
        usage_sse_text_block ++
        "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":null},\"usage\":{\"output_tokens\":200}}\n\n" ++
        "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"input_tokens\":10682,\"cache_read_input_tokens\":120,\"output_tokens\":510}}\n\n" ++
        "data: {\"type\":\"message_stop\"}\n\n";
    var buf: [4]UsageDelta = undefined;
    try std.testing.expectEqualSlices(UsageDelta, &.{
        .{ .input_tokens = 10682, .cache_read_input_tokens = 120, .output_tokens = 510 },
    }, try replayUsageEvents(sse, &buf));
}

test "EventIterator: a zero message_start placeholder leaves the whole message_delta report" {
    const sse =
        "data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_3\",\"usage\":{\"input_tokens\":0,\"output_tokens\":0}}}\n\n" ++
        usage_sse_text_block ++
        "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"input_tokens\":1200,\"output_tokens\":80,\"cache_read_input_tokens\":9000}}\n\n" ++
        "data: {\"type\":\"message_stop\"}\n\n";
    var buf: [4]UsageDelta = undefined;
    try std.testing.expectEqualSlices(UsageDelta, &.{
        .{ .input_tokens = 1200, .output_tokens = 80, .cache_read_input_tokens = 9000 },
    }, try replayUsageEvents(sse, &buf));
}

test "EventIterator: message_delta revising input_tokens down when cache tokens split out replaces message_start estimate" {
    const sse =
        "data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_4\",\"usage\":{\"input_tokens\":8607,\"output_tokens\":0,\"cache_read_input_tokens\":0,\"cache_creation_input_tokens\":0}}}\n\n" ++
        usage_sse_text_block ++
        "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"input_tokens\":1434,\"output_tokens\":65,\"cache_read_input_tokens\":16000,\"cache_creation_input_tokens\":0}}\n\n" ++
        "data: {\"type\":\"message_stop\"}\n\n";
    var buf: [4]UsageDelta = undefined;
    try std.testing.expectEqualSlices(UsageDelta, &.{
        .{ .input_tokens = 1434, .output_tokens = 65, .cache_read_input_tokens = 16000 },
    }, try replayUsageEvents(sse, &buf));
}

test "EventIterator: message_delta revising input_tokens to zero overrides message_start estimate" {
    const sse =
        "data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_5\",\"usage\":{\"input_tokens\":8607,\"output_tokens\":0}}}\n\n" ++
        usage_sse_text_block ++
        "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"input_tokens\":0,\"output_tokens\":65,\"cache_read_input_tokens\":16000}}\n\n" ++
        "data: {\"type\":\"message_stop\"}\n\n";
    var buf: [4]UsageDelta = undefined;
    try std.testing.expectEqualSlices(UsageDelta, &.{
        .{ .input_tokens = 0, .output_tokens = 65, .cache_read_input_tokens = 16000 },
    }, try replayUsageEvents(sse, &buf));
}

test "EventIterator: clean EOF after stop_reason without message_stop still flushes reconciled usage" {
    const sse =
        "data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_6\",\"usage\":{\"input_tokens\":8607,\"output_tokens\":0}}}\n\n" ++
        usage_sse_text_block ++
        "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"input_tokens\":1434,\"output_tokens\":65,\"cache_read_input_tokens\":16000}}\n\n";
    var buf: [4]UsageDelta = undefined;
    try std.testing.expectEqualSlices(UsageDelta, &.{
        .{ .input_tokens = 1434, .output_tokens = 65, .cache_read_input_tokens = 16000 },
    }, try replayUsageEvents(sse, &buf));
}

test "EventIterator: incomplete stream before stop_reason does not emit speculative message_start usage" {
    const sse =
        "data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_7\",\"usage\":{\"input_tokens\":8607,\"output_tokens\":0}}}\n\n" ++
        usage_sse_text_block;
    var reader = std.Io.Reader.fixed(sse);
    var it = EventIterator.init(&reader);
    defer it.deinit(std.testing.allocator);
    var saw_usage = false;
    var saw_incomplete = false;
    while (true) {
        const ev_opt = it.next(std.testing.allocator) catch |err| {
            try std.testing.expectEqual(error.StreamIncomplete, err);
            saw_incomplete = true;
            break;
        };
        const ev = ev_opt orelse break;
        defer ev.deinit(std.testing.allocator);
        if (ev == .usage) saw_usage = true;
    }
    try std.testing.expect(saw_incomplete);
    try std.testing.expect(!saw_usage);
}

test "EventIterator: an unrecognized stop_reason still counts as reported" {
    const sse =
        "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"future_unrecognized_stop\"}}\n\n";
    var reader = std.Io.Reader.fixed(sse);
    var it = EventIterator.init(&reader);
    try std.testing.expect(try it.next(std.testing.allocator) == null);
    try std.testing.expect(it.last_stop_reason == .unknown);
}

test "EventIterator: model_context_window_exceeded and refusal record abnormal stop and model_error" {
    for ([_]struct { raw: []const u8, expected: StopReason, cat: model_error.Category }{
        .{ .raw = "model_context_window_exceeded", .expected = .context_window_exceeded, .cat = .context_window },
        .{ .raw = "refusal", .expected = .refusal, .cat = .unknown },
        .{ .raw = "pause_turn", .expected = .pause_turn, .cat = .unknown },
    }) |case| {
        var capture: model_error.Capture = .{};
        const scope = model_error.Scope.enter(&capture);
        defer scope.exit();
        model_error.noteResponseHead(200, "req_test_1731", null, "");

        var sse_buf: [256]u8 = undefined;
        const sse = try std.fmt.bufPrint(
            &sse_buf,
            "data: {{\"type\":\"message_delta\",\"delta\":{{\"stop_reason\":\"{s}\"}}}}\n\n",
            .{case.raw},
        );
        var reader = std.Io.Reader.fixed(sse);
        var it = EventIterator.init(&reader);
        try std.testing.expect(try it.next(std.testing.allocator) == null);
        try std.testing.expectEqual(case.expected, it.last_stop_reason);
        try std.testing.expect(capture.has_failure);
        var detail: model_error.Detail = .{};
        capture.finish(&detail);
        try std.testing.expectEqual(case.cat, detail.category);
        try std.testing.expectEqualStrings(case.raw, detail.view().code.?);
        try std.testing.expectEqual(@as(?u16, 200), detail.http_status);
    }
}

test "EventIterator: message_stop without any stop_reason is StreamIncomplete" {
    // The frame tail arrived, but the stream never said how it stopped: the
    // same hole as an EOF before message_delta (issue #269 review).
    const sse =
        "data: {\"type\":\"content_block_delta\",\"delta\":{\"text\":\"x\"}}\n\n" ++
        "data: {\"type\":\"message_stop\"}\n\n";
    var reader = std.Io.Reader.fixed(sse);
    var it = EventIterator.init(&reader);
    const e1 = (try it.next(std.testing.allocator)).?;
    defer e1.deinit(std.testing.allocator);
    try std.testing.expectError(error.StreamIncomplete, it.next(std.testing.allocator));
    try std.testing.expect(try it.next(std.testing.allocator) == null);
}

test "EventIterator: message_stop with a tool_use block still open is StreamIncomplete, not a silent drop" {
    const sse =
        "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"tool_use\",\"id\":\"t1\",\"name\":\"Write\",\"input\":{}}}\n\n" ++
        "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"{\\\"file_path\"}}\n\n" ++
        "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"tool_use\"}}\n\n" ++
        "data: {\"type\":\"message_stop\"}\n\n";
    var reader = std.Io.Reader.fixed(sse);
    var it = EventIterator.init(&reader);
    defer it.deinit(std.testing.allocator);
    try std.testing.expectError(error.StreamIncomplete, it.next(std.testing.allocator));
}

test "EventIterator: a server tool call without its result is a complete pause_turn" {
    // Anthropic pauses long server-tool turns: server_tool_use, then
    // stop_reason pause_turn, and no web_search_tool_result yet. The tool runs
    // server-side, so nothing the client must execute is half-delivered.
    const sse =
        "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"server_tool_use\",\"id\":\"srv_1\",\"name\":\"web_search\",\"input\":{}}}\n\n" ++
        "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
        "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"pause_turn\"}}\n\n" ++
        "data: {\"type\":\"message_stop\"}\n\n";
    var reader = std.Io.Reader.fixed(sse);
    var it = EventIterator.init(&reader);
    defer it.deinit(std.testing.allocator);
    while (try it.next(std.testing.allocator)) |ev| {
        defer ev.deinit(std.testing.allocator);
        if (@as(std.meta.Tag(Event), ev) == .done) break;
    }
    try std.testing.expect(it.last_stop_reason == .pause_turn);
}

test "EventIterator: EOF inside an open tool_use block is StreamIncomplete even after a stop_reason" {
    // A non-conforming tail: the tool block never closed, so its arguments
    // are partial and the call must not be dropped silently.
    const sse =
        "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"tool_use\",\"id\":\"t1\",\"name\":\"Read\",\"input\":{}}}\n\n" ++
        "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"{\\\"file\"}}\n\n" ++
        "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"tool_use\"}}\n\n";
    var reader = std.Io.Reader.fixed(sse);
    var it = EventIterator.init(&reader);
    defer it.deinit(std.testing.allocator);
    try std.testing.expectError(error.StreamIncomplete, it.next(std.testing.allocator));
}

test "EventIterator: abort before first event" {
    var sig = AbortSignal.init();
    sig.abort(.user_ctrl_c);
    const sse = "data: {\"type\":\"content_block_delta\",\"delta\":{\"text\":\"x\"}}\n";
    var reader = std.Io.Reader.fixed(sse);
    var it = EventIterator.initWithAbort(&reader, &sig);
    try std.testing.expectError(error.Aborted, it.next(std.testing.allocator));
}

test "EventIterator: abort between events" {
    var sig = AbortSignal.init();
    const sse =
        "data: {\"type\":\"content_block_delta\",\"delta\":{\"text\":\"a\"}}\n" ++
        "data: {\"type\":\"content_block_delta\",\"delta\":{\"text\":\"b\"}}\n";
    var reader = std.Io.Reader.fixed(sse);
    var it = EventIterator.initWithAbort(&reader, &sig);
    const e1 = (try it.next(std.testing.allocator)).?;
    defer e1.deinit(std.testing.allocator);
    sig.abort(.user_ctrl_c);
    try std.testing.expectError(error.Aborted, it.next(std.testing.allocator));
}

test "EventIterator: an empty 200 body is StreamIncomplete, not an empty answer" {
    // No event at all (a proxy that answered 200 with nothing): the stream never
    // said how it stopped, so it must not read as an empty end_turn.
    var reader = std.Io.Reader.fixed("");
    var it = EventIterator.init(&reader);
    defer it.deinit(std.testing.allocator);
    try std.testing.expectError(error.StreamIncomplete, it.next(std.testing.allocator));
    try std.testing.expect(try it.next(std.testing.allocator) == null);
}

// ============================================================================
// M1.10 真实 napi 代理风格 fixture 测试
// ============================================================================

test "napi-style: content_block_start with nested-end type + input_json_delta accumulation" {
    // 对齐 `napi.origintask.cn` 真实返回：
    //   content_block 的字段顺序是 id/input/name/type（type 在末尾）
    //   initial input 是空 {}；参数通过后续 input_json_delta 累加
    const sse =
        "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"id\":\"toolu_abc\",\"input\":{},\"name\":\"Glob\",\"type\":\"tool_use\"}}\n" ++
        "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"{\\\"path\\\":\\\"/tmp\\\"}\"}}\n" ++
        "data: {\"type\":\"content_block_stop\",\"index\":0}\n" ++
        "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"}}\n" ++
        "data: {\"type\":\"message_stop\"}\n";
    var reader = std.Io.Reader.fixed(sse);
    var it = EventIterator.init(&reader);
    defer it.deinit(std.testing.allocator);

    const e1 = (try it.next(std.testing.allocator)).?;
    defer e1.deinit(std.testing.allocator);
    try std.testing.expect(@as(std.meta.Tag(Event), e1) == .tool_use_start);
    try std.testing.expectEqualStrings("toolu_abc", e1.tool_use_start.id);
    try std.testing.expectEqualStrings("Glob", e1.tool_use_start.name);
    try std.testing.expectEqualStrings("{\"path\":\"/tmp\"}", e1.tool_use_start.input_json);

    const e2 = (try it.next(std.testing.allocator)).?;
    defer e2.deinit(std.testing.allocator);
    try std.testing.expect(@as(std.meta.Tag(Event), e2) == .done);
}

test "napi-style: multiple input_json_delta across chunks accumulate" {
    // 真实场景：tool input 参数较长时 LLM 会把 partial_json 拆成多段
    const sse =
        "data: {\"type\":\"content_block_start\",\"content_block\":{\"id\":\"t1\",\"input\":{},\"name\":\"Bash\",\"type\":\"tool_use\"}}\n" ++
        "data: {\"type\":\"content_block_delta\",\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"{\\\"comm\"}}\n" ++
        "data: {\"type\":\"content_block_delta\",\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"and\\\":\\\"\"}}\n" ++
        "data: {\"type\":\"content_block_delta\",\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"ls -la\\\"}\"}}\n" ++
        "data: {\"type\":\"content_block_stop\"}\n";
    var reader = std.Io.Reader.fixed(sse);
    var it = EventIterator.init(&reader);
    defer it.deinit(std.testing.allocator);

    const ev = (try it.next(std.testing.allocator)).?;
    defer ev.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("{\"command\":\"ls -la\"}", ev.tool_use_start.input_json);
}

test "napi-style: text + tool_use in same stream" {
    // LLM 先说几句话，再调工具
    const sse =
        "data: {\"type\":\"content_block_start\",\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n" ++
        "data: {\"type\":\"content_block_delta\",\"delta\":{\"type\":\"text_delta\",\"text\":\"Let me check.\"}}\n" ++
        "data: {\"type\":\"content_block_stop\"}\n" ++
        "data: {\"type\":\"content_block_start\",\"content_block\":{\"id\":\"t1\",\"input\":{},\"name\":\"Read\",\"type\":\"tool_use\"}}\n" ++
        "data: {\"type\":\"content_block_delta\",\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"{\\\"path\\\":\\\"/x\\\"}\"}}\n" ++
        "data: {\"type\":\"content_block_stop\"}\n" ++
        "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"}}\n" ++
        "data: {\"type\":\"message_stop\"}\n";
    var reader = std.Io.Reader.fixed(sse);
    var it = EventIterator.init(&reader);
    defer it.deinit(std.testing.allocator);

    const e1 = (try it.next(std.testing.allocator)).?;
    defer e1.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("Let me check.", e1.text_delta);

    const e2 = (try it.next(std.testing.allocator)).?;
    defer e2.deinit(std.testing.allocator);
    try std.testing.expect(@as(std.meta.Tag(Event), e2) == .tool_use_start);
    try std.testing.expectEqualStrings("Read", e2.tool_use_start.name);
    try std.testing.expectEqualStrings("{\"path\":\"/x\"}", e2.tool_use_start.input_json);

    const e3 = (try it.next(std.testing.allocator)).?;
    defer e3.deinit(std.testing.allocator);
    try std.testing.expect(@as(std.meta.Tag(Event), e3) == .done);
}

test "napi-style: tool_use with empty input keeps {}" {
    // 某些工具不接受参数，input_json_delta 不会出现
    const sse =
        "data: {\"type\":\"content_block_start\",\"content_block\":{\"id\":\"t1\",\"input\":{},\"name\":\"NoArgTool\",\"type\":\"tool_use\"}}\n" ++
        "data: {\"type\":\"content_block_stop\"}\n";
    var reader = std.Io.Reader.fixed(sse);
    var it = EventIterator.init(&reader);
    defer it.deinit(std.testing.allocator);

    const ev = (try it.next(std.testing.allocator)).?;
    defer ev.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("{}", ev.tool_use_start.input_json);
}

test "napi-style: two tool_use in one message" {
    // 并行调多个工具
    const sse =
        "data: {\"type\":\"content_block_start\",\"content_block\":{\"id\":\"t1\",\"input\":{},\"name\":\"A\",\"type\":\"tool_use\"}}\n" ++
        "data: {\"type\":\"content_block_delta\",\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"{\\\"x\\\":1}\"}}\n" ++
        "data: {\"type\":\"content_block_stop\"}\n" ++
        "data: {\"type\":\"content_block_start\",\"content_block\":{\"id\":\"t2\",\"input\":{},\"name\":\"B\",\"type\":\"tool_use\"}}\n" ++
        "data: {\"type\":\"content_block_delta\",\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"{\\\"y\\\":2}\"}}\n" ++
        "data: {\"type\":\"content_block_stop\"}\n";
    var reader = std.Io.Reader.fixed(sse);
    var it = EventIterator.init(&reader);
    defer it.deinit(std.testing.allocator);

    const e1 = (try it.next(std.testing.allocator)).?;
    defer e1.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("t1", e1.tool_use_start.id);
    try std.testing.expectEqualStrings("{\"x\":1}", e1.tool_use_start.input_json);

    const e2 = (try it.next(std.testing.allocator)).?;
    defer e2.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("t2", e2.tool_use_start.id);
    try std.testing.expectEqualStrings("{\"y\":2}", e2.tool_use_start.input_json);
}

test "extractInputJsonDelta: non-input-json-delta returns null" {
    // text_delta 不应被当成 input_json_delta
    const data = "{\"type\":\"content_block_delta\",\"delta\":{\"type\":\"text_delta\",\"text\":\"hi\"}}";
    try std.testing.expect(extractInputJsonDelta(data) == null);
}

test "extractInputJsonDelta: napi order works" {
    const data = "{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"abc\"}}";
    try std.testing.expectEqualStrings("abc", extractInputJsonDelta(data).?);
}

test "extractToolUse: napi field order works" {
    const data = "{\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"id\":\"toolu_xyz\",\"input\":{},\"name\":\"Grep\",\"type\":\"tool_use\"}}";
    const tu = extractToolUse(data).?;
    try std.testing.expectEqualStrings("toolu_xyz", tu.id);
    try std.testing.expectEqualStrings("Grep", tu.name);
}

test "validateJsonObject: valid passes" {
    try validateJsonObject("{\"a\":1,\"b\":[2,3]}");
}

test "validateJsonObject: invalid errors" {
    try std.testing.expectError(error.InvalidJson, validateJsonObject("{not json}"));
    try std.testing.expectError(error.InvalidJson, validateJsonObject("{\"a\":}"));
}

test "extractServerToolUse: web_search query" {
    const data = "{\"type\":\"content_block_start\",\"index\":1,\"content_block\":{\"type\":\"server_tool_use\",\"id\":\"srvtoolu_x\",\"name\":\"web_search\",\"input\":{\"query\":\"zig 0.16 release notes\"}}}";
    const r = extractServerToolUse(data).?;
    try std.testing.expectEqualStrings("web_search", r.name);
    try std.testing.expectEqualStrings("zig 0.16 release notes", r.query);
}

test "extractServerToolUse: returns null for tool_use" {
    const data = "{\"type\":\"content_block_start\",\"content_block\":{\"type\":\"tool_use\",\"id\":\"t1\",\"name\":\"Bash\",\"input\":{}}}";
    try std.testing.expect(extractServerToolUse(data) == null);
}

test "extractServerToolResult: gets content array" {
    const data = "{\"type\":\"content_block_start\",\"index\":2,\"content_block\":{\"type\":\"web_search_tool_result\",\"tool_use_id\":\"srvtoolu_x\",\"content\":[{\"type\":\"web_search_result\",\"title\":\"Zig 0.16\",\"url\":\"https://ziglang.org/news/0.16.0/\"}]}}";
    const r = extractServerToolResult(data).?;
    try std.testing.expect(std.mem.indexOf(u8, r.content_array_raw, "Zig 0.16") != null);
}

test "renderWebSearchResults: single result" {
    const arr = "[{\"type\":\"web_search_result\",\"title\":\"Zig 0.16\",\"url\":\"https://example.org/0.16\"}]";
    const out = try renderWebSearchResults(std.testing.allocator, arr);
    defer std.testing.allocator.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "[Web search: 1 result]") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "Zig 0.16") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "https://example.org/0.16") != null);
}

test "renderWebSearchResults: empty array → 不打噪音(回归:旧版误显示 0 results)" {
    // 真后端(代理)发 content:[](只喂模型不透传)。此时必须**不**渲染 "0 results"
    // ——那行对用户是误导(实际有结果)。返回空串。
    const out = try renderWebSearchResults(std.testing.allocator, "[]");
    defer std.testing.allocator.free(out);
    try std.testing.expectEqualStrings("", out);
    try std.testing.expect(std.mem.indexOf(u8, out, "0 results") == null);
}

test "EventIterator: 真后端形态(空数组 + 占位 query)不打噪音" {
    // 复刻 napi.metask-ai.com 真实响应:server_tool_use query 占位 "web search",
    // web_search_tool_result content:[]。旧版会吐 [Web search: "web search"] + [Web search: 0 results]
    // 这两行噪音。修复后:搜索标记不含 query 字面、空结果不打 "0 results"。
    const sse =
        "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"server_tool_use\",\"id\":\"srvtoolu_x\",\"name\":\"web_search\",\"input\":{\"query\":\"web search\"}}}\n" ++
        "data: {\"type\":\"content_block_start\",\"index\":1,\"content_block\":{\"type\":\"web_search_tool_result\",\"tool_use_id\":\"srvtoolu_x\",\"content\":[]}}\n" ++
        "data: {\"type\":\"content_block_delta\",\"delta\":{\"text\":\"今天的 AI 新闻...\"}}\n" ++
        "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"}}\n" ++
        "data: {\"type\":\"message_stop\"}\n";
    var reader = std.Io.Reader.fixed(sse);
    var it = EventIterator.init(&reader);
    defer it.deinit(std.testing.allocator);

    // 收集所有 text_delta 拼起来
    var all: std.ArrayList(u8) = .empty;
    defer all.deinit(std.testing.allocator);
    while (try it.next(std.testing.allocator)) |ev| {
        defer ev.deinit(std.testing.allocator);
        if (ev == .text_delta) try all.appendSlice(std.testing.allocator, ev.text_delta);
        if (ev == .web_search_result) try all.appendSlice(std.testing.allocator, ev.web_search_result.ui_text);
        if (ev == .done) break;
    }
    const s = all.items;
    // 不含占位 query 字面、不含 "0 results"
    try std.testing.expect(std.mem.indexOf(u8, s, "\"web search\"") == null);
    try std.testing.expect(std.mem.indexOf(u8, s, "0 results") == null);
    // 出 "Did 1 search in"(对齐 cc),且模型回答透传
    try std.testing.expect(std.mem.indexOf(u8, s, "Did 1 search in") != null);
    try std.testing.expect(std.mem.indexOf(u8, s, "今天的 AI 新闻") != null);
}

test "renderWebSearchResults: multiple results" {
    const arr =
        "[{\"type\":\"web_search_result\",\"title\":\"A\",\"url\":\"https://a/\"}," ++
        "{\"type\":\"web_search_result\",\"title\":\"B\",\"url\":\"https://b/\"}," ++
        "{\"type\":\"web_search_result\",\"title\":\"C\",\"url\":\"https://c/\"}]";
    const out = try renderWebSearchResults(std.testing.allocator, arr);
    defer std.testing.allocator.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "3 results") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "A") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "C") != null);
}

test "StopReason.fromStr" {
    try std.testing.expect(StopReason.fromStr("max_tokens") == .max_tokens);
    try std.testing.expect(StopReason.fromStr("end_turn") == .end_turn);
    try std.testing.expect(StopReason.fromStr("tool_use") == .tool_use);
    try std.testing.expect(StopReason.fromStr("pause_turn") == .pause_turn);
    try std.testing.expect(StopReason.fromStr("refusal") == .refusal);
    try std.testing.expect(StopReason.fromStr("garbage") == .unknown);
}

test "EventIterator records last_stop_reason from message_delta" {
    const a = std.testing.allocator;
    const sse =
        "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"max_tokens\"},\"usage\":{\"output_tokens\":5}}\n\n" ++
        "data: {\"type\":\"message_stop\"}\n\n";
    var reader = std.Io.Reader.fixed(sse);
    var it = EventIterator.init(&reader);
    defer it.deinit(a);
    // drain
    while (try it.next(a)) |ev| {
        ev.deinit(a);
    }
    try std.testing.expect(it.last_stop_reason == .max_tokens);
}

test "extractThinkingDelta: 从 thinking_delta 事件提取 thinking 内容" {
    const a = std.testing.allocator;
    const sse =
        "data: {\"type\":\"content_block_delta\",\"delta\":{\"type\":\"thinking_delta\",\"thinking\":\"let me think\"}}\n\n";
    var reader = std.Io.Reader.fixed(sse);
    var it = EventIterator.init(&reader);
    defer it.deinit(a);
    var got: ?[]u8 = null;
    if (try it.next(a)) |ev| {
        switch (ev) {
            .thinking_delta => |t| got = t,
            else => ev.deinit(a),
        }
    }
    defer if (got) |g| a.free(g);
    try std.testing.expect(got != null);
    try std.testing.expectEqualStrings("let me think", got.?);
}

test "extractThinkingDelta: 非 thinking_delta 事件返回 null" {
    const a = std.testing.allocator;
    const sse =
        "data: {\"type\":\"content_block_delta\",\"delta\":{\"type\":\"text_delta\",\"text\":\"hello\"}}\n\n";
    var reader = std.Io.Reader.fixed(sse);
    var it = EventIterator.init(&reader);
    defer it.deinit(a);
    if (try it.next(a)) |ev| {
        switch (ev) {
            .thinking_delta => |t| {
                a.free(t);
                return error.UnexpectedThinking;
            },
            else => ev.deinit(a),
        }
    }
}

test "extractThinkingDelta: unescape 转义内容" {
    const a = std.testing.allocator;
    const sse =
        "data: {\"type\":\"content_block_delta\",\"delta\":{\"type\":\"thinking_delta\",\"thinking\":\"line1\\nline2\"}}\n\n";
    var reader = std.Io.Reader.fixed(sse);
    var it = EventIterator.init(&reader);
    defer it.deinit(a);
    var got: ?[]u8 = null;
    if (try it.next(a)) |ev| {
        switch (ev) {
            .thinking_delta => |t| got = t,
            else => ev.deinit(a),
        }
    }
    defer if (got) |g| a.free(g);
    try std.testing.expect(got != null);
    try std.testing.expectEqualStrings("line1\nline2", got.?);
}

const Transcript = struct {
    text: std.ArrayList(u8) = .empty,
    thinking: std.ArrayList(u8) = .empty,
    tools: std.ArrayList(u8) = .empty,
    kinds: std.ArrayList(std.meta.Tag(Event)) = .empty,
    stop: StopReason = .unknown,

    fn read(a: std.mem.Allocator, sse: []const u8) !Transcript {
        var reader = std.Io.Reader.fixed(sse);
        var it = EventIterator.init(&reader);
        defer it.deinit(a);
        var out: Transcript = .{};
        errdefer out.deinit(a);
        while (try it.next(a)) |ev| {
            defer ev.deinit(a);
            switch (ev) {
                .text_delta => |t| try out.text.appendSlice(a, t),
                .thinking_delta => |t| try out.thinking.appendSlice(a, t),
                .tool_use_start => |t| try out.tools.print(a, "{s}:{s};", .{ t.name, t.input_json }),
                else => {},
            }
            try out.kinds.append(a, std.meta.activeTag(ev));
        }
        out.stop = it.last_stop_reason;
        return out;
    }

    fn deinit(self: *Transcript, a: std.mem.Allocator) void {
        self.text.deinit(a);
        self.thinking.deinit(a);
        self.tools.deinit(a);
        self.kinds.deinit(a);
    }
};

const BLOCK_END = "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n";
const TURN_END = "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"}}\n\ndata: {\"type\":\"message_stop\"}\n\n";
const TOOL_OPEN = "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"tool_use\",\"id\":\"t1\",\"name\":\"Write\",\"input\":{}}}\n\n";

fn splitDelta(a: std.mem.Allocator, delta_type: []const u8, field: []const u8, raw: []const u8, cut: usize) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    for ([_][]const u8{ raw[0..cut], raw[cut..] }) |part|
        try out.print(a, "data: {{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{{\"type\":\"{s}\",\"{s}\":\"{s}\"}}}}\n\n", .{ delta_type, field, part });
    return out.toOwnedSlice(a);
}

fn endsInsideEscape(part: []const u8) bool {
    var run: usize = 0;
    while (run < part.len and part[part.len - 1 - run] == '\\') run += 1;
    return run % 2 == 1;
}

test "EventIterator: a surrogate pair cut at any byte arrives whole in text, thinking and tool input" {
    const a = std.testing.allocator;
    const prose = "a\\n\\uD83D\\uDE00\\\\b";
    for (1..prose.len) |cut| {
        if (endsInsideEscape(prose[0..cut])) continue;
        inline for (.{ .{ "text_delta", "text" }, .{ "thinking_delta", "thinking" } }) |kind| {
            const deltas = try splitDelta(a, kind[0], kind[1], prose, cut);
            defer a.free(deltas);
            const wire = try std.mem.concat(a, u8, &.{ deltas, BLOCK_END, TURN_END });
            defer a.free(wire);
            var got = try Transcript.read(a, wire);
            defer got.deinit(a);
            try std.testing.expectEqualStrings("a\n\u{1F600}\\b", @field(got, kind[1]).items);
        }
    }
    const input = "{\\\"t\\\":\\\"\\\\ud83d\\\\ude00 \\uD83D\\uDE00 \\\\n\\\"}";
    for (1..input.len) |cut| {
        if (endsInsideEscape(input[0..cut])) continue;
        const deltas = try splitDelta(a, "input_json_delta", "partial_json", input, cut);
        defer a.free(deltas);
        const wire = try std.mem.concat(a, u8, &.{ TOOL_OPEN, deltas, BLOCK_END, TURN_END });
        defer a.free(wire);
        var got = try Transcript.read(a, wire);
        defer got.deinit(a);
        try std.testing.expectEqualStrings("Write:{\"t\":\"\\ud83d\\ude00 \u{1F600} \\n\"};", got.tools.items);
    }
}

test "EventIterator: a lone high surrogate is one U+FFFD before whatever ends its block" {
    const a = std.testing.allocator;
    const lone = "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"x\\uD83D\"}}\n\n";
    const think = "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"thinking_delta\",\"thinking\":\"\\uD83D\"}}\n\n";
    const plain = "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"y\"}}\n\n";
    const ping = "event: ping\ndata: {\"type\":\"ping\"}\n\n";
    const Case = struct { wire: []const u8, text: []const u8, thinking: []const u8 = "", kinds: []const std.meta.Tag(Event) };
    for ([_]Case{
        .{ .wire = lone ++ ping ++ plain ++ TURN_END, .text = "x\u{FFFD}y", .kinds = &.{ .text_delta, .text_delta, .done } },
        .{ .wire = lone ++ BLOCK_END ++ TURN_END, .text = "x\u{FFFD}", .kinds = &.{ .text_delta, .text_delta, .done } },
        .{ .wire = lone ++ TURN_END, .text = "x\u{FFFD}", .kinds = &.{ .text_delta, .text_delta, .done } },
        .{ .wire = lone ++ TOOL_OPEN ++ BLOCK_END ++ TURN_END, .text = "x\u{FFFD}", .kinds = &.{ .text_delta, .text_delta, .tool_use_start, .done } },
        .{ .wire = think ++ plain ++ TURN_END, .text = "y", .thinking = "\u{FFFD}", .kinds = &.{ .thinking_delta, .text_delta, .done } },
    }) |case| {
        var got = try Transcript.read(a, case.wire);
        defer got.deinit(a);
        try std.testing.expectEqualStrings(case.text, got.text.items);
        try std.testing.expectEqualStrings(case.thinking, got.thinking.items);
        try std.testing.expectEqualSlices(std.meta.Tag(Event), case.kinds, got.kinds.items);
    }
}

const PRETTY_TURN =
    "event: message_start\ndata: {\ndata:   \"type\": \"message_start\",\ndata:   \"message\": {\ndata:     \"usage\": {\ndata:       \"input_tokens\": 7\ndata:     }\ndata:   }\ndata: }\n\n" ++
    "event: content_block_delta\ndata: {\r\ndata:   \"type\": \"content_block_delta\",\r\n: keep-alive\r\ndata:   \"delta\": {\r\ndata:     \"type\": \"text_delta\",\r\ndata:     \"text\": \"hi }\"\r\ndata:   }\r\ndata: }\r\n\r\n" ++
    "data: {\ndata:   \"type\": \"content_block_start\",\ndata:   \"content_block\": {\ndata:     \"type\": \"tool_use\",\ndata:     \"id\": \"t1\",\ndata:     \"name\": \"Read\",\ndata:     \"input\": {}\ndata:   }\ndata: }\n\n" ++
    "data: {\ndata:   \"type\": \"content_block_delta\",\ndata:   \"delta\": {\ndata:     \"type\": \"input_json_delta\",\ndata:     \"partial_json\": \"{\\\"p\\\":1}\"\ndata:   }\ndata: }\n\n" ++
    "data: {\ndata:   \"type\": \"content_block_stop\"\ndata: }\n\n" ++
    "data: {\ndata:   \"type\": \"message_delta\",\ndata:   \"delta\": {\ndata:     \"stop_reason\": \"tool_use\"\ndata:   },\ndata:   \"usage\": {\ndata:     \"output_tokens\": 3\ndata:   }\ndata: }\n\n" ++
    "data: {\ndata:   \"type\": \"message_stop\"\ndata: }";

test "EventIterator: pretty-printed events over several data lines read like single-line ones" {
    const a = std.testing.allocator;
    var got = try Transcript.read(a, PRETTY_TURN);
    defer got.deinit(a);
    try std.testing.expectEqualStrings("hi }", got.text.items);
    try std.testing.expectEqualStrings("Read:{\"p\":1};", got.tools.items);
    try std.testing.expectEqualSlices(std.meta.Tag(Event), &.{ .text_delta, .tool_use_start, .usage, .done }, got.kinds.items);
    try std.testing.expectEqual(StopReason.tool_use, got.stop);
}

test "EventIterator: liveness still counts physical lines of a joined event" {
    const Count = struct {
        progress: usize = 0,
        keepalive: usize = 0,
        fn onProgress(ctx: *anyopaque) void {
            @as(*@This(), @ptrCast(@alignCast(ctx))).progress += 1;
        }
        fn onKeepalive(ctx: *anyopaque) void {
            @as(*@This(), @ptrCast(@alignCast(ctx))).keepalive += 1;
        }
    };
    var count: Count = .{};
    var reader = std.Io.Reader.fixed("data: {\n: ping\ndata: \"type\":\"content_block_delta\",\ndata: \"delta\":{\"text\":\"x\"}}\n\n");
    var it = EventIterator.init(&reader);
    defer it.deinit(std.testing.allocator);
    it.setProgressHook(.{ .ctx = &count, .call = Count.onProgress, .keepalive = Count.onKeepalive });
    const ev = (try it.next(std.testing.allocator)).?;
    defer ev.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("x", ev.text_delta);
    try std.testing.expectEqual(@as(usize, 3), count.progress);
    try std.testing.expectEqual(@as(usize, 1), count.keepalive);
}

test "EventIterator: a stream cut inside a tool call or a joined event is StreamIncomplete and runs nothing" {
    const a = std.testing.allocator;
    const args = "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"{\\\"p\\\":\\\"\\uD83D\"}}\n\n";
    for ([_][]const u8{
        TOOL_OPEN ++ args,
        TOOL_OPEN ++ args ++ "data: {\ndata: \"type\":\"content_block_stop\"",
        "data: {\ndata: \"type\":\"message_delta\",\ndata: \"delta\":{\"stop_reason\":\"end_turn\"}",
    }) |wire| {
        var reader = std.Io.Reader.fixed(wire);
        var it = EventIterator.init(&reader);
        defer it.deinit(a);
        try std.testing.expectError(error.StreamIncomplete, it.next(a));
        try std.testing.expect(try it.next(a) == null);
    }
}

test "EventIterator: a joined event over the limit is StreamTooLong, then terminal" {
    const a = std.testing.allocator;
    const half = MAX_SSE_LINE_BYTES / 2 + 1;
    const wire = try a.alloc(u8, 2 * (half + "data: ".len + 1));
    defer a.free(wire);
    @memset(wire, ' ');
    for ([_]usize{ 0, wire.len / 2 }) |at| {
        @memcpy(wire[at..][0.."data: [".len], "data: [");
        wire[at + wire.len / 2 - 1] = '\n';
    }
    var reader = std.Io.Reader.fixed(wire);
    var it = EventIterator.init(&reader);
    defer it.deinit(a);
    try std.testing.expectError(error.StreamTooLong, it.next(a));
    try std.testing.expect(try it.next(a) == null);
}

test "EventIterator: a refusal inside an open tool_use block ends as that refusal and drops the call" {
    const a = std.testing.allocator;
    var capture: model_error.Capture = .{};
    const scope = model_error.Scope.enter(&capture);
    defer scope.exit();
    model_error.noteResponseHead(200, "req_open_tool", null, "");
    const open = TOOL_OPEN ++ "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"{\\\"p\"}}\n\n" ++
        "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"refusal\"}}\n\n";
    for ([_][]const u8{ open ++ "data: {\"type\":\"message_stop\"}\n\n", open }) |wire| {
        var got = try Transcript.read(a, wire);
        defer got.deinit(a);
        try std.testing.expectEqual(StopReason.refusal, got.stop);
        try std.testing.expectEqual(@as(usize, 0), got.tools.items.len);
        var detail: model_error.Detail = .{};
        capture.finish(&detail);
        try std.testing.expectEqualStrings("refusal", detail.view().code.?);
    }
}

fn readAndDrop(a: std.mem.Allocator, wire: []const u8) !void {
    var got = try Transcript.read(a, wire);
    got.deinit(a);
}

test "EventIterator: every allocation failure surfaces and frees" {
    const lone = "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"x\\uD83D\"}}\n\n";
    const search = "data: {\"type\":\"content_block_start\",\"content_block\":{\"type\":\"server_tool_use\",\"id\":\"s\",\"name\":\"web_search\",\"input\":{}}}\n\n" ++
        "data: {\"type\":\"content_block_delta\",\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"{\\\"query\\\":\\\"zig\\\"}\"}}\n\n" ++ BLOCK_END ++
        "data: {\"type\":\"content_block_start\",\"content_block\":{\"type\":\"web_search_tool_result\",\"tool_use_id\":\"s\",\"content\":[]}}\n\n";
    try std.testing.checkAllAllocationFailures(std.testing.allocator, readAndDrop, .{search ++ lone ++ PRETTY_TURN});
}

fn expectEvents(sse: []const u8, expected: []const []const u8) !void {
    var reader = std.Io.Reader.fixed(sse);
    var overflow: std.ArrayList(u8) = .empty;
    defer overflow.deinit(std.testing.allocator);
    var events: SseEventAssembler = .{};
    defer events.deinit(std.testing.allocator);
    var seen: usize = 0;
    while (try takeSseLine(std.testing.allocator, &reader, &overflow)) |line| {
        const payload = (try events.push(std.testing.allocator, line)) orelse continue;
        try std.testing.expect(seen < expected.len);
        try std.testing.expectEqualStrings(expected[seen], payload);
        seen += 1;
    }
    try std.testing.expectEqual(expected.len, seen);
}

test "SSE events: single data lines pass through, with or without a blank line between them" {
    try expectEvents("data: {\"a\":1}\ndata:{\"b\":[2,\"}\"]} \r\n\ndata: [DONE]\n", &.{ "{\"a\":1}", "{\"b\":[2,\"}\"]}", "[DONE]" });
    try expectEvents("event: x\nid: 1\n: note\ndata:\ndata: plain\n\n", &.{"plain"});
}

test "SSE events: a single data line is borrowed, not copied" {
    var events: SseEventAssembler = .{};
    defer events.deinit(std.testing.allocator);
    const line = "data: {\"a\":\"\\\"}\"}";
    const payload = (try events.push(std.testing.failing_allocator, line)).?;
    try std.testing.expectEqual(line.ptr + "data: ".len, payload.ptr);
}

test "SSE events: several data lines join with a newline and leave when the JSON closes" {
    try expectEvents(
        "event: message\ndata: {\ndata:   \"a\": \"}\\\"\",\n: keep-alive\nid: 7\ndata:   \"b\": [\r\ndata: 1]\ndata: }\n\ndata: {\"c\":3}\n\n",
        &.{ "{\n  \"a\": \"}\\\"\",\n  \"b\": [\n1]\n}", "{\"c\":3}" },
    );
}

test "SSE events: the last event needs no blank line, an unclosed one leaves at the blank line and never at the end" {
    try expectEvents("data: {\ndata: \"a\":1}", &.{"{\n\"a\":1}"});
    try expectEvents("data: {\"a\":1\n\ndata: {\"b\":2}\n", &.{ "{\"a\":1", "{\"b\":2}" });
    try expectEvents("data: {\ndata: \"a\":1", &.{});
}

test "SSE events: a joined event stays under the line limit" {
    const a = std.testing.allocator;
    const half = try a.alloc(u8, MAX_SSE_LINE_BYTES / 2);
    defer a.free(half);
    @memset(half, 'x');
    @memcpy(half[0.."data: [\"".len], "data: [\"");
    var events: SseEventAssembler = .{};
    defer events.deinit(a);
    try std.testing.expect(try events.push(a, half) == null);
    @memcpy(half[0.."data: xx".len], "data: xx");
    try std.testing.expect(try events.push(a, half) == null);
    try std.testing.expectError(error.StreamTooLong, events.push(a, half));
    try std.testing.expect(events.buffer.items.len <= MAX_SSE_LINE_BYTES);
}

test "SSE lines: longer than the reader buffer, cut at the limit" {
    const a = std.testing.allocator;
    var source = std.Io.Reader.fixed("data: " ++ "y" ** 500 ++ "\nnext\n");
    var small: [32]u8 = undefined;
    var limited = std.Io.Reader.limited(&source, .unlimited, &small);
    var overflow: std.ArrayList(u8) = .empty;
    defer overflow.deinit(a);
    try std.testing.expectEqual(@as(usize, 506), (try takeSseLine(a, &limited.interface, &overflow)).?.len);
    try std.testing.expectEqualStrings("next", (try takeSseLine(a, &limited.interface, &overflow)).?);
    try std.testing.expect(try takeSseLine(a, &limited.interface, &overflow) == null);
}

fn assembleAll(allocator: std.mem.Allocator, sse: []const u8) !void {
    var source = std.Io.Reader.fixed(sse);
    var small: [16]u8 = undefined;
    var limited = std.Io.Reader.limited(&source, .unlimited, &small);
    var overflow: std.ArrayList(u8) = .empty;
    defer overflow.deinit(allocator);
    var events: SseEventAssembler = .{};
    defer events.deinit(allocator);
    while (try takeSseLine(allocator, &limited.interface, &overflow)) |line| _ = try events.push(allocator, line);
}

test "SSE events: every allocation failure surfaces and frees" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, assembleAll, .{
        "data: {\ndata: \"key\": \"" ++ "z" ** 200 ++ "\",\ndata: \"n\": [1,\ndata: 2]}\n\n",
    });
}

const TEST_PREFIX: reasoning_item.Digest = @splat('a');

fn captureDetails(allocator: std.mem.Allocator, deltas: []const []const u8) !?[]u8 {
    var capture = reasoning_capture.ReasoningDetails.init(allocator, TEST_PREFIX);
    defer capture.deinit();
    for (deltas) |delta| try capture.observe(delta);
    return capture.finish();
}

fn expectDetails(expected: ?[]const u8, deltas: []const []const u8) !void {
    const item = try captureDetails(std.testing.allocator, deltas) orelse
        return std.testing.expectEqual(@as(?[]const u8, null), expected);
    defer std.testing.allocator.free(item);
    const details = reasoning_item.openRouterDetails(.{ .model = "m", .json = item }, .{ .model = "m", .prefix = TEST_PREFIX }).?;
    try std.testing.expectEqualStrings(expected orelse return error.TestUnexpectedItem, details);
}

test "ReasoningDetails merges text fragments by index and lets a signature close the block" {
    try expectDetails(
        "[{\"type\":\"reasoning.text\",\"text\":\"one \\uD83D\\uDE00\",\"signature\":\"s1\",\"id\":\"r1\",\"format\":\"anthropic-claude-v1\",\"index\":0,\"x_new\":{\"k\":1}}," ++
            "{\"type\":\"reasoning.text\",\"text\":\"two\",\"index\":1,\"signature\":\"s2\"}," ++
            "{\"type\":\"reasoning.text\",\"text\":\"three\",\"signature\":\"s3\",\"index\":1}]",
        &.{
            "{\"reasoning_details\":[{\"type\":\"reasoning.text\",\"text\":\"one \\uD83D\",\"signature\":null,\"id\":null,\"format\":\"anthropic-claude-v1\",\"index\":0,\"x_new\":{\"k\":1}}]}",
            "{\"reasoning_details\":[{\"type\":\"reasoning.text\",\"text\":\"\\uDE00\",\"id\":\"r1\",\"index\":0}]}",
            "{\"reasoning_details\":[{\"type\":\"reasoning.text\",\"text\":\"two\",\"index\":1}]}",
            "{\"reasoning_details\":[{\"type\":\"reasoning.text\",\"signature\":\"s1\",\"index\":0},{\"type\":\"reasoning.text\",\"signature\":\"s2\",\"index\":1}]}",
            "{\"reasoning_details\":[{\"type\":\"reasoning.text\",\"text\":\"three\",\"signature\":\"s3\",\"index\":1}]}",
            "{\"content\":\"x\"}",
        },
    );
}

test "ReasoningDetails keeps encrypted entries whole and apart, and merges summary fragments" {
    try expectDetails(
        "[{\"type\":\"reasoning.summary\",\"summary\":\"plan it\",\"index\":0}," ++
            "{\"type\":\"reasoning.encrypted\",\"data\":\"AAA\",\"id\":\"rs_1\",\"index\":0}," ++
            "{\"type\":\"reasoning.encrypted\",\"data\":\"BBB\",\"id\":\"rs_2\",\"index\":0}]",
        &.{
            "{\"reasoning_details\":[{\"type\":\"reasoning.summary\",\"summary\":\"plan \",\"index\":0}]}",
            "{\"reasoning_details\":[{\"type\":\"reasoning.summary\",\"summary\":\"it\",\"index\":0}]}",
            "{\"reasoning_details\":[{\"type\":\"reasoning.encrypted\",\"data\":\"AAA\",\"id\":\"rs_1\",\"index\":0}]}",
            "{\"reasoning_details\":[{\"type\":\"reasoning.encrypted\",\"data\":\"BBB\",\"id\":\"rs_2\",\"index\":0}]}",
        },
    );
}

test "ReasoningDetails merges neither across an encrypted entry of the same index nor between two ids" {
    try expectDetails(
        "[{\"type\":\"reasoning.summary\",\"summary\":\"first\",\"id\":\"rs_1\",\"index\":0}," ++
            "{\"type\":\"reasoning.encrypted\",\"data\":\"E1\",\"id\":\"rs_1\",\"index\":0}," ++
            "{\"type\":\"reasoning.summary\",\"summary\":\"second half\",\"index\":0,\"id\":\"rs_2\"}," ++
            "{\"type\":\"reasoning.summary\",\"summary\":\"third\",\"id\":\"rs_3\",\"index\":0}," ++
            "{\"type\":\"reasoning.encrypted\",\"data\":\"E2\",\"id\":\"rs_3\",\"index\":0}]",
        &.{
            "{\"reasoning_details\":[{\"type\":\"reasoning.summary\",\"summary\":\"first\",\"id\":\"rs_1\",\"index\":0}]}",
            "{\"reasoning_details\":[{\"type\":\"reasoning.encrypted\",\"data\":\"E1\",\"id\":\"rs_1\",\"index\":0}]}",
            "{\"reasoning_details\":[{\"type\":\"reasoning.summary\",\"summary\":\"second \",\"index\":0}]}",
            "{\"reasoning_details\":[{\"type\":\"reasoning.summary\",\"summary\":\"half\",\"id\":\"rs_2\",\"index\":0}]}",
            "{\"reasoning_details\":[{\"type\":\"reasoning.summary\",\"summary\":\"third\",\"id\":\"rs_3\",\"index\":0}]}",
            "{\"reasoning_details\":[{\"type\":\"reasoning.encrypted\",\"data\":\"E2\",\"id\":\"rs_3\",\"index\":0}]}",
        },
    );
}

test "ReasoningDetails makes no item without state to replay, or with part of it missing" {
    try expectDetails(null, &.{"{\"reasoning_details\":[{\"type\":\"reasoning.text\",\"text\":\"plain\",\"signature\":null}]}"});
    try expectDetails(null, &.{"{\"reasoning_details\":[]}"});
    try expectDetails(null, &.{"{\"reasoning_details\":[{\"type\":\"reasoning.encrypted\",\"data\":\"[REDACTED]\"}]}"});
    try expectDetails(null, &.{"{\"reasoning_details\":[{\"type\":\"reasoning.text\",\"text\":\"a\",\"signature\":\"s\",\"index\":0},{\"type\":\"reasoning.text\",\"text\":\"b\",\"index\":1}]}"});
}

fn captureDetailsUnderPressure(allocator: std.mem.Allocator) !void {
    const item = try captureDetails(allocator, &.{
        "{\"reasoning_details\":[{\"type\":\"reasoning.text\",\"text\":\"a\",\"index\":0}]}",
        "{\"reasoning_details\":[{\"type\":\"reasoning.text\",\"text\":\"b\",\"signature\":\"s\",\"index\":0},{\"type\":\"reasoning.encrypted\",\"data\":\"X\"}]}",
    });
    allocator.free(item.?);
}

test "ReasoningDetails releases everything when an allocation fails" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, captureDetailsUnderPressure, .{});
}

const SignedRead = struct {
    kinds: std.ArrayList(std.meta.Tag(Event)) = .empty,
    item: ?[]u8 = null,

    fn read(a: std.mem.Allocator, sse: []const u8) !SignedRead {
        var reader = std.Io.Reader.fixed(sse);
        var it = EventIterator.init(&reader);
        defer it.deinit(a);
        it.captureSignedThinking(TEST_PREFIX);
        var out: SignedRead = .{};
        errdefer out.deinit(a);
        while (try it.next(a)) |ev| {
            defer ev.deinit(a);
            try out.kinds.append(a, std.meta.activeTag(ev));
            if (ev != .reasoning_item) continue;
            try std.testing.expect(out.item == null);
            out.item = try a.dupe(u8, ev.reasoning_item);
        }
        return out;
    }

    fn deinit(self: *SignedRead, a: std.mem.Allocator) void {
        self.kinds.deinit(a);
        if (self.item) |item| a.free(item);
    }

    fn readAndFree(a: std.mem.Allocator, sse: []const u8) !void {
        var got = try read(a, sse);
        got.deinit(a);
    }
};

const SIGNED_TOOL_TURN = "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"thinking\",\"thinking\":\"\",\"signature\":\"\"}}\n\n" ++
    "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"thinking_delta\",\"thinking\":\"a\\uD83D\"}}\n\n" ++
    "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"thinking_delta\",\"thinking\":\"\\uDE00 b\\uD83D\"}}\n\n" ++
    "data: {\ndata: \"type\":\"content_block_delta\",\"index\":0,\ndata: \"delta\":{\"type\":\"signature_delta\",\"signature\":\"SIG\"}}\n\n" ++ BLOCK_END ++
    "data: {\"type\":\"content_block_start\",\"index\":1,\"content_block\":{\"type\":\"redacted_thinking\",\"data\":\"SECRET\"}}\n\n" ++ BLOCK_END ++
    "data: {\"type\":\"content_block_start\",\"index\":2,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n" ++
    "data: {\"type\":\"content_block_delta\",\"index\":2,\"delta\":{\"type\":\"text_delta\",\"text\":\"x\\uD83D\"}}\n\n" ++ BLOCK_END ++ TOOL_OPEN ++
    "data: {\"type\":\"content_block_delta\",\"index\":3,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"{}\"}}\n\n";

fn stopWith(comptime reason: []const u8) []const u8 {
    return "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"" ++ reason ++ "\"},\"usage\":{\"output_tokens\":3}}\n\n" ++
        "data: {\"type\":\"message_delta\",\"delta\":{},\"usage\":{\"output_tokens\":4}}\n\ndata: {\"type\":\"message_stop\"}\n\n";
}

test "signed thinking: a held half escape leaves first and the item is made once, with the pair whole" {
    const a = std.testing.allocator;
    var got = try SignedRead.read(a, SIGNED_TOOL_TURN ++ BLOCK_END ++ comptime stopWith("tool_use"));
    defer got.deinit(a);
    try std.testing.expectEqualSlices(std.meta.Tag(Event), &.{
        .thinking_delta, .thinking_delta, .thinking_delta, .text_delta, .text_delta, .tool_use_start, .reasoning_item, .usage, .done,
    }, got.kinds.items);
    const item = got.item.?;
    try std.testing.expect(std.mem.indexOf(u8, item, "\"thinking\":\"a\u{1F600} b\u{FFFD}\",\"signature\":\"SIG\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, item, "\"data\":\"SECRET\"") != null);
}

test "signed thinking: an abnormal stop keeps the item back, with the tool call closed or still open" {
    const a = std.testing.allocator;
    inline for (.{ "refusal", "pause_turn", "content_filter", "model_context_window_exceeded" }) |reason| {
        inline for (.{ BLOCK_END, "" }) |tool_end| {
            var got = try SignedRead.read(a, SIGNED_TOOL_TURN ++ tool_end ++ comptime stopWith(reason));
            defer got.deinit(a);
            try std.testing.expect(got.item == null);
            try std.testing.expectEqual(tool_end.len > 0, std.mem.indexOfScalar(std.meta.Tag(Event), got.kinds.items, .tool_use_start) != null);
        }
    }
    try std.testing.expectError(error.StreamIncomplete, SignedRead.read(a, SIGNED_TOOL_TURN ++ comptime stopWith("tool_use")));
}

test "signed thinking: a null stop_reason in the middle of the answer is no report, so later blocks stay in the item" {
    const a = std.testing.allocator;
    const null_stop = "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":null},\"usage\":{\"output_tokens\":1}}\n\n";
    const thinking = "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"thinking\",\"thinking\":\"\",\"signature\":\"";
    const answer = thinking ++ "SIG-1\"}}\n\n" ++ BLOCK_END ++ null_stop ++ thinking ++ "SIG-2\"}}\n\n" ++ BLOCK_END;
    var got = try SignedRead.read(a, answer ++ comptime stopWith("end_turn"));
    defer got.deinit(a);
    const item = got.item.?;
    try std.testing.expect(std.mem.indexOf(u8, item, "\"signature\":\"SIG-1\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, item, "\"signature\":\"SIG-2\"") != null);
    try std.testing.expectError(error.StreamIncomplete, SignedRead.read(a, answer));
}

test "signed thinking: message_stop after nothing but a null stop_reason ends the answer and makes the item once" {
    const a = std.testing.allocator;
    const null_stop = "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":null},\"usage\":{\"output_tokens\":1}}\n\n";
    const signed = "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"thinking\",\"thinking\":\"\",\"signature\":\"SIG-1\"}}\n\n" ++ BLOCK_END;
    const message_stop = "data: {\"type\":\"message_stop\"}\n\n";
    var got = try SignedRead.read(a, signed ++ null_stop ++ message_stop);
    defer got.deinit(a);
    try std.testing.expectEqualSlices(std.meta.Tag(Event), &.{ .reasoning_item, .usage, .done }, got.kinds.items);
    try std.testing.expect(std.mem.indexOf(u8, got.item.?, "\"signature\":\"SIG-1\"") != null);
    try std.testing.expectError(error.StreamIncomplete, SignedRead.read(a, signed ++ TOOL_OPEN ++ null_stop ++ message_stop));
    try std.testing.checkAllAllocationFailures(a, SignedRead.readAndFree, .{@as([]const u8, signed ++ null_stop ++ message_stop)});
}

test "EventIterator: message_stop after nothing but a null stop_reason is a complete answer with an unknown stop" {
    const a = std.testing.allocator;
    var reader = std.Io.Reader.fixed("data: {\"type\":\"content_block_delta\",\"delta\":{\"text\":\"x\"}}\n\n" ++
        "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":null}}\n\ndata: {\"type\":\"message_stop\"}\n\n");
    var it = EventIterator.init(&reader);
    const text = (try it.next(a)).?;
    defer text.deinit(a);
    try std.testing.expectEqualStrings("x", text.text_delta);
    try std.testing.expectEqual(std.meta.Tag(Event).done, std.meta.activeTag((try it.next(a)).?));
    try std.testing.expect(try it.next(a) == null);
    try std.testing.expectEqual(StopReason.unknown, it.last_stop_reason);
}

test "signed thinking: allocation failures across held escapes, joined events and the item never leak" {
    inline for (.{ SIGNED_TOOL_TURN ++ BLOCK_END ++ comptime stopWith("tool_use"), SIGNED_TOOL_TURN ++ comptime stopWith("refusal") }) |wire|
        try std.testing.checkAllAllocationFailures(std.testing.allocator, SignedRead.readAndFree, .{@as([]const u8, wire)});
}

fn replayRefusalDetails(a: std.mem.Allocator, details: []const u8, expected: []const u8) !void {
    var capture: model_error.Capture = .{};
    const scope = model_error.Scope.enter(&capture);
    defer scope.exit();
    var sse_buf: [512]u8 = undefined;
    const sse = try std.fmt.bufPrint(&sse_buf, "data: {{\"type\":\"message_delta\",\"delta\":{{\"stop_reason\":\"refusal\"{s}}}}}\n\ndata: {{\"type\":\"message_stop\"}}\n\n", .{details});
    var reader = std.Io.Reader.fixed(sse);
    var it = EventIterator.init(&reader);
    defer it.deinit(a);
    while (try it.next(a)) |event| event.deinit(a);
    var detail: model_error.Detail = .{};
    capture.finish(&detail);
    try std.testing.expectEqualStrings("refusal", detail.view().code.?);
    try std.testing.expectEqualStrings(expected, detail.view().message);
}

test "EventIterator: a refusal carries the provider's explanation, or a message of our own without one" {
    const fallback = "The model stopped before completing an answer (refusal).";
    const a = std.testing.allocator;
    try std.testing.checkAllAllocationFailures(a, replayRefusalDetails, .{
        ",\"stop_details\":{\"type\":\"refusal\",\"category\":\"cyber\",\"explanation\":\"Declined: \\\"cyber\\\" \\u4e2d.\"}",
        "Declined: \"cyber\" 中.",
    });
    try replayRefusalDetails(a, ",\"stop_details\":{\"type\":\"refusal\",\"category\":null,\"explanation\":null}", fallback);
    try replayRefusalDetails(a, ",\"stop_details\":null", fallback);
    try replayRefusalDetails(a, "", fallback);
}
