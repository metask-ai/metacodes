//! Structured detail about the model request that ended a Run (issue #408).
//!
//! `StopReason.api_error` says a Run failed on the model; a host also needs to
//! know why, to tell "add funds" from "sign in again" from "retry later". This
//! module carries that fact from the provider clients to whoever started the
//! Run, without interpreting it: an upstream code such as `insufficient_balance`
//! passes through as bytes, and nothing here knows what it means for a business.
//!
//! **Ownership and attribution.** `agent_loop.run` owns one `Capture` on its
//! stack and publishes it through a thread-local `Scope` for the provider calls
//! it makes, all of which run on its own thread (the idle monitor only shuts a
//! socket down; the reader on this thread reports the stall). A concurrent Run
//! on another thread has another Capture, a nested Run on this thread shadows
//! this one and restores it on exit, and a write outside any Run is a no-op.
//! `last_error.zig` remains the TUI's process-wide "latest failure" text; this
//! module has no process-wide state.
//!
//! **Staleness.** A response the provider accepted clears the recorded failure,
//! so a retry that succeeds leaves nothing behind. `agent_loop.run` reads the
//! Capture only when the Run's stop reason is a model failure.
//!
//! **Text is hostile.** Every string came from the server. Fields are stored in
//! fixed buffers with control bytes flattened, known secret shapes masked, and
//! the credential the request carried masked. The Capture keeps only that
//! credential's length and hash, never its bytes: a Session's update must leave
//! no copy of the old key behind (doc/AGENTCORE_BINARY_ABI.md, "Credential
//! updates"). Nothing here allocates from the heap, because failure paths must
//! not fail for memory.

const std = @import("std");
const json_depth = @import("metacodes-base").util.json_depth;
const error_class = @import("error_class.zig");
const last_error = @import("last_error.zig");
const http_status = @import("http_status.zig");
const util_json = @import("metacodes-base").util.json;
const util_time = @import("metacodes-base").util.time;

pub const Category = @import("metacodes-base").api.model_error.Category;
pub const Retry = @import("metacodes-base").api.model_error.Retry;

pub const CODE_CAP = 128;
pub const TYPE_CAP = 128;
pub const REQUEST_ID_CAP = 128;
pub const MESSAGE_CAP = 1024;

const REDACTED = "[REDACTED]";

fn Text(comptime cap: usize) type {
    return struct {
        const Self = @This();
        buf: [cap]u8 = undefined,
        len: usize = 0,
        truncated: bool = false,

        fn set(self: *Self, raw: []const u8, secret: ?SecretPrint) void {
            // Flatten first: a control byte inside a key must not hide it from
            // the masking below. Client error bodies fit the scratch (at most
            // 4 KiB); a stream frame can outgrow it and be cut here.
            var clean_buf: [8 * 1024]u8 = undefined;
            const clean = clean_buf[0..last_error.copySanitized(&clean_buf, raw)];
            const kept = if (raw.len > clean_buf.len) withoutCutCredential(clean, secret) else clean;
            const written = redactInto(&self.buf, kept, secret);
            self.len = written.len;
            self.truncated = written.truncated or clean.len < raw.len;
        }

        fn slice(self: *const Self) []const u8 {
            return self.buf[0..self.len];
        }

        fn optional(self: *const Self) ?[]const u8 {
            return if (self.len == 0) null else self.slice();
        }
    };
}

/// One failure, by value. Hosts read it through `view`, whose slices borrow
/// this struct.
pub const Detail = struct {
    category: Category = .unknown,
    retry: Retry = .unknown,
    http_status: ?u16 = null,
    retry_after_ms: ?u64 = null,
    attempts: u32 = 1,
    synthetic_message: bool = true,
    elapsed_ms: u64 = 0,
    code: Text(CODE_CAP) = .{},
    type: Text(TYPE_CAP) = .{},
    request_id: Text(REQUEST_ID_CAP) = .{},
    message: Text(MESSAGE_CAP) = .{},

    pub const View = @import("metacodes-base").api.model_error.View;

    pub fn view(self: *const Detail) View {
        return .{
            .category = self.category,
            .code = self.code.optional(),
            .type = self.type.optional(),
            .message = self.message.slice(),
            .http_status = self.http_status,
            .request_id = self.request_id.optional(),
            .retry = self.retry,
            .retry_after_ms = self.retry_after_ms,
            .attempts = self.attempts,
            .truncated = self.code.truncated or self.type.truncated or
                self.request_id.truncated or self.message.truncated,
            .synthetic_message = self.synthetic_message,
            .elapsed_ms = self.elapsed_ms,
        };
    }

    /// For a model failure no provider call described (the request never left,
    /// or a host boundary refused it). `unknown` says so instead of guessing.
    pub fn unknownFailure(out: *Detail) void {
        out.* = .{};
        out.message.set("The model request failed without further detail.", null);
    }

    /// `StopReason.max_tokens_exhausted`: a complete response, repeatedly cut at
    /// the output limit. No request failed, so no status or code applies.
    pub fn outputLimit(out: *Detail) void {
        out.* = .{ .category = .output_limit, .retry = .not_retryable };
        out.message.set("The model kept reaching its output token limit without completing an answer.", null);
    }

    pub fn inputLeftOut(out: *Detail, code: []const u8, message: []const u8) void {
        out.* = .{ .category = .context_window, .retry = .not_retryable, .attempts = 0 };
        out.code.set(code, null);
        out.message.set(message, null);
    }

    pub fn outputLimitInToolCalls(out: *Detail) void {
        out.* = .{ .category = .output_limit, .retry = .not_retryable };
        out.message.set("The model's tool calls were cut off at its output token limit several times in a row, so they were not run. Ask for smaller steps, or raise the output limit (--max-tokens, or max_tokens in request_overrides).", null);
    }
};

pub const SendKind = enum { first, token_replay, transient_retry, cache_control_retry };

pub const MAX_SENDS = 16;
const SEND_CODE_CAP = 64;
const SEND_REQUEST_ID_CAP = 96;

pub const Send = struct {
    kind: SendKind,
    body_bytes: u64,
    body_sha256: [32]u8,
    sent_at_unix_ns: u64,
    http_status: ?u16 = null,
    code: Text(SEND_CODE_CAP) = .{},
    request_id: Text(SEND_REQUEST_ID_CAP) = .{},

    pub fn errorCode(self: *const Send) ?[]const u8 {
        return self.code.optional();
    }

    pub fn serverRequestId(self: *const Send) ?[]const u8 {
        return self.request_id.optional();
    }
};

pub const Sends = struct {
    items: []const Send,
    total: u32,
};

const SendLog = struct {
    buf: [MAX_SENDS]Send = undefined,
    len: usize = 0,
    total: u32 = 0,
    next_kind: ?SendKind = null,

    fn append(self: *SendLog, send: Send) void {
        if (self.len == MAX_SENDS) {
            std.mem.copyForwards(Send, self.buf[0 .. MAX_SENDS - 1], self.buf[1..]);
            self.len -= 1;
        }
        self.buf[self.len] = send;
        self.len += 1;
        self.total +|= 1;
    }

    fn latest(self: *SendLog) ?*Send {
        return if (self.len == 0) null else &self.buf[self.len - 1];
    }

    fn unanswered(self: *SendLog) ?*Send {
        const send = self.latest() orelse return null;
        return if (send.http_status == null) send else null;
    }

    fn noteCode(self: *SendLog, parsed: Parsed, secret: ?SecretPrint) void {
        const send = self.latest() orelse return;
        if (send.code.len > 0) return;
        if (parsed.code orelse parsed.type_name) |value| send.code.set(value, secret);
    }
};

const ResponseHead = struct {
    status_code: ?u16 = null,
    retry_after_ms: ?u64 = null,
    request_id: Text(REQUEST_ID_CAP) = .{},
};

pub const ReplayedReasoning = enum { none, signed_thinking, encrypted_reasoning };

/// The state one Run's provider calls write to. Owned by `agent_loop.run`.
pub const Capture = struct {
    has_failure: bool = false,
    failure: Detail = .{},
    head: ResponseHead = .{},
    attempts: u32 = 0,
    request_started_awake_ms: ?u64 = null,
    awake_clock_ms: ?*const fn () u64 = null,
    /// The credential of the latest request, to recognize it in what comes back.
    credential: ?SecretPrint = null,
    sends: SendLog = .{},
    image_rejected: bool = false,
    thinking_rejected: bool = false,
    unexplained_refusal: bool = false,
    replayed: ReplayedReasoning = .none,
    held: Detail = .{},
    held_attempts: u32 = 0,
    held_summary: ?last_error.Snapshot = null,

    fn nowAwakeMs(self: *const Capture) u64 {
        return if (self.awake_clock_ms) |clock| clock() else @intCast(@max(util_time.awakeNowMs(), 0));
    }

    /// The Run's failure into `out`; `unknownFailure` when none was recorded.
    pub fn finish(self: *const Capture, out: *Detail) void {
        if (self.has_failure) out.* = self.failure else Detail.unknownFailure(out);
        out.attempts = @max(self.attempts, 1);
        if (self.request_started_awake_ms) |started| {
            const current = self.nowAwakeMs() -| started;
            if (current > out.elapsed_ms) out.elapsed_ms = current;
        }
    }

    fn fresh(self: *Capture) *Detail {
        self.has_failure = true;
        self.image_rejected = false;
        self.thinking_rejected = false;
        self.unexplained_refusal = false;
        self.failure = .{};
        if (self.request_started_awake_ms) |started| {
            self.failure.elapsed_ms = self.nowAwakeMs() -| started;
        }
        return &self.failure;
    }

    /// A failure answered after the response head: it belongs to that response.
    fn withHead(self: *Capture, detail: *Detail) void {
        detail.http_status = self.head.status_code;
        detail.request_id = self.head.request_id;
    }
};

threadlocal var active: ?*Capture = null;

/// Publishes a Capture for this thread until `exit`, restoring what it shadowed.
pub const Scope = struct {
    previous: ?*Capture,

    pub fn enter(capture: *Capture) Scope {
        const previous = active;
        active = capture;
        return .{ .previous = previous };
    }

    pub fn exit(self: Scope) void {
        active = self.previous;
    }
};

/// One logical model request starts; its physical attempts count from here.
pub fn beginRequest() void {
    const capture = active orelse return;
    capture.attempts = 0;
    capture.request_started_awake_ms = capture.nowAwakeMs();
}

/// One physical attempt of the current request starts.
pub fn noteAttempt() void {
    const capture = active orelse return;
    if (capture.request_started_awake_ms == null) {
        capture.request_started_awake_ms = capture.nowAwakeMs();
    }
    capture.attempts +|= 1;
}

/// The provider answered a response head. Remembered for whatever fails next
/// on this response; the status is not yet a failure. `credential` is the
/// secret the request carried.
pub fn noteResponseHead(status: u16, request_id: ?[]const u8, retry_after_ms: ?u64, credential: []const u8) void {
    const capture = active orelse return;
    capture.head = .{ .status_code = status, .retry_after_ms = retry_after_ms };
    capture.credential = SecretPrint.of(credential);
    if (request_id) |id| capture.head.request_id.set(id, capture.credential);
    if (capture.sends.unanswered()) |send| {
        send.http_status = status;
        if (request_id) |id| send.request_id.set(id, capture.credential);
    }
}

/// The provider accepted the request: earlier attempts' failures are over.
pub fn clearFailure() void {
    const capture = active orelse return;
    capture.has_failure = false;
}

pub fn beginSends() void {
    const capture = active orelse return;
    capture.sends = .{};
    capture.replayed = .none;
}

pub fn noteReplayed(kind: ReplayedReasoning) void {
    const capture = active orelse return;
    capture.replayed = kind;
}

pub fn suspectedReplay() ReplayedReasoning {
    const capture = active orelse return .none;
    return if (capture.has_failure and capture.unexplained_refusal) capture.replayed else .none;
}

pub fn holdFailure() void {
    const capture = active orelse return;
    capture.held = capture.failure;
    capture.held_attempts = capture.attempts;
    capture.held_summary = last_error.snapshot();
}

pub fn restoreHeldFailure() void {
    const capture = active orelse return;
    capture.fresh().* = capture.held;
    capture.attempts = capture.held_attempts;
    last_error.restore(capture.held_summary);
}

