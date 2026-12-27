const std = @import("std");

/// 反转义 JSON 字符串中的 `\n \r \t \" \\ \b \f \uXXXX`，返回 allocator 拥有的新 buffer。
///
/// `\uXXXX` 处理：
///   - 4 hex 字符 → u16 code unit
///   - 高代理对（D800..DBFF）后跟低代理对（DC00..DFFF）→ 合成 code point 再编 UTF-8
///   - 裸代理（无配对）→ UTF-8 不合法，输出 U+FFFD replacement char
///   - 格式不合法（非 hex 字符）→ 保留原样字面量（fail-open；调用方 Edit 会再 StringNotFound）
pub fn unescapeString(data: []const u8, allocator: std.mem.Allocator) ![]u8 {
    var result = try std.ArrayList(u8).initCapacity(allocator, data.len);
    errdefer result.deinit(allocator);
    var i: usize = 0;
    while (i < data.len) {
        if (data[i] != '\\' or i + 1 >= data.len) {
            try result.append(allocator, data[i]);
            i += 1;
            continue;
        }
        i += 1; // 跳 backslash
        switch (data[i]) {
            '"' => {
                try result.append(allocator, '"');
                i += 1;
            },
            '\\' => {
                try result.append(allocator, '\\');
                i += 1;
            },
            '/' => {
                try result.append(allocator, '/');
                i += 1;
            },
            'b' => {
                try result.append(allocator, 8);
                i += 1;
            },
            'f' => {
                try result.append(allocator, 12);
                i += 1;
            },
            'n' => {
                try result.append(allocator, '\n');
                i += 1;
            },
            'r' => {
                try result.append(allocator, '\r');
                i += 1;
            },
            't' => {
                try result.append(allocator, '\t');
                i += 1;
            },
            'u' => {
                // 需要 4 hex
                if (i + 4 >= data.len) {
                    // 不够 4 位：保留字面 "\u..."
                    try result.append(allocator, '\\');
                    try result.append(allocator, 'u');
                    i += 1;
                    continue;
                }
                const hex1 = parseHex4(data[i + 1 .. i + 5]) orelse {
                    // 非 hex：保留字面
                    try result.append(allocator, '\\');
                    try result.append(allocator, 'u');
                    i += 1;
                    continue;
                };
                i += 5; // 跳 u + 4 hex

                // 高代理：尝试配低代理
                var cp: u21 = hex1;
                if (hex1 >= 0xD800 and hex1 <= 0xDBFF) {
                    if (i + 5 < data.len and data[i] == '\\' and data[i + 1] == 'u') {
                        if (parseHex4(data[i + 2 .. i + 6])) |hex2| {
                            if (hex2 >= 0xDC00 and hex2 <= 0xDFFF) {
                                cp = 0x10000 + (@as(u21, hex1 - 0xD800) << 10) + @as(u21, hex2 - 0xDC00);
                                i += 6;
                            } else {
                                cp = 0xFFFD; // 裸高代理
                            }
                        } else {
                            cp = 0xFFFD;
                        }
                    } else {
                        cp = 0xFFFD;
                    }
                } else if (hex1 >= 0xDC00 and hex1 <= 0xDFFF) {
                    // 裸低代理
                    cp = 0xFFFD;
                }

                // 编码 UTF-8
                var utf8_buf: [4]u8 = undefined;
                const utf8_len = std.unicode.utf8Encode(cp, &utf8_buf) catch blk: {
                    const replacement = [_]u8{ 0xEF, 0xBF, 0xBD }; // U+FFFD
                    try result.appendSlice(allocator, &replacement);
                    break :blk 0;
                };
                if (utf8_len > 0) try result.appendSlice(allocator, utf8_buf[0..utf8_len]);
            },
            else => {
                // 未知 escape：原样保留（JSON spec 不合法，但 fail-open 更有用）
                try result.append(allocator, data[i]);
                i += 1;
            },
        }
    }
    return try result.toOwnedSlice(allocator);
}

pub const FragmentDecoder = struct {
    held: [max_held]u8 = undefined,
    held_len: u8 = 0,

    const max_held = "\\uD83D\\uDE0".len;

    pub fn holding(self: *const FragmentDecoder) bool {
        return self.held_len != 0;
    }

    pub fn decode(self: *FragmentDecoder, raw: []const u8, allocator: std.mem.Allocator) ![]u8 {
        if (self.held_len == 0) return self.decodeWhole(raw, allocator);
        const joined = try std.mem.concat(allocator, u8, &.{ self.held[0..self.held_len], raw });
        defer allocator.free(joined);
        return self.decodeWhole(joined, allocator);
    }

    pub fn finish(self: *FragmentDecoder, allocator: std.mem.Allocator) !?[]u8 {
        if (self.held_len == 0) return null;
        const decoded = try unescapeString(self.held[0..self.held_len], allocator);
        self.held_len = 0;
        return decoded;
    }

    fn decodeWhole(self: *FragmentDecoder, raw: []const u8, allocator: std.mem.Allocator) ![]u8 {
        const cut = openEscapeStart(raw);
        const decoded = try unescapeString(raw[0..cut], allocator);
        const tail = raw[cut..];
        @memcpy(self.held[0..tail.len], tail);
        self.held_len = @intCast(tail.len);
        return decoded;
    }

    fn openEscapeStart(raw: []const u8) usize {
        var i: usize = 0;
        while (std.mem.indexOfScalarPos(u8, raw, i, '\\')) |start| {
            const unit = switch (readEscape(raw[start..])) {
                .open => return start,
                .other => {
                    i = start + 2;
                    continue;
                },
                .unit => |value| value,
            };
            i = start + 6;
            if (unit < 0xD800 or unit > 0xDBFF) continue;
            if (i == raw.len) return start;
            if (raw[i] != '\\') continue;
            switch (readEscape(raw[i..])) {
                .open => return start,
                .other => {},
                .unit => |low| if (low >= 0xDC00 and low <= 0xDFFF) {
                    i += 6;
                },
            }
        }
        return raw.len;
    }

    const Escape = union(enum) { open, other, unit: u16 };

    fn readEscape(raw: []const u8) Escape {
        if (raw.len < 2) return .open;
        if (raw[1] != 'u') return .other;
        const digits = raw[2..@min(raw.len, 6)];
        for (digits) |digit| if (!std.ascii.isHex(digit)) return .other;
        return if (digits.len < 4) .open else .{ .unit = parseHex4(digits).? };
    }
};

/// 解析 4 个 hex 字符为 u16。任何非 hex 字符返 null。
fn parseHex4(s: []const u8) ?u16 {
    if (s.len < 4) return null;
    var v: u16 = 0;
    var i: usize = 0;
    while (i < 4) : (i += 1) {
        const c = s[i];
        const digit: u16 = switch (c) {
            '0'...'9' => c - '0',
            'a'...'f' => c - 'a' + 10,
            'A'...'F' => c - 'A' + 10,
            else => return null,
        };
        v = (v << 4) | digit;
    }
    return v;
}

