//! WebFetch：拉取 URL 内容并返回纯文本摘要。
//!
//! 实现策略：
//! - 用系统 curl（已有 vendor/curl 或 /usr/bin/curl）抓 HTML
//! - curl `--compressed`：服务端压缩的响应（gzip/deflate，及该 curl 支持的 br/zstd）先解码再抽文本；
//!   curl 解不了的编码或损坏的压缩体是显式失败，绝不当作页面文本返回（#358）
//! - 简单 HTML-to-text：strip <script>/<style>/标签 + HTML entity decode
//! - **返回全文**（受 128MiB artifact 上界）。**不再自截 8KB**——由 Tool Result 内核的 Session CAS
//!   统一处理三件套：小页 inline 全文，大页进入 Session CAS 并返回无路径 artifact receipt，
//!   模型用 ReadArtifact(offset,limit) 分页取剩余。curl、HTML 清洗和 JSON 编码均为固定块流式路径。
//!
//! 不做：
//! - JS 渲染页面（需要无头浏览器）
//! - HTML 转 Markdown（HTML 只做粗粒度文本提取）
//! - 预批准域名（P2）
//!
//! 返回 JSON: {"url":"...","bytes":N,"content":"<全文>"}(大页直接返回 typed artifact receipt)

const std = @import("std");
const builtin = @import("builtin");
const common = @import("metacodes-guard").tools.common;
const ToolContext = @import("context.zig").ToolContext;
const util_json = @import("metacodes-base").util.json;

// 出站 User-Agent 与产品版本同源;不再附带早期误标的第三方主页。
const user_agent = "metacodes/" ++ @import("metacodes-base").version.semver;
const ToolResultBody = @import("context.zig").ToolResultBody;
const artifact_store = @import("metacodes-guard").core.tool_result_artifact;
const result_spool = @import("result_spool.zig");

const STDERR_CAPTURE_BYTES: usize = 64 * 1024;
const MAX_TEXT_CAPTURE_BYTES: usize = 60 * 1024 * 1024;

/// v39 G4 离线熔断(终局取证:离线容器里 agent 陷 WebFetch 并行重试风暴后
/// 进程死亡、零结果事件,整个 harbor run 中止)。进程级连续失败计数:达阈值
/// 后本 run 拒绝继续外呼,给模型"环境离线,改用本地手段"的明确信号;任一次
/// 成功即复位——长交互会话不会被一段网络抖动永久禁用。进程级=eval 每
/// trial 独立进程,作用域天然正确。
pub const OFFLINE_BREAKER_THRESHOLD: u32 = 5;
var consecutive_failures = std.atomic.Value(u32).init(0);

/// 测试钩子:复位熔断计数。
pub fn resetOfflineBreakerForTest() void {
    consecutive_failures.store(0, .release);
}

/// 测试钩子:模拟一次网络失败(与 execute 失败路径同一计数器)。
pub fn noteFetchFailureForTest() u32 {
    return consecutive_failures.fetchAdd(1, .acq_rel) + 1;
}

pub fn offlineBreakerTripped() bool {
    return consecutive_failures.load(.acquire) >= OFFLINE_BREAKER_THRESHOLD;
}

/// curl's CURLE_BAD_CONTENT_ENCODING: the response named a Content-Encoding
/// this curl cannot decode (br or zstd on a curl built without them, or an
/// unknown token), or the compressed body was corrupt.
const CURL_BAD_CONTENT_ENCODING: i32 = 61;

/// The curl command line both paths run. `--compressed` advertises the
/// encodings this curl can decode and decodes the body before HTML
/// extraction; without it a server that compresses anyway handed the
/// extractor raw gzip/deflate/br bytes, returned as a successful page (#358).
/// `-S` keeps curl's one-line reason on stderr under `-s`.
fn curlArgv(url_z: [*:0]const u8) [14]?[*:0]const u8 {
    const argv0: [*:0]const u8 = if (builtin.os.tag == .windows) "curl" else "/usr/bin/curl";
    return .{
        argv0,
        "-s", // silent
        "-S", // but still name the error
        "-L", // follow redirects
        "--compressed",
        "--max-time",
        "15",
        "--user-agent",
        user_agent,
        "--globoff",
        "--write-out",
        content_type_write_out,
        url_z,
        null,
    };
}

const final_content_type_variable = "%header{content-type}";
const content_type_label = "metacodes-content-type:";
const last_content_type_label = "metacodes-last-content-type:";
const content_type_write_out = "\\n" ++ content_type_label ++ final_content_type_variable ++
    "\\n" ++ last_content_type_label ++ "%{content_type}";
const content_type_trailer = "\n" ++ content_type_label;
const last_content_type_separator = "\n" ++ last_content_type_label;
const curl_max_http_header: usize = 100 * 1024;
const content_type_trailer_window: usize = content_type_trailer.len + last_content_type_separator.len + 2 * curl_max_http_header;

const BodyKind = enum { html, text, unrecognized };

const Body = struct {
    len: u64,
    kind: BodyKind,
};

const text_application_subtypes = [_][]const u8{ "json", "xml", "javascript", "ecmascript", "x-javascript", "x-ecmascript" };

