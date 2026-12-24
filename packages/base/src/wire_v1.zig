const std = @import("std");
const json_depth = @import("util/json_depth.zig");
const util_json = @import("util/json.zig");
const ui_request = @import("wire_v1/types.zig");
pub const frontend_capabilities = @import("wire_v1/capabilities.zig");

pub const AskQuestion = ui_request.AskQuestion;
pub const AskOption = ui_request.AskOption;
pub const PermissionChoice = ui_request.PermissionChoice;
pub const UiRequest = ui_request.UiRequest;
pub const UiResponse = ui_request.UiResponse;
pub const Unanswered = ui_request.Unanswered;
pub const EventTag = ui_request.EventTag;

const event_types = @import("wire_v1/events.zig");
const typed_submission = @import("wire_v1/typed_submission.zig");
pub const Attribute = typed_submission.Attribute;
pub const writeAttributes = typed_submission.writeAttributes;

pub const RunContext = event_types.RunContext;
pub const HostEvent = event_types.HostEvent;
pub const UserMessage = event_types.UserMessage;
pub const ConfigChange = event_types.ConfigChange;
pub const Route = event_types.Route;
pub const ConfigEventSink = event_types.ConfigEventSink;
pub const SessionLifecycle = event_types.SessionLifecycle;
pub const JournalEvent = event_types.JournalEvent;

pub const SCHEMA_VERSION: u32 = 1;

pub fn beginEvent(json: *std.json.Stringify, context: ?RunContext, tag: []const u8) std.json.Stringify.Error!void {
    try json.beginObject();
    try json.objectField("v");
    try json.write(SCHEMA_VERSION);
    try json.objectField("type");
    try json.write(tag);
    if (context) |run| {
        try json.objectField("run_id");
        try json.write(run.run_id);
        if (run.trace_id) |trace_id| {
            try json.objectField("trace_id");
            try json.write(trace_id);
        }
    }
    try json.objectField("data");
}

/// One HostEvent as a wire line, caller-owned.
pub fn writeHostEvent(allocator: std.mem.Allocator, event: HostEvent) error{OutOfMemory}![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    var json: std.json.Stringify = .{ .writer = &out.writer };
    writeHostEventTo(&json, event) catch return error.OutOfMemory;
    return finishLine(allocator, &out);
}

fn writeHostEventTo(json: *std.json.Stringify, event: HostEvent) std.json.Stringify.Error!void {
    try beginEvent(json, null, @tagName(event));
    switch (event) {
        .user_message => |message| try writeUserMessage(json, message),
        inline else => |payload| try json.write(payload),
    }
    try json.endObject();
}

fn writeUserMessage(json: *std.json.Stringify, message: UserMessage) std.json.Stringify.Error!void {
    try json.beginObject();
    try json.objectField("run_id");
    try json.write(message.run_id);
    try json.objectField("trace_id");
    try json.write(message.trace_id);
    try json.objectField("text");
    try json.write(message.text);
    try json.objectField("replaces");
    try json.write(message.replaces);
    if (message.source) |source| {
        try json.objectField("source");
        try json.write(source);
    }
    if (message.kind) |kind| {
        try json.objectField("kind");
        try json.write(kind);
    }
    if (message.idempotency_key) |key| {
        try json.objectField("idempotency_key");
        try json.write(key);
    }
    if (message.attributes.len != 0) {
        try json.objectField("attributes");
        try typed_submission.writeAttributes(json, message.attributes);
    }
    try json.endObject();
}

pub fn writeJournalEvent(allocator: std.mem.Allocator, context: ?RunContext, event: JournalEvent) error{OutOfMemory}![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    var json: std.json.Stringify = .{ .writer = &out.writer };
    beginEvent(&json, context, @tagName(event)) catch return error.OutOfMemory;
    switch (event) {
        .stream_done => json.write(null) catch return error.OutOfMemory,
        inline else => |payload| json.write(payload) catch return error.OutOfMemory,
    }
    json.endObject() catch return error.OutOfMemory;
    return finishLine(allocator, &out);
}