/// JSON 字符串内容转义核心——仓库唯一实现,别再手搓副本(2026-07-12 已合并 5 份散落
/// 拷贝,其中 3 份+本函数原版共 4 份漏转义控制字符——请求体非法 JSON → API 400 的病根)。
/// 保证输出满足 RFC 8259:`" \` 和 0x00-0x1F 全转义(\n \r \t 用短形式,其余 \u00XX);
/// 非法 UTF-8 序列替换为 U+FFFD——JSON 文档必须是合法 UTF-8,垃圾字节不许污染整个请求体。
/// sink 只需提供 writeAll([]const u8)(*std.Io.Writer 天然满足)。
fn encodeStringInner(s: []const u8, sink: anytype) !void {
    var i: usize = 0;
    var plain_start: usize = 0; // 连续可透传字节段的起点,批量 flush 而非逐字节写
    while (i < s.len) {
        const c = s[i];
        if (c >= 0x20 and c < 0x80 and c != '"' and c != '\\') {
            i += 1;
            continue;
        }
        if (c >= 0x80) {
            const seq_len: ?usize = if (std.unicode.utf8ByteSequenceLength(c)) |l| l else |_| null;
            if (seq_len) |l| {
                if (l <= s.len - i and std.unicode.utf8ValidateSlice(s[i .. i + l])) {
                    i += l; // 合法多字节序列,并入透传段
                    continue;
                }
            }
            // 非法 UTF-8(孤立 continuation/截断/overlong/surrogate):逐字节替换 U+FFFD
            try sink.writeAll(s[plain_start..i]);
            try sink.writeAll("\u{FFFD}");
            i += 1;
            plain_start = i;
            continue;
        }
        try sink.writeAll(s[plain_start..i]);
        switch (c) {
            '"' => try sink.writeAll("\\\""),
            '\\' => try sink.writeAll("\\\\"),
            '\n' => try sink.writeAll("\\n"),
            '\r' => try sink.writeAll("\\r"),
            '\t' => try sink.writeAll("\\t"),
            else => {
                var tmp: [6]u8 = undefined;
                const esc = std.fmt.bufPrint(&tmp, "\\u{x:0>4}", .{c}) catch unreachable;
                try sink.writeAll(esc);
            },
        }
        i += 1;
        plain_start = i;
    }
    try sink.writeAll(s[plain_start..]);
}

const ListSink = struct {
    list: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
    fn writeAll(self: ListSink, bytes: []const u8) !void {
        try self.list.appendSlice(self.allocator, bytes);
    }
};

/// 序列化字符串为 JSON(含引号),追加到 buf。转义语义见 encodeStringInner。
pub fn serializeString(s: []const u8, buf: *std.ArrayList(u8), allocator: std.mem.Allocator) !void {
    try buf.append(allocator, '"');
    try encodeStringInner(s, ListSink{ .list = buf, .allocator = allocator });
    try buf.append(allocator, '"');
}

/// serializeString 去引号版:只写转义后的字符串内容(调用方自己拼引号/片段)。
pub fn serializeStringContents(s: []const u8, buf: *std.ArrayList(u8), allocator: std.mem.Allocator) !void {
    try encodeStringInner(s, ListSink{ .list = buf, .allocator = allocator });
}

/// serializeString 的 writer 版(含引号)。转义语义见 encodeStringInner。
pub fn writeJsonString(w: *std.Io.Writer, s: []const u8) !void {
    try w.writeByte('"');
    try encodeStringInner(s, w);
    try w.writeByte('"');
}

/// writeJsonString 去引号版(writer 侧):只写转义后的字符串内容,调用方自己拼引号——
/// 一个 JSON 字符串值要分几段写出时用(stream-json 把跨增量拼回的字符与本增量正文接进
/// 同一个 "text" 值)。转义/替换语义与 serializeStringContents 逐字节一致。
pub fn writeJsonStringContents(w: *std.Io.Writer, s: []const u8) !void {
    try encodeStringInner(s, w);
}

/// Write human-readable text while repairing malformed UTF-8.  This is the
/// unquoted counterpart of `writeJsonStringContents`: control-byte policy is
/// left to the caller, but arbitrary provider/user bytes cannot leak as an
/// invalid host-visible stream.
pub fn writeUtf8Repaired(w: *std.Io.Writer, s: []const u8) !void {
    var i: usize = 0;
    var plain_start: usize = 0;
    while (i < s.len) {
        const b = s[i];
        if (b < 0x80) {
            i += 1;
            continue;
        }
        const n = std.unicode.utf8ByteSequenceLength(b) catch null;
        if (n) |len| {
            if (len <= s.len - i and std.unicode.utf8ValidateSlice(s[i .. i + len])) {
                i += len;
                continue;
            }
        }
        try w.writeAll(s[plain_start..i]);
        try w.writeAll("\u{FFFD}");
        i += 1;
        plain_start = i;
    }
    try w.writeAll(s[plain_start..]);
}

/// Repair raw JSON produced by a generic serializer at the transport
/// boundary.  The standard stringifier escapes syntax but does not guarantee
/// that borrowed byte slices are valid UTF-8.  Invalid bytes can only be
/// payload bytes inside a quoted string in a structurally valid document; keep
/// syntax and escapes byte-for-byte, replacing each malformed payload byte
/// with U+FFFD.  Callers that already use `writeJsonString` do not need this
/// final-defense pass.
pub fn repairJsonUtf8(allocator: std.mem.Allocator, input: []const u8) ![]u8 {
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(allocator);
    try out.ensureTotalCapacity(allocator, input.len);
    var in_string = false;
    var escaped = false;
    var i: usize = 0;
    while (i < input.len) {
        const b = input[i];
        if (!in_string) {
            try out.append(allocator, b);
            if (b == '"') in_string = true;
            i += 1;
            continue;
        }
        if (escaped) {
            try out.append(allocator, b);
            escaped = false;
            i += 1;
            continue;
        }
        if (b == '\\') {
            try out.append(allocator, b);
            escaped = true;
            i += 1;
            continue;
        }
        if (b == '"') {
            try out.append(allocator, b);
            in_string = false;
            i += 1;
            continue;
        }
        if (b >= 0x80) {
            const len = std.unicode.utf8ByteSequenceLength(b) catch null;
            if (len) |n| {
                if (n <= input.len - i and std.unicode.utf8ValidateSlice(input[i .. i + n])) {
                    try out.appendSlice(allocator, input[i .. i + n]);
                    i += n;
                    continue;
                }
            }
            try out.appendSlice(allocator, "\xEF\xBF\xBD");
            i += 1;
            continue;
        }
        try out.append(allocator, b);
        i += 1;
    }
    return try out.toOwnedSlice(allocator);
}

/// 序列化浮点数为 JSON number,追加到 buf。
/// 用 std.fmt 整数+小数形式,避免科学计数法(JSON number 接受但厂商兼容性差)。
pub fn serializeNumber(v: anytype, buf: *std.ArrayList(u8), allocator: std.mem.Allocator) !void {
    // 用 std.fmt.formatType 走 Zig 默认浮点格式(非科学计数法)。
    var tmp: [64]u8 = undefined;
    const formatted = try std.fmt.bufPrint(&tmp, "{d}", .{v});
    try buf.appendSlice(allocator, formatted);
}