fn bodyKind(content_type: []const u8) BodyKind {
    const essence = std.mem.trim(u8, content_type[0 .. std.mem.indexOfScalar(u8, content_type, ';') orelse content_type.len], " \t");
    const slash = std.mem.indexOfScalar(u8, essence, '/') orelse return .unrecognized;
    const top = essence[0..slash];
    const sub = essence[slash + 1 ..];
    if (!isMediaToken(top) or !isMediaToken(sub)) return .unrecognized;
    if (std.ascii.eqlIgnoreCase(essence, "text/html") or std.ascii.eqlIgnoreCase(essence, "application/xhtml+xml")) return .html;
    if (std.ascii.eqlIgnoreCase(top, "text")) return .text;
    if (std.ascii.endsWithIgnoreCase(sub, "+json") or std.ascii.endsWithIgnoreCase(sub, "+xml")) return .text;
    if (!std.ascii.eqlIgnoreCase(top, "application")) return .unrecognized;
    for (text_application_subtypes) |name| {
        if (std.ascii.eqlIgnoreCase(sub, name)) return .text;
    }
    return .unrecognized;
}

fn isMediaToken(bytes: []const u8) bool {
    if (bytes.len == 0) return false;
    for (bytes) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and std.mem.indexOfScalar(u8, "!#$%&'*+-.^_`|~", byte) == null) return false;
    }
    return true;
}

fn trailerContentType(written: []const u8) []const u8 {
    const separator = std.mem.indexOf(u8, written, last_content_type_separator) orelse return written;
    const final = written[0..separator];
    if (!std.mem.eql(u8, final, final_content_type_variable)) return final;
    return written[separator + last_content_type_separator.len ..];
}

fn bodyBeforeTrailer(tail: []const u8, total: u64) Body {
    const start = std.mem.lastIndexOf(u8, tail, content_type_trailer) orelse
        return .{ .len = total, .kind = .unrecognized };
    return .{
        .len = total - tail.len + start,
        .kind = bodyKind(trailerContentType(tail[start + content_type_trailer.len ..])),
    };
}

fn isTextByte(byte: u8) bool {
    return byte >= 0x20 or byte == '\t' or byte == '\n' or byte == '\r';
}

fn keepTextBytes(bytes: []u8) []u8 {
    var kept: usize = 0;
    for (bytes) |byte| {
        if (!isTextByte(byte)) continue;
        bytes[kept] = byte;
        kept += 1;
    }
    return bytes[0..kept];
}

fn bufferedBody(stdout: []const u8, capture_complete: bool) Body {
    if (!capture_complete) return .{ .len = stdout.len, .kind = .unrecognized };
    return bodyBeforeTrailer(stdout[stdout.len - @min(stdout.len, content_type_trailer_window) ..], stdout.len);
}

fn capturedBody(allocator: std.mem.Allocator, stdout: *artifact_store.Capture, capture_complete: bool) !Body {
    if (!capture_complete) return .{ .len = stdout.bytes, .kind = .unrecognized };
    const window: usize = @intCast(@min(stdout.bytes, content_type_trailer_window));
    const tail = try stdout.readRangeAlloc(allocator, stdout.bytes - window, window);
    defer allocator.free(tail);
    return bodyBeforeTrailer(tail, stdout.bytes);
}

/// A body curl could not decode is a failed fetch, never page text. Nor is it
/// a network failure: the server answered, so the offline breaker resets
/// instead of counting toward OFFLINE.
fn undecodableBody(ctx: *const ToolContext, curl_stderr: []const u8) error{FetchFailed} {
    consecutive_failures.store(0, .release);
    const trimmed = std.mem.trim(u8, curl_stderr, " \t\r\n");
    const reason = std.mem.trimEnd(u8, trimmed[0 .. std.mem.indexOfScalar(u8, trimmed, '\n') orelse trimmed.len], "\r");
    common.setErrorDetail(ctx.error_detail, ctx.allocator, "WebFetch could not decode the response body: {s}. The server sent a Content-Encoding this system's curl cannot decode, or a corrupt compressed body; no page text was returned, and fetching the same URL again will fail the same way.", .{if (reason.len != 0) reason else "curl exit 61"});
    return error.FetchFailed;
}

/// Production byte-zero path. curl stdout first lands in a private Capture;
/// HTML stripping and JSON encoding each stream through bounded captures, so
/// no stage owns the full downloaded page or the full encoded tool result.
pub fn executeBody(ctx: *const ToolContext, args: []const u8) anyerror!ToolResultBody {
    var body: ToolResultBody = undefined;
    try executeBodyInto(&body, ctx, args);
    return body;
}