const OTHER_REFUSALS = [_][]const u8{
    "unsupported_endpoint", "model_not_found",       "model not found",      "unknown model", "no such model", "invalid model",
    "max_tokens",           "max_completion_tokens", "max_output_tokens",    "rate limit",    "rate_limit",    "quota",
    "billing",              "credit balance",        "insufficient_balance", "api key",       "api_key",       "invalid_token",
    "token_expired",        "cache_control",
};

fn namesAnotherRefusal(body: []const u8) bool {
    if (error_class.isContextWindowExceeded(body) or error_class.isImageRejected(body)) return true;
    for (OTHER_REFUSALS) |phrase| if (std.ascii.indexOfIgnoreCase(body, phrase) != null) return true;
    return false;
}

fn isUnexplainedRefusal(status: ?u16, parsed: Parsed, body: []const u8) bool {
    if (status != 400) return false;
    if (parsed.upstream_status) |upstream| if (upstream != 400) return false;
    for ([_]?[]const u8{ parsed.type_name, parsed.code, parsed.status }) |name| {
        if (technicalCategory(name)) |category| if (category != .invalid_request) return false;
    }
    return !error_class.isThinkingRejected(body) and !namesAnotherRefusal(body);
}

fn streamRefusalStatus(parsed: Parsed) ?u16 {
    if (parsed.upstream_status) |status| return status;
    if (parsed.code) |code| if (std.fmt.parseInt(u16, code, 10)) |status| return status else |_| {};
    const category = technicalCategory(parsed.type_name) orelse technicalCategory(parsed.code) orelse technicalCategory(parsed.status);
    return if (category == .invalid_request) 400 else null;
}

pub fn nextSendIs(kind: SendKind) void {
    const capture = active orelse return;
    capture.sends.next_kind = kind;
}

pub fn noteSend(body: []const u8) void {
    const capture = active orelse return;
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(body, &digest, .{});
    const kind = capture.sends.next_kind orelse .first;
    capture.sends.next_kind = null;
    capture.sends.append(.{
        .kind = kind,
        .body_bytes = body.len,
        .body_sha256 = digest,
        .sent_at_unix_ns = @intCast(std.math.clamp(util_time.nowWallNs(), 0, std.math.maxInt(u64))),
    });
}

pub fn sends() ?Sends {
    const capture = active orelse return null;
    return .{ .items = capture.sends.buf[0..capture.sends.len], .total = capture.sends.total };
}

/// A non-2xx answer whose head `noteResponseHead` has seen.
pub fn noteHttpFailure(status: u16, body: []const u8) void {
    const capture = active orelse return;
    const secret = capture.credential;
    var scratch: [PARSE_SCRATCH_BYTES]u8 = undefined;
    const parsed = parseErrorPayload(&scratch, body);
    capture.sends.noteCode(parsed, secret);
    const detail = capture.fresh();
    capture.image_rejected = error_class.isImageRejection(status, body);
    capture.thinking_rejected = status == 400 and error_class.isThinkingRejected(body);
    capture.unexplained_refusal = isUnexplainedRefusal(status, parsed, body);
    capture.withHead(detail);
    detail.http_status = status;
    detail.retry_after_ms = capture.head.retry_after_ms;
    fillUpstream(detail, parsed, secret);
    if (detail.request_id.len == 0) if (parsed.request_id) |id| detail.request_id.set(id, secret);
    const window = error_class.isContextWindowExceeded(body);
    detail.category = if (window) .context_window else categoryForStatus(status);
    detail.retry = if (window) .not_retryable else retryForStatus(status, detail.retry_after_ms != null, parsed);
    if (detail.message.len == 0) {
        var buf: [96]u8 = undefined;
        const trimmed = std.mem.trim(u8, body, " \t\r\n");
        // A bare-text body is often the only explanation. Markup is a proxy's
        // error page, and JSON without a message is noise to a person.
        if (trimmed.len > 0 and parsed.payload == .none and trimmed[0] != '<' and trimmed[0] != '{' and trimmed[0] != '[') {
            detail.message.set(trimmed, secret);
            if (detail.message.len > 0) detail.synthetic_message = false;
        } else {
            detail.message.set(std.fmt.bufPrint(&buf, "HTTP {d} response without a readable message.", .{status}) catch "HTTP failure.", null);
        }
    }
}

pub fn failureRejectsImage() bool {
    const capture = active orelse return false;
    if (!capture.has_failure or capture.failure.http_status != 400) return false;
    return error_class.isImageRejected(capture.failure.message.slice());
}

pub fn failureCode() ?[]const u8 {
    const capture = active orelse return null;
    if (!capture.has_failure) return null;
    return capture.failure.code.optional();
}

pub fn rejectedImageMessage() ?[]const u8 {
    const capture = active orelse return null;
    if (!capture.has_failure or !capture.image_rejected) return null;
    return capture.failure.message.slice();
}

pub fn failureRejectsThinking() bool {
    const capture = active orelse return false;
    return capture.has_failure and capture.thinking_rejected;
}

pub fn restateFailureMessage(message: []const u8) void {
    const capture = active orelse return;
    if (!capture.has_failure) return;
    capture.failure.message.set(message, capture.credential);
    capture.failure.synthetic_message = true;
}

/// The failure just recorded said in its body, not in `Retry-After`, how long
/// until the same request can succeed: a plan's usage window that opens again
/// at a stated time. The same fact as the header, so the same field, unless
/// the head already named one.
pub fn noteRetryAfterInBody(ms: u64) void {
    const capture = active orelse return;
    if (!capture.has_failure) return;
    if (capture.failure.retry_after_ms == null) capture.failure.retry_after_ms = ms;
}

/// A 3xx to a request that carries a key is an answer, not a hop. The fix is to
/// use that URL as the endpoint, so the message says where it points.
pub fn noteRedirect(status: u16, location: []const u8) void {
    const capture = active orelse return;
    const detail = capture.fresh();
    capture.withHead(detail);
    detail.http_status = status;
    detail.category = .invalid_request;
    detail.retry = .not_retryable;
    detail.code.set("endpoint_redirect", null);
    var buf: [512]u8 = undefined;
    const message = if (locationMayBeCut(location))
        std.fmt.bufPrint(&buf, "The endpoint redirected (HTTP {d}) to a URL too long to report; requests that carry a key do not follow redirects, so use that URL as the endpoint.", .{status})
    else
        std.fmt.bufPrint(&buf, "The endpoint redirected (HTTP {d}) to {s}; requests that carry a key do not follow redirects, so use that URL as the endpoint.", .{ status, location });
    detail.message.set(message catch "The endpoint redirected; use the target URL as the endpoint.", capture.credential);
}

pub fn noteUnexpectedHtml(status: u16) void {
    const capture = active orelse return;
    const detail = capture.fresh();
    capture.withHead(detail);
    detail.http_status = status;
    detail.category = .unexpected_html;
    detail.retry = .not_retryable;
    detail.code.set("html_response", null);
    detail.message.set("Received an HTML web page instead of a model response. Check whether Wi-Fi sign-in is required or a proxy intercepted the connection.", null);
}

/// A Location at the clients' bound may have been cut, and a credential cut in
/// two no longer matches its print. Naming no URL is the safe answer.
fn locationMayBeCut(location: []const u8) bool {
    return location.len >= http_status.REDIRECT_LOCATION_BYTES;
}

/// Room for any Location the clients keep, masked. The densest input is `key=a&`
/// repeated, where 6 bytes become 15.
pub const MaskedLocation = Text(http_status.REDIRECT_LOCATION_BYTES * 3);

/// A Location for the text outside this module (the log, the TUI's summary):
/// control bytes flattened, the credential and secret shapes masked, borrowing
/// `out`. Null when it may have been cut, so that it cannot be quoted safely.
pub fn maskLocation(out: *MaskedLocation, location: []const u8, credential: []const u8) ?[]const u8 {
    if (locationMayBeCut(location)) return null;
    out.set(location, SecretPrint.of(credential));
    return out.slice();
}

/// A server's failure text for the sinks outside this module (the log, the
/// TUI's summary). What does not fit is dropped after masking, so nothing is cut
/// in two here.
pub const MaskedFailure = Text(8 * 1024);

/// `raw` with control bytes flattened, the credential and secret shapes masked,
/// borrowing `out`. A request outside any Run has no Capture, so the caller
/// brings the print of what its request carried.
pub fn maskFailure(out: *MaskedFailure, raw: []const u8, credential: ?SecretPrint) []const u8 {
    out.set(raw, credential);
    return out.slice();
}

pub const Redacted = struct {
    text: []u8,
    hit_lines: []u32,

    pub fn deinit(self: *Redacted, gpa: std.mem.Allocator) void {
        gpa.free(self.text);
        gpa.free(self.hit_lines);
        self.* = undefined;
    }
};

pub fn redactAlloc(gpa: std.mem.Allocator, src: []const u8) error{OutOfMemory}!Redacted {
    var text: std.ArrayList(u8) = try .initCapacity(gpa, src.len);
    errdefer text.deinit(gpa);
    var hit_lines: std.ArrayList(u32) = .empty;
    errdefer hit_lines.deinit(gpa);
    var lines = std.mem.splitScalar(u8, src, '\n');
    var number: u32 = 0;
    while (lines.next()) |line| {
        number += 1;
        if (number > 1) try text.append(gpa, '\n');
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        const redacted = try redactLine(arena_state.allocator(), line);
        try text.appendSlice(gpa, redacted orelse line);
        if (redacted != null) try hit_lines.append(gpa, number);
    }
    return .{ .text = try text.toOwnedSlice(gpa), .hit_lines = try hit_lines.toOwnedSlice(gpa) };
}

const JsonRedaction = union(enum) { not_json, clean, redacted: []const u8 };

fn redactLine(arena: std.mem.Allocator, line: []const u8) error{OutOfMemory}!?[]const u8 {
    return switch (try redactJson(arena, line)) {
        .not_json => redactText(arena, line),
        .clean => null,
        .redacted => |json| json,
    };
}

fn redactJson(arena: std.mem.Allocator, text: []const u8) error{OutOfMemory}!JsonRedaction {
    const trimmed = std.mem.trim(u8, text, " \t\r");
    if (trimmed.len == 0 or (trimmed[0] != '{' and trimmed[0] != '[')) return .not_json;
    var value = json_depth.parseFromSliceLeaky(std.json.Value, arena, trimmed, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .not_json,
    };
    if (!try redactValue(arena, &value)) return .clean;
    return .{ .redacted = json_depth.writeAlloc(arena, value, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.JsonNestingTooDeep => return .not_json,
    } };
}

fn redactValue(arena: std.mem.Allocator, value: *std.json.Value) error{OutOfMemory}!bool {
    switch (value.*) {
        .string => |string| {
            const redacted = switch (try redactJson(arena, string)) {
                .not_json => try redactText(arena, string),
                .clean => null,
                .redacted => |json| json,
            } orelse return false;
            value.* = .{ .string = redacted };
            return true;
        },
        .array => |*array| {
            var hit = false;
            for (array.items) |*item| hit = (try redactValue(arena, item)) or hit;
            return hit;
        },
        .object => |*object| {
            var hit = false;
            var it = object.iterator();
            while (it.next()) |entry| {
                if (isFileSecretKey(entry.key_ptr.*) and isScalarSecret(entry.value_ptr.*)) {
                    entry.value_ptr.* = .{ .string = REDACTED };
                    hit = true;
                } else {
                    hit = (try redactValue(arena, entry.value_ptr)) or hit;
                }
            }
            return hit;
        },
        else => return false,
    }
}

fn isFileSecretKey(name: []const u8) bool {
    for (FILE_SECRET_KEYS) |key| if (std.ascii.eqlIgnoreCase(name, key)) return true;
    return false;
}

fn isScalarSecret(value: std.json.Value) bool {
    return switch (value) {
        .string => |text| text.len > 0 and !std.mem.eql(u8, text, REDACTED),
        .integer, .float, .number_string => true,
        else => false,
    };
}

fn redactText(arena: std.mem.Allocator, line: []const u8) error{OutOfMemory}!?[]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var hit = false;
    var i: usize = 0;
    while (i < line.len) {
        const piece = nextPiece(line, i, null, &FILE_SECRET_KEYS);
        i += piece.consumed;
        try out.appendSlice(arena, piece.keep);
        try out.appendSlice(arena, piece.mask);
        hit = hit or piece.mask.len > 0;
    }
    return if (hit) out.items else null;
}

/// Text cut at a bound can end in part of the credential, which no longer
/// matches its print. Such a part is shorter than the credential, so dropping
/// that many bytes from the end removes it, whatever the text was.
pub fn withoutCutCredential(text: []const u8, credential: ?SecretPrint) []const u8 {
    const print = credential orelse return text;
    return text[0..text.len -| (print.len - 1)];
}