/// 从 JSON 对象字符串中查找 `"field":"value"` 形式的字符串值。
/// 不反转义返回值（调用方按需调 unescapeString）。
pub fn extractStringField(data: []const u8, field: []const u8) ?[]const u8 {
    var pattern_buf: [256]u8 = undefined;
    // Keep malformed/provider-controlled field names a normal miss.  The
    // fixed scratch buffer is an implementation detail and must never turn a
    // long key into a bounds panic in Debug or ReleaseSafe builds.
    if (field.len >= pattern_buf.len - 3) return null;
    pattern_buf[0] = '"';
    @memcpy(pattern_buf[1..][0..field.len], field);
    pattern_buf[1 + field.len] = '"';
    pattern_buf[2 + field.len] = ':';
    // 只匹配到 `"field":`,冒号后允许空白(模型/标准 JSON 序列化器常发 `"k": "v"`)。
    const pattern = pattern_buf[0 .. 3 + field.len];

    const idx = std.mem.indexOf(u8, data, pattern) orelse return null;
    var start = idx + pattern.len;
    // 跳过冒号后的空白(空格 / tab / 换行)。
    while (start < data.len and (data[start] == ' ' or data[start] == '\t' or data[start] == '\n' or data[start] == '\r')) : (start += 1) {}
    // 必须是字符串值的开引号。
    if (start >= data.len or data[start] != '"') return null;
    start += 1;
    var end = start;
    var escaped = false;
    while (end < data.len) : (end += 1) {
        if (escaped) {
            escaped = false;
            continue;
        }
        if (data[end] == '\\') {
            escaped = true;
            continue;
        }
        if (data[end] == '"') break;
    }
    if (end >= data.len) return null;
    return data[start..end];
}

/// extractAndUnescapeStringField 的 raw 版:同一转义奇偶状态机找真正的闭引号,但**不**
/// 解码,返回借用 data 的原始转义 slice。跨 chunk 拼接场景必须用它:SSE 片段可以在
/// `\uXXXX` 代理对中间断开,逐片段解码会把拆开的高/低代理各变成一个 U+FFFD——只有按
/// 原始字节拼完、终值一次解码才无损(OpenAI 流式 tool-call arguments 的 decode-once 契约)。
/// 字段缺失/非 string 值/值内裸控制字节(<0x20,合法 JSON 必须转义它们)返回 null。
pub fn extractRawStringField(data: []const u8, field: []const u8) ?[]const u8 {
    var pattern_buf: [256]u8 = undefined;
    if (field.len >= pattern_buf.len - 3) return null;
    pattern_buf[0] = '"';
    @memcpy(pattern_buf[1..][0..field.len], field);
    pattern_buf[1 + field.len] = '"';
    pattern_buf[2 + field.len] = ':';
    const pattern = pattern_buf[0 .. field.len + 3];

    const field_index = std.mem.indexOf(u8, data, pattern) orelse return null;
    var cursor = field_index + pattern.len;
    while (cursor < data.len and std.ascii.isWhitespace(data[cursor])) : (cursor += 1) {}
    if (cursor >= data.len or data[cursor] != '"') return null;
    cursor += 1;
    const value_start = cursor;
    var escaped = false;
    while (cursor < data.len) : (cursor += 1) {
        const byte = data[cursor];
        if (escaped) {
            escaped = false;
            continue;
        }
        if (byte == '\\') {
            escaped = true;
            continue;
        }
        if (byte == '"') return data[value_start..cursor];
        if (byte < 0x20) return null;
    }
    return null;
}

/// 提取一个 JSON string 字段并解除其外层 JSON 转义,返回 allocator 拥有的新 buffer。
/// 与 extractStringField 的区别:值扫描用转义奇偶状态机找真正的闭引号(`\\"` 不早断)、
/// 拒绝值内裸控制字节(<0x20,合法 JSON 必须转义它们),且返回值已过 unescapeString。
/// 流式 SSE 的 string 片段(OpenAI content/reasoning_content、Responses delta)
/// 都装在 JSON string 里——不解除转义,`\n`/`\uXXXX` 会以字面量流进 UI/工具层。
/// 空串返回空 owned buffer(与缺字段可区分);字段缺失/非 string 值(如 null)返回 null。
/// caller free。
pub fn extractAndUnescapeStringField(data: []const u8, field: []const u8, allocator: std.mem.Allocator) !?[]u8 {
    const raw = extractRawStringField(data, field) orelse return null;
    return try unescapeString(raw, allocator);
}

/// 提取顶层字段为**字符串或数字**(返回 raw slice,借 data 内存)。缺失返回 null。
/// `extractStringField` 只认带引号的字符串值;但模型常把"看起来是数字的 id"发成裸数字
/// (实测:TaskCreate 返 id="1" 后,模型调 TaskUpdate 发 `"taskId":1` 而非 `"1"` → 旧版
/// 当作缺字段报 MissingTaskId)。本函数对 id 类字段容错:带引号走字符串(可含转义),裸值
/// 取到下一个 `,`/`}`/空白前的 token(数字/true/false/null 的字面量),供数字 id 用。
/// 注意:字符串分支返回**已去引号但仍含转义**的内层(同 extractStringField),裸值分支返回原样
/// 字面量;调用方按需 unescape。
pub fn extractStringOrNumberField(data: []const u8, field: []const u8) ?[]const u8 {
    var pattern_buf: [256]u8 = undefined;
    if (field.len >= pattern_buf.len - 3) return null;
    pattern_buf[0] = '"';
    @memcpy(pattern_buf[1..][0..field.len], field);
    pattern_buf[1 + field.len] = '"';
    pattern_buf[2 + field.len] = ':';
    const pattern = pattern_buf[0 .. 3 + field.len];

    const idx = std.mem.indexOf(u8, data, pattern) orelse return null;
    var start = idx + pattern.len;
    while (start < data.len and (data[start] == ' ' or data[start] == '\t' or data[start] == '\n' or data[start] == '\r')) : (start += 1) {}
    if (start >= data.len) return null;
    if (data[start] == '"') {
        // 字符串值:沿用 extractStringField 的内层提取(处理转义引号)。
        start += 1;
        var end = start;
        var escaped = false;
        while (end < data.len) : (end += 1) {
            const byte = data[end];
            if (escaped) {
                escaped = false;
                continue;
            }
            if (byte == '\\') {
                escaped = true;
                continue;
            }
            if (byte == '"') break;
        }
        if (end >= data.len) return null;
        return data[start..end];
    }
    // 裸值(数字 / true / false / null):取到分隔符前的 token。
    var end = start;
    while (end < data.len) : (end += 1) {
        const c = data[end];
        if (c == ',' or c == '}' or c == ']' or c == ' ' or c == '\t' or c == '\n' or c == '\r') break;
    }
    if (end == start) return null;
    return data[start..end];
}

/// 提取顶层布尔字段 `"field":true|false`(值不带引号)。缺失或非法返回 null。
pub fn extractBoolField(data: []const u8, field: []const u8) ?bool {
    var pattern_buf: [256]u8 = undefined;
    if (field.len >= pattern_buf.len - 3) return null;
    pattern_buf[0] = '"';
    @memcpy(pattern_buf[1..][0..field.len], field);
    pattern_buf[1 + field.len] = '"';
    pattern_buf[2 + field.len] = ':';
    const pattern = pattern_buf[0 .. 3 + field.len];

    const idx = std.mem.indexOf(u8, data, pattern) orelse return null;
    var p = idx + pattern.len;
    while (p < data.len and (data[p] == ' ' or data[p] == '\t')) : (p += 1) {}
    if (std.mem.startsWith(u8, data[p..], "true")) return true;
    if (std.mem.startsWith(u8, data[p..], "false")) return false;
    return null;
}

