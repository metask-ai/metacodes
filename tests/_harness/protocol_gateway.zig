const std = @import("std");
const net = @import("platform").net;
const psync = @import("platform").sync;

pub const Wire = enum { messages, chat, responses, models };

pub const Reply = enum { text, task };

pub const Script = struct {
    messages: []const Reply = &.{},
    chat: []const Reply = &.{},
    responses: []const Reply = &.{},
};

pub const Options = struct {
    models_body: []const u8 = "{\"object\":\"list\",\"data\":[]}",
    script: Script = .{},
};

pub const MESSAGES_REPLY_TEXT = "matrix messages reply";
pub const CHAT_REPLY_TEXT = "matrix chat reply";
pub const RESPONSES_REPLY_TEXT = "matrix responses reply";

const TASK_ARGUMENTS = "{\\\"subagent_type\\\":\\\"general-purpose\\\",\\\"prompt\\\":\\\"say ok\\\",\\\"description\\\":\\\"probe\\\"}";

const MESSAGES_TEXT_SSE =
    "event: message_start\n" ++
    "data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_matrix\",\"type\":\"message\",\"role\":\"assistant\",\"model\":\"matrix\",\"content\":[],\"stop_reason\":null,\"usage\":{\"input_tokens\":3,\"output_tokens\":1}}}\n\n" ++
    "event: content_block_start\n" ++
    "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n" ++
    "event: content_block_delta\n" ++
    "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"" ++ MESSAGES_REPLY_TEXT ++ "\"}}\n\n" ++
    "event: content_block_stop\n" ++
    "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
    "event: message_delta\n" ++
    "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":3}}\n\n" ++
    "event: message_stop\n" ++
    "data: {\"type\":\"message_stop\"}\n\n";

const MESSAGES_TASK_SSE =
    "event: message_start\n" ++
    "data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_matrix_task\",\"type\":\"message\",\"role\":\"assistant\",\"model\":\"matrix\",\"content\":[],\"stop_reason\":null,\"usage\":{\"input_tokens\":3,\"output_tokens\":1}}}\n\n" ++
    "event: content_block_start\n" ++
    "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"tool_use\",\"id\":\"toolu_matrix\",\"name\":\"Task\",\"input\":{}}}\n\n" ++
    "event: content_block_delta\n" ++
    "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"" ++ TASK_ARGUMENTS ++ "\"}}\n\n" ++
    "event: content_block_stop\n" ++
    "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
    "event: message_delta\n" ++
    "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"tool_use\"},\"usage\":{\"output_tokens\":5}}\n\n" ++
    "event: message_stop\n" ++
    "data: {\"type\":\"message_stop\"}\n\n";

const CHAT_TEXT_SSE =
    "data: {\"id\":\"chatcmpl-matrix\",\"object\":\"chat.completion.chunk\",\"choices\":[{\"index\":0,\"delta\":{\"role\":\"assistant\",\"content\":\"" ++ CHAT_REPLY_TEXT ++ "\"},\"finish_reason\":null}]}\n\n" ++
    "data: {\"id\":\"chatcmpl-matrix\",\"object\":\"chat.completion.chunk\",\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n" ++
    "data: {\"id\":\"chatcmpl-matrix\",\"object\":\"chat.completion.chunk\",\"choices\":[],\"usage\":{\"prompt_tokens\":3,\"completion_tokens\":3,\"total_tokens\":6}}\n\n" ++
    "data: [DONE]\n\n";

const CHAT_TASK_SSE =
    "data: {\"id\":\"chatcmpl-matrix-task\",\"object\":\"chat.completion.chunk\",\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"call_matrix\",\"type\":\"function\",\"function\":{\"name\":\"Task\",\"arguments\":\"" ++ TASK_ARGUMENTS ++ "\"}}]},\"finish_reason\":null}]}\n\n" ++
    "data: {\"id\":\"chatcmpl-matrix-task\",\"object\":\"chat.completion.chunk\",\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"tool_calls\"}]}\n\n" ++
    "data: [DONE]\n\n";