/// A failure declared inside an accepted stream: an Anthropic error frame, a
/// top-level OpenAI/Gemini `error` object, or a Responses `response.failed`.
pub fn noteStreamError(payload: []const u8) void {
    const capture = active orelse return;
    var scratch: [PARSE_SCRATCH_BYTES]u8 = undefined;
    const parsed = parseErrorPayload(&scratch, payload);
    capture.sends.noteCode(parsed, capture.credential);
    const detail = capture.fresh();
    capture.thinking_rejected = error_class.isThinkingRejected(payload);
    capture.unexplained_refusal = isUnexplainedRefusal(streamRefusalStatus(parsed), parsed, payload);
    capture.withHead(detail);
    fillUpstream(detail, parsed, capture.credential);
    if (detail.request_id.len == 0) if (parsed.request_id) |id| detail.request_id.set(id, capture.credential);
    if (error_class.isContextWindowExceeded(payload)) {
        detail.category = .context_window;
        detail.retry = .not_retryable;
    } else {
        const known = upstreamStatusCategory(parsed) orelse technicalCategory(parsed.type_name) orelse technicalCategory(parsed.code);
        detail.category = if (known) |value| value else .unknown;
        detail.retry = if (known != null and upstreamIsTechnical(parsed)) retryForCategory(detail.category) else .unknown;
    }
    if (detail.message.len == 0) detail.message.set("The provider reported an error inside the response stream.", null);
}

pub fn isOverloaded(payload: []const u8) bool {
    var scratch: [PARSE_SCRATCH_BYTES]u8 = undefined;
    const parsed = parseErrorPayload(&scratch, payload);
    if (upstreamStatusCategory(parsed) == .overloaded) return true;
    for ([_]?[]const u8{ parsed.type_name, parsed.code, parsed.status }) |name| {
        if (technicalCategory(name) == .overloaded) return true;
    }
    const code = parsed.code orelse return false;
    const status = std.fmt.parseInt(u16, code, 10) catch return false;
    return categoryForStatus(status) == .overloaded;
}

pub fn responseRetryAfterMs() ?u64 {
    const capture = active orelse return null;
    return capture.head.retry_after_ms;
}

/// A failure before any response head: connecting, sending or waiting for one.
pub fn noteTransportFailure(category: Category, retry: Retry, message: []const u8) void {
    noteTransportFailureWithCode(category, retry, null, message);
}

pub fn noteTransportFailureWithCode(category: Category, retry: Retry, code: ?[]const u8, message: []const u8) void {
    const capture = active orelse return;
    const detail = capture.fresh();
    detail.category = category;
    detail.retry = retry;
    if (code) |c| detail.code.set(c, null);
    detail.message.set(message, capture.credential);
}

/// A failure after the response head that is not the server's own statement:
/// a stalled, dead or incomplete stream.
pub fn noteStreamFailure(category: Category, retry: Retry, message: []const u8) void {
    noteStreamFailureWithCode(category, retry, null, message);
}

pub fn noteStreamFailureWithCode(category: Category, retry: Retry, code: ?[]const u8, message: []const u8) void {
    const capture = active orelse return;
    const detail = capture.fresh();
    capture.withHead(detail);
    detail.category = category;
    detail.retry = retry;
    if (code) |c| detail.code.set(c, null);
    detail.message.set(message, capture.credential);
}

/// An accepted HTTP 200 stream that ended on a non-completion protocol stop
/// reason (refusal, safety/content filter, paused server turn, context-window
/// limit, malformed tool call, or cancelled response). Records the upstream
/// stop identifier verbatim in `code` under the accepted response's head.
pub fn noteAbnormalStop(category: Category, code: []const u8, message: []const u8) void {
    const capture = active orelse return;
    const detail = capture.fresh();
    capture.withHead(detail);
    detail.category = category;
    detail.retry = .not_retryable;
    if (code.len > 0) detail.code.set(code, capture.credential);
    if (message.len > 0) {
        detail.message.set(message, capture.credential);
    } else {
        var buf: [160]u8 = undefined;
        detail.message.set(
            std.fmt.bufPrint(
                &buf,
                "The model stopped before completing an answer ({s}).",
                .{if (code.len > 0) code else "abnormal_stop"},
            ) catch "The model stopped before completing an answer.",
            capture.credential,
        );
    }
}

/// Fallback net for abnormal protocol stops when a test fake or wrapper did
/// not already populate `Capture` via `noteAbnormalStop`.
pub fn ensureAbnormalStop(category: Category, code: []const u8, message: []const u8) void {
    const capture = active orelse return;
    if (capture.has_failure) return;
    noteAbnormalStop(category, code, message);
}

pub fn isAbnormalStopCode(expected: []const u8) bool {
    const capture = active orelse return false;
    if (!capture.has_failure) return false;
    const code = capture.failure.view().code orelse return false;
    return std.mem.eql(u8, code, expected);
}

/// The Run stops on a context-window rejection that automatic compaction could
/// not recover from. The provider's own rejection stays the reported failure
/// when it is still the latest one; when a later recovery request replaced or
/// cleared it (a summary request that succeeded, or failed for another
/// reason), the failure the Run stops on is recorded as what it is.
pub fn noteContextWindowUnrecovered(message: []const u8) void {
    const capture = active orelse return;
    if (capture.has_failure and capture.failure.category == .context_window) return;
    const detail = capture.fresh();
    detail.category = .context_window;
    detail.retry = .not_retryable;
    detail.message.set(message, capture.credential);
}

pub fn explainContextWindow(message: []const u8) void {
    const capture = active orelse return;
    const answered = capture.has_failure and capture.failure.category == .context_window and capture.failure.http_status != null;
    if (!answered) {
        const detail = capture.fresh();
        detail.category = .context_window;
        detail.retry = .not_retryable;
        detail.message.set(message, capture.credential);
        return;
    }
    var buf: [2 * MESSAGE_CAP]u8 = undefined;
    const joined = std.fmt.bufPrint(&buf, "{s} The provider said: {s}", .{ message, capture.failure.message.slice() }) catch message;
    capture.failure.message.set(joined, capture.credential);
}

const RequestErrorDesc = struct {
    category: Category,
    retry: Retry,
    code: ?[]const u8 = null,
    message: ?[]const u8 = null,
};

fn describeRequestError(err: anyerror) ?RequestErrorDesc {
    return switch (err) {
        error.UnknownHostName,
        error.NoAddressReturned,
        error.NameServerFailure,
        error.TemporaryNameServerFailure,
        error.ResolvConfParseFailed,
        error.InvalidDnsARecord,
        error.InvalidDnsAAAARecord,
        error.InvalidDnsCnameRecord,
        error.DetectingNetworkConfigurationFailed,
        => .{
            .category = .connection,
            .retry = .retryable,
            .code = "dns_lookup_failed",
            .message = "Could not resolve the model endpoint domain name (DNS lookup failed); check your network connection, DNS settings, or endpoint URL.",
        },
        error.ConnectionRefused => .{
            .category = .connection,
            .retry = .retryable,
            .code = "connection_refused",
            .message = "Could not connect to the model endpoint because the target address or port refused the connection; check that the service is running and the endpoint address and port are valid.",
        },
        error.AccessDenied,
        error.PermissionDenied,
        => .{
            .category = .connection,
            .retry = .not_retryable,
            .code = "connection_blocked",
            .message = "Outbound connection to the model endpoint was blocked by OS permissions, a local firewall, or sandbox rules; check your firewall or network permission settings.",
        },
        error.SystemResources,
        error.ProcessFdQuotaExceeded,
        error.SystemFdQuotaExceeded,
        => .{
            .category = .connection,
            .retry = .not_retryable,
            .code = "network_resources_exhausted",
            .message = "Could not open a network connection because local file descriptors or socket resources are exhausted; close unused connections or raise the open-file limit and try again.",
        },
        error.EndOfStream,
        error.UnexpectedReadFailure,
        error.UnexpectedWriteFailure,
        error.WriteFailed,
        error.ReadFailed,
        error.BrokenPipe,
        error.HttpConnectionClosing,
        => .{
            .category = .connection,
            .retry = .retryable,
            .code = "connection_interrupted",
            .message = "The connection to the model endpoint was interrupted after connecting; check your network or proxy stability and try again.",
        },
        error.TransientNetwork,
        error.ConnectionPending,
        error.ConnectionResetByPeer,
        error.ConnectionTimedOut,
        error.Timeout,
        error.ConnectFailed,
        error.NetworkUnreachable,
        error.NetworkDown,
        error.HostUnreachable,
        error.AddressNotAvailable,
        error.AddressUnavailable,
        error.AddressInUse,
        error.WouldBlock,
        => .{
            .category = .connection,
            .retry = .retryable,
            .code = "endpoint_unreachable",
            .message = "Could not reach the model endpoint; check your network connection, then verify the endpoint address and port.",
        },
        error.AddressFamilyUnsupported,
        error.AddressFamilyNotSupported,
        error.ProtocolUnsupportedBySystem,
        error.ProtocolUnsupportedByAddressFamily,
        error.ProtocolFamilyNotAvailable,
        error.SocketModeUnsupported,
        error.OptionUnsupported,
        => .{
            .category = .connection,
            .retry = .not_retryable,
            .code = "endpoint_unreachable",
            .message = "Could not reach the model endpoint; check your network connection, then verify the endpoint address and port.",
        },
        error.InvalidUrl,
        error.UnsupportedUriScheme,
        error.UriMissingHost,
        => .{
            .category = .invalid_request,
            .retry = .not_retryable,
            .code = "invalid_endpoint_url",
            .message = "The model endpoint URL format is invalid; check --base-url or your endpoint configuration and use a complete HTTP or HTTPS address.",
        },
        error.TlsInitializationFailed => .{
            .category = .connection,
            .retry = .unknown,
            .code = "tls_handshake_failed",
            .message = "Could not establish a TLS connection with the model endpoint: a network or proxy issue may have interrupted the handshake, or the server's TLS certificate failed verification (expired, untrusted, or for a different host); check your network or proxy settings first, then verify the endpoint URL, certificate, and system clock.",
        },
        error.CertificateBundleLoadFailure => .{
            .category = .connection,
            .retry = .unknown,
            .code = "tls_certificate_failed",
            .message = "TLS certificate verification failed while loading or checking trusted certificates; check your system CA bundle, SSL_CERT_FILE setting, or system clock.",
        },
        else => null,
    };
}

/// `agent_loop`'s net under the clients: a failed send nobody described.
pub fn noteRequestError(err: anyerror) void {
    const capture = active orelse return;
    if (capture.has_failure) return;
    const detail = capture.fresh();
    if (describeRequestError(err)) |desc| {
        detail.category = desc.category;
        detail.retry = desc.retry;
        if (desc.code) |code| detail.code.set(code, null);
        if (desc.message) |msg| {
            detail.message.set(msg, capture.credential);
            return;
        }
    }
    const classified = classifyError(err);
    detail.category = classified.category;
    detail.retry = classified.retry;
    var buf: [128]u8 = undefined;
    detail.message.set(std.fmt.bufPrint(&buf, "The model request failed: {s}.", .{@errorName(err)}) catch "The model request failed.", null);
}

/// `agent_loop`'s net under the stream readers: a failed read nobody described.
/// The clients describe a stall and a stream that ended before its stop report
/// themselves (`client.reportBodyStall`, `client.reportStreamIncomplete`), so
/// those never reach this undescribed. `RequestFailed` is the name the clients
/// reserve for a mid-stream disconnect; any other name is a local decode
/// failure that a resend repeats.
pub fn noteStreamReadError(err: anyerror) void {
    const capture = active orelse return;
    if (capture.has_failure) return;
    var buf: [128]u8 = undefined;
    if (err == error.RequestFailed) {
        noteStreamFailure(.stream_interrupted, .retryable, "The connection dropped while the response was streaming.");
    } else {
        noteStreamFailure(.unknown, .unknown, std.fmt.bufPrint(&buf, "The response stream could not be read: {s}.", .{@errorName(err)}) catch "The response stream could not be read.");
    }
}

const ErrorClass = struct { category: Category, retry: Retry };