/// `executeBody` writing its result to `out`. In a function returning a
/// ToolResultBody, each `return error.X` would copy a 3.7 KiB constant, one
/// per error name (doc/PERF_MEMORY_PRINCIPLES.md §3g).
fn executeBodyInto(out: *ToolResultBody, ctx: *const ToolContext, args: []const u8) anyerror!void {
    if (ctx.artifact_root.len == 0) {
        out.* = .initInline(try execute(ctx, args));
        return;
    }

    const allocator = ctx.allocator;
    const url = common.extractJsonArg(args, "url") orelse return error.MissingUrl;
    if (url.len == 0) return error.EmptyUrl;
    _ = common.extractJsonArg(args, "prompt");
    if (!std.mem.startsWith(u8, url, "http://") and !std.mem.startsWith(u8, url, "https://"))
        return error.InvalidUrl;
    if (offlineBreakerTripped()) {
        common.setErrorDetail(ctx.error_detail, allocator, "WebFetch disabled for this run after {d} consecutive network failures — the environment appears to be OFFLINE. Do not retry any network tool; solve the task with local files and commands only.", .{consecutive_failures.load(.acquire)});
        return error.FetchFailed;
    }

    const url_z = try allocator.dupeZ(u8, url);
    defer allocator.free(url_z);
    var argv = curlArgv(url_z.ptr);
    var spawned = try common.spawnCaptureToSpoolTimed(
        argv[0..],
        allocator,
        ctx.artifact_root,
        ctx.abort,
        20_000,
        ctx.spawn_tick_fn,
        artifact_store.MAX_ARTIFACT_BYTES,
        STDERR_CAPTURE_BYTES,
        null,
    );
    defer spawned.deinit();
    // Before the generic check: a corrupt body exits 61 after part of it was
    // decoded, and that partial page must not pass as the result.
    if (spawned.exit_code == CURL_BAD_CONTENT_ENCODING) {
        const curl_stderr = try spawned.stderr.readRangeAlloc(allocator, 0, @intCast(@min(spawned.stderr.bytes, 300)));
        defer allocator.free(curl_stderr);
        return undecodableBody(ctx, curl_stderr);
    }
    if (spawned.exit_code != 0 and (spawned.capture_complete or spawned.stdout.bytes == 0)) {
        const failures = consecutive_failures.fetchAdd(1, .acq_rel) + 1;
        if (failures >= OFFLINE_BREAKER_THRESHOLD) {
            common.setErrorDetail(ctx.error_detail, allocator, "WebFetch failed ({d} consecutive network failures) — the environment appears to be OFFLINE. Further WebFetch calls this run will be rejected; solve the task with local files and commands only.", .{failures});
        }
        return error.FetchFailed;
    }
    consecutive_failures.store(0, .release);

    const body = try capturedBody(allocator, &spawned.stdout, spawned.capture_complete);
    var text_capture = try artifact_store.Capture.begin(
        allocator,
        ctx.artifact_root,
        MAX_TEXT_CAPTURE_BYTES,
    );
    defer text_capture.deinit();
    switch (body.kind) {
        .text => try copyText(&spawned.stdout, body.len, &text_capture),
        .html, .unrecognized => try streamHtmlToText(&spawned.stdout, body.len, &text_capture),
    }
    _ = try text_capture.sealExternal(); // local writer; permits an empty page

    var result_capture = try artifact_store.Capture.begin(
        allocator,
        ctx.artifact_root,
        artifact_store.MAX_ARTIFACT_BYTES,
    );
    defer result_capture.deinit();
    var result_writer = result_spool.CaptureWriter.init(&result_capture);
    try result_writer.writer.writeAll("{\"url\":");
    try util_json.writeJsonString(&result_writer.writer, url);
    try result_writer.writer.print(",\"bytes\":{d},\"content\":\"", .{text_capture.bytes});
    try text_capture.rewind();
    var buffer: [64 * 1024]u8 = undefined;
    var pending: [4]u8 = undefined;
    var pending_len: usize = 0;
    while (true) {
        const count = try text_capture.read(&buffer);
        if (count == 0) break;
        var combined: [64 * 1024 + 4]u8 = undefined;
        @memcpy(combined[0..pending_len], pending[0..pending_len]);
        @memcpy(combined[pending_len .. pending_len + count], buffer[0..count]);
        const bytes = combined[0 .. pending_len + count];
        const complete = utf8CompletePrefix(bytes);
        try util_json.writeJsonStringContents(&result_writer.writer, bytes[0..complete]);
        const tail = bytes[complete..];
        @memcpy(pending[0..tail.len], tail);
        pending_len = tail.len;
    }
    if (pending_len > 0) try util_json.writeJsonStringContents(&result_writer.writer, pending[0..pending_len]);
    try result_writer.writer.writeAll("\"}");
    try result_writer.check();
    try result_capture.seal();
    out.* = try result_spool.finishCaptureAsBody(
        allocator,
        ctx.artifact_root,
        &result_capture,
        .json,
        spawned.capture_complete,
        ctx.result_budget,
    );
}

/// Return a prefix whose valid UTF-8 sequences are complete. At most three
/// bytes can remain pending (the longest UTF-8 sequence is four bytes and the
/// leading byte itself is retained). Invalid bytes are emitted immediately so
/// the canonical JSON writer can replace them with U+FFFD.
fn utf8CompletePrefix(bytes: []const u8) usize {
    var p: usize = 0;
    while (p < bytes.len) {
        const length = std.unicode.utf8ByteSequenceLength(bytes[p]) catch {
            p += 1;
            continue;
        };
        if (length > bytes.len - p) break;
        if (std.unicode.utf8ValidateSlice(bytes[p .. p + length])) {
            p += length;
        } else {
            p += 1;
        }
    }
    return p;
}