/// How a UI request ended, as `ui_request_closed.outcome` reports it.
pub const RequestClosed = enum {
    /// The client's well-formed answer was used.
    answered,
    /// Interrupt, close or timeout won; nothing was granted.
    cancelled,
    /// The client's answer could not be read; nothing was granted.
    malformed,
};

/// Why a request ended without the client's well-formed answer: what
/// `cancelResponse` reports and what the Host journals, from one value.
pub const NoAnswer = enum {
    /// Nobody answered before the Host's deadline.
    timed_out,
    /// An interrupt or a close won.
    cancelled,
    /// The client's answer could not be read.
    unreadable,

    /// The `ui_request_closed` outcome to journal. A timeout closes as
    /// `cancelled`: v1's outcome set has no timeout, and adding one is a
    /// breaking change (doc/WIRE_PROTOCOL.md §4).
    pub fn closed(self: NoAnswer) RequestClosed {
        return switch (self) {
            .timed_out, .cancelled => .cancelled,
            .unreadable => .malformed,
        };
    }
};

/// The announcement of UI request `id`, caller-owned.
pub fn writeRequest(allocator: std.mem.Allocator, id: u64, request: *const UiRequest) error{OutOfMemory}![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    var json: std.json.Stringify = .{ .writer = &out.writer };
    writeRequestTo(&json, id, request) catch return error.OutOfMemory;
    return finishLine(allocator, &out);
}

fn writeRequestTo(json: *std.json.Stringify, id: u64, request: *const UiRequest) std.json.Stringify.Error!void {
    try json.beginObject();
    try json.objectField("v");
    try json.write(SCHEMA_VERSION);
    try json.objectField("type");
    try json.write("ui_request");
    try json.objectField("id");
    try json.write(id);
    try json.objectField("kind");
    try json.write(@tagName(request.*));
    try json.objectField("request");
    try json.beginObject();
    switch (request.*) {
        .permission => |permission| {
            try json.objectField("tool");
            try json.write(permission.tool);
            try json.objectField("args");
            try json.write(permission.args);
            if (permission.reason) |reason| {
                try json.objectField("reason");
                try json.write(reason);
            }
        },
        .ask_question => |questions| {
            try json.objectField("questions");
            try json.beginArray();
            for (questions) |question| {
                try json.beginObject();
                try json.objectField("question");
                try json.write(question.question);
                try json.objectField("header");
                try json.write(question.header);
                try json.objectField("multi_select");
                try json.write(question.multi);
                try json.objectField("options");
                try json.beginArray();
                for (question.options) |option| {
                    try json.beginObject();
                    try json.objectField("label");
                    try json.write(option.label);
                    try json.objectField("description");
                    try json.write(option.description);
                    try json.objectField("preview");
                    try json.write(option.preview);
                    try json.endObject();
                }
                try json.endArray();
                try json.endObject();
            }
            try json.endArray();
        },
        .custom => |custom| {
            try json.objectField("kind");
            try json.write(custom.kind);
            try json.objectField("payload_json");
            try json.write(custom.payload_json);
        },
    }
    try json.endObject();
    try json.endObject();
}

/// The line that closes UI request `id`, caller-owned.
pub fn writeRequestClosed(allocator: std.mem.Allocator, id: u64, outcome: RequestClosed) error{OutOfMemory}![]u8 {
    return std.fmt.allocPrint(allocator, "{{\"v\":{d},\"type\":\"ui_request_closed\",\"id\":{d},\"outcome\":\"{s}\"}}", .{ SCHEMA_VERSION, id, @tagName(outcome) });
}

/// `writeRequestClosed` with `by`, who gave the answer the request closed on
/// (`answerApprover`), appended under doc/WIRE_PROTOCOL.md §4's additive rule
/// 2 (#446). Null writes exactly `writeRequestClosed`'s line, so a request
/// whose answer named nobody keeps its bytes. Caller-owned.
pub fn writeRequestClosedBy(allocator: std.mem.Allocator, id: u64, outcome: RequestClosed, by: ?[]const u8) error{OutOfMemory}![]u8 {
    const approver = by orelse return writeRequestClosed(allocator, id, outcome);
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    var json: std.json.Stringify = .{ .writer = &out.writer };
    writeRequestClosedTo(&json, id, outcome, approver) catch return error.OutOfMemory;
    return finishLine(allocator, &out);
}