fn classifyError(err: anyerror) ErrorClass {
    if (describeRequestError(err)) |desc| return .{ .category = desc.category, .retry = desc.retry };
    return switch (err) {
        error.Unauthorized, error.TokenExpired, error.CredentialRejected, error.InvalidCredential => .{ .category = .authentication, .retry = .not_retryable },
        error.RateLimited => .{ .category = .rate_limited, .retry = .retryable },
        error.ServiceUnavailable => .{ .category = .overloaded, .retry = .retryable },
        error.ServerError, error.BadGateway => .{ .category = .server_error, .retry = .retryable },
        error.ContextWindowExceeded => .{ .category = .context_window, .retry = .not_retryable },
        error.ImageInputUnsupported => .{ .category = .invalid_request, .retry = .not_retryable },
        error.UnexpectedHtmlResponse => .{ .category = .unexpected_html, .retry = .not_retryable },
        error.HeadTimeout => .{ .category = .timeout, .retry = .retryable },
        else => .{ .category = .unknown, .retry = .unknown },
    };
}

fn upstreamStatusCategory(parsed: Parsed) ?Category {
    const status = parsed.upstream_status orelse return null;
    return switch (categoryForStatus(status)) {
        .unknown => null,
        else => |category| category,
    };
}

fn categoryForStatus(status: u16) Category {
    return switch (status) {
        401 => .authentication,
        402 => .payment_required,
        403 => .permission,
        404 => .not_found,
        408, 504, 524 => .timeout,
        429 => .rate_limited,
        503, 529 => .overloaded,
        300...399 => .invalid_request,
        400, 405...407, 409...428, 430...499 => .invalid_request,
        500...502, 505...523, 525...528, 530...599 => .server_error,
        else => .unknown,
    };
}

fn retryForStatus(status: u16, has_retry_after: bool, parsed: Parsed) Retry {
    // A server that names a time to come back has answered the question.
    if (has_retry_after and status >= 400) return .retryable;
    return switch (status) {
        408, 429, 500, 502...599 => if (upstreamIsTechnical(parsed)) .retryable else .unknown,
        409, 425 => .unknown,
        300...399, 400...407, 410...424, 426...428, 430...499, 501 => .not_retryable,
        else => .unknown,
    };
}

fn retryForCategory(category: Category) Retry {
    return switch (category) {
        .rate_limited, .overloaded, .server_error, .timeout, .connection, .stream_interrupted => .retryable,
        .authentication, .permission, .payment_required, .not_found, .invalid_request, .context_window, .output_limit, .unexpected_html => .not_retryable,
        .unknown => .unknown,
    };
}

/// Absent, or an error type that names a technical condition rather than a
/// provider's account state. Everything else stays opaque, and opaque makes
/// retry guidance `unknown`: this list is the whole of what is recognized.
fn upstreamIsTechnical(parsed: Parsed) bool {
    return (parsed.code == null or technicalCategory(parsed.code) != null) and
        (parsed.type_name == null or technicalCategory(parsed.type_name) != null);
}

fn technicalCategory(name: ?[]const u8) ?Category {
    const value = name orelse return null;
    const table = [_]struct { []const u8, Category }{
        .{ "overloaded_error", .overloaded },
        .{ "overloaded", .overloaded },
        .{ "service_unavailable", .overloaded },
        .{ "UNAVAILABLE", .overloaded },
        .{ "server_is_overloaded", .overloaded },
        .{ "insufficient_system_resource", .overloaded },
        .{ "rate_limit_error", .rate_limited },
        .{ "rate_limit_exceeded", .rate_limited },
        .{ "authentication_error", .authentication },
        .{ "UNAUTHENTICATED", .authentication },
        .{ "permission_error", .permission },
        .{ "PERMISSION_DENIED", .permission },
        .{ "invalid_request_error", .invalid_request },
        .{ "INVALID_ARGUMENT", .invalid_request },
        .{ "not_found_error", .not_found },
        .{ "NOT_FOUND", .not_found },
        .{ "api_error", .server_error },
        .{ "server_error", .server_error },
        .{ "internal_error", .server_error },
        .{ "internal_server_error", .server_error },
        .{ "aborted", .server_error },
        .{ "network_error", .server_error },
        .{ "INTERNAL", .server_error },
        .{ "timeout_error", .timeout },
        .{ "request_timeout", .timeout },
        .{ "DEADLINE_EXCEEDED", .timeout },
        // Amazon Bedrock: the event stream's `:exception-type` (lowerCamel,
        // ConverseStreamOutput) and the HTTP error names (PascalCase).
        .{ "throttlingException", .rate_limited },
        .{ "ThrottlingException", .rate_limited },
        .{ "serviceUnavailableException", .overloaded },
        .{ "ServiceUnavailableException", .overloaded },
        .{ "ModelNotReadyException", .overloaded },
        .{ "internalServerException", .server_error },
        .{ "InternalServerException", .server_error },
        .{ "modelStreamErrorException", .server_error },
        .{ "ModelStreamErrorException", .server_error },
        .{ "ModelErrorException", .server_error },
        .{ "validationException", .invalid_request },
        .{ "ValidationException", .invalid_request },
        .{ "AccessDeniedException", .permission },
        .{ "ResourceNotFoundException", .not_found },
        .{ "ModelTimeoutException", .timeout },
    };
    for (table) |entry| if (std.mem.eql(u8, entry[0], value)) return entry[1];
    return null;
}

fn fillUpstream(detail: *Detail, parsed: Parsed, secret: ?SecretPrint) void {
    if (parsed.code orelse parsed.type_name) |value| detail.code.set(value, secret);
    if (parsed.type_name) |value| detail.type.set(value, secret);
    if (parsed.message) |value| {
        detail.message.set(value, secret);
        if (detail.message.len > 0) detail.synthetic_message = false;
    }
}

// --- error payload parsing ---------------------------------------------------

/// Parsing runs on the failure path of a thread that may be short of heap, so
/// it uses a stack arena. A body larger than this falls back to field scanning.
const PARSE_SCRATCH_BYTES = 32 * 1024;

const Parsed = struct {
    code: ?[]const u8 = null,
    type_name: ?[]const u8 = null,
    message: ?[]const u8 = null,
    request_id: ?[]const u8 = null,
    status: ?[]const u8 = null,
    upstream_status: ?u16 = null,
    payload: enum { none, json, partial_json } = .none,
};

/// The error object out of every dialect seen in practice:
/// `{"error":{"type","code","message"}}` (Anthropic, OpenAI, compatibles),
/// `[{"error":{"code":429,"status":"RESOURCE_EXHAUSTED","message"}}]` (Gemini),
/// `{"response":{"error":{...}}}` (Responses `response.failed`),
/// `{"type":"error","code","message"}` (Responses `error`),
/// `{"code":1113,"msg":"..."}` and `{"error":"...","message":"..."}` (gateways).
/// The slices borrow `scratch` or `body`.
fn parseErrorPayload(scratch: []u8, body: []const u8) Parsed {
    var fba = std.heap.FixedBufferAllocator.init(scratch);
    const a = fba.allocator();
    const root = std.json.parseFromSliceLeaky(std.json.Value, a, body, .{}) catch return scanPartialJson(body);
    var object = objectOf(root) orelse return .{};
    var out: Parsed = .{ .payload = .json };
    if (object.get("response")) |response| if (objectOf(response)) |inner| {
        if (inner.get("error") != null) object = inner;
    };
    out.request_id = stringField(object, "request_id") orelse stringField(object, "requestId");

    var fields = object;
    var nested = false;
    if (object.get("error")) |value| switch (value) {
        .object => |inner| {
            fields = inner;
            nested = true;
        },
        .string => |text| {
            // `{"error":"insufficient_balance"}` is a code; `{"error":"Key is
            // not valid"}` is a sentence. An identifier has no spaces.
            if (std.mem.indexOfScalar(u8, text, ' ') == null) out.code = text else out.message = text;
        },
        else => {},
    };
    if (out.request_id == null) out.request_id = stringField(fields, "request_id") orelse stringField(fields, "requestId");

    out.type_name = stringField(fields, "type");
    out.status = stringField(fields, "status");
    out.upstream_status = statusField(fields, "upstream_status");
    // The event discriminator of a flat frame, not an error type.
    if (out.type_name) |name| if (std.mem.eql(u8, name, "error")) {
        out.type_name = null;
    };
    // A flat envelope's `status` is usually "error" or "fail"; inside an error
    // object it is Gemini's canonical code.
    if (out.code == null) out.code = stringField(fields, "code") orelse
        (if (nested) stringField(fields, "status") else null) orelse
        stringField(fields, "error_code") orelse
        stringField(fields, "errorCode") orelse
        numberField(a, fields, "code") orelse
        numberField(a, fields, "error_code");
    if (out.message == null) out.message = stringField(fields, "message") orelse
        stringField(fields, "msg") orelse
        stringField(fields, "error_description") orelse
        stringField(fields, "detail");
    return out;
}

/// Client error bodies are read with a bound, so a long JSON body arrives cut
/// and does not parse; its leading fields are still the useful ones.
fn scanPartialJson(body: []const u8) Parsed {
    const trimmed = std.mem.trimStart(u8, body, " \t\r\n");
    if (trimmed.len == 0 or (trimmed[0] != '{' and trimmed[0] != '[')) return .{};
    var out: Parsed = .{
        .code = util_json.extractStringField(trimmed, "code"),
        .type_name = util_json.extractStringField(trimmed, "type"),
        .message = util_json.extractStringField(trimmed, "message"),
        .request_id = util_json.extractStringField(trimmed, "request_id"),
        .payload = .partial_json,
    };
    if (out.type_name) |name| if (name.len == 0 or std.mem.eql(u8, name, "error")) {
        out.type_name = null;
    };
    if (out.code) |c| if (c.len == 0) {
        out.code = null;
    };
    if (out.message) |m| if (m.len == 0) {
        out.message = null;
    };
    return out;
}

fn objectOf(value: std.json.Value) ?std.json.ObjectMap {
    return switch (value) {
        .object => |object| object,
        .array => |array| if (array.items.len > 0) objectOf(array.items[0]) else null,
        else => null,
    };
}

fn stringField(object: std.json.ObjectMap, name: []const u8) ?[]const u8 {
    const value = object.get(name) orelse return null;
    return switch (value) {
        .string => |text| if (text.len == 0) null else text,
        else => null,
    };
}

fn statusField(object: std.json.ObjectMap, name: []const u8) ?u16 {
    const value = object.get(name) orelse return null;
    return switch (value) {
        .integer => |number| std.math.cast(u16, number),
        else => null,
    };
}

fn numberField(a: std.mem.Allocator, object: std.json.ObjectMap, name: []const u8) ?[]const u8 {
    const value = object.get(name) orelse return null;
    return switch (value) {
        .integer => |number| std.fmt.allocPrint(a, "{d}", .{number}) catch null,
        else => null,
    };
}

// --- redaction ---------------------------------------------------------------

const Written = struct { len: usize, truncated: bool };

/// A credential's length and hash: enough to recognize it, not to recover it.
pub const SecretPrint = struct {
    len: usize,
    hash: u64,

    /// Null below the length where a match could be an ordinary word.
    pub fn of(secret: []const u8) ?SecretPrint {
        if (secret.len < SECRET_MIN_BYTES) return null;
        return .{ .len = secret.len, .hash = std.hash.Wyhash.hash(0, secret) };
    }

    fn matches(self: SecretPrint, candidate: []const u8) bool {
        return candidate.len >= self.len and std.hash.Wyhash.hash(0, candidate[0..self.len]) == self.hash;
    }
};

fn isTokenByte(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '-' or byte == '_' or byte == '.' or byte == '*' or byte == '~' or byte == '+' or byte == '/' or byte == '=';
}

/// Keys and tokens carry recognizable prefixes; 8 bytes keeps an English word
/// that happens to start with one out of the match.
const SECRET_PREFIXES = [_][]const u8{ "sk-", "sk_", "rk-", "pk-", "ak-", "AIza", "ya29.", "eyJ", "ghp_", "gho_", "github_pat_", "xoxb-", "xoxp-", "AKIA", "ASIA" };
const SECRET_MIN_BYTES = 8;

/// A word followed by `:` or `=` whose value is a secret, whatever it looks like.
const SECRET_KEYS = FILE_SECRET_KEYS ++ [_][]const u8{"key"};

const FILE_SECRET_KEYS = [_][]const u8{ "x-api-key", "api_key", "api-key", "apikey", "access_token", "refresh_token", "auth_token", "id_token", "token", "secret", "client_secret", "password", "passwd", "authorization", "x-goog-api-key" };