const HtmlStream = struct {
    destination: *artifact_store.Capture,
    tag: [1024]u8 = undefined,
    tag_len: usize = 0,
    in_tag: bool = false,
    skip: enum { none, script, style } = .none,
    entity: [16]u8 = undefined,
    entity_len: usize = 0,
    last_was_space: bool = true,

    fn feed(self: *HtmlStream, bytes: []const u8) !void {
        for (bytes) |byte| try self.feedByte(byte);
    }

    fn finish(self: *HtmlStream) !void {
        if (self.entity_len != 0) try self.writeLiteral(self.entity[0..self.entity_len]);
    }

    fn feedByte(self: *HtmlStream, byte: u8) !void {
        if (self.in_tag) {
            if (byte == '>') {
                self.in_tag = false;
                try self.finishTag();
            } else if (self.tag_len < self.tag.len) {
                self.tag[self.tag_len] = byte;
                self.tag_len += 1;
            }
            return;
        }
        if (byte == '<') {
            if (self.entity_len != 0) {
                try self.writeLiteral(self.entity[0..self.entity_len]);
                self.entity_len = 0;
            }
            self.in_tag = true;
            self.tag_len = 0;
            return;
        }
        if (self.skip != .none) return;

        if (self.entity_len != 0) {
            if (self.entity_len < self.entity.len) {
                self.entity[self.entity_len] = byte;
                self.entity_len += 1;
                if (byte == ';') {
                    const encoded = self.entity[0..self.entity_len];
                    if (parseEntity(encoded)) |decoded|
                        try self.writeLiteral(decoded.text)
                    else
                        try self.writeLiteral(encoded);
                    self.entity_len = 0;
                }
                return;
            }
            try self.writeLiteral(self.entity[0..self.entity_len]);
            self.entity_len = 0;
        }
        if (byte == '&') {
            self.entity[0] = '&';
            self.entity_len = 1;
            return;
        }
        try self.writeTextByte(byte);
    }

    fn finishTag(self: *HtmlStream) !void {
        const raw = std.mem.trim(u8, self.tag[0..self.tag_len], " \t\r\n");
        const closing = raw.len > 0 and raw[0] == '/';
        const start: usize = if (closing) 1 else 0;
        var end = start;
        while (end < raw.len and (std.ascii.isAlphanumeric(raw[end]) or raw[end] == '-')) : (end += 1) {}
        const name = raw[start..end];
        if (self.skip != .none) {
            if (closing and ((self.skip == .script and std.ascii.eqlIgnoreCase(name, "script")) or
                (self.skip == .style and std.ascii.eqlIgnoreCase(name, "style")))) self.skip = .none;
            return;
        }
        if (!closing and std.ascii.eqlIgnoreCase(name, "script")) {
            self.skip = .script;
            return;
        }
        if (!closing and std.ascii.eqlIgnoreCase(name, "style")) {
            self.skip = .style;
            return;
        }
        if (std.ascii.eqlIgnoreCase(name, "script") or std.ascii.eqlIgnoreCase(name, "style")) return;
        try self.writeSpace();
    }

    fn writeTextByte(self: *HtmlStream, byte: u8) !void {
        if (byte == ' ' or byte == '\t' or byte == '\n' or byte == '\r') return self.writeSpace();
        if (byte < 0x20) return;
        if (self.last_was_space and self.destination.bytes != 0)
            try self.destination.write(" ");
        try self.destination.write(&.{byte});
        self.last_was_space = false;
    }

    fn writeLiteral(self: *HtmlStream, bytes: []const u8) !void {
        for (bytes) |byte| try self.writeTextByte(byte);
    }

    fn writeSpace(self: *HtmlStream) !void {
        self.last_was_space = true;
    }
};

fn streamHtmlToText(source: *artifact_store.Capture, body_len: u64, destination: *artifact_store.Capture) !void {
    try source.rewind();
    var stream = HtmlStream{ .destination = destination };
    var remaining = body_len;
    var buffer: [64 * 1024]u8 = undefined;
    while (remaining != 0) {
        const count = try source.read(buffer[0..@intCast(@min(remaining, buffer.len))]);
        if (count == 0) return error.ArtifactSourceChanged;
        try stream.feed(buffer[0..count]);
        remaining -= count;
    }
    try stream.finish();
}

fn copyText(source: *artifact_store.Capture, body_len: u64, destination: *artifact_store.Capture) !void {
    try source.rewind();
    var remaining = body_len;
    var buffer: [64 * 1024]u8 = undefined;
    while (remaining != 0) {
        const count = try source.read(buffer[0..@intCast(@min(remaining, buffer.len))]);
        if (count == 0) return error.ArtifactSourceChanged;
        remaining -= count;
        const text = keepTextBytes(buffer[0..count]);
        if (text.len != 0) try destination.write(text);
    }
}