const RESPONSES_TEXT_SSE =
    "event: response.created\n" ++
    "data: {\"type\":\"response.created\",\"response\":{\"id\":\"resp_matrix\"}}\n\n" ++
    "event: response.output_text.delta\n" ++
    "data: {\"type\":\"response.output_text.delta\",\"item_id\":\"msg_matrix\",\"output_index\":0,\"delta\":\"" ++ RESPONSES_REPLY_TEXT ++ "\"}\n\n" ++
    "event: response.completed\n" ++
    "data: {\"type\":\"response.completed\",\"response\":{\"id\":\"resp_matrix\",\"status\":\"completed\",\"usage\":{\"input_tokens\":3,\"input_tokens_details\":{\"cached_tokens\":0},\"output_tokens\":3}}}\n\n";

const RESPONSES_TASK_SSE =
    "event: response.output_item.added\n" ++
    "data: {\"type\":\"response.output_item.added\",\"output_index\":0,\"item\":{\"type\":\"function_call\",\"id\":\"fc_matrix\",\"call_id\":\"call_matrix\",\"name\":\"Task\",\"arguments\":\"\"}}\n\n" ++
    "event: response.function_call_arguments.delta\n" ++
    "data: {\"type\":\"response.function_call_arguments.delta\",\"item_id\":\"fc_matrix\",\"output_index\":0,\"delta\":\"" ++ TASK_ARGUMENTS ++ "\"}\n\n" ++
    "event: response.function_call_arguments.done\n" ++
    "data: {\"type\":\"response.function_call_arguments.done\",\"item_id\":\"fc_matrix\",\"output_index\":0,\"arguments\":\"" ++ TASK_ARGUMENTS ++ "\"}\n\n" ++
    "event: response.completed\n" ++
    "data: {\"type\":\"response.completed\",\"response\":{\"id\":\"resp_matrix_task\",\"status\":\"completed\",\"usage\":{\"input_tokens\":3,\"input_tokens_details\":{\"cached_tokens\":0},\"output_tokens\":5}}}\n\n";

const NOT_FOUND_BODY = "{\"error\":{\"type\":\"not_found\",\"message\":\"no such path on the protocol matrix gateway\"}}";

pub fn sse(wire: Wire, reply: Reply) []const u8 {
    return switch (wire) {
        .messages => if (reply == .task) MESSAGES_TASK_SSE else MESSAGES_TEXT_SSE,
        .chat => if (reply == .task) CHAT_TASK_SSE else CHAT_TEXT_SSE,
        .responses => if (reply == .task) RESPONSES_TASK_SSE else RESPONSES_TEXT_SSE,
        .models => "",
    };
}

pub fn replyText(wire: Wire) []const u8 {
    return switch (wire) {
        .messages => MESSAGES_REPLY_TEXT,
        .chat => CHAT_REPLY_TEXT,
        .responses => RESPONSES_REPLY_TEXT,
        .models => "",
    };
}

fn withoutQuery(path: []const u8) []const u8 {
    return path[0 .. std.mem.indexOfScalar(u8, path, '?') orelse path.len];
}

pub fn pathWire(path: []const u8) ?Wire {
    const bare = std.mem.trimEnd(u8, withoutQuery(path), "/");
    if (std.mem.endsWith(u8, bare, "/v1/messages")) return .messages;
    if (std.mem.endsWith(u8, bare, "/chat/completions")) return .chat;
    if (std.mem.endsWith(u8, bare, "/responses")) return .responses;
    if (std.mem.endsWith(u8, bare, "/models")) return .models;
    return null;
}

fn answerWire(path: []const u8) ?Wire {
    if (pathWire(path)) |wire| return wire;
    if (std.mem.endsWith(u8, std.mem.trimEnd(u8, withoutQuery(path), "/"), "/completions")) return .chat;
    return null;
}

pub fn bodyWire(allocator: std.mem.Allocator, body: []const u8) ?Wire {
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, body, .{}) catch return null;
    defer parsed.deinit();
    if (parsed.value != .object) return null;
    const fields = parsed.value.object;
    if (fields.get("input") != null and (fields.get("store") != null or fields.get("instructions") != null)) return .responses;
    if (fields.get("messages") != null and fields.get("stream_options") != null) return .chat;
    if (fields.get("messages") != null and fields.get("max_tokens") != null) return .messages;
    return null;
}