/// Copies `src` to `out`, masking the credential and secret shapes, and stops
/// short of a split code point. Masking runs before the cap applies, so the cap
/// cannot cut a secret into something the patterns no longer see.
fn redactInto(out: []u8, src: []const u8, secret: ?SecretPrint) Written {
    var written: usize = 0;
    var i: usize = 0;
    while (i < src.len) {
        const piece = nextPiece(src, i, secret, &SECRET_KEYS);
        i += piece.consumed;
        for ([_][]const u8{ piece.keep, piece.mask }) |part| {
            if (part.len == 0) continue;
            if (written + part.len > out.len) {
                return .{ .len = utf8Prefix(out, written, part), .truncated = true };
            }
            @memcpy(out[written..][0..part.len], part);
            written += part.len;
        }
    }
    return .{ .len = written, .truncated = false };
}

const Piece = struct { keep: []const u8, mask: []const u8, consumed: usize };

fn nextPiece(src: []const u8, i: usize, secret: ?SecretPrint, keys: []const []const u8) Piece {
    if (secret) |print| if (print.matches(src[i..]))
        return .{ .keep = "", .mask = REDACTED, .consumed = print.len };

    const at_boundary = i == 0 or !isTokenByte(src[i - 1]);
    if (at_boundary) {
        for (SECRET_PREFIXES) |prefix| {
            if (!std.mem.startsWith(u8, src[i..], prefix)) continue;
            const token = tokenEnd(src, i) - i;
            if (token >= SECRET_MIN_BYTES) return .{ .keep = "", .mask = REDACTED, .consumed = token };
        }
        if (startsWithIgnoreCase(src[i..], "bearer ")) {
            const value_at = skipSpaces(src, i + "bearer ".len);
            const end = tokenEnd(src, value_at);
            if (end > value_at) return .{ .keep = src[i .. i + "bearer ".len], .mask = REDACTED, .consumed = end - i };
        }
        for (keys) |key| {
            if (!startsWithIgnoreCase(src[i..], key)) continue;
            const value_at = secretValueAt(src, i + key.len) orelse continue;
            const end = valueEnd(src, value_at);
            if (end == value_at) continue;
            // `authorization: Bearer x`: the scheme is not the secret; the
            // bearer rule above masks what follows when the scan reaches it.
            if (isAuthScheme(src[value_at..end])) continue;
            return .{ .keep = src[i..value_at], .mask = REDACTED, .consumed = end - i };
        }
    }
    return .{ .keep = src[i .. i + 1], .mask = "", .consumed = 1 };
}

fn isAuthScheme(word: []const u8) bool {
    return std.ascii.eqlIgnoreCase(word, "bearer") or std.ascii.eqlIgnoreCase(word, "basic");
}

fn tokenEnd(src: []const u8, from: usize) usize {
    var end = from;
    while (end < src.len and isTokenByte(src[end])) : (end += 1) {}
    return end;
}

fn skipSpaces(src: []const u8, from: usize) usize {
    var at = from;
    while (at < src.len and src[at] == ' ') : (at += 1) {}
    return at;
}

/// Past `key`: an optional closing quote, spaces, then `:` or `=` and an
/// optional opening quote. Null when no separator follows, so the word alone
/// ("invalid token provided") is prose.
fn secretValueAt(src: []const u8, after_key: usize) ?usize {
    var at = after_key;
    if (at < src.len and (src[at] == '"' or src[at] == '\'')) at += 1;
    at = skipSpaces(src, at);
    if (at >= src.len or (src[at] != ':' and src[at] != '=')) return null;
    at = skipSpaces(src, at + 1);
    if (at < src.len and (src[at] == '"' or src[at] == '\'')) at += 1;
    return at;
}

fn valueEnd(src: []const u8, from: usize) usize {
    var end = from;
    while (end < src.len) : (end += 1) {
        switch (src[end]) {
            ' ', '"', '\'', ',', '&', '}', ']', ')', ';' => break,
            else => {},
        }
    }
    return end;
}

fn startsWithIgnoreCase(haystack: []const u8, prefix: []const u8) bool {
    return haystack.len >= prefix.len and std.ascii.eqlIgnoreCase(haystack[0..prefix.len], prefix);
}

/// `part` does not fit: fill what does, then give back a code point the cap
/// split (the scan copies byte by byte, so it can end inside one anywhere).
fn utf8Prefix(out: []u8, written: usize, part: []const u8) usize {
    const room = @min(out.len - written, part.len);
    @memcpy(out[written..][0..room], part[0..room]);
    var end = written + room;
    var back: usize = 0;
    while (back < 4 and back < end) : (back += 1) {
        const byte = out[end - 1 - back];
        if ((byte & 0xC0) == 0x80) continue;
        const need = std.unicode.utf8ByteSequenceLength(byte) catch 1;
        if (need > back + 1) end -= back + 1;
        break;
    }
    return end;
}

// --- unit tests --------------------------------------------------------------

const testing = std.testing;

fn finishFor(capture: *const Capture) Detail {
    var detail: Detail = undefined;
    capture.finish(&detail);
    return detail;
}

test "nothing recorded is unknown and says so" {
    var capture = Capture{};
    const detail = finishFor(&capture);
    const view = detail.view();
    try testing.expectEqual(Category.unknown, view.category);
    try testing.expectEqual(Retry.unknown, view.retry);
    try testing.expect(view.message.len > 0);
    try testing.expect(view.code == null and view.http_status == null);
}

test "writes outside a Scope are no-ops and a nested Scope restores the outer one" {
    noteHttpFailure(500, "{}");
    var outer = Capture{};
    const outer_scope = Scope.enter(&outer);
    defer outer_scope.exit();
    noteTransportFailure(.connection, .retryable, "outer");
    {
        var inner = Capture{};
        const inner_scope = Scope.enter(&inner);
        defer inner_scope.exit();
        noteTransportFailure(.timeout, .retryable, "inner");
        try testing.expectEqualStrings("inner", inner.failure.message.slice());
    }
    try testing.expectEqualStrings("outer", outer.failure.message.slice());
    clearFailure();
    try testing.expect(!outer.has_failure);
}

test "a 400 that names an image offers its message for restatement until a later failure or acceptance replaces it" {
    var capture = Capture{};
    const scope = Scope.enter(&capture);
    defer scope.exit();
    try testing.expectEqual(@as(?[]const u8, null), rejectedImageMessage());
    noteResponseHead(400, null, null, "");
    noteHttpFailure(400, "{\"type\":\"error\",\"error\":{\"type\":\"invalid_request_error\",\"message\":\"Bad image data\"}}");
    try testing.expectEqualStrings("Bad image data", rejectedImageMessage().?);
    restateFailureMessage("The image was removed.");
    const detail = finishFor(&capture);
    try testing.expectEqualStrings("The image was removed.", detail.view().message);
    try testing.expectEqual(@as(?u16, 400), detail.view().http_status);
    try testing.expectEqual(Category.invalid_request, detail.view().category);

    noteHttpFailure(400, "{\"error\":{\"message\":\"nope\"}}");
    try testing.expectEqual(@as(?[]const u8, null), rejectedImageMessage());
    noteHttpFailure(400, "{\"error\":{\"message\":\"image too big\"}}");
    clearFailure();
    try testing.expectEqual(@as(?[]const u8, null), rejectedImageMessage());
    noteHttpFailure(500, "{\"error\":{\"message\":\"image service down\"}}");
    try testing.expectEqual(@as(?[]const u8, null), rejectedImageMessage());
}

fn httpDetail(status: u16, retry_after: ?u64, body: []const u8) Detail {
    var capture = Capture{};
    const scope = Scope.enter(&capture);
    defer scope.exit();
    noteResponseHead(status, "req-head", retry_after, "");
    noteHttpFailure(status, body);
    return finishFor(&capture);
}

test "failureRejectsImage: only a 400 whose message is about an image" {
    try testing.expect(!failureRejectsImage());
    var capture = Capture{};
    const scope = Scope.enter(&capture);
    defer scope.exit();
    try testing.expect(!failureRejectsImage());
    noteResponseHead(400, null, null, "");
    noteHttpFailure(400, "{\"type\":\"error\",\"error\":{\"type\":\"invalid_request_error\",\"message\":\"The request failed because the image format is not supported by the API.\"}}");
    try testing.expect(failureRejectsImage());
    clearFailure();
    try testing.expect(!failureRejectsImage());
    noteResponseHead(400, null, null, "");
    noteHttpFailure(400, "{\"error\":{\"type\":\"invalid_request_error\",\"message\":\"tools.0: invalid schema\"}}");
    try testing.expect(!failureRejectsImage());
    noteResponseHead(500, null, null, "");
    noteHttpFailure(500, "{\"error\":{\"message\":\"image service down\"}}");
    try testing.expect(!failureRejectsImage());
}

test "failureCode: the upstream code of the failure in force, none outside a Run or after acceptance" {
    try testing.expectEqual(@as(?[]const u8, null), failureCode());
    var capture = Capture{};
    const scope = Scope.enter(&capture);
    defer scope.exit();
    try testing.expectEqual(@as(?[]const u8, null), failureCode());
    noteResponseHead(400, null, null, "");
    noteHttpFailure(400, "{\"error\":{\"code\":\"unsupported_endpoint\",\"message\":\"not served on /v1/messages\",\"type\":\"invalid_request_error\"}}");
    try testing.expectEqualStrings("unsupported_endpoint", failureCode().?);
    clearFailure();
    try testing.expectEqual(@as(?[]const u8, null), failureCode());
}

test "a business code on a retryable status leaves retry guidance unknown" {
    const quota = httpDetail(429, null, "{\"error\":{\"type\":\"insufficient_quota\",\"code\":\"insufficient_quota\",\"message\":\"You exceeded your quota\"}}");
    try testing.expectEqual(Category.rate_limited, quota.category);
    try testing.expectEqual(Retry.unknown, quota.retry);
    try testing.expectEqualStrings("insufficient_quota", quota.code.slice());
    try testing.expectEqualStrings("You exceeded your quota", quota.message.slice());
    try testing.expectEqualStrings("req-head", quota.request_id.slice());

    const burst = httpDetail(429, null, "{\"error\":{\"type\":\"rate_limit_error\",\"message\":\"slow down\"}}");
    try testing.expectEqual(Retry.retryable, burst.retry);
    const told = httpDetail(429, 1500, "{\"error\":{\"code\":\"whatever\",\"message\":\"later\"}}");
    try testing.expectEqual(Retry.retryable, told.retry);
    try testing.expectEqual(@as(?u64, 1500), told.retry_after_ms);
}

test "every dialect's error shape yields its code and message" {
    const cases = [_]struct { body: []const u8, code: ?[]const u8, message: []const u8 }{
        .{ .body = "{\"type\":\"error\",\"error\":{\"type\":\"overloaded_error\",\"message\":\"busy\"},\"request_id\":\"r\"}", .code = "overloaded_error", .message = "busy" },
        .{ .body = "[{\"error\":{\"code\":429,\"message\":\"quota\",\"status\":\"RESOURCE_EXHAUSTED\"}}]", .code = "RESOURCE_EXHAUSTED", .message = "quota" },
        .{ .body = "{\"code\":1113,\"msg\":\"余额不足\"}", .code = "1113", .message = "余额不足" },
        .{ .body = "{\"error\":\"insufficient_balance\",\"message\":\"Top up\"}", .code = "insufficient_balance", .message = "Top up" },
        .{ .body = "{\"error\":\"Key is not valid\"}", .code = null, .message = "Key is not valid" },
        .{ .body = "{\"type\":\"response.failed\",\"response\":{\"error\":{\"code\":\"server_error\",\"message\":\"boom\"}}}", .code = "server_error", .message = "boom" },
        .{ .body = "{\"type\":\"error\",\"code\":\"weird\",\"message\":\"flat\"}", .code = "weird", .message = "flat" },
    };
    for (cases) |case| {
        const detail = httpDetail(400, null, case.body);
        if (case.code) |code| {
            try testing.expectEqualStrings(code, detail.code.slice());
        } else {
            try testing.expectEqual(@as(usize, 0), detail.code.len);
        }
        try testing.expectEqualStrings(case.message, detail.message.slice());
    }
}

test "a body cut by the read bound still yields its leading fields" {
    const detail = httpDetail(400, null, "{\"error\":{\"code\":\"cut_code\",\"message\":\"cut message\",\"extra\":\"aaaaa");
    try testing.expectEqualStrings("cut_code", detail.code.slice());
    try testing.expectEqualStrings("cut message", detail.message.slice());
}