pub fn execute(ctx: *const ToolContext, args: []const u8) anyerror![]u8 {
    const allocator = ctx.allocator;
    const url = common.extractJsonArg(args, "url") orelse return error.MissingUrl;
    if (url.len == 0) return error.EmptyUrl;
    // prompt 字段目前不使用（让模型自己在收到 content 后做分析），但保留接口
    _ = common.extractJsonArg(args, "prompt");

    // 基本 URL 合法性：必须以 http:// 或 https:// 开头
    if (!std.mem.startsWith(u8, url, "http://") and !std.mem.startsWith(u8, url, "https://")) {
        return error.InvalidUrl;
    }

    if (offlineBreakerTripped()) {
        common.setErrorDetail(ctx.error_detail, allocator, "WebFetch disabled for this run after {d} consecutive network failures — the environment appears to be OFFLINE. Do not retry any network tool; solve the task with local files and commands only.", .{consecutive_failures.load(.acquire)});
        return error.FetchFailed;
    }

    // 用 curl 抓取
    const url_z = try allocator.dupeZ(u8, url);
    defer allocator.free(url_z);

    var argv = curlArgv(url_z.ptr);
    const out = try common.spawnCaptureWithStderrTimed(argv[0..argv.len], allocator, ctx.abort, 20_000, ctx.spawn_tick_fn, common.MAX_SPAWN_CAPTURE_BYTES, null);
    defer allocator.free(out.stdout);
    defer allocator.free(out.stderr);

    if (out.exit_code == CURL_BAD_CONTENT_ENCODING)
        return undecodableBody(ctx, out.stderr[0..@min(out.stderr.len, 300)]);
    if (out.exit_code != 0) {
        const n = consecutive_failures.fetchAdd(1, .acq_rel) + 1;
        if (n >= OFFLINE_BREAKER_THRESHOLD) {
            common.setErrorDetail(ctx.error_detail, allocator, "WebFetch failed ({d} consecutive network failures) — the environment appears to be OFFLINE. Further WebFetch calls this run will be rejected; solve the task with local files and commands only.", .{n});
        }
        return error.FetchFailed;
    }
    consecutive_failures.store(0, .release);

    // Legacy no-artifact-root compatibility path(受 16MiB 捕获上界)。
    const body = bufferedBody(out.stdout, out.capture_complete);
    const page = out.stdout[0..@intCast(body.len)];
    const converted: ?[]u8 = switch (body.kind) {
        .text => null,
        .html, .unrecognized => try htmlToText(page, allocator),
    };
    defer if (converted) |owned| allocator.free(owned);
    const text = converted orelse keepTextBytes(page);

    // 返回全文；大页在 AgentLoop 投影为 content-addressed receipt，模型用 ReadArtifact 分片恢复。
    var aw: std.Io.Writer.Allocating = .init(allocator);
    defer aw.deinit();
    try aw.writer.writeAll("{\"url\":");
    try util_json.writeJsonString(&aw.writer, url);
    try aw.writer.print(",\"bytes\":{d},\"content\":", .{text.len});
    try util_json.writeJsonString(&aw.writer, text);
    try aw.writer.writeAll("}");
    return try aw.toOwnedSlice();
}

/// 极简 HTML 到文本：strip <script>/<style> 块 + strip 所有 tags + 折叠空白 + 基本 entity decode。
/// 不做：表格渲染、li 项目符号、heading 层级。适合"把网页内容塞进 prompt 让模型理解"场景。
fn htmlToText(html: []const u8, allocator: std.mem.Allocator) ![]u8 {
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(allocator);

    var i: usize = 0;
    var last_was_space = true; // 首字符不输出 leading whitespace
    while (i < html.len) {
        // 跳过 <script>...</script> 和 <style>...</style>
        if (html[i] == '<' and i + 1 < html.len) {
            if (skipBlock(html, i, "<script", "</script>")) |end| {
                i = end;
                continue;
            }
            if (skipBlock(html, i, "<style", "</style>")) |end| {
                i = end;
                continue;
            }
            // 普通 tag：跳到 '>'
            const gt = std.mem.indexOfScalarPos(u8, html, i, '>') orelse break;
            // 一些 block-level tag 之后插一个空格，避免 "foo</p><p>bar" → "foobar"
            if (!last_was_space) {
                try out.append(allocator, ' ');
                last_was_space = true;
            }
            i = gt + 1;
            continue;
        }

        const c = html[i];
        if (c == '&') {
            // entity decode：只处理常见的
            if (parseEntity(html[i..])) |pair| {
                try out.appendSlice(allocator, pair.text);
                i += pair.consumed;
                last_was_space = false;
                continue;
            }
        }
        // 空白折叠
        if (c == ' ' or c == '\t' or c == '\n' or c == '\r') {
            if (!last_was_space) {
                try out.append(allocator, ' ');
                last_was_space = true;
            }
            i += 1;
            continue;
        }
        // 控制字节(NUL 等 <0x20,\t\n\r 上面已处理)是提取文本里的垃圾,丢弃——顺带防
        // 二进制 URL 的控制字节经 encodeJsonString 转 \u00XX 6x 膨胀(Linus 登记的内存尖峰)。
        if (c < 0x20) {
            i += 1;
            continue;
        }
        try out.append(allocator, c);
        last_was_space = false;
        i += 1;
    }

    // trim trailing space
    while (out.items.len > 0 and out.items[out.items.len - 1] == ' ') {
        _ = out.pop();
    }
    return try out.toOwnedSlice(allocator);
}

/// 若从 start 开始匹配 open_prefix（大小写不敏感），跳到 close 之后，返新 index。
fn skipBlock(html: []const u8, start: usize, open_prefix: []const u8, close: []const u8) ?usize {
    if (start + open_prefix.len > html.len) return null;
    if (!std.ascii.eqlIgnoreCase(html[start..][0..open_prefix.len], open_prefix)) return null;
    const end = std.mem.indexOfPos(u8, html, start, close) orelse return null;
    return end + close.len;
}