fn writeRequestClosedTo(json: *std.json.Stringify, id: u64, outcome: RequestClosed, approver: []const u8) std.json.Stringify.Error!void {
    try json.beginObject();
    try json.objectField("v");
    try json.write(SCHEMA_VERSION);
    try json.objectField("type");
    try json.write("ui_request_closed");
    try json.objectField("id");
    try json.write(id);
    try json.objectField("outcome");
    try json.write(@tagName(outcome));
    try json.objectField("by");
    try json.write(approver);
    try json.endObject();
}

/// The longest approver (`by`) an answer may name, in bytes.
pub const MAX_APPROVER_BYTES: usize = 256;

pub const ApproverError = error{
    /// `by` is present but is not a JSON string of 1 to `MAX_APPROVER_BYTES`
    /// bytes. A Host refuses such an answer before it is taken, so a request
    /// is never closed on an answer whose approver could not be recorded.
    InvalidApprover,
    OutOfMemory,
};

/// Who gave `json`, an answer to a UI request, as it names them in its
/// optional `by` field (#446), copied into `allocator`. Self-reported and
/// unauthenticated: a Host that needs a verified approver takes it from its
/// own authentication, not from an answer body. Null when it names
/// nobody: no `by`, `"by":null`, or an answer that is not a JSON object
/// (`parseResponse` reads that one as malformed anyway). The answer itself is
/// read by `parseResponse` alone; `by` never changes that reading.
pub fn answerApprover(allocator: std.mem.Allocator, json: []const u8) ApproverError!?[]u8 {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const parsed = json_depth.parseFromSliceLeaky(std.json.Value, arena.allocator(), json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    if (parsed != .object) return null;
    const value = parsed.object.get("by") orelse return null;
    return switch (value) {
        .null => null,
        .string => |name| if (name.len == 0 or name.len > MAX_APPROVER_BYTES)
            error.InvalidApprover
        else
            try allocator.dupe(u8, name),
        else => error.InvalidApprover,
    };
}

/// A `ui_request` line read back: `writeRequest`'s inverse.
pub const Announcement = struct {
    id: u64,
    /// Slices into the arena given to `parseRequest`.
    request: UiRequest,
};

/// Reads a `ui_request` line `writeRequest` wrote, for a Host that keeps an
/// announcement and needs the request again (a suspended request after a
/// restart, #446). Everything is allocated in `arena`, which the caller frees
/// as a whole. A line that is not a v1 `ui_request` is `error.NotARequest`.
pub fn parseRequest(arena: std.mem.Allocator, line: []const u8) error{ NotARequest, OutOfMemory }!Announcement {
    const parsed = json_depth.parseFromSliceLeaky(std.json.Value, arena, line, .{ .allocate = .alloc_always }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.NotARequest,
    };
    if (parsed != .object) return error.NotARequest;
    const object = parsed.object;
    const version = object.get("v") orelse return error.NotARequest;
    if (version != .integer or version.integer != SCHEMA_VERSION) return error.NotARequest;
    const line_type = stringOf(object, "type") orelse return error.NotARequest;
    if (!std.mem.eql(u8, line_type, "ui_request")) return error.NotARequest;
    const id = object.get("id") orelse return error.NotARequest;
    if (id != .integer or id.integer <= 0) return error.NotARequest;
    const kind = std.meta.stringToEnum(std.meta.Tag(UiRequest), stringOf(object, "kind") orelse return error.NotARequest) orelse
        return error.NotARequest;
    const body_value = object.get("request") orelse return error.NotARequest;
    if (body_value != .object) return error.NotARequest;
    const body = body_value.object;
    const request: UiRequest = switch (kind) {
        .permission => .{ .permission = .{
            .tool = stringOf(body, "tool") orelse return error.NotARequest,
            .args = stringOf(body, "args") orelse return error.NotARequest,
        } },
        .custom => .{ .custom = .{
            .kind = stringOf(body, "kind") orelse return error.NotARequest,
            .payload_json = stringOf(body, "payload_json") orelse return error.NotARequest,
        } },
        .ask_question => blk: {
            const list = body.get("questions") orelse return error.NotARequest;
            if (list != .array) return error.NotARequest;
            const questions = try arena.alloc(AskQuestion, list.array.items.len);
            for (list.array.items, questions) |item, *question| {
                if (item != .object) return error.NotARequest;
                const multi = item.object.get("multi_select") orelse return error.NotARequest;
                if (multi != .bool) return error.NotARequest;
                const option_list = item.object.get("options") orelse return error.NotARequest;
                if (option_list != .array) return error.NotARequest;
                const options = try arena.alloc(AskOption, option_list.array.items.len);
                for (option_list.array.items, options) |option_value, *option| {
                    if (option_value != .object) return error.NotARequest;
                    option.* = .{
                        .label = stringOf(option_value.object, "label") orelse return error.NotARequest,
                        .description = stringOf(option_value.object, "description") orelse return error.NotARequest,
                        .preview = stringOf(option_value.object, "preview") orelse return error.NotARequest,
                    };
                }
                question.* = .{
                    .question = stringOf(item.object, "question") orelse return error.NotARequest,
                    .header = stringOf(item.object, "header") orelse return error.NotARequest,
                    .multi = multi.bool,
                    .options = options,
                };
            }
            break :blk .{ .ask_question = questions };
        },
    };
    return .{ .id = @intCast(id.integer), .request = request };
}

fn stringOf(object: std.json.ObjectMap, field: []const u8) ?[]const u8 {
    const value = object.get(field) orelse return null;
    return if (value == .string) value.string else null;
}

/// The line reporting that `request` was not announced because the
/// frontend's declaration excludes it, caller-owned. It takes no request id:
/// nothing is pending and nothing can answer it.
pub fn writeRequestUnavailable(
    allocator: std.mem.Allocator,
    request: *const UiRequest,
    reason: frontend_capabilities.Unavailable,
) error{OutOfMemory}![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    var json: std.json.Stringify = .{ .writer = &out.writer };
    writeRequestUnavailableTo(&json, request, reason) catch return error.OutOfMemory;
    return finishLine(allocator, &out);
}

fn writeRequestUnavailableTo(json: *std.json.Stringify, request: *const UiRequest, reason: frontend_capabilities.Unavailable) std.json.Stringify.Error!void {
    try json.beginObject();
    try json.objectField("v");
    try json.write(SCHEMA_VERSION);
    try json.objectField("type");
    try json.write("ui_request_unavailable");
    try json.objectField("kind");
    try json.write(@tagName(request.*));
    if (request.* == .custom) {
        try json.objectField("custom_kind");
        try json.write(request.custom.kind);
    }
    try json.objectField("reason");
    try json.write(@tagName(reason));
    try json.endObject();
}

// ── Capability frames (doc/WIRE_PROTOCOL.md §2) ──────────────────────────────

/// Why a capability frame was refused; its name is
/// `capabilities_refused.reason`.
pub const RefusalError = error{
    /// Not one JSON object.
    NotAnObject,
    /// Over `capabilities.MAX_FRAME_BYTES`.
    FrameTooLarge,
    /// `v` absent or not `SCHEMA_VERSION`.
    SchemaVersionMismatch,
    /// `type` is not "capabilities".
    NotCapabilities,
    /// `ui_requests` absent, or a list that is not an array of strings of at
    /// most `MAX_NAME_BYTES`.
    InvalidField,
    /// `ui_requests` lists "custom": custom kinds are declared in `custom`.
    CustomInUiRequests,
    /// A `custom` entry is not `<name>@<major>`.
    InvalidCustomKind,
    /// A list is longer than its bound.
    TooManyEntries,
};

pub const DeclareError = RefusalError || error{OutOfMemory};

/// Reads a frontend's capability frame. The Declaration owns its memory (an
/// arena over `gpa`); `json` is only borrowed for the call. Names this core
/// does not know are kept in `ignored_*`, not refused, so a newer frontend
/// is routed by what this core can deliver.
pub fn parseCapabilities(gpa: std.mem.Allocator, json: []const u8) DeclareError!frontend_capabilities.Declaration {
    const caps = frontend_capabilities;
    if (json.len > caps.MAX_FRAME_BYTES) return error.FrameTooLarge;
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    // alloc_always: every string the Declaration keeps is in the arena, never
    // in the caller's buffer.
    const parsed = json_depth.parseFromSliceLeaky(std.json.Value, a, json, .{ .allocate = .alloc_always }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.NotAnObject,
    };
    if (parsed != .object) return error.NotAnObject;
    const object = parsed.object;
    const version = object.get("v") orelse return error.SchemaVersionMismatch;
    if (version != .integer or version.integer != SCHEMA_VERSION) return error.SchemaVersionMismatch;
    const frame_type = object.get("type") orelse return error.NotCapabilities;
    if (frame_type != .string or !std.mem.eql(u8, frame_type.string, "capabilities")) return error.NotCapabilities;

    var named = std.EnumSet(caps.NamedKind).initEmpty();
    var ignored_ui_requests: std.ArrayList([]const u8) = .empty;
    const ui_requests = try stringList(object, "ui_requests", caps.MAX_UI_REQUESTS) orelse return error.InvalidField;
    for (ui_requests) |item| {
        const name = item.string;
        if (std.mem.eql(u8, name, "custom")) return error.CustomInUiRequests;
        if (std.meta.stringToEnum(caps.NamedKind, name)) |kind| {
            named.insert(kind);
        } else try appendDistinct(a, &ignored_ui_requests, name);
    }

    var custom: std.ArrayList([]const u8) = .empty;
    if (try stringList(object, "custom", caps.MAX_CUSTOM_KINDS)) |kinds| {
        for (kinds) |item| {
            if (!caps.isVersionedKind(item.string)) return error.InvalidCustomKind;
            try appendDistinct(a, &custom, item.string);
        }
    }

    var events: ?std.EnumSet(caps.EventTag) = null;
    var ignored_events: std.ArrayList([]const u8) = .empty;
    if (try stringList(object, "events", caps.MAX_EVENTS)) |names| {
        var set = std.EnumSet(caps.EventTag).initEmpty();
        for (names) |item| {
            if (std.meta.stringToEnum(caps.EventTag, item.string)) |tag| {
                set.insert(tag);
            } else try appendDistinct(a, &ignored_events, item.string);
        }
        events = set;
    }

    return .{
        .arena = arena,
        .capabilities = .{
            .named = named,
            .custom = try custom.toOwnedSlice(a),
            .events = events,
        },
        .ignored_ui_requests = try ignored_ui_requests.toOwnedSlice(a),
        .ignored_events = try ignored_events.toOwnedSlice(a),
    };
}

/// The strings of the array at `field`, or null when it is absent or null.
fn stringList(object: std.json.ObjectMap, field: []const u8, max: usize) RefusalError!?[]const std.json.Value {
    const value = object.get(field) orelse return null;
    if (value == .null) return null;
    if (value != .array) return error.InvalidField;
    const items = value.array.items;
    if (items.len > max) return error.TooManyEntries;
    for (items) |item| {
        if (item != .string or item.string.len > frontend_capabilities.MAX_NAME_BYTES) return error.InvalidField;
    }
    return items;
}

fn appendDistinct(a: std.mem.Allocator, list: *std.ArrayList([]const u8), name: []const u8) error{OutOfMemory}!void {
    for (list.items) |seen| {
        if (std.mem.eql(u8, seen, name)) return;
    }
    try list.append(a, name);
}

/// The `capabilities_accepted` line for `declaration`, caller-owned. Named
/// kinds and events are in UiRequest / CoreEvent tag order, custom kinds in
/// the frame's.
pub fn writeCapabilitiesAccepted(allocator: std.mem.Allocator, declaration: *const frontend_capabilities.Declaration) error{OutOfMemory}![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    var json: std.json.Stringify = .{ .writer = &out.writer };
    writeCapabilitiesAcceptedTo(&json, declaration) catch return error.OutOfMemory;
    return finishLine(allocator, &out);
}

fn writeCapabilitiesAcceptedTo(json: *std.json.Stringify, declaration: *const frontend_capabilities.Declaration) std.json.Stringify.Error!void {
    const declared = &declaration.capabilities;
    try json.beginObject();
    try json.objectField("v");
    try json.write(SCHEMA_VERSION);
    try json.objectField("type");
    try json.write("capabilities_accepted");
    try json.objectField("ui_requests");
    try json.beginArray();
    var named = declared.named.iterator();
    while (named.next()) |kind| try json.write(@tagName(kind));
    try json.endArray();
    try json.objectField("custom");
    try json.write(declared.custom);
    try json.objectField("events");
    if (declared.events) |*events| {
        try json.beginArray();
        var tags = events.iterator();
        while (tags.next()) |tag| try json.write(@tagName(tag));
        try json.endArray();
    } else try json.write(null);
    try json.objectField("ignored");
    try json.beginObject();
    try json.objectField("ui_requests");
    try json.write(declaration.ignored_ui_requests);
    try json.objectField("events");
    try json.write(declaration.ignored_events);
    try json.endObject();
    try json.endObject();
}

/// The `capabilities_refused` reply to a frame `parseCapabilities` refused,
/// caller-owned. Its `v` tells a frontend of another version which one this
/// core speaks.
pub fn writeCapabilitiesRefused(allocator: std.mem.Allocator, reason: RefusalError) error{OutOfMemory}![]u8 {
    return std.fmt.allocPrint(allocator, "{{\"v\":{d},\"type\":\"capabilities_refused\",\"reason\":\"{s}\"}}", .{ SCHEMA_VERSION, @errorName(reason) });
}

/// An accepted frame and its `capabilities_accepted` line, both owned by the
/// allocator given to `acceptCapabilities`.
pub const Accepted = struct {
    declaration: frontend_capabilities.Declaration,
    line: []u8,
};

/// Parses a frame and writes its acknowledgement: what a Host installs in its
/// Session's capability slot. On error nothing is left to free.
pub fn acceptCapabilities(gpa: std.mem.Allocator, json: []const u8) DeclareError!Accepted {
    var declaration = try parseCapabilities(gpa, json);
    errdefer declaration.deinit();
    return .{ .declaration = declaration, .line = try writeCapabilitiesAccepted(gpa, &declaration) };
}

pub fn finishLine(allocator: std.mem.Allocator, out: *std.Io.Writer.Allocating) error{OutOfMemory}![]u8 {
    const raw = try out.toOwnedSlice();
    defer allocator.free(raw);
    return util_json.repairJsonUtf8(allocator, raw);
}

pub const CancelError = error{InputAborted} || ui_request.Unanswered;

pub const NoAnswerError = CancelError || error{UiCancelled};

const NoAnswerOutcome = struct {
    err: NoAnswerError,
    recoverable: bool,
};

fn noAnswerOutcome(request: *const UiRequest, why: NoAnswer) NoAnswerOutcome {
    return switch (request.*) {
        .permission => .{
            .err = switch (why) {
                .timed_out => error.UiRequestTimedOut,
                .cancelled => error.UiRequestCancelled,
                .unreadable => error.UiAnswerUnreadable,
            },
            .recoverable = true,
        },
        .ask_question => .{ .err = error.UiCancelled, .recoverable = true },
        .custom => .{ .err = error.InputAborted, .recoverable = false },
    };
}

pub fn noAnswerError(request: *const UiRequest, why: NoAnswer) NoAnswerError {
    return noAnswerOutcome(request, why).err;
}

pub fn isNoAnswerError(request: *const UiRequest, err: anyerror) bool {
    inline for (std.meta.tags(NoAnswer)) |why| {
        const outcome = noAnswerOutcome(request, why);
        if (outcome.recoverable and outcome.err == err) return true;
    }
    return false;
}

/// How a requester fails a request that ended with nobody's answer. Nothing
/// is ever granted. A permission prompt fails with the `Unanswered`
/// error naming `why`, so the gate denies it and tells the model the user did
/// not decline it; a question or a custom UI reports `error.InputAborted`, as
/// Esc does in the terminal.
pub fn cancelResponse(request: *const UiRequest, why: NoAnswer) CancelError {
    return switch (noAnswerError(request, why)) {
        error.UiCancelled => error.InputAborted,
        else => |err| err,
    };
}

pub const ParseError = error{ InputAborted, UiAnswerUnreadable, OutOfMemory };

/// The `ui_request_closed` outcome for a `parseResponse` failure: an answer
/// that could not be read is `malformed`; running out of memory reading it
/// is not the client's fault and closes as `cancelled`.
pub fn closedOnParseError(err: ParseError) RequestClosed {
    return switch (err) {
        error.InputAborted, error.UiAnswerUnreadable => NoAnswer.unreadable.closed(),
        error.OutOfMemory => .cancelled,
    };
}

/// Parses the Host's answer `json` to `request` into `out`. Answer slices
/// (`answers`, `custom`) are owned by `allocator`. Anything malformed fails as
/// `cancelResponse(request, .unreadable)` does and leaves `out` unwritten:
/// `error.UiAnswerUnreadable` for a permission prompt, `error.InputAborted`
/// for a question or a custom UI. The Host closes the request as
/// `closedOnParseError` says, or as `answered` when this returns.
pub fn parseResponse(
    request: *const UiRequest,
    json: []const u8,
    allocator: std.mem.Allocator,
    out: *UiResponse,
) ParseError!void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const parsed = json_depth.parseFromSliceLeaky(std.json.Value, arena.allocator(), json, .{}) catch
        return malformed(request);
    if (parsed != .object) return malformed(request);
    const object = parsed.object;
    if (object.get("v")) |version| {
        if (version != .integer or version.integer != SCHEMA_VERSION) return malformed(request);
    }

    switch (request.*) {
        .permission => {
            const choice = choiceField(object, PermissionChoice) orelse return malformed(request);
            out.* = .{ .permission = choice };
            return;
        },
        .ask_question => |questions| {
            const value = object.get("answers") orelse return malformed(request);
            if (value != .array or value.array.items.len != questions.len) return malformed(request);
            for (value.array.items) |item| {
                if (item != .string) return malformed(request);
            }
            const answers = try allocator.alloc([]const u8, questions.len);
            var filled: usize = 0;
            errdefer {
                for (answers[0..filled]) |answer| allocator.free(answer);
                allocator.free(answers);
            }
            for (value.array.items, 0..) |item, index| {
                answers[index] = try allocator.dupe(u8, item.string);
                filled += 1;
            }
            out.* = .{ .answers = answers };
            return;
        },
        .custom => {
            const result = object.get("result") orelse return malformed(request);
            const raw = json_depth.writeAlloc(allocator, result, .{}) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.JsonNestingTooDeep => return malformed(request),
            };
            defer allocator.free(raw);
            out.* = .{ .custom = try util_json.repairJsonUtf8(allocator, raw) };
            return;
        },
    }
}