/// 提取 `"field":<digits>` 的非负整数值(裸数字,值不带引号)。缺失/非整数返回 0。
/// 用 indexOf 找首个 `"field":`,故对嵌套子对象里的唯一字段名同样有效(如 OpenAI 的
/// prompt_tokens_details.cached_tokens)。不处理浮点/负数/科学记数——计数类字段都是非负整数。
pub fn extractIntField(data: []const u8, field: []const u8) u64 {
    var pat_buf: [256]u8 = undefined;
    if (field.len >= pat_buf.len - 3) return 0;
    pat_buf[0] = '"';
    @memcpy(pat_buf[1..][0..field.len], field);
    pat_buf[1 + field.len] = '"';
    pat_buf[2 + field.len] = ':';
    const pat = pat_buf[0 .. 3 + field.len];
    const idx = std.mem.indexOf(u8, data, pat) orelse return 0;
    var i = idx + pat.len;
    while (i < data.len and (data[i] == ' ' or data[i] == '\t')) : (i += 1) {}
    const start = i;
    while (i < data.len and data[i] >= '0' and data[i] <= '9') : (i += 1) {}
    if (i == start) return 0;
    return std.fmt.parseInt(u64, data[start..i], 10) catch 0;
}

pub fn extractSignedIntField(data: []const u8, field: []const u8) ?i64 {
    var pat_buf: [256]u8 = undefined;
    if (field.len >= pat_buf.len - 3) return null;
    pat_buf[0] = '"';
    @memcpy(pat_buf[1..][0..field.len], field);
    pat_buf[1 + field.len] = '"';
    pat_buf[2 + field.len] = ':';
    const pat = pat_buf[0 .. 3 + field.len];
    const idx = std.mem.indexOf(u8, data, pat) orelse return null;
    var i = idx + pat.len;
    while (i < data.len and (data[i] == ' ' or data[i] == '\t')) : (i += 1) {}
    const start = i;
    if (i < data.len and data[i] == '-') i += 1;
    const digits_start = i;
    while (i < data.len and data[i] >= '0' and data[i] <= '9') : (i += 1) {}
    if (i == digits_start) return null;
    if (i < data.len and switch (data[i]) {
        ',', '}', ']', ' ', '\t', '\r', '\n' => false,
        else => true,
    }) return null;
    return std.fmt.parseInt(i64, data[start..i], 10) catch null;
}

/// 顶层成员原值:`data` 是一个 JSON object 文本,返回其**顶层**(深度 1)成员 `key` 的
/// 完整值字节(借用 data;string 含引号,object/array 含两端括号,标量原样)。
/// 与上面的 extract*Field 不同,这里不做首次 substring 匹配:键只出现在嵌套对象里、或
/// 只以字符串内容出现,都不算命中。缺失、`data` 不是 object、值截断未闭合、结构不合法
/// → null。键按原始字节比较(调用方传的都是不含转义的 ASCII 键名)。重复键取首个。
pub fn topLevelField(data: []const u8, key: []const u8) ?[]const u8 {
    var i = skipJsonWhitespace(data, 0);
    if (i >= data.len or data[i] != '{') return null;
    i = skipJsonWhitespace(data, i + 1);
    if (i < data.len and data[i] == '}') return null;
    while (i < data.len) {
        if (data[i] != '"') return null;
        const key_end = jsonValueEnd(data, i) orelse return null;
        const member_key = data[i + 1 .. key_end - 1];
        i = skipJsonWhitespace(data, key_end);
        if (i >= data.len or data[i] != ':') return null;
        const value_start = skipJsonWhitespace(data, i + 1);
        const value_end = jsonValueEnd(data, value_start) orelse return null;
        if (std.mem.eql(u8, member_key, key)) return data[value_start..value_end];
        i = skipJsonWhitespace(data, value_end);
        if (i >= data.len or data[i] != ',') return null;
        i = skipJsonWhitespace(data, i + 1);
    }
    return null;
}

pub const ArrayElements = struct {
    data: []const u8,
    index: usize = 0,

    pub fn next(self: *ArrayElements) ?[]const u8 {
        const separator: u8 = if (self.index == 0) '[' else ',';
        const at = skipJsonWhitespace(self.data, self.index);
        if (at >= self.data.len or self.data[at] != separator) return null;
        const start = skipJsonWhitespace(self.data, at + 1);
        self.index = jsonValueEnd(self.data, start) orelse return null;
        return self.data[start..self.index];
    }
};

pub fn arrayElements(data: []const u8) ArrayElements {
    return .{ .data = data };
}

pub const ObjectMembers = struct {
    data: []const u8,
    index: usize = 0,

    pub const Member = struct { key: []const u8, value: []const u8 };

    pub fn next(self: *ObjectMembers) ?Member {
        const separator: u8 = if (self.index == 0) '{' else ',';
        const at = skipJsonWhitespace(self.data, self.index);
        if (at >= self.data.len or self.data[at] != separator) return null;
        const key_start = skipJsonWhitespace(self.data, at + 1);
        if (key_start >= self.data.len or self.data[key_start] != '"') return null;
        const key_end = jsonValueEnd(self.data, key_start) orelse return null;
        const colon = skipJsonWhitespace(self.data, key_end);
        if (colon >= self.data.len or self.data[colon] != ':') return null;
        const value_start = skipJsonWhitespace(self.data, colon + 1);
        self.index = jsonValueEnd(self.data, value_start) orelse return null;
        return .{ .key = self.data[key_start + 1 .. key_end - 1], .value = self.data[value_start..self.index] };
    }
};

pub fn objectMembers(data: []const u8) ObjectMembers {
    return .{ .data = data };
}

test "objectMembers yields each raw member of a JSON object" {
    var it = objectMembers("{ \"a\" : \"x\\\"\" ,\"b\":{\"a\":1}, \"c\":null}");
    const first = it.next().?;
    try std.testing.expectEqualStrings("a", first.key);
    try std.testing.expectEqualStrings("\"x\\\"\"", first.value);
    try std.testing.expectEqualStrings("{\"a\":1}", it.next().?.value);
    try std.testing.expectEqualStrings("null", it.next().?.value);
    try std.testing.expect(it.next() == null);
    var empty = objectMembers("{}");
    try std.testing.expect(empty.next() == null);
    var truncated = objectMembers("{\"a\":\"x");
    try std.testing.expect(truncated.next() == null);
}

test "arrayElements yields each raw element of a JSON array" {
    var it = arrayElements(" [ {\"a\":[1,2]} , \"x,]\",3]");
    try std.testing.expectEqualStrings("{\"a\":[1,2]}", it.next().?);
    try std.testing.expectEqualStrings("\"x,]\"", it.next().?);
    try std.testing.expectEqualStrings("3", it.next().?);
    try std.testing.expect(it.next() == null);
    var empty = arrayElements("[]");
    try std.testing.expect(empty.next() == null);
    var object = arrayElements("{\"a\":1}");
    try std.testing.expect(object.next() == null);
    var truncated = arrayElements("[{\"a\":1}, {\"b\"");
    try std.testing.expect(truncated.next() != null);
    try std.testing.expect(truncated.next() == null);
}

/// 顶层成员,且值是**完整闭合的 JSON object**(含两端花括号,借用 data)。键在但值是
/// null/标量/数组 → null。"有无即语义"的字段(provider usage 等)必须用它判存在:
/// OpenAI `stream_options.include_usage` 下每个普通 chunk 都带 `"usage":null`,
/// substring 判存在会把它当成 usage(issue #258)。
pub fn topLevelObjectField(data: []const u8, key: []const u8) ?[]const u8 {
    const value = topLevelField(data, key) orelse return null;
    return if (value[0] == '{') value else null;
}

/// Top-level string member of a tool-argument object: the bytes between the
/// quotes, **still JSON-escaped** (borrowed from data). Missing, or a value
/// that is not a string → null. Tool executors read their arguments with the
/// `topLevel*` lookups, never with the first-substring `extract*Field`
/// family: a key inside a nested value or inside a string is not the
/// argument, and whitespace around the colon is still the same key (#494).
pub fn topLevelStringField(data: []const u8, key: []const u8) ?[]const u8 {
    const value = topLevelField(data, key) orelse return null;
    if (value.len < 2 or value[0] != '"') return null;
    return value[1 .. value.len - 1];
}