pub const Request = struct {
    raw: []const u8,

    pub fn line(self: Request) []const u8 {
        return self.raw[0 .. std.mem.indexOf(u8, self.raw, "\r\n") orelse self.raw.len];
    }

    pub fn method(self: Request) []const u8 {
        const text = self.line();
        return text[0 .. std.mem.indexOfScalar(u8, text, ' ') orelse text.len];
    }

    pub fn path(self: Request) []const u8 {
        const text = self.line();
        const start = (std.mem.indexOfScalar(u8, text, ' ') orelse return "") + 1;
        const end = std.mem.indexOfScalarPos(u8, text, start, ' ') orelse text.len;
        return text[start..end];
    }

    pub fn header(self: Request, name: []const u8) ?[]const u8 {
        var lines = std.mem.splitSequence(u8, self.raw, "\r\n");
        _ = lines.next();
        while (lines.next()) |text| {
            if (text.len == 0) break;
            const colon = std.mem.indexOfScalar(u8, text, ':') orelse continue;
            if (!std.ascii.eqlIgnoreCase(std.mem.trim(u8, text[0..colon], " "), name)) continue;
            return std.mem.trim(u8, text[colon + 1 ..], " ");
        }
        return null;
    }

    pub fn body(self: Request) []const u8 {
        const at = std.mem.indexOf(u8, self.raw, "\r\n\r\n") orelse return "";
        return self.raw[at + 4 ..];
    }
};

pub const ProtocolGateway = struct {
    pub const MAX_REQUESTS: usize = 32;
    const MAX_REQUEST_BYTES: usize = 1024 * 1024;

    listen_sock: net.Socket,
    port: u16,
    thread: std.Thread,
    options: Options,
    closing: std.atomic.Value(bool) = .init(false),
    mutex: psync.Mutex = .{},
    requests: [MAX_REQUESTS][]u8 = undefined,
    count: usize = 0,
    overflowed: bool = false,
    served: [3]usize = .{ 0, 0, 0 },

    pub fn start(options: Options) !*ProtocolGateway {
        const listener = try net.listenLoopback(0, 16);
        errdefer net.closeSocket(listener.sock);
        const self = try std.heap.page_allocator.create(ProtocolGateway);
        errdefer std.heap.page_allocator.destroy(self);
        self.* = .{
            .listen_sock = listener.sock,
            .port = listener.port,
            .thread = undefined,
            .options = options,
        };
        self.thread = try std.Thread.spawn(.{}, serve, .{self});
        return self;
    }

    pub fn stop(self: *ProtocolGateway) void {
        self.closing.store(true, .release);
        var attempt: u8 = 0;
        while (attempt < 3) : (attempt += 1) {
            if (net.connectLoopback(self.port)) |wake| {
                net.closeSocket(wake);
                break;
            } else |_| {}
        }
        net.closeSocket(self.listen_sock);
        self.thread.join();
        for (self.requests[0..self.count]) |raw| std.heap.page_allocator.free(raw);
        std.heap.page_allocator.destroy(self);
    }

    pub fn origin(self: *const ProtocolGateway, allocator: std.mem.Allocator) ![]u8 {
        return std.fmt.allocPrint(allocator, "http://127.0.0.1:{d}", .{self.port});
    }

    pub fn requestCount(self: *ProtocolGateway) usize {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.count;
    }

    pub fn requestAt(self: *ProtocolGateway, index: usize) ?Request {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (index >= self.count) return null;
        return .{ .raw = self.requests[index] };
    }

    pub fn captureOverflowed(self: *ProtocolGateway) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.overflowed;
    }

    fn serve(self: *ProtocolGateway) void {
        while (true) {
            const conn = net.acceptConn(self.listen_sock) orelse return;
            if (self.closing.load(.acquire)) {
                net.closeSocket(conn);
                return;
            }
            self.answer(conn);
            net.closeSocket(conn);
        }
    }

    fn answer(self: *ProtocolGateway, conn: net.Socket) void {
        const buffer = std.heap.page_allocator.alloc(u8, MAX_REQUEST_BYTES) catch return;
        defer std.heap.page_allocator.free(buffer);
        const total = readRequest(conn, buffer);
        if (total == 0) return;
        const request = Request{ .raw = buffer[0..total] };
        self.capture(request.raw);
        const wire = answerWire(request.path()) orelse {
            sendStatus(conn, "HTTP/1.1 404 Not Found", NOT_FOUND_BODY);
            return;
        };
        switch (wire) {
            .models => sendStatus(conn, "HTTP/1.1 200 OK", self.options.models_body),
            .messages, .chat, .responses => sendStream(conn, sse(wire, self.nextReply(wire))),
        }
    }

    fn nextReply(self: *ProtocolGateway, wire: Wire) Reply {
        const script = switch (wire) {
            .messages => self.options.script.messages,
            .chat => self.options.script.chat,
            .responses => self.options.script.responses,
            .models => return .text,
        };
        const slot = &self.served[@intFromEnum(wire)];
        defer slot.* += 1;
        return if (slot.* < script.len) script[slot.*] else .text;
    }

    fn capture(self: *ProtocolGateway, raw: []const u8) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.count == MAX_REQUESTS) {
            self.overflowed = true;
            return;
        }
        const copy = std.heap.page_allocator.dupe(u8, raw) catch {
            self.overflowed = true;
            return;
        };
        self.requests[self.count] = copy;
        self.count += 1;
    }
};