const EntityPair = struct { text: []const u8, consumed: usize };

fn parseEntity(s: []const u8) ?EntityPair {
    // 命名实体（最常见几个）
    const named = [_]struct { name: []const u8, text: []const u8 }{
        .{ .name = "&amp;", .text = "&" },
        .{ .name = "&lt;", .text = "<" },
        .{ .name = "&gt;", .text = ">" },
        .{ .name = "&quot;", .text = "\"" },
        .{ .name = "&apos;", .text = "'" },
        .{ .name = "&nbsp;", .text = " " },
        .{ .name = "&copy;", .text = "©" },
        .{ .name = "&reg;", .text = "®" },
        .{ .name = "&hellip;", .text = "…" },
        .{ .name = "&mdash;", .text = "—" },
        .{ .name = "&ndash;", .text = "–" },
    };
    for (named) |e| {
        if (std.mem.startsWith(u8, s, e.name)) return .{ .text = e.text, .consumed = e.name.len };
    }
    // 数字实体 &#NNN; — 略过不处理，原样输出 '&'
    return null;
}

// ============================================================================
// Tests
// ============================================================================

test "htmlToText strips tags" {
    const a = std.testing.allocator;
    const html = "<html><body><h1>Hi</h1><p>World</p></body></html>";
    const t = try htmlToText(html, a);
    defer a.free(t);
    try std.testing.expectEqualStrings("Hi World", t);
}

test "htmlToText strips script and style" {
    const a = std.testing.allocator;
    const html = "<style>body{}</style>Hello<script>alert(1)</script>World";
    const t = try htmlToText(html, a);
    defer a.free(t);
    try std.testing.expectEqualStrings("HelloWorld", t);
}

test "htmlToText decodes basic entities" {
    const a = std.testing.allocator;
    const html = "A &amp; B &lt;C&gt; &quot;D&quot;";
    const t = try htmlToText(html, a);
    defer a.free(t);
    try std.testing.expectEqualStrings("A & B <C> \"D\"", t);
}

test "htmlToText collapses whitespace" {
    const a = std.testing.allocator;
    const html = "  a  \n\n  b  \t c  ";
    const t = try htmlToText(html, a);
    defer a.free(t);
    try std.testing.expectEqualStrings("a b c", t);
}

test "JSON capture paging carries an incomplete UTF-8 suffix" {
    const first = "prefix\xe4";
    try std.testing.expectEqual(@as(usize, first.len - 1), utf8CompletePrefix(first));
    const second = "\xbd\x8c suffix";
    var combined: [32]u8 = undefined;
    @memcpy(combined[0..1], first[first.len - 1 ..]);
    @memcpy(combined[1 .. 1 + second.len], second);
    try std.testing.expectEqual(@as(usize, 1 + second.len), utf8CompletePrefix(combined[0 .. 1 + second.len]));
}

test "streamHtmlToText preserves legacy semantics across tag and entity chunk boundaries" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buffer);
    const root = root_buffer[0..root_len];
    const html = "<html><body>Hello <scr" ++
        "ipt>ignored &amp;</scr" ++
        "ipt><p>A &am" ++
        "p; B</p><style>x{}</style> Tail</body></html>";
    const expected = try htmlToText(html, allocator);
    defer allocator.free(expected);

    var source = try artifact_store.Capture.begin(allocator, root, 4096);
    defer source.deinit();
    try source.write(html[0..21]);
    try source.write(html[21..47]);
    try source.write(html[47..63]);
    try source.write(html[63..]);
    try source.write(content_type_trailer ++ "text/html");
    try source.seal();
    var destination = try artifact_store.Capture.begin(allocator, root, 4096);
    defer destination.deinit();
    try streamHtmlToText(&source, html.len, &destination);
    _ = try destination.sealExternal();
    const actual = try destination.readRangeAlloc(allocator, 0, @intCast(destination.bytes));
    defer allocator.free(actual);
    try std.testing.expectEqualStrings(expected, actual);
}

test "WebFetch rejects non-http URLs" {
    const a = std.testing.allocator;
    const ctx = ToolContext{ .allocator = a };
    try std.testing.expectError(error.InvalidUrl, execute(&ctx, "{\"url\":\"file:///etc/passwd\"}"));
    try std.testing.expectError(error.InvalidUrl, execute(&ctx, "{\"url\":\"ftp://x\"}"));
}

test "v39 offline breaker trips after threshold and rejects before spawn" {
    resetOfflineBreakerForTest();
    defer resetOfflineBreakerForTest();
    var i: u32 = 0;
    while (i < OFFLINE_BREAKER_THRESHOLD - 1) : (i += 1) {
        _ = noteFetchFailureForTest();
    }
    try std.testing.expect(!offlineBreakerTripped());
    _ = noteFetchFailureForTest();
    try std.testing.expect(offlineBreakerTripped());
    // tripped 后 execute 必须在 spawn 前拒绝,并携带 OFFLINE 提示。
    var detail: ?[]const u8 = null;
    var ctx = ToolContext{ .allocator = std.testing.allocator, .error_detail = &detail };
    defer if (detail) |d| std.testing.allocator.free(d);
    const r = execute(&ctx, "{\"url\":\"https://example.com/x\"}");
    try std.testing.expectError(error.FetchFailed, r);
    try std.testing.expect(detail != null);
    try std.testing.expect(std.mem.indexOf(u8, detail.?, "OFFLINE") != null);
}