/// Top-level boolean member (`true`/`false`). Missing or another type → null.
pub fn topLevelBoolField(data: []const u8, key: []const u8) ?bool {
    const value = topLevelField(data, key) orelse return null;
    if (std.mem.eql(u8, value, "true")) return true;
    if (std.mem.eql(u8, value, "false")) return false;
    return null;
}

/// Top-level member that is a string (inner bytes, still escaped) or a bare
/// scalar lexeme (number/true/false/null), the structural counterpart of
/// `extractStringOrNumberField` for id-like arguments. Object/array → null.
pub fn topLevelStringOrNumberField(data: []const u8, key: []const u8) ?[]const u8 {
    const value = topLevelField(data, key) orelse return null;
    return switch (value[0]) {
        '"' => if (value.len >= 2) value[1 .. value.len - 1] else null,
        '{', '[' => null,
        else => value,
    };
}

test "topLevel*Field: structural tool-argument lookups (#494)" {
    const args = "{\"o\":{\"name\":\"inner\"},\"name\" : \"outer\",\"bg\" :true,\"id\": 7,\"s\":\"\\\"name\\\":\\\"x\\\"\"}";
    try std.testing.expectEqualStrings("outer", topLevelStringField(args, "name").?);
    try std.testing.expect(topLevelBoolField(args, "bg").?);
    try std.testing.expectEqualStrings("7", topLevelStringOrNumberField(args, "id").?);
    try std.testing.expectEqualStrings("outer", topLevelStringOrNumberField(args, "name").?);
    try std.testing.expect(topLevelStringOrNumberField(args, "o") == null);
    try std.testing.expect(topLevelStringField(args, "id") == null);
    try std.testing.expect(topLevelBoolField(args, "name") == null);
    try std.testing.expect(topLevelStringField("{\"s\":\"\\\"k\\\":\\\"v\\\"\"}", "k") == null);
    try std.testing.expect(topLevelStringField("{\"o\":{\"k\":\"v\"}}", "k") == null);
}

fn skipJsonWhitespace(data: []const u8, from: usize) usize {
    var i = from;
    while (i < data.len and (data[i] == ' ' or data[i] == '\t' or data[i] == '\n' or data[i] == '\r')) : (i += 1) {}
    return i;
}

/// 从 data[start] 起一个完整 JSON 值的结束下标(不含)。string 走转义奇偶状态机
/// (`\\"` 不早断);object/array 按括号深度配平并整体跳过其中的字符串;标量取到
/// 分隔符/空白之前。截断未闭合、或 start 处不是值的起点 → null。不做完整语法校验。
fn jsonValueEnd(data: []const u8, start: usize) ?usize {
    if (start >= data.len) return null;
    switch (data[start]) {
        '"' => {
            var i = start + 1;
            var escaped = false;
            while (i < data.len) : (i += 1) {
                if (escaped) {
                    escaped = false;
                    continue;
                }
                switch (data[i]) {
                    '\\' => escaped = true,
                    '"' => return i + 1,
                    else => {},
                }
            }
            return null;
        },
        '{', '[' => {
            var depth: usize = 0;
            var i = start;
            while (i < data.len) : (i += 1) {
                switch (data[i]) {
                    // 字符串整体跳过:其中的括号/引号不参与配平。
                    '"' => i = (jsonValueEnd(data, i) orelse return null) - 1,
                    '{', '[' => depth += 1,
                    '}', ']' => {
                        depth -= 1;
                        if (depth == 0) return i + 1;
                    },
                    else => {},
                }
            }
            return null;
        },
        ',', ':', '}', ']', ' ', '\t', '\n', '\r' => return null,
        else => {
            var i = start;
            while (i < data.len) : (i += 1) switch (data[i]) {
                ',', '}', ']', ' ', '\t', '\n', '\r' => break,
                else => {},
            };
            return i;
        },
    }
}

test "topLevelObjectField: 只认顶层、值为 object 的成员" {
    const usage_obj = "{\"prompt_tokens\":7,\"prompt_tokens_details\":{\"cached_tokens\":2}}";
    // 顶层 object(前后位置、冒号两侧空白都行)。
    try std.testing.expectEqualStrings(usage_obj, topLevelObjectField("{\"choices\":[],\"usage\":" ++ usage_obj ++ "}", "usage").?);
    try std.testing.expectEqualStrings(usage_obj, topLevelObjectField(" { \"usage\" : " ++ usage_obj ++ " , \"choices\":[]}", "usage").?);
    // 值为 null / 数组 / 数字 / 字符串:键在但不是 object → null。
    try std.testing.expect(topLevelObjectField("{\"choices\":[{\"delta\":{}}],\"usage\":null}", "usage") == null);
    try std.testing.expect(topLevelObjectField("{\"usage\":null,\"choices\":[{\"delta\":{\"content\":\"x\"}}]}", "usage") == null);
    try std.testing.expect(topLevelObjectField("{\"usage\":[1]}", "usage") == null);
    try std.testing.expect(topLevelObjectField("{\"usage\":0}", "usage") == null);
    try std.testing.expect(topLevelObjectField("{\"usage\":\"{}\"}", "usage") == null);
    // 只在嵌套层 / 字符串内容里出现 → 不是顶层成员。
    try std.testing.expect(topLevelObjectField("{\"choices\":[{\"usage\":{\"prompt_tokens\":1}}]}", "usage") == null);
    try std.testing.expect(topLevelObjectField("{\"delta\":{\"content\":\"\\\"usage\\\":{}\"}}", "usage") == null);
    try std.testing.expect(topLevelObjectField("{\"content\":\"usage\"}", "usage") == null);
    // 前一个成员的字符串值里含括号/转义引号,不影响后续成员定位。
    try std.testing.expectEqualStrings("{\"a\":1}", topLevelObjectField("{\"s\":\"}{]\\\"[\",\"usage\":{\"a\":1}}", "usage").?);
    // 截断未闭合 / 非 object 文本 / 空 object → null。
    try std.testing.expect(topLevelObjectField("{\"usage\":{\"prompt_tokens\":1", "usage") == null);
    try std.testing.expect(topLevelObjectField("[{\"usage\":{}}]", "usage") == null);
    try std.testing.expect(topLevelObjectField("{}", "usage") == null);
    try std.testing.expect(topLevelObjectField("", "usage") == null);
}

test "topLevelField: 返回任意类型顶层成员的完整值" {
    const data = "{\"a\":\"x\\\"y\",\"b\":[1,{\"c\":2}],\"n\":null,\"k\":12}";
    try std.testing.expectEqualStrings("\"x\\\"y\"", topLevelField(data, "a").?);
    try std.testing.expectEqualStrings("[1,{\"c\":2}]", topLevelField(data, "b").?);
    try std.testing.expectEqualStrings("null", topLevelField(data, "n").?);
    try std.testing.expectEqualStrings("12", topLevelField(data, "k").?);
    try std.testing.expect(topLevelField(data, "c") == null);
}

test "extractIntField basic + nested + missing" {
    try std.testing.expectEqual(@as(u64, 42), extractIntField("{\"a\":42,\"b\":7}", "a"));
    // 嵌套子对象里的字段
    try std.testing.expectEqual(@as(u64, 99), extractIntField("{\"x\":{\"y\":99}}", "y"));
    // 冒号后空格
    try std.testing.expectEqual(@as(u64, 5), extractIntField("{\"k\": 5}", "k"));
    // 缺失 → 0
    try std.testing.expectEqual(@as(u64, 0), extractIntField("{\"a\":1}", "z"));
}