test "markup and empty bodies get a status message, plain text is kept" {
    const html = httpDetail(502, null, "<html><body>Bad gateway</body></html>");
    try testing.expectEqualStrings("HTTP 502 response without a readable message.", html.message.slice());
    try testing.expectEqual(Retry.retryable, html.retry);
    const empty = httpDetail(500, null, "");
    try testing.expectEqualStrings("HTTP 500 response without a readable message.", empty.message.slice());
    const text = httpDetail(500, null, "upstream connect error");
    try testing.expectEqualStrings("upstream connect error", text.message.slice());
}

test "secrets are masked in every field, the credential exactly" {
    var capture = Capture{};
    const scope = Scope.enter(&capture);
    defer scope.exit();
    noteResponseHead(401, null, null, "plainsecretvalue");
    noteHttpFailure(401, "{\"error\":{\"code\":\"bad-key\",\"message\":\"Incorrect key plainsecretvalue provided: sk-abc123***xyz, Authorization: Bearer tok_123456, api_key=abc123&x=1, \\\"password\\\": \\\"hunter2\\\" for token expired\"}}");
    const message = capture.failure.message.slice();
    for ([_][]const u8{ "plainsecretvalue", "sk-abc123", "tok_123456", "abc123&", "hunter2" }) |leak| {
        if (std.mem.indexOf(u8, message, leak) != null) {
            std.debug.print("leaked {s} in {s}\n", .{ leak, message });
            return error.SecretLeaked;
        }
    }
    try testing.expect(std.mem.indexOf(u8, message, "token expired") != null);
    try testing.expect(std.mem.indexOf(u8, message, "Authorization: Bearer [REDACTED]") != null);
}

test "the credential is masked in a stream frame too, from its print alone" {
    var capture = Capture{};
    const scope = Scope.enter(&capture);
    defer scope.exit();
    noteResponseHead(200, null, null, "plainsecretvalue");
    noteStreamError("{\"type\":\"x\",\"message\":\"bad key plainsecretvalue here\"}");
    try testing.expectEqualStrings("bad key [REDACTED] here", capture.failure.message.slice());
}

test "the credential is masked in caller-supplied failure text and the request id" {
    var capture = Capture{};
    const scope = Scope.enter(&capture);
    defer scope.exit();
    noteResponseHead(200, "rid-plainsecretvalue", null, "plainsecretvalue");
    try testing.expectEqualStrings("rid-[REDACTED]", capture.head.request_id.slice());
    noteTransportFailure(.connection, .retryable, "dial http://h/plainsecretvalue/x failed");
    try testing.expectEqualStrings("dial http://h/[REDACTED]/x failed", capture.failure.message.slice());
    noteStreamFailure(.timeout, .retryable, "read http://h/plainsecretvalue/x failed");
    try testing.expectEqualStrings("read http://h/[REDACTED]/x failed", capture.failure.message.slice());
}

test "maskLocation masks the credential, fits the densest Location and refuses one that may be cut" {
    var masked: MaskedLocation = .{};
    try testing.expectEqualStrings(
        "http://h/[REDACTED]/x?ref=[REDACTED]",
        maskLocation(&masked, "http://h/plainsecretvalue/x?ref=plainsecretvalue", "plainsecretvalue").?,
    );

    // A known shape is masked with no credential to match, and control bytes
    // cannot hide it.
    try testing.expectEqualStrings("http://h/?x= [REDACTED]", maskLocation(&masked, "http://h/?x=\x01sk-abcdefgh1234", "").?);

    const dense = "key=a&" ** ((http_status.REDIRECT_LOCATION_BYTES - 1) / "key=a&".len);
    _ = maskLocation(&masked, dense, "").?;
    try testing.expect(!masked.truncated);
    try testing.expectEqual(dense.len / "key=a&".len * "key=[REDACTED]&".len, masked.len);

    const at_bound = "p" ** http_status.REDIRECT_LOCATION_BYTES;
    try testing.expect(maskLocation(&masked, at_bound, "plainsecretvalue") == null);
    try testing.expect(maskLocation(&masked, at_bound[1..], "plainsecretvalue") != null);
}

test "maskFailure masks what it is given, and needs no Run to do it" {
    var masked: MaskedFailure = .{};
    try testing.expectEqualStrings(
        "bad [REDACTED] key: [REDACTED] [REDACTED]",
        maskFailure(&masked, "bad plainsecretvalue key: abc sk-abcdefgh1234", SecretPrint.of("plainsecretvalue")),
    );
}

test "redactAlloc masks a whole file line by line and says which lines" {
    const src = "{\"role\":\"user\",\"blocks\":[{\"type\":\"text\",\"text\":\"plain\"}]}\n" ++
        "{\"text\":\"use sk-abcdefgh1234 and token=abc\nnext\"}\n" ++
        "{\"text\":\"Authorization: Bearer eyJhbGciOiJIUzI1NiJ9\"}\n";
    var redacted = try redactAlloc(testing.allocator, src);
    defer redacted.deinit(testing.allocator);
    try testing.expectEqualStrings(
        "{\"role\":\"user\",\"blocks\":[{\"type\":\"text\",\"text\":\"plain\"}]}\n" ++
            "{\"text\":\"use [REDACTED] and token=[REDACTED]\nnext\"}\n" ++
            "{\"text\":\"Authorization: Bearer [REDACTED]\"}\n",
        redacted.text,
    );
    try testing.expectEqualSlices(u32, &.{ 2, 4 }, redacted.hit_lines);

    const span = "{\"attributes\":[{\"key\":\"gen_ai.request.model\",\"value\":{\"stringValue\":\"m\"}}]}\n";
    var clean = try redactAlloc(testing.allocator, span);
    defer clean.deinit(testing.allocator);
    try testing.expectEqualStrings(span, clean.text);
    try testing.expectEqual(@as(usize, 0), clean.hit_lines.len);
}

test "redactAlloc masks secrets inside JSON strings and keeps every JSONL record valid" {
    const src = "{\"role\":\"user\",\"blocks\":[{\"type\":\"text\",\"text\":\"use password=\\\"anotherOpaque456\\\" now\"}]}\n" ++
        "{\"role\":\"assistant\",\"blocks\":[{\"type\":\"tool_use\",\"id\":\"t1\",\"name\":\"Write\",\"input\":\"{\\\"content\\\":\\\"{\\\\\\\"api_key\\\\\\\":\\\\\\\"opaqueCredential123\\\\\\\"}\\\"}\"}]}\n" ++
        "{\"api_key\":\"opaqueCredential789\",\"input_tokens\":5}\n";
    var redacted = try redactAlloc(testing.allocator, src);
    defer redacted.deinit(testing.allocator);
    for ([_][]const u8{ "anotherOpaque456", "opaqueCredential123", "opaqueCredential789" }) |secret| {
        try testing.expect(std.mem.indexOf(u8, redacted.text, secret) == null);
    }
    try testing.expectEqualSlices(u32, &.{ 1, 2, 3 }, redacted.hit_lines);
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, redacted.text, "\n"), '\n');
    while (lines.next()) |line| {
        const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, line, .{});
        parsed.deinit();
    }
    try testing.expect(std.mem.indexOf(u8, redacted.text, "\"input_tokens\":5") != null);
}

test "redactAlloc masks a record nested 300 levels deep as text instead of rewriting it" {
    const deep = try json_depth.nested(testing.allocator, "{\"api_key\":\"opaqueCredential789\",\"x\":", 300, "}");
    defer testing.allocator.free(deep);
    var redacted = try redactAlloc(testing.allocator, deep);
    defer redacted.deinit(testing.allocator);
    try testing.expect(std.mem.indexOf(u8, redacted.text, "opaqueCredential789") == null);
    try testing.expectEqualSlices(u32, &.{1}, redacted.hit_lines);
}

test "a credential cut at a bound leaves nothing behind" {
    const print = SecretPrint.of("plainsecretvalue");
    const cut = "body plainsec";
    try testing.expectEqualStrings("", withoutCutCredential(cut, print));
    try testing.expectEqualStrings("body plainsec", withoutCutCredential(cut, null));
    const longer = "0123456789012345" ++ "body plainsec";
    try testing.expectEqualStrings("0123456789012345"[0..14], withoutCutCredential(longer, print));

    // A frame longer than the scratch is cut there, inside the credential.
    var masked: MaskedFailure = .{};
    const frame = "x" ** (8 * 1024 - 8) ++ "plainsecretvalue";
    const shown = maskFailure(&masked, frame, print);
    try testing.expect(std.mem.indexOf(u8, shown, "plainsec") == null);
    try testing.expect(masked.truncated);
    try testing.expect(shown.len > 8000);
}

test "control bytes are flattened and fields are bounded without splitting UTF-8" {
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(testing.allocator);
    try body.appendSlice(testing.allocator, "{\"error\":{\"code\":\"");
    try body.appendNTimes(testing.allocator, 'c', CODE_CAP + 40);
    try body.appendSlice(testing.allocator, "\",\"message\":\"a\\u001b[31m");
    for (0..1000) |_| try body.appendSlice(testing.allocator, "错");
    try body.appendSlice(testing.allocator, "\"}}");
    const detail = httpDetail(400, null, body.items);
    const view = detail.view();
    try testing.expectEqual(@as(usize, CODE_CAP), view.code.?.len);
    try testing.expect(view.message.len <= MESSAGE_CAP);
    try testing.expect(std.unicode.utf8ValidateSlice(view.message));
    try testing.expect(std.mem.indexOfScalar(u8, view.message, 0x1b) == null);
    try testing.expect(view.truncated);
}

test "isOverloaded recognizes every dialect's overload frame and nothing else" {
    try testing.expect(isOverloaded("{\"type\":\"error\",\"error\":{\"type\":\"overloaded_error\",\"message\":\"Overloaded\"}}"));
    try testing.expect(isOverloaded("{\"type\":\"overloaded_error\",\"message\":\"busy\"}"));
    try testing.expect(isOverloaded("{\"code\":503,\"message\":\"The model is overloaded.\",\"status\":\"UNAVAILABLE\"}"));
    try testing.expect(isOverloaded("{\"code\":529,\"message\":\"Overloaded\"}"));
    try testing.expect(isOverloaded("{\"code\":\"server_is_overloaded\",\"message\":\"busy\"}"));
    try testing.expect(isOverloaded("{\"type\":\"serviceUnavailableException\",\"message\":\"busy\"}"));
    try testing.expect(!isOverloaded("{\"type\":\"invalid_request_error\",\"message\":\"bad\"}"));
    try testing.expect(!isOverloaded("{\"code\":500,\"message\":\"internal\",\"status\":\"INTERNAL\"}"));
    try testing.expect(!isOverloaded("{\"type\":\"throttlingException\",\"message\":\"slow down\"}"));
    try testing.expect(!isOverloaded("not json"));
    try testing.expect(isOverloaded("{\"type\":\"error\",\"error\":{\"type\":\"api_error\",\"message\":\"Backend returned 503\",\"upstream_status\":503}}"));
    try testing.expect(!isOverloaded("{\"type\":\"error\",\"error\":{\"type\":\"api_error\",\"message\":\"Backend returned 500\",\"upstream_status\":500}}"));
}

test "a stream frame is classified by its technical type; an unknown one stays opaque" {
    var capture = Capture{};
    const scope = Scope.enter(&capture);
    defer scope.exit();
    noteResponseHead(200, "req-stream", null, "");
    noteStreamError("{\"type\":\"overloaded_error\",\"message\":\"busy\"}");
    try testing.expectEqual(Category.overloaded, capture.failure.category);
    try testing.expectEqual(Retry.retryable, capture.failure.retry);
    try testing.expectEqual(@as(?u16, 200), capture.failure.http_status);
    try testing.expectEqualStrings("req-stream", capture.failure.request_id.slice());
    noteStreamError("{\"type\":\"billing_error\",\"message\":\"no credit\"}");
    try testing.expectEqual(Category.unknown, capture.failure.category);
    try testing.expectEqual(Retry.unknown, capture.failure.retry);
    try testing.expectEqualStrings("billing_error", capture.failure.code.slice());
}