test "WebFetch #358: curl asks for and decodes compressed responses" {
    const argv = curlArgv("http://example.com/");
    var compressed = false;
    var show_error = false;
    for (argv[1 .. argv.len - 1]) |arg| {
        const text = std.mem.span(arg.?);
        if (std.mem.eql(u8, text, "--compressed")) compressed = true;
        if (std.mem.eql(u8, text, "-S")) show_error = true;
    }
    try std.testing.expect(compressed);
    try std.testing.expect(show_error);
    try std.testing.expectEqualStrings("http://example.com/", std.mem.span(argv[argv.len - 2].?));
    try std.testing.expect(argv[argv.len - 1] == null);
}

test "WebFetch #358: an undecodable body fails with curl's reason and does not count toward OFFLINE" {
    resetOfflineBreakerForTest();
    defer resetOfflineBreakerForTest();
    var i: u32 = 0;
    while (i < OFFLINE_BREAKER_THRESHOLD - 1) : (i += 1) _ = noteFetchFailureForTest();

    var detail: ?[]const u8 = null;
    const ctx = ToolContext{ .allocator = std.testing.allocator, .error_detail = &detail };
    defer if (detail) |d| std.testing.allocator.free(d);
    try std.testing.expectEqual(error.FetchFailed, undecodableBody(&ctx, "curl: (61) Unrecognized content encoding type\r\nsecond line\n"));
    try std.testing.expect(std.mem.indexOf(u8, detail.?, "could not decode the response body: curl: (61) Unrecognized content encoding type. ") != null);
    try std.testing.expect(std.mem.indexOf(u8, detail.?, "second line") == null);
    try std.testing.expect(std.mem.indexOf(u8, detail.?, "OFFLINE") == null);
    // The server answered: the streak of network failures is broken.
    try std.testing.expectEqual(@as(u32, 0), consecutive_failures.load(.acquire));
    try std.testing.expectEqual(@as(u32, 1), noteFetchFailureForTest());

    std.testing.allocator.free(detail.?);
    detail = null;
    try std.testing.expectEqual(error.FetchFailed, undecodableBody(&ctx, ""));
    try std.testing.expect(std.mem.indexOf(u8, detail.?, "body: curl exit 61.") != null);
}

test "WebFetch #747: curl makes one transfer and writes its Content-Type after the body" {
    const argv = curlArgv("http://example.com/");
    var write_out: ?[]const u8 = null;
    var globoff = false;
    for (argv[1 .. argv.len - 2], argv[2 .. argv.len - 1]) |flag, value| {
        const text = std.mem.span(flag.?);
        if (std.mem.eql(u8, text, "--write-out")) write_out = std.mem.span(value.?);
        if (std.mem.eql(u8, text, "--globoff")) globoff = true;
    }
    try std.testing.expect(globoff);
    try std.testing.expectEqualStrings(
        "\\nmetacodes-content-type:%header{content-type}\\nmetacodes-last-content-type:%{content_type}",
        write_out.?,
    );
    try std.testing.expectEqualStrings("http://example.com/", std.mem.span(argv[argv.len - 2].?));
}

fn curlTrailer(comptime final: []const u8, comptime last: []const u8) []const u8 {
    return content_type_trailer ++ final ++ last_content_type_separator ++ last;
}

test "WebFetch #747: only HTML media types are converted to text" {
    const cases = [_]struct { []const u8, BodyKind }{
        .{ "text/html; charset=utf-8", .html },
        .{ " Text/HTML ", .html },
        .{ "application/xhtml+xml", .html },
        .{ "text/markdown; charset=utf-8", .text },
        .{ "TEXT/Plain;Charset=UTF-8", .text },
        .{ "text/csv", .text },
        .{ "text/xml", .text },
        .{ "application/json", .text },
        .{ "application/problem+json", .text },
        .{ "application/xml", .text },
        .{ "application/rss+xml", .text },
        .{ "image/svg+xml", .text },
        .{ "application/javascript", .text },
        .{ "", .unrecognized },
        .{ "application/octet-stream", .unrecognized },
        .{ "application/pdf", .unrecognized },
        .{ "image/png", .unrecognized },
        .{ "text", .unrecognized },
        .{ "text/", .unrecognized },
        .{ "/plain", .unrecognized },
        .{ "text/plain, text/html", .unrecognized },
    };
    for (cases) |case| {
        errdefer std.debug.print("content type: \"{s}\"\n", .{case[0]});
        try std.testing.expectEqual(case[1], bodyKind(case[0]));
    }
}