test "field extractors reject oversized names without touching scratch buffers" {
    const long_name = "x" ** 253;
    try std.testing.expect(extractStringField("{}", long_name) == null);
    try std.testing.expect(extractStringOrNumberField("{}", long_name) == null);
    try std.testing.expect(extractBoolField("{}", long_name) == null);
    try std.testing.expectEqual(@as(u64, 0), extractIntField("{}", long_name));
    try std.testing.expect(extractSignedIntField("{}", long_name) == null);
}

test "extractSignedIntField parses negative, zero, positive and rejects invalid values" {
    try std.testing.expectEqual(@as(?i64, -1073741819), extractSignedIntField("{\"exit_code\":-1073741819}", "exit_code"));
    try std.testing.expectEqual(@as(?i64, -1), extractSignedIntField("{\"exit_code\": -1}", "exit_code"));
    try std.testing.expectEqual(@as(?i64, 0), extractSignedIntField("{\"exit_code\":0}", "exit_code"));
    try std.testing.expectEqual(@as(?i64, 42), extractSignedIntField("{\"x\":{\"exit_code\":42}}", "exit_code"));
    try std.testing.expect(extractSignedIntField("{\"a\":1}", "exit_code") == null);
    try std.testing.expect(extractSignedIntField("{\"exit_code\":null}", "exit_code") == null);
    try std.testing.expect(extractSignedIntField("{\"exit_code\":\"0\"}", "exit_code") == null);
    try std.testing.expect(extractSignedIntField("{\"exit_code\":-}", "exit_code") == null);
    try std.testing.expect(extractSignedIntField("{\"exit_code\":0.5}", "exit_code") == null);
    try std.testing.expect(extractSignedIntField("{\"exit_code\":0abc}", "exit_code") == null);
}

test "unescapeString basic" {
    const r = try unescapeString("hello\\nworld", std.testing.allocator);
    defer std.testing.allocator.free(r);
    try std.testing.expectEqualStrings("hello\nworld", r);
}

test "unescapeString quote" {
    const r = try unescapeString("say \\\"hi\\\"", std.testing.allocator);
    defer std.testing.allocator.free(r);
    try std.testing.expectEqualStrings("say \"hi\"", r);
}

test "unescapeString backslash" {
    const r = try unescapeString("a\\\\b", std.testing.allocator);
    defer std.testing.allocator.free(r);
    try std.testing.expectEqualStrings("a\\b", r);
}

test "serializeString escapes newline" {
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(std.testing.allocator);
    try serializeString("a\nb", &buf, std.testing.allocator);
    try std.testing.expectEqualStrings("\"a\\nb\"", buf.items);
}

test "serializeString escapes quote" {
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(std.testing.allocator);
    try serializeString("say \"hi\"", &buf, std.testing.allocator);
    try std.testing.expectEqualStrings("\"say \\\"hi\\\"\"", buf.items);
}

test "serializeString escapes control chars as \\u00XX" {
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(std.testing.allocator);
    try serializeString("a\x00b\x1bc\x07d", &buf, std.testing.allocator);
    try std.testing.expectEqualStrings("\"a\\u0000b\\u001bc\\u0007d\"", buf.items);
}

test "serializeString control chars round-trip via unescapeString" {
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(std.testing.allocator);
    const original = "x\x00\x01\x1f\ny";
    try serializeString(original, &buf, std.testing.allocator);
    const back = try unescapeString(buf.items[1 .. buf.items.len - 1], std.testing.allocator);
    defer std.testing.allocator.free(back);
    try std.testing.expectEqualStrings(original, back);
}

test "serializeString leaves ascii, utf8 and bare DEL untouched" {
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(std.testing.allocator);
    // 0x7f(DEL)不是 printable,但 RFC 8259 只强制转义 <0x20——DEL 裸放是故意的。
    try serializeString("普通文本 ok ~\x7f", &buf, std.testing.allocator);
    try std.testing.expectEqualStrings("\"普通文本 ok ~\x7f\"", buf.items);
}

test "serializeString replaces invalid utf8 with U+FFFD" {
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(std.testing.allocator);
    // 孤立 continuation + 截断的 3 字节序列开头 + 合法字节
    try serializeString("a\x80b\xe4\xbdok", &buf, std.testing.allocator);
    try std.testing.expectEqualStrings("\"a\u{FFFD}b\u{FFFD}\u{FFFD}ok\"", buf.items);
}