test "the nets under the clients never overwrite a described failure" {
    var capture = Capture{};
    const scope = Scope.enter(&capture);
    defer scope.exit();
    noteRequestError(error.RateLimited);
    try testing.expectEqual(Category.rate_limited, capture.failure.category);
    noteRequestError(error.ConnectionRefused);
    try testing.expectEqual(Category.rate_limited, capture.failure.category);
    clearFailure();
    noteStreamReadError(error.RequestFailed);
    try testing.expectEqual(Category.stream_interrupted, capture.failure.category);
    clearFailure();
    noteStreamReadError(error.InvalidJson);
    try testing.expectEqual(Category.unknown, capture.failure.category);
    try testing.expect(std.mem.indexOf(u8, capture.failure.message.slice(), "InvalidJson") != null);
}

test "an image the model cannot take is an invalid request, not an unknown failure" {
    var capture = Capture{};
    const scope = Scope.enter(&capture);
    defer scope.exit();
    noteRequestError(error.ImageInputUnsupported);
    try testing.expectEqual(Category.invalid_request, capture.failure.category);
    try testing.expectEqual(Retry.not_retryable, capture.failure.retry);
}

test "attempts count the current request only" {
    var capture = Capture{};
    const scope = Scope.enter(&capture);
    defer scope.exit();
    noteAttempt();
    noteAttempt();
    beginRequest();
    noteAttempt();
    noteTransportFailure(.connection, .retryable, "x");
    try testing.expectEqual(@as(u32, 1), finishFor(&capture).attempts);
}

test "sends record each body's size and digest, the head and the code that answered it, and why it went again" {
    noteSend("outside any Run");
    var capture = Capture{};
    const scope = Scope.enter(&capture);
    defer scope.exit();
    const secret = "sk-ant-api03-sendlogsecretvalue";
    beginSends();
    noteSend("{\"model\":\"m\"}");
    noteResponseHead(401, "req-first", null, secret);
    noteHttpFailure(401, "{\"error\":{\"code\":\"token_expired\",\"message\":\"expired for " ++ secret ++ "\"}}");
    nextSendIs(.token_replay);
    noteSend("{\"model\":\"m\"}");
    noteResponseHead(200, "req-replay", null, secret);

    const log = sends().?;
    try testing.expectEqual(@as(u32, 2), log.total);
    try testing.expectEqual(@as(usize, 2), log.items.len);
    const first = log.items[0];
    const replay = log.items[1];
    try testing.expectEqual(SendKind.first, first.kind);
    try testing.expectEqual(SendKind.token_replay, replay.kind);
    try testing.expectEqual(@as(u64, 13), first.body_bytes);
    var expected: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash("{\"model\":\"m\"}", &expected, .{});
    try testing.expectEqualSlices(u8, &expected, &first.body_sha256);
    try testing.expectEqualSlices(u8, &first.body_sha256, &replay.body_sha256);
    try testing.expectEqual(@as(?u16, 401), first.http_status);
    try testing.expectEqualStrings("token_expired", first.errorCode().?);
    try testing.expectEqualStrings("req-first", first.serverRequestId().?);
    try testing.expectEqual(@as(?u16, 200), replay.http_status);
    try testing.expect(replay.errorCode() == null);
    try testing.expectEqualStrings("req-replay", replay.serverRequestId().?);
    try testing.expect(first.sent_at_unix_ns > 0);

    beginSends();
    try testing.expectEqual(@as(u32, 0), sends().?.total);
    noteSend("next request");
    try testing.expectEqual(SendKind.first, sends().?.items[0].kind);
}

test "a head answers only the send still waiting for one, and a stream error frame names its code" {
    var capture = Capture{};
    const scope = Scope.enter(&capture);
    defer scope.exit();
    beginSends();
    noteSend("a");
    noteResponseHead(200, null, null, "");
    noteResponseHead(503, "late", null, "");
    noteStreamError("{\"type\":\"error\",\"error\":{\"type\":\"overloaded_error\",\"message\":\"busy\"}}");
    const only = sends().?.items[0];
    try testing.expectEqual(@as(?u16, 200), only.http_status);
    try testing.expect(only.serverRequestId() == null);
    try testing.expectEqualStrings("overloaded_error", only.errorCode().?);
}

test "a request that sends more than the log holds keeps the latest sends and counts them all" {
    var capture = Capture{};
    const scope = Scope.enter(&capture);
    defer scope.exit();
    beginSends();
    for (0..MAX_SENDS + 3) |i| {
        if (i > 0) nextSendIs(.transient_retry);
        var body: [8]u8 = undefined;
        noteSend(std.fmt.bufPrint(&body, "{d}", .{i}) catch unreachable);
    }
    const log = sends().?;
    try testing.expectEqual(@as(u32, MAX_SENDS + 3), log.total);
    try testing.expectEqual(@as(usize, MAX_SENDS), log.items.len);
    try testing.expectEqual(@as(u64, 2), log.items[log.items.len - 1].body_bytes);
    try testing.expectEqual(SendKind.transient_retry, log.items[0].kind);
}

test "a context window explanation keeps the provider's words, and stands alone when nothing was answered" {
    var capture: Capture = .{};
    const scope = Scope.enter(&capture);
    defer scope.exit();
    var detail: Detail = .{};
    noteContextWindowUnrecovered("The estimated request size reached the local context blocking limit.");
    explainContextWindow("Lower the output limit.");
    capture.finish(&detail);
    try testing.expectEqualStrings("Lower the output limit.", detail.view().message);
    try testing.expectEqual(Category.context_window, detail.category);

    noteResponseHead(400, null, null, "");
    noteHttpFailure(400, "{\"error\":{\"message\":\"maximum context length is 128000 tokens\"}}");
    explainContextWindow("Lower the output limit.");
    capture.finish(&detail);
    try testing.expectEqualStrings("Lower the output limit. The provider said: maximum context length is 128000 tokens", detail.view().message);
    try testing.expectEqual(@as(?u16, 400), detail.http_status);
}

test "namesAnotherRefusal: a request problem the text names, not a refusal worded in a way nobody listed" {
    for ([_][]const u8{
        "prompt is too long: 250000 tokens > 200000 maximum",
        "max_tokens: 999999 > 128000, which is the maximum allowed number of output tokens",
        "Could not process image",
        "{\"error\":{\"code\":\"model_not_found\"}}",
        "Your credit balance is too low to access the API",
        "Rate limit reached",
        "{\"error\":{\"code\":\"unsupported_endpoint\"}}",
        "Incorrect API key provided",
    }) |body| try std.testing.expect(namesAnotherRefusal(body));
    for ([_][]const u8{
        "reasoning replay verification failed",
        "thinking signature mismatch",
        "The encrypted content for item rs_1 could not be verified.",
        "messages: unexpected field",
    }) |body| try std.testing.expect(!namesAnotherRefusal(body));
}

fn suspectAfter(status: u16, body: []const u8) ReplayedReasoning {
    noteHttpFailure(status, body);
    return suspectedReplay();
}

test "suspectedReplay: an unexplained 400 to a request that carried replayed reasoning, nothing else" {
    var capture = Capture{};
    const scope = Scope.enter(&capture);
    defer scope.exit();
    const strange = "{\"error\":{\"type\":\"invalid_request_error\",\"message\":\"reasoning replay verification failed\"}}";
    try testing.expectEqual(ReplayedReasoning.none, suspectAfter(400, strange));
    noteReplayed(.signed_thinking);
    try testing.expectEqual(ReplayedReasoning.signed_thinking, suspectAfter(400, strange));
    try testing.expectEqual(ReplayedReasoning.signed_thinking, suspectAfter(400, "bad thinking"));
    noteReplayed(.encrypted_reasoning);
    try testing.expectEqual(ReplayedReasoning.encrypted_reasoning, suspectAfter(400, "{\"error\":{\"code\":\"invalid_encrypted_content\",\"message\":\"could not be verified\"}}"));
    for ([_]u16{ 401, 403, 404, 422, 429, 500, 503 }) |status| try testing.expectEqual(ReplayedReasoning.none, suspectAfter(status, strange));
    for ([_][]const u8{
        "{\"error\":{\"type\":\"rate_limit_error\",\"message\":\"slow down\"}}",
        "{\"error\":{\"type\":\"authentication_error\",\"message\":\"no\"}}",
        "{\"error\":{\"type\":\"not_found_error\",\"message\":\"no\"}}",
        "{\"error\":{\"message\":\"busy\",\"upstream_status\":429}}",
        "{\"error\":{\"message\":\"messages.1.content.0: Invalid `signature` in `thinking` block\"}}",
    }) |body| try testing.expectEqual(ReplayedReasoning.none, suspectAfter(400, body));

    noteStreamError("{\"message\":\"reasoning replay verification failed\",\"code\":400}");
    try testing.expectEqual(ReplayedReasoning.encrypted_reasoning, suspectedReplay());
    noteStreamError("{\"type\":\"invalid_request_error\",\"message\":\"reasoning replay verification failed\"}");
    try testing.expectEqual(ReplayedReasoning.encrypted_reasoning, suspectedReplay());
    noteStreamError("{\"message\":\"reasoning replay verification failed\",\"code\":502}");
    try testing.expectEqual(ReplayedReasoning.none, suspectedReplay());
    noteStreamError("{\"message\":\"reasoning replay verification failed\"}");
    try testing.expectEqual(ReplayedReasoning.none, suspectedReplay());

    _ = suspectAfter(400, strange);
    clearFailure();
    try testing.expectEqual(ReplayedReasoning.none, suspectedReplay());
    _ = suspectAfter(400, strange);
    beginSends();
    try testing.expectEqual(ReplayedReasoning.none, suspectedReplay());
}

test "a held failure comes back whole after a later one, in the Run's detail and in the summary" {
    var capture = Capture{};
    const scope = Scope.enter(&capture);
    defer scope.exit();
    noteAttempt();
    noteHttpFailure(400, "{\"error\":{\"type\":\"invalid_request_error\",\"message\":\"the first\"}}");
    last_error.recordHttp(400, "the first");
    holdFailure();
    clearFailure();
    noteAttempt();
    noteHttpFailure(503, "{\"error\":{\"type\":\"overloaded_error\",\"message\":\"the second\"}}");
    last_error.recordHttp(503, "the second");
    restoreHeldFailure();
    var detail: Detail = .{};
    capture.finish(&detail);
    try testing.expectEqualStrings("the first", detail.view().message);
    try testing.expectEqual(@as(?u16, 400), detail.view().http_status);
    try testing.expectEqual(Category.invalid_request, detail.view().category);
    try testing.expectEqual(@as(u32, 1), detail.view().attempts);
    var summary: [last_error.SUMMARY_BUF_LEN]u8 = undefined;
    try testing.expectEqualStrings("HTTP 400: the first", last_error.take(&summary).?);
}

test "transient HTTP statuses classify as retryable when upstream error is absent or technical" {
    var capture = Capture{};
    const scope = Scope.enter(&capture);
    defer scope.exit();
    for ([_]u16{ 408, 504, 507, 520, 522, 524 }) |status| {
        noteResponseHead(status, null, null, "");
        noteHttpFailure(status, "");
        var detail: Detail = .{};
        capture.finish(&detail);
        try testing.expectEqual(Retry.retryable, detail.view().retry);
        if (status == 408 or status == 504 or status == 524) {
            try testing.expectEqual(Category.timeout, detail.view().category);
        }
    }
    noteResponseHead(501, null, null, "");
    noteHttpFailure(501, "");
    var not_impl: Detail = .{};
    capture.finish(&not_impl);
    try testing.expectEqual(Retry.not_retryable, not_impl.view().retry);
    noteResponseHead(409, null, null, "");
    noteHttpFailure(409, "");
    var bare_conflict: Detail = .{};
    capture.finish(&bare_conflict);
    try testing.expectEqual(Retry.unknown, bare_conflict.view().retry);
    noteResponseHead(409, null, null, "");
    noteHttpFailure(409, "{\"error\":{\"code\":\"business_conflict\",\"message\":\"nope\"}}");
    var business: Detail = .{};
    capture.finish(&business);
    try testing.expectEqual(Retry.unknown, business.view().retry);
}