test "WebFetch #747: the body ends where curl's Content-Type trailer begins" {
    const page = "<p>a page that quotes" ++ comptime curlTrailer("text/html", "text/html") ++ "</p>\n";
    const stdout = page ++ comptime curlTrailer("text/plain; charset=utf-8", "text/plain; charset=utf-8");
    const body = bufferedBody(stdout, true);
    try std.testing.expectEqual(@as(u64, page.len), body.len);
    try std.testing.expectEqual(BodyKind.text, body.kind);

    const cases = [_]struct { []const u8, BodyKind }{
        .{ curlTrailer("text/markdown", "text/markdown"), .text },
        .{ curlTrailer("", "text/plain; charset=utf-8"), .unrecognized },
        .{ curlTrailer(final_content_type_variable, "text/markdown"), .text },
        .{ curlTrailer(final_content_type_variable, ""), .unrecognized },
        .{ curlTrailer("text/html", "metacodes-content-type:text/plain"), .html },
        .{ content_type_trailer ++ "text/plain", .text },
    };
    for (cases) |case| {
        errdefer std.debug.print("trailer: \"{s}\"\n", .{case[0]});
        const split = bodyBeforeTrailer(case[0], "page".len + case[0].len);
        try std.testing.expectEqual(@as(u64, "page".len), split.len);
        try std.testing.expectEqual(case[1], split.kind);
    }

    const markdown = curlTrailer("text/markdown", "text/markdown");
    const windowed = bodyBeforeTrailer(markdown, 1 << 20);
    try std.testing.expectEqual(@as(u64, (1 << 20) - markdown.len), windowed.len);
    try std.testing.expectEqual(BodyKind.text, windowed.kind);

    const cut = bufferedBody(stdout, false);
    try std.testing.expectEqual(@as(u64, stdout.len), cut.len);
    try std.testing.expectEqual(BodyKind.unrecognized, cut.kind);

    const no_trailer = bufferedBody("<p>no trailer</p>\n", true);
    try std.testing.expectEqual(@as(u64, "<p>no trailer</p>\n".len), no_trailer.len);
    try std.testing.expectEqual(BodyKind.unrecognized, no_trailer.kind);
}

test "WebFetch #747: copyText keeps the text, tabs and line breaks across reads and stops before the trailer" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buffer);
    const root = root_buffer[0..root_len];

    const pattern = "  <!-- x -->\r\n\t<url>\x0c\x1b]0;t\x07\x00";
    const kept = "  <!-- x -->\r\n\t<url>]0;t";
    const repeats = 64 * 1024 / pattern.len + 2;
    const body = try allocator.alloc(u8, repeats * pattern.len);
    defer allocator.free(body);
    const expected = try allocator.alloc(u8, repeats * kept.len);
    defer allocator.free(expected);
    for (0..repeats) |index| {
        @memcpy(body[index * pattern.len ..][0..pattern.len], pattern);
        @memcpy(expected[index * kept.len ..][0..kept.len], kept);
    }
    var source = try artifact_store.Capture.begin(allocator, root, body.len + 4096);
    defer source.deinit();
    try source.write(body);
    try source.write(curlTrailer("text/plain", "text/plain"));
    try source.seal();
    var destination = try artifact_store.Capture.begin(allocator, root, body.len);
    defer destination.deinit();
    try copyText(&source, body.len, &destination);
    _ = try destination.sealExternal();
    const copied = try destination.readRangeAlloc(allocator, 0, @intCast(destination.bytes));
    defer allocator.free(copied);
    try std.testing.expectEqualSlices(u8, expected, copied);
}

test "WebFetch #747: streamHtmlToText carries an entity across reads and stops before the trailer" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buffer);
    const root = root_buffer[0..root_len];

    const filler = try allocator.alloc(u8, 64 * 1024 - "<p>".len - 2);
    defer allocator.free(filler);
    @memset(filler, 'w');
    const html = try std.mem.concat(allocator, u8, &.{ "<p>", filler, "&amp; B </p><b>end</b>" });
    defer allocator.free(html);
    const expected = try htmlToText(html, allocator);
    defer allocator.free(expected);
    try std.testing.expect(std.mem.endsWith(u8, expected, "w& B end"));

    var source = try artifact_store.Capture.begin(allocator, root, html.len + 4096);
    defer source.deinit();
    try source.write(html);
    try source.write(content_type_trailer ++ "text/html");
    try source.seal();
    var destination = try artifact_store.Capture.begin(allocator, root, html.len);
    defer destination.deinit();
    try streamHtmlToText(&source, html.len, &destination);
    _ = try destination.sealExternal();
    const actual = try destination.readRangeAlloc(allocator, 0, @intCast(destination.bytes));
    defer allocator.free(actual);
    try std.testing.expectEqualStrings(expected, actual);
}

test "WebFetch #747: a large capture is split at the trailer in its last window" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buffer);
    const root = root_buffer[0..root_len];

    const body = try allocator.alloc(u8, 3 * content_type_trailer_window);
    defer allocator.free(body);
    @memset(body, 'm');
    const trailer = curlTrailer("text/markdown; charset=utf-8", "text/markdown; charset=utf-8");
    var stdout = try artifact_store.Capture.begin(allocator, root, body.len + trailer.len);
    defer stdout.deinit();
    try stdout.write(body);
    try stdout.write(trailer);
    try stdout.seal();

    const complete = try capturedBody(allocator, &stdout, true);
    try std.testing.expectEqual(@as(u64, body.len), complete.len);
    try std.testing.expectEqual(BodyKind.text, complete.kind);

    const cut = try capturedBody(allocator, &stdout, false);
    try std.testing.expectEqual(@as(u64, body.len + trailer.len), cut.len);
    try std.testing.expectEqual(BodyKind.unrecognized, cut.kind);
}