fn malformed(request: *const UiRequest) error{ InputAborted, UiAnswerUnreadable } {
    return switch (request.*) {
        .permission => error.UiAnswerUnreadable,
        .ask_question, .custom => error.InputAborted,
    };
}

fn choiceField(object: std.json.ObjectMap, comptime E: type) ?E {
    const value = object.get("choice") orelse return null;
    if (value != .string) return null;
    return std.meta.stringToEnum(E, value.string);
}

test "parseResponse: a Host answer nested 300 levels deep is unreadable and its custom result is never written back" {
    const a = std.testing.allocator;
    const deep = try json_depth.nested(a, "{\"v\":1,\"answers\":[\"yes\"],\"result\":", 300, "}");
    defer a.free(deep);
    var out: UiResponse = undefined;
    const custom: UiRequest = .{ .custom = .{ .kind = "board@1", .payload_json = "{}" } };
    try std.testing.expectError(error.InputAborted, parseResponse(&custom, deep, a, &out));
    const permission: UiRequest = .{ .permission = .{ .tool = "Bash", .args = "{}" } };
    try std.testing.expectError(error.UiAnswerUnreadable, parseResponse(&permission, deep, a, &out));
    try std.testing.expect(try answerApprover(a, deep) == null);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    try std.testing.expectError(error.NotARequest, parseRequest(arena.allocator(), deep));
}