test "writeJsonStringContents matches serializeStringContents output (no quotes)" {
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(std.testing.allocator);
    const input = "mix\x00\"quote\"\\slash 中文\x80tail\xe5\x88";
    try serializeStringContents(input, &buf, std.testing.allocator);

    var wbuf: [256]u8 = undefined;
    var fw = std.Io.Writer.fixed(&wbuf);
    try writeJsonStringContents(&fw, input);
    try std.testing.expectEqualStrings(buf.items, fw.buffered());
    // 去引号:首字节就是正文;补上引号后是 std.json 接受的合法字符串,非法字节已成 U+FFFD。
    try std.testing.expect(fw.buffered()[0] == 'm');
    const quoted = try std.fmt.allocPrint(std.testing.allocator, "\"{s}\"", .{fw.buffered()});
    defer std.testing.allocator.free(quoted);
    const parsed = try std.json.parseFromSlice([]const u8, std.testing.allocator, quoted, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("mix\x00\"quote\"\\slash 中文\u{FFFD}tail\u{FFFD}\u{FFFD}", parsed.value);
}

test "writeJsonString matches serializeString output" {
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(std.testing.allocator);
    const input = "mix\x00\"quote\"\\slash 中文\x80tail";
    try serializeString(input, &buf, std.testing.allocator);

    var wbuf: [256]u8 = undefined;
    var fw = std.Io.Writer.fixed(&wbuf);
    try writeJsonString(&fw, input);
    try std.testing.expectEqualStrings(buf.items, fw.buffered());
}

/// differential 裁判:输出必须被 std.json 接受;输出必须是合法 UTF-8;
/// 合法 UTF-8 输入必须逐字节 round-trip;两个公开入口(list/writer)输出必须逐字节一致。
fn diffCheckAgainstStdJson(input: []const u8) !void {
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(std.testing.allocator);
    try serializeString(input, &buf, std.testing.allocator);
    const parsed = std.json.parseFromSlice([]const u8, std.testing.allocator, buf.items, .{}) catch |e| {
        std.debug.print("std.json rejected our output: input={x} output={s}\n", .{ input, buf.items });
        return e;
    };
    defer parsed.deinit();
    try std.testing.expect(std.unicode.utf8ValidateSlice(parsed.value));
    if (std.unicode.utf8ValidateSlice(input)) {
        try std.testing.expectEqualSlices(u8, input, parsed.value);
    }
    // writer 入口与 list 入口必须同像素(最坏膨胀 6x + 2 引号,fuzz 输入 ≤ 64 字节)。
    var wbuf: [512]u8 = undefined;
    var fw = std.Io.Writer.fixed(&wbuf);
    try writeJsonString(&fw, input);
    try std.testing.expectEqualStrings(buf.items, fw.buffered());
}

test "serializeString differential vs std.json: all single bytes" {
    var byte: usize = 0;
    while (byte < 256) : (byte += 1) {
        const b = [_]u8{@intCast(byte)};
        try diffCheckAgainstStdJson(&b);
    }
}

test "serializeString differential vs std.json: random byte strings" {
    var prng = std.Random.DefaultPrng.init(0x5eed_cafe);
    const rand = prng.random();
    var iter: usize = 0;
    while (iter < 1000) : (iter += 1) {
        var data: [64]u8 = undefined;
        const len = rand.intRangeAtMost(usize, 0, data.len);
        rand.bytes(data[0..len]);
        try diffCheckAgainstStdJson(data[0..len]);
    }
}

test "serializeString differential vs std.json: adversarial cases" {
    const cases = [_][]const u8{
        "", "\x00", "\"", "\\", "\\u0000", "a\x1f\x7fb",
        "\xed\xa0\x80", // CESU-8 surrogate 编码(非法)
        "\xc0\x80", // overlong NUL(非法)
        "\xf4\x90\x80\x80", // 超出 U+10FFFF(非法)
        "\xf0\x9f\x92\xa9", // 合法 4 字节 emoji
        "结尾截断\xe4\xbd",
    };
    for (cases) |c| try diffCheckAgainstStdJson(c);
}

test "extractStringField basic" {
    const data = "{\"id\":\"abc\",\"name\":\"foo\"}";
    try std.testing.expectEqualStrings("abc", extractStringField(data, "id").?);
    try std.testing.expectEqualStrings("foo", extractStringField(data, "name").?);
}

test "extractStringField missing" {
    try std.testing.expect(extractStringField("{\"a\":1}", "missing") == null);
}

test "extractStringField tolerates whitespace after colon" {
    // 回归:模型/标准 JSON 序列化器常发 `"key": "value"`(冒号后空格)。
    // 旧实现要求引号紧贴冒号 → Task/Agent/MCP 全部 MissingField。
    const sp = "{\"subject\": \"do x\", \"description\": \"desc\"}";
    try std.testing.expectEqualStrings("do x", extractStringField(sp, "subject").?);
    try std.testing.expectEqualStrings("desc", extractStringField(sp, "description").?);
    // tab / 换行也容忍
    const tab = "{\"k\":\t\"v\"}";
    try std.testing.expectEqualStrings("v", extractStringField(tab, "k").?);
    const nl = "{\n  \"k\":\n  \"v\"\n}";
    try std.testing.expectEqualStrings("v", extractStringField(nl, "k").?);
    // 非字符串值(数字)→ null(本函数只取 string)
    try std.testing.expect(extractStringField("{\"k\": 5}", "k") == null);
}

test "extractStringField handles even backslashes before closing quote" {
    const data = "{\"msg\":\"fragment\\\\\"}";
    try std.testing.expectEqualStrings("fragment\\\\", extractStringField(data, "msg").?);
}

test "extractAndUnescapeStringField 解除一层 JSON 转义并处理反斜杠奇偶" {
    const a = std.testing.allocator;
    const decoded = (try extractAndUnescapeStringField(
        "{\"arguments\":\"{\\\"name\\\":\\\"review\\\",\\\"path\\\":\\\"C:\\\\\\\\tmp\\\"}\"}",
        "arguments",
        a,
    )) orelse return error.MissingArguments;
    defer a.free(decoded);
    try std.testing.expectEqualStrings(
        "{\"name\":\"review\",\"path\":\"C:\\\\tmp\"}",
        decoded,
    );

    // 值以转义反斜杠结尾:奇偶状态机不把 `\\` 后的引号误当值内转义引号吞掉。
    const trailing = (try extractAndUnescapeStringField(
        "{\"arguments\":\"fragment\\\\\"}",
        "arguments",
        a,
    )) orelse return error.MissingArguments;
    defer a.free(trailing);
    try std.testing.expectEqualStrings("fragment\\", trailing);
}

test "extractAndUnescapeStringField 解码 \\n/\\t/\\uXXXX 与空串/null 值" {
    const a = std.testing.allocator;
    const decoded = (try extractAndUnescapeStringField(
        "{\"content\":\"a\\nb\\tc\\u4f60\"}",
        "content",
        a,
    )) orelse return error.MissingContent;
    defer a.free(decoded);
    try std.testing.expectEqualStrings("a\nb\tc你", decoded);

    // 空串:返回空 owned buffer(caller 可 free),不是 null——空片段与缺字段可区分。
    const empty = (try extractAndUnescapeStringField(
        "{\"content\":\"\"}",
        "content",
        a,
    )) orelse return error.MissingContent;
    defer a.free(empty);
    try std.testing.expectEqualStrings("", empty);

    // 非 string 值(null 字面量)→ null(本函数只取 string)。
    try std.testing.expect((try extractAndUnescapeStringField(
        "{\"content\":null}",
        "content",
        a,
    )) == null);
}

test "extractRawStringField 保留转义原样(含拆开的代理对半边)" {
    // raw 版不解码:`\n` / `\"` / 半个代理对都按原始字节返回,供跨 chunk 拼接后一次解码。
    try std.testing.expectEqualStrings(
        "a\\nb\\\"c",
        extractRawStringField("{\"delta\":\"a\\nb\\\"c\"}", "delta").?,
    );
    try std.testing.expectEqualStrings(
        "{\\\"msg\\\":\\\"\\ud83c",
        extractRawStringField("{\"delta\":\"{\\\"msg\\\":\\\"\\ud83c\"}", "delta").?,
    );
    // 值以转义反斜杠结尾:奇偶状态机不把 `\\` 后的闭引号误当值内转义引号吞掉。
    try std.testing.expectEqualStrings(
        "fragment\\\\",
        extractRawStringField("{\"delta\":\"fragment\\\\\"}", "delta").?,
    );
    // 非 string 值(null)/缺字段 → null。
    try std.testing.expect(extractRawStringField("{\"delta\":null}", "delta") == null);
    try std.testing.expect(extractRawStringField("{\"a\":1}", "delta") == null);
}

test "extractStringOrNumberField: string 与裸数字都取" {
    // 字符串值:同 extractStringField。
    try std.testing.expectEqualStrings("abc", extractStringOrNumberField("{\"id\":\"abc\"}", "id").?);
    // 裸数字(真 bug:模型发 "taskId":1)→ 取成 "1"。
    try std.testing.expectEqualStrings("1", extractStringOrNumberField("{\"taskId\":1}", "taskId").?);
    // 数字在中间(后跟 ,)。
    try std.testing.expectEqualStrings("42", extractStringOrNumberField("{\"taskId\":42,\"x\":1}", "taskId").?);
    // 冒号后空白 + 数字。
    try std.testing.expectEqualStrings("7", extractStringOrNumberField("{\"taskId\": 7 }", "taskId").?);
    // 字符串在中间(后跟 ,)。
    try std.testing.expectEqualStrings("整理核心架构", extractStringOrNumberField("{\"taskId\":\"整理核心架构\",\"s\":1}", "taskId").?);
    // 缺字段 → null。
    try std.testing.expect(extractStringOrNumberField("{\"a\":1}", "taskId") == null);
    // 数字 id 是末字段(后跟 })。
    try std.testing.expectEqualStrings("3", extractStringOrNumberField("{\"status\":\"completed\",\"taskId\":3}", "taskId").?);
}

test "unescapeString preserves plain text" {
    const r = try unescapeString("hello", std.testing.allocator);
    defer std.testing.allocator.free(r);
    try std.testing.expectEqualStrings("hello", r);
}

test "unescapeString handles tab" {
    const r = try unescapeString("a\\tb", std.testing.allocator);
    defer std.testing.allocator.free(r);
    try std.testing.expectEqualStrings("a\tb", r);
}

test "unescapeString handles empty" {
    const r = try unescapeString("", std.testing.allocator);
    defer std.testing.allocator.free(r);
    try std.testing.expectEqualStrings("", r);
}

test "unescapeString handles unknown escape" {
    // 未知转义按原字符输出（非严格 JSON，但对 API 响应够用）
    const r = try unescapeString("a\\xb", std.testing.allocator);
    defer std.testing.allocator.free(r);
    try std.testing.expectEqualStrings("axb", r);
}

test "unescapeString \\uXXXX basic ASCII" {
    // A → 'A'
    const r = try unescapeString("\\u0041BC", std.testing.allocator);
    defer std.testing.allocator.free(r);
    try std.testing.expectEqualStrings("ABC", r);
}

test "unescapeString \\uXXXX BMP Chinese" {
    // 你好 → "你好"（UTF-8: E4 BD A0 E5 A5 BD）
    const r = try unescapeString("\\u4f60\\u597d", std.testing.allocator);
    defer std.testing.allocator.free(r);
    try std.testing.expectEqualStrings("\xe4\xbd\xa0\xe5\xa5\xbd", r);
    try std.testing.expectEqualStrings("你好", r);
}

test "unescapeString \\uXXXX surrogate pair emoji" {
    // 🎉 = U+1F389；UTF-16 surrogate pair D83C DF89
    // UTF-8: F0 9F 8E 89
    const r = try unescapeString("\\uD83C\\uDF89", std.testing.allocator);
    defer std.testing.allocator.free(r);
    try std.testing.expectEqualStrings("\xf0\x9f\x8e\x89", r);
    try std.testing.expectEqualStrings("🎉", r);
}

test "unescapeString lone high surrogate becomes replacement" {
    // 裸高代理 → U+FFFD (EF BF BD)
    const r = try unescapeString("\\uD800x", std.testing.allocator);
    defer std.testing.allocator.free(r);
    try std.testing.expectEqualStrings("\xef\xbf\xbdx", r);
}

test "unescapeString \\b \\f supported" {
    const r = try unescapeString("a\\bb\\fc", std.testing.allocator);
    defer std.testing.allocator.free(r);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 'a', 8, 'b', 12, 'c' }, r);
}