test "synthetic_message, scanPartialJson flat error type, redirect code, and awake elapsed_ms" {
    const Clock = struct {
        var now: u64 = 10_000;
        fn read() u64 {
            return now;
        }
    };
    Clock.now = 10_000;
    var capture = Capture{ .awake_clock_ms = Clock.read };
    const scope = Scope.enter(&capture);
    defer scope.exit();

    beginRequest();
    noteAttempt();
    Clock.now = 11_250;
    noteResponseHead(504, null, null, "");
    noteHttpFailure(504, "");
    var detail = finishFor(&capture);
    try testing.expectEqual(true, detail.view().synthetic_message);
    try testing.expectEqual(@as(u64, 1_250), detail.view().elapsed_ms);

    Clock.now = 12_000;
    noteHttpFailure(504, "plain gateway timeout");
    detail = finishFor(&capture);
    try testing.expectEqual(false, detail.view().synthetic_message);
    try testing.expectEqual(@as(u64, 2_000), detail.view().elapsed_ms);

    noteHttpFailure(504, "{\"type\":\"error\",\"message\":\"cut upstream\",\"pad\":\"aaaa");
    detail = finishFor(&capture);
    try testing.expectEqual(false, detail.view().synthetic_message);
    try testing.expect(detail.view().type == null);
    try testing.expect(detail.view().code == null);
    try testing.expectEqual(Retry.retryable, detail.view().retry);

    restateFailureMessage("Replaced by kernel.");
    detail = finishFor(&capture);
    try testing.expectEqual(true, detail.view().synthetic_message);

    noteResponseHead(302, null, null, "");
    noteRedirect(302, "https://api.example.test/v1");
    detail = finishFor(&capture);
    try testing.expectEqual(true, detail.view().synthetic_message);
    const redirect_code = detail.view().code orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("endpoint_redirect", redirect_code);

    noteResponseHead(200, null, null, "");
    noteUnexpectedHtml(200);
    detail = finishFor(&capture);
    try testing.expectEqual(Category.unexpected_html, detail.view().category);
    try testing.expectEqual(true, detail.view().synthetic_message);
    const html_code = detail.view().code orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("html_response", html_code);
}

test "noteRequestError classifies DNS, connection refused, unreachable endpoint, post-connect drops, invalid URL, and TLS failures with structured codes and plain actionable messages" {
    const raw_zig_names = [_][]const u8{
        "UnknownHostName",
        "NameServerFailure",
        "NoAddressReturned",
        "TemporaryNameServerFailure",
        "ConnectionRefused",
        "NetworkUnreachable",
        "ConnectionTimedOut",
        "EndOfStream",
        "ReadFailed",
        "WriteFailed",
        "BrokenPipe",
        "UnexpectedReadFailure",
        "HttpConnectionClosing",
        "InvalidUrl",
        "UnsupportedUriScheme",
        "UriMissingHost",
        "TlsInitializationFailed",
        "CertificateBundleLoadFailure",
        "RequestFailed",
    };

    const Case = struct {
        err: anyerror,
        category: Category,
        retry: Retry,
        code: []const u8,
        needle: []const u8,
        ordered_before: ?[2][]const u8 = null,
        forbid: ?[]const u8 = null,
    };

    const cases = [_]Case{
        .{ .err = error.UnknownHostName, .category = .connection, .retry = .retryable, .code = "dns_lookup_failed", .needle = "DNS", .ordered_before = .{ "network", "endpoint URL" } },
        .{ .err = error.NameServerFailure, .category = .connection, .retry = .retryable, .code = "dns_lookup_failed", .needle = "DNS", .ordered_before = .{ "network", "endpoint URL" } },
        .{ .err = error.ConnectionRefused, .category = .connection, .retry = .retryable, .code = "connection_refused", .needle = "refused" },
        .{ .err = error.NetworkUnreachable, .category = .connection, .retry = .retryable, .code = "endpoint_unreachable", .needle = "endpoint", .ordered_before = .{ "network", "endpoint address" } },
        .{ .err = error.ConnectionTimedOut, .category = .connection, .retry = .retryable, .code = "endpoint_unreachable", .needle = "endpoint", .ordered_before = .{ "network", "endpoint address" } },
        .{ .err = error.ReadFailed, .category = .connection, .retry = .retryable, .code = "connection_interrupted", .needle = "interrupted", .forbid = "Could not connect" },
        .{ .err = error.WriteFailed, .category = .connection, .retry = .retryable, .code = "connection_interrupted", .needle = "interrupted", .forbid = "Could not connect" },
        .{ .err = error.EndOfStream, .category = .connection, .retry = .retryable, .code = "connection_interrupted", .needle = "interrupted", .forbid = "Could not connect" },
        .{ .err = error.BrokenPipe, .category = .connection, .retry = .retryable, .code = "connection_interrupted", .needle = "interrupted", .forbid = "Could not connect" },
        .{ .err = error.UnexpectedReadFailure, .category = .connection, .retry = .retryable, .code = "connection_interrupted", .needle = "interrupted", .forbid = "Could not connect" },
        .{ .err = error.HttpConnectionClosing, .category = .connection, .retry = .retryable, .code = "connection_interrupted", .needle = "interrupted", .forbid = "Could not connect" },
        .{ .err = error.InvalidUrl, .category = .invalid_request, .retry = .not_retryable, .code = "invalid_endpoint_url", .needle = "--base-url" },
        .{ .err = error.UnsupportedUriScheme, .category = .invalid_request, .retry = .not_retryable, .code = "invalid_endpoint_url", .needle = "--base-url" },
        .{ .err = error.UriMissingHost, .category = .invalid_request, .retry = .not_retryable, .code = "invalid_endpoint_url", .needle = "--base-url" },
        .{ .err = error.TlsInitializationFailed, .category = .connection, .retry = .unknown, .code = "tls_handshake_failed", .needle = "certificate", .ordered_before = .{ "network", "certificate" } },
        .{ .err = error.CertificateBundleLoadFailure, .category = .connection, .retry = .unknown, .code = "tls_certificate_failed", .needle = "certificate" },
    };

    for (cases) |c| {
        var capture = Capture{};
        const scope = Scope.enter(&capture);
        defer scope.exit();
        noteAttempt();
        noteRequestError(c.err);
        const detail = finishFor(&capture);
        const view = detail.view();
        try testing.expectEqual(c.category, view.category);
        try testing.expectEqual(c.retry, view.retry);
        const got_code = view.code orelse return error.TestUnexpectedResult;
        try testing.expectEqualStrings(c.code, got_code);
        try testing.expect(std.mem.indexOf(u8, view.message, c.needle) != null);
        try testing.expect(std.mem.indexOf(u8, view.message, "check") != null);
        if (c.ordered_before) |pair| {
            const first_idx = std.mem.indexOf(u8, view.message, pair[0]) orelse return error.TestUnexpectedResult;
            const second_idx = std.mem.indexOf(u8, view.message, pair[1]) orelse return error.TestUnexpectedResult;
            try testing.expect(first_idx < second_idx);
        }
        if (c.forbid) |banned| {
            try testing.expect(std.mem.indexOf(u8, view.message, banned) == null);
        }
        for (raw_zig_names) |raw_name| {
            try testing.expect(std.mem.indexOf(u8, view.message, raw_name) == null);
        }
    }
}

test "noteRequestError classifies #1953 custom connect errors and never shadows ContextWindowExceeded" {
    const raw_zig_names = [_][]const u8{
        "ConnectionPending",
        "AccessDenied",
        "PermissionDenied",
        "AddressInUse",
        "WouldBlock",
        "ResolvConfParseFailed",
        "InvalidDnsARecord",
        "InvalidDnsAAAARecord",
        "InvalidDnsCnameRecord",
        "DetectingNetworkConfigurationFailed",
        "SystemResources",
        "ProcessFdQuotaExceeded",
        "SystemFdQuotaExceeded",
        "AddressFamilyUnsupported",
        "AddressFamilyNotSupported",
        "ProtocolUnsupportedBySystem",
        "ProtocolUnsupportedByAddressFamily",
        "ProtocolFamilyNotAvailable",
        "SocketModeUnsupported",
        "OptionUnsupported",
        "RequestFailed",
    };

    const Case = struct {
        err: anyerror,
        category: Category,
        retry: Retry,
        code: []const u8,
        needle: []const u8,
    };

    const cases = [_]Case{
        .{ .err = error.ConnectionPending, .category = .connection, .retry = .retryable, .code = "endpoint_unreachable", .needle = "endpoint" },
        .{ .err = error.AddressInUse, .category = .connection, .retry = .retryable, .code = "endpoint_unreachable", .needle = "endpoint" },
        .{ .err = error.WouldBlock, .category = .connection, .retry = .retryable, .code = "endpoint_unreachable", .needle = "endpoint" },
        .{ .err = error.ResolvConfParseFailed, .category = .connection, .retry = .retryable, .code = "dns_lookup_failed", .needle = "DNS" },
        .{ .err = error.InvalidDnsARecord, .category = .connection, .retry = .retryable, .code = "dns_lookup_failed", .needle = "DNS" },
        .{ .err = error.InvalidDnsAAAARecord, .category = .connection, .retry = .retryable, .code = "dns_lookup_failed", .needle = "DNS" },
        .{ .err = error.InvalidDnsCnameRecord, .category = .connection, .retry = .retryable, .code = "dns_lookup_failed", .needle = "DNS" },
        .{ .err = error.DetectingNetworkConfigurationFailed, .category = .connection, .retry = .retryable, .code = "dns_lookup_failed", .needle = "DNS" },
        .{ .err = error.AccessDenied, .category = .connection, .retry = .not_retryable, .code = "connection_blocked", .needle = "firewall" },
        .{ .err = error.PermissionDenied, .category = .connection, .retry = .not_retryable, .code = "connection_blocked", .needle = "firewall" },
        .{ .err = error.SystemResources, .category = .connection, .retry = .not_retryable, .code = "network_resources_exhausted", .needle = "resources" },
        .{ .err = error.ProcessFdQuotaExceeded, .category = .connection, .retry = .not_retryable, .code = "network_resources_exhausted", .needle = "file descriptors" },
        .{ .err = error.SystemFdQuotaExceeded, .category = .connection, .retry = .not_retryable, .code = "network_resources_exhausted", .needle = "file descriptors" },
        .{ .err = error.AddressFamilyUnsupported, .category = .connection, .retry = .not_retryable, .code = "endpoint_unreachable", .needle = "endpoint" },
        .{ .err = error.AddressFamilyNotSupported, .category = .connection, .retry = .not_retryable, .code = "endpoint_unreachable", .needle = "endpoint" },
        .{ .err = error.ProtocolUnsupportedBySystem, .category = .connection, .retry = .not_retryable, .code = "endpoint_unreachable", .needle = "endpoint" },
        .{ .err = error.ProtocolUnsupportedByAddressFamily, .category = .connection, .retry = .not_retryable, .code = "endpoint_unreachable", .needle = "endpoint" },
        .{ .err = error.ProtocolFamilyNotAvailable, .category = .connection, .retry = .not_retryable, .code = "endpoint_unreachable", .needle = "endpoint" },
        .{ .err = error.SocketModeUnsupported, .category = .connection, .retry = .not_retryable, .code = "endpoint_unreachable", .needle = "endpoint" },
        .{ .err = error.OptionUnsupported, .category = .connection, .retry = .not_retryable, .code = "endpoint_unreachable", .needle = "endpoint" },
    };

    for (cases) |c| {
        var capture = Capture{};
        const scope = Scope.enter(&capture);
        defer scope.exit();
        noteAttempt();
        noteRequestError(c.err);
        const detail = finishFor(&capture);
        const view = detail.view();
        try testing.expectEqual(c.category, view.category);
        try testing.expectEqual(c.retry, view.retry);
        const got_code = view.code orelse return error.TestUnexpectedResult;
        try testing.expectEqualStrings(c.code, got_code);
        try testing.expect(std.mem.indexOf(u8, view.message, c.needle) != null);
        for (raw_zig_names) |raw_name| {
            try testing.expect(std.mem.indexOf(u8, view.message, raw_name) == null);
        }
    }

    {
        var capture = Capture{};
        const scope = Scope.enter(&capture);
        defer scope.exit();
        noteAttempt();
        noteRequestError(error.ContextWindowExceeded);
        const detail = finishFor(&capture);
        const view = detail.view();
        try testing.expectEqual(Category.context_window, view.category);
        try testing.expectEqual(Retry.not_retryable, view.retry);
        try testing.expect(view.code == null);
    }

    {
        var capture = Capture{};
        const scope = Scope.enter(&capture);
        defer scope.exit();
        noteAttempt();
        noteStreamError("{\"error\":{\"type\":\"invalid_request_error\",\"code\":\"context_length_exceeded\",\"message\":\"This model's maximum context length is 128000 tokens.\"}}");
        noteRequestError(error.ConnectionPending);
        const detail = finishFor(&capture);
        const view = detail.view();
        try testing.expectEqual(Category.context_window, view.category);
        try testing.expectEqualStrings("context_length_exceeded", view.code orelse return error.TestUnexpectedResult);
    }
}