fn readRequest(conn: net.Socket, buffer: []u8) usize {
    var total: usize = 0;
    var head_end: ?usize = null;
    var content_length: usize = 0;
    while (total < buffer.len and head_end == null) {
        const n = net.recv(conn, buffer[total..]);
        if (n <= 0) return total;
        total += @intCast(n);
        if (std.mem.indexOf(u8, buffer[0..total], "\r\n\r\n")) |at| {
            head_end = at + 4;
            content_length = contentLength(buffer[0..at]);
        }
    }
    const start = head_end orelse return total;
    while (total < buffer.len and total - start < content_length) {
        const n = net.recv(conn, buffer[total..@min(buffer.len, start + content_length)]);
        if (n <= 0) break;
        total += @intCast(n);
    }
    return total;
}

fn contentLength(head: []const u8) usize {
    var lines = std.mem.splitSequence(u8, head, "\r\n");
    while (lines.next()) |text| {
        const colon = std.mem.indexOfScalar(u8, text, ':') orelse continue;
        if (!std.ascii.eqlIgnoreCase(std.mem.trim(u8, text[0..colon], " "), "content-length")) continue;
        return std.fmt.parseInt(usize, std.mem.trim(u8, text[colon + 1 ..], " \t"), 10) catch 0;
    }
    return 0;
}

fn sendStatus(conn: net.Socket, status_line: []const u8, body: []const u8) void {
    var head_buffer: [256]u8 = undefined;
    const head = std.fmt.bufPrint(&head_buffer, "{s}\r\ncontent-type: application/json\r\ncontent-length: {d}\r\nconnection: close\r\n\r\n", .{ status_line, body.len }) catch return;
    writeAll(conn, head) catch return;
    writeAll(conn, body) catch return;
}

fn sendStream(conn: net.Socket, body: []const u8) void {
    var head_buffer: [256]u8 = undefined;
    const head = std.fmt.bufPrint(&head_buffer, "HTTP/1.1 200 OK\r\ncontent-type: text/event-stream\r\ncache-control: no-cache\r\ncontent-length: {d}\r\nconnection: close\r\n\r\n", .{body.len}) catch return;
    writeAll(conn, head) catch return;
    writeAll(conn, body) catch return;
}

fn writeAll(conn: net.Socket, bytes: []const u8) error{ PeerClosed, WriteFailed }!void {
    var offset: usize = 0;
    while (offset < bytes.len) {
        const n = net.send(conn, bytes[offset..]);
        if (n < 0) switch (net.lastSocketFailure()) {
            .interrupted => continue,
            .peer_closed => return error.PeerClosed,
            .other => return error.WriteFailed,
        };
        if (n == 0) return error.WriteFailed;
        offset += @intCast(n);
    }
}