test "unescapeString \\/ supported" {
    // JSON 允许 \/ 转义（冗余但合法）
    const r = try unescapeString("a\\/b", std.testing.allocator);
    defer std.testing.allocator.free(r);
    try std.testing.expectEqualStrings("a/b", r);
}

test "unescapeString invalid hex keeps literal" {
    // \uZZZZ 不是合法 hex → 保留 \u 字面
    const r = try unescapeString("\\uZZZZ", std.testing.allocator);
    defer std.testing.allocator.free(r);
    try std.testing.expectEqualStrings("\\uZZZZ", r);
}

test "serializeString handles tab" {
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(std.testing.allocator);
    try serializeString("a\tb", &buf, std.testing.allocator);
    try std.testing.expectEqualStrings("\"a\\tb\"", buf.items);
}

test "serializeString handles backslash" {
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(std.testing.allocator);
    try serializeString("a\\b", &buf, std.testing.allocator);
    try std.testing.expectEqualStrings("\"a\\\\b\"", buf.items);
}

test "serializeString empty string" {
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(std.testing.allocator);
    try serializeString("", &buf, std.testing.allocator);
    try std.testing.expectEqualStrings("\"\"", buf.items);
}

test "repairJsonUtf8 repairs malformed payload without changing syntax" {
    const out = try repairJsonUtf8(std.testing.allocator, "{\"message\":\"ok\xe4\\n\"}");
    defer std.testing.allocator.free(out);
    try std.testing.expectEqualStrings("{\"message\":\"ok\xef\xbf\xbd\\n\"}", out);
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, out, .{});
    defer parsed.deinit();
}

fn expectFragments(raw: []const u8, cuts: []const usize) !void {
    const a = std.testing.allocator;
    const whole = try unescapeString(raw, a);
    defer a.free(whole);
    var decoder: FragmentDecoder = .{};
    var joined: std.ArrayList(u8) = .empty;
    defer joined.deinit(a);
    var from: usize = 0;
    for (0..cuts.len + 1) |i| {
        const to = if (i < cuts.len) cuts[i] else raw.len;
        const part = try decoder.decode(raw[from..to], a);
        defer a.free(part);
        try std.testing.expect(std.unicode.utf8ValidateSlice(part));
        try joined.appendSlice(a, part);
        from = to;
    }
    if (try decoder.finish(a)) |rest| {
        defer a.free(rest);
        try joined.appendSlice(a, rest);
    }
    try std.testing.expectEqualStrings(whole, joined.items);
    try std.testing.expect(!decoder.holding());
}

test "FragmentDecoder: any two cuts decode to the same bytes as the whole string" {
    const cases = [_][]const u8{
        "a\\uD83D\\uDE00b",
        "\\\\\\\\uD83D\\n\\\"\\/\\t",
        "\\\\ud83d\\\\ude00",
        "\\uD83Dx\\uD83D\\n\\uD83D\\uD83D\\uDE00",
        "\\uD83D\\u4F60\\uDE00\\u00e9",
        "\\uD83D\\uZZ\\u12G4\\q",
        "plain \u{4f60}\\u597d",
        "\\uD83D",
        "\\uD83D\\uDE",
    };
    for (cases) |raw| {
        for (0..raw.len + 1) |first| {
            for (first..raw.len + 1) |second| {
                if ((first < raw.len and raw[first] & 0xC0 == 0x80) or (second < raw.len and raw[second] & 0xC0 == 0x80)) continue;
                try expectFragments(raw, &.{ first, second });
            }
        }
        var every: [64]usize = undefined;
        for (every[0..raw.len], 0..) |*cut, i| cut.* = i;
        if (std.mem.indexOfAny(u8, raw, "\u{4f60}") == null) try expectFragments(raw, every[0..raw.len]);
    }
}

test "FragmentDecoder: a surrogate pair waits, a lone high surrogate is one U+FFFD" {
    const a = std.testing.allocator;
    var decoder: FragmentDecoder = .{};
    const first = try decoder.decode("x\\uD83D", a);
    defer a.free(first);
    try std.testing.expectEqualStrings("x", first);
    try std.testing.expect(decoder.holding());
    const pair = try decoder.decode("\\uDE00", a);
    defer a.free(pair);
    try std.testing.expectEqualStrings("\u{1F600}", pair);

    const none = try decoder.decode("\\uD83D", a);
    defer a.free(none);
    try std.testing.expectEqual(@as(usize, 0), none.len);
    const lone = try decoder.decode("y", a);
    defer a.free(lone);
    try std.testing.expectEqualStrings("\u{FFFD}y", lone);

    const again = try decoder.decode("\\uD83D", a);
    defer a.free(again);
    const end = (try decoder.finish(a)).?;
    defer a.free(end);
    try std.testing.expectEqualStrings("\u{FFFD}", end);
    try std.testing.expect(try decoder.finish(a) == null);
}

fn decodeFragments(allocator: std.mem.Allocator, fragments: []const []const u8) !void {
    var decoder: FragmentDecoder = .{};
    for (fragments) |fragment| allocator.free(try decoder.decode(fragment, allocator));
    if (try decoder.finish(allocator)) |rest| allocator.free(rest);
}

test "FragmentDecoder: every allocation failure surfaces and frees" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, decodeFragments, .{
        @as([]const []const u8, &.{ "a\\uD8", "3D\\", "uDE00b\\uD83D" }),
    });
}
