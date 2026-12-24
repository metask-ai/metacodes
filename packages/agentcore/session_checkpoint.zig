//! AgentCore-owned Session checkpoint envelope and streaming codec.
//!
//! Persistence media, encryption, authenticity and retention remain Host
//! responsibilities. This module owns only the bounded canonical envelope.

const std = @import("std");
const core = @import("core_imports.zig");
const Conversation = core.conversation.Conversation;
const message = core.message;
const SessionId = core.session_id.SessionId;
const ContentId = core.content_id.ContentId;
const content_id_bytes = core.content_id.ENCODED_BYTES;

pub const STATE_SCHEMA_REVISION: u32 = 1;
pub const FULL_STATE_SCHEMA_REVISION: u32 = 2;
const split_schema_revision: u32 = 3;
const Sha256 = std.crypto.hash.sha2.Sha256;

pub const ConversationMode = enum { projected, full };
/// Persisted compatibility marker for the current checkpoint envelope. This is
/// intentionally independent from the public AgentCore API table revision.
pub const CHECKPOINT_COMPATIBILITY_MARKER: u32 = 8;
/// The envelope of a Session with a prompt profile (#184): the marker-8 layout
/// plus a seventh section, the encoded profile, whose length is in header
/// bytes 184..192. A Session without a profile keeps the marker-8 envelope
/// byte for byte, so its checkpoints stay readable by earlier libraries; one
/// with a profile is refused by them as incompatible, never misread.
pub const PROMPT_PROFILE_COMPATIBILITY_MARKER: u32 = 9;
/// The envelope of a Session with a goal (#277): the marker-9 layout - its
/// prompt profile section may be empty - plus an eighth section, the encoded
/// goal (`goal_checkpoint`), whose length is in header bytes 164..168. A
/// Session without a goal keeps the marker-8 or marker-9 envelope byte for
/// byte; one with a goal is refused by earlier libraries as incompatible.
pub const GOAL_COMPATIBILITY_MARKER: u32 = 10;
pub const MESSAGE_EXTENSIONS_COMPATIBILITY_MARKER: u32 = 11;
pub const CONTENT_ID_COMPATIBILITY_MARKER: u32 = 12;
pub const HEADER_BYTES: usize = 192;
pub const DIGEST_BYTES: usize = 32;
pub const MIN_CHECKPOINT_BUDGET: u64 = HEADER_BYTES + DIGEST_BYTES + 1;
pub const ABSOLUTE_MAX_CHECKPOINT_BYTES: u64 = 1024 * 1024 * 1024;
pub const DEFAULT_MAX_SECTION_BYTES: u64 = 256 * 1024 * 1024;
pub const DEFAULT_MAX_STRING_BYTES: u64 = 16 * 1024 * 1024;
pub const DEFAULT_MAX_MESSAGES: u64 = 1_000_000;
pub const DEFAULT_MAX_BLOCKS_PER_MESSAGE: u64 = 4096;
pub const DEFAULT_CHUNK_BYTES: u32 = 64 * 1024;
pub const MAX_CHUNK_BYTES: u32 = 1024 * 1024;

const magic = "METASK-R6-CKPT\x00\x00";
const section_count: u32 = 6;
const prompt_profile_section_count: u32 = 7;
const goal_section_count: u32 = 8;
const content_id_section_count: u32 = 9;
const flag_has_compact_summary: u32 = 1 << 0;
const flag_has_message_extensions: u32 = 1 << 1;
const role_ext_flag: u8 = 0x80;
const ext_flag_unknown_origin: u8 = 1 << 0;
const ext_flag_extra_json: u8 = 1 << 1;
const ext_flag_block_extras: u8 = 1 << 2;
const ext_flag_delivered_images: u8 = 1 << 3;
const ext_flags_mask: u8 = ext_flag_unknown_origin | ext_flag_extra_json | ext_flag_block_extras | ext_flag_delivered_images;

pub const Error = error{
    OutOfMemory,
    InvalidBudget,
    ResourceLimit,
    Corrupt,
    UnsupportedSchema,
    IncompatibleAbi,
    SinkFailed,
    SourceFailed,
};

pub const Limits = struct {
    hard_bytes: u64,
    chunk_bytes: u32 = DEFAULT_CHUNK_BYTES,
    max_section_bytes: u64 = DEFAULT_MAX_SECTION_BYTES,
    max_string_bytes: u64 = DEFAULT_MAX_STRING_BYTES,
    max_messages: u64 = DEFAULT_MAX_MESSAGES,
    max_blocks_per_message: u64 = DEFAULT_MAX_BLOCKS_PER_MESSAGE,

    pub fn validate(self: Limits) Error!void {
        if (self.hard_bytes < MIN_CHECKPOINT_BUDGET or
            self.hard_bytes > ABSOLUTE_MAX_CHECKPOINT_BYTES or
            self.chunk_bytes == 0 or self.chunk_bytes > MAX_CHUNK_BYTES or
            self.max_section_bytes == 0 or
            self.max_section_bytes > ABSOLUTE_MAX_CHECKPOINT_BYTES or
            self.max_string_bytes == 0 or
            self.max_string_bytes > self.max_section_bytes or
            self.max_messages == 0 or self.max_blocks_per_message == 0)
            return error.InvalidBudget;
    }
};

pub const TerminalKind = enum(u32) {
    none = 0,
    run = 1,
    compact = 2,
    budget_exhausted = 3,
    resource_limit = 4,
};

pub const AuthoritySections = struct {
    skill: []const u8 = "",
    permission: []const u8 = "",
    mcp: []const u8 = "",
};

/// All slices are borrowed and must remain immutable for the synchronous
/// export call. No credential, callback, pointer or live handle field exists.
pub const Snapshot = struct {
    session_id: SessionId,
    checkpoint_generation: u64,
    last_run_id: u64,
    last_compact_id: u64,
    terminal_kind: TerminalKind,
    terminal_id: u64,
    model: []const u8,
    conversation: *const Conversation,
    policy_generation: u64 = 0,
    catalog_generation: u64 = 0,
    authority: AuthoritySections = .{},
    /// The encoded prompt profile section (`prompt_checkpoint`); empty when
    /// the Session has no profile.
    prompt_profile: []const u8 = "",
    /// The encoded goal section (`goal_checkpoint`); empty without a goal.
    goal: []const u8 = "",
    content_id: ?ContentId = null,
    conversation_mode: ConversationMode = .projected,
};

pub const Descriptor = struct {
    conversation_mode: ConversationMode = .projected,
    session_id: SessionId,
    checkpoint_generation: u64,
    total_bytes: u64,
    last_run_id: u64,
    last_compact_id: u64,
    terminal_kind: TerminalKind,
    terminal_id: u64,
    policy_generation: u64,
    catalog_generation: u64,
};

pub const SavedMessages = struct {
    messages: MessagePrefix,
    inactive_bytes: u64,
    digest: [32]u8,
};

pub const Decoded = struct {
    saved: ?SavedMessages = null,
    allocator: std.mem.Allocator,
    descriptor: Descriptor,
    model: []u8,
    conversation: Conversation,
    skill_state: []u8,
    permission_state: []u8,
    mcp_state: []u8,
    /// Empty for a marker-8 checkpoint: the Session had no prompt profile.
    prompt_profile: []u8,
    /// Empty below marker 10: the Session had no goal.
    goal: []u8,
    content_id: ?ContentId = null,

    pub fn deinit(self: *Decoded) void {
        self.conversation.deinit();
        self.allocator.free(self.model);
        self.allocator.free(self.skill_state);
        self.allocator.free(self.permission_state);
        self.allocator.free(self.mcp_state);
        self.allocator.free(self.prompt_profile);
        self.allocator.free(self.goal);
        self.* = undefined;
    }
};

pub const Sink = struct {
    ctx: *anyopaque,
    write_fn: *const fn (ctx: *anyopaque, bytes: []const u8) anyerror!void,
};

pub const Source = struct {
    ctx: *anyopaque,
    read_fn: *const fn (ctx: *anyopaque, out: []u8) anyerror!usize,
};

pub const ExportReport = struct {
    generation: u64,
    total_bytes: u64,
    chunk_count: u64,
    digest: [DIGEST_BYTES]u8,
};

pub const Usage = struct {
    total_bytes: u64,
    message_bytes: u64,
    message_count: u64,
};

const Measurement = struct {
    total_bytes: u64,
    message_bytes: u64,
    message_count: u64,
    compact_boundary: u64,
    model_bytes: u64,
    summary_bytes: u64,
    skill_bytes: u64,
    permission_bytes: u64,
    mcp_bytes: u64,
    prompt_bytes: u64,
    goal_bytes: u64,
    flags: u32,
    has_message_extensions: bool = false,
    has_content_id: bool = false,
};

pub fn exportToSink(snapshot: Snapshot, limits: Limits, sink: Sink) Error!ExportReport {
    try limits.validate();
    const measured = try measure(snapshot, limits);
    var header = encodeHeader(snapshot, measured);
    var writer = Writer.init(sink, limits, measured.total_bytes);
    try writePrefix(&writer, &header, snapshot);
    for (snapshotMessages(snapshot)) |item|
        try writeMessage(&writer, item);
    var digest: [DIGEST_BYTES]u8 = undefined;
    writer.hasher.final(&digest);
    try writer.writeDigest(&digest);
    if (writer.written != measured.total_bytes) return error.Corrupt;
    return .{
        .generation = snapshot.checkpoint_generation,
        .total_bytes = measured.total_bytes,
        .chunk_count = writer.chunk_count,
        .digest = digest,
    };
}

fn writePrefix(writer: *Writer, header: *const [HEADER_BYTES]u8, snapshot: Snapshot) Error!void {
    try writer.writeHashed(header);
    try writer.writeHashed(snapshot.model);
    if (snapshot.conversation.compact_summary) |summary|
        try writer.writeHashed(summary);
    try writer.writeHashed(snapshot.authority.skill);
    try writer.writeHashed(snapshot.authority.permission);
    try writer.writeHashed(snapshot.authority.mcp);
    try writer.writeHashed(snapshot.prompt_profile);
    try writer.writeHashed(snapshot.goal);
    if (snapshot.content_id) |id| try writer.writeHashed(&id.encode());
}

pub const MessagePrefix = struct {
    count: usize = 0,
    bytes: u64 = 0,
    hasher: Sha256 = Sha256.init(.{}),
    has_message_extensions: bool = false,
    delivered_images: u64 = 0,
};

pub const Increment = struct {
    report: ExportReport,
    messages: MessagePrefix,
};

pub fn exportIncrement(snapshot: Snapshot, limits: Limits, prefix_sink: Sink, message_sink: Sink, saved: MessagePrefix) Error!Increment {
    try limits.validate();
    const measured = try measureWithPrefix(snapshot, limits, saved);
    var header = encodeHeader(snapshot, measured);
    putInt(&header, 16, u32, split_schema_revision);
    var writer = Writer.init(prefix_sink, limits, measured.total_bytes);
    try writePrefix(&writer, &header, snapshot);
    var metadata_hash = writer.hasher;
    writer.hasher = saved.hasher;
    writer.sink = message_sink;
    writer.written += saved.bytes;
    const messages = snapshotMessages(snapshot);
    for (messages[saved.count..]) |item| try writeMessage(&writer, item);
    if (writer.written != measured.total_bytes - DIGEST_BYTES) return error.Corrupt;
    var message_hash = writer.hasher;
    metadata_hash.update(&message_hash.finalResult());
    return .{
        .messages = .{
            .count = messages.len,
            .bytes = measured.message_bytes,
            .hasher = writer.hasher,
            .has_message_extensions = measured.has_message_extensions,
            .delivered_images = deliveredImagesFingerprint(messages),
        },
        .report = .{ .generation = snapshot.checkpoint_generation, .total_bytes = measured.total_bytes, .chunk_count = writer.chunk_count, .digest = metadata_hash.finalResult() },
    };
}

/// Measure the exact canonical checkpoint representation without touching a
/// Host sink. Admission code uses this to preserve the durable-state invariant
/// before accepting another state change.
pub fn measureSnapshot(snapshot: Snapshot, limits: Limits) Error!Usage {
    const measured = try measure(snapshot, limits);
    return .{
        .total_bytes = measured.total_bytes,
        .message_bytes = measured.message_bytes,
        .message_count = measured.message_count,
    };
}

/// Exact encoded delta for one Message containing one text block. Text Runs
/// reserve their pre-admission root record through this; multimodal Runs use
/// `encodedUserPartsMessageBytes`.
pub fn encodedTextMessageBytes(bytes: []const u8) Error!u64 {
    if (!std.unicode.utf8ValidateSlice(bytes)) return error.Corrupt;
    return checkedAdd(14, bytes.len);
}

/// Exact encoded delta for one user Message built from ordered text/image
/// parts, matching `measureMessage` byte for byte: 1 role byte + 4 count
/// bytes, then per block one tag byte plus 8-byte-length-prefixed strings
/// (text, or media_type then base64 data).
pub fn encodedUserPartsMessageBytes(parts: []const message.UserContentPart) Error!u64 {
    if (parts.len == 0) return error.Corrupt;
    var size: u64 = 1 + 4;
    for (parts) |part| {
        size = try checkedAdd(size, 1);
        switch (part) {
            .text => |bytes| {
                if (!std.unicode.utf8ValidateSlice(bytes)) return error.Corrupt;
                size = try checkedAdd(try checkedAdd(size, 8), bytes.len);
            },
            .image => |image| {
                if (!std.unicode.utf8ValidateSlice(image.media_type) or
                    !std.unicode.utf8ValidateSlice(image.data))
                    return error.Corrupt;
                size = try checkedAdd(try checkedAdd(size, 8), image.media_type.len);
                size = try checkedAdd(try checkedAdd(size, 8), image.data.len);
            },
        }
    }
    return size;
}

pub const SINGLE_IMAGE_DELIVERY_TRAILER_BYTES: u64 = 1 + 4 + 4;

pub fn userPartsDeliveryTrailerBytes(parts: []const message.UserContentPart) Error!u64 {
    var images: u64 = 0;
    for (parts) |part| {
        if (part == .image) images = try checkedAdd(images, 1);
    }
    if (images == 0) return 0;
    const indices = std.math.mul(u64, 4, images) catch return error.ResourceLimit;
    return checkedAdd(5, indices);
}

pub fn pendingImageDeliveryBytes(conversation: *const Conversation) Error!u64 {
    var total: u64 = 0;
    for (conversation.activeMessages()) |item| {
        total = try checkedAdd(total, try pendingMessageDeliveryBytes(item));
    }
    return total;
}

fn pendingMessageDeliveryBytes(item: message.Message) Error!u64 {
    var already_delivered: u64 = 0;
    var undelivered: u64 = 0;
    for (item.blocks) |block| {
        switch (block) {
            .image => {
                if (item.delivered) {
                    already_delivered += 1;
                } else {
                    undelivered += 1;
                }
            },
            .tool_result => |result| {
                if (!isImageResult(result)) continue;
                if (result.delivered) {
                    already_delivered += 1;
                } else {
                    undelivered += 1;
                }
            },
            else => {},
        }
    }
    if (undelivered == 0) return 0;
    const had_other_trailer = item.unknown_origin.len > 0 or
        item.extra_json.len > 0 or
        item.block_extras.len > 0;
    var delta: u64 = 0;
    if (!had_other_trailer and already_delivered == 0) delta = try checkedAdd(delta, 1);
    if (already_delivered == 0) delta = try checkedAdd(delta, 4);
    const indices = std.math.mul(u64, 4, undelivered) catch return error.ResourceLimit;
    return checkedAdd(delta, indices);
}

pub fn decodeFromSource(
    allocator: std.mem.Allocator,
    source: Source,
    limits: Limits,
) Error!Decoded {
    try limits.validate();
    var reader = Reader.init(source, limits);
    var header: [HEADER_BYTES]u8 = undefined;
    try reader.readHashed(&header);
    const parsed = try parseHeader(&header, limits);
    reader.expected_total = parsed.measurement.total_bytes;

    const model = try reader.readOwned(
        allocator,
        parsed.measurement.model_bytes,
        parsed.payload_end,
    );
    errdefer allocator.free(model);
    if (model.len == 0 or !std.unicode.utf8ValidateSlice(model))
        return error.Corrupt;
    const summary = if ((parsed.measurement.flags & flag_has_compact_summary) != 0)
        try reader.readOwned(
            allocator,
            parsed.measurement.summary_bytes,
            parsed.payload_end,
        )
    else
        null;
    defer if (summary) |bytes| allocator.free(bytes);
    if (summary) |bytes| if (!std.unicode.utf8ValidateSlice(bytes))
        return error.Corrupt;

    const skill_state = try reader.readOwned(
        allocator,
        parsed.measurement.skill_bytes,
        parsed.payload_end,
    );
    errdefer allocator.free(skill_state);
    const permission_state = try reader.readOwned(
        allocator,
        parsed.measurement.permission_bytes,
        parsed.payload_end,
    );
    errdefer allocator.free(permission_state);
    const mcp_state = try reader.readOwned(
        allocator,
        parsed.measurement.mcp_bytes,
        parsed.payload_end,
    );
    errdefer allocator.free(mcp_state);
    const prompt_profile = try reader.readOwned(
        allocator,
        parsed.measurement.prompt_bytes,
        parsed.payload_end,
    );
    errdefer allocator.free(prompt_profile);
    const goal = try reader.readOwned(
        allocator,
        parsed.measurement.goal_bytes,
        parsed.payload_end,
    );
    errdefer allocator.free(goal);
    const saved_content_id: ?ContentId = if (parsed.measurement.has_content_id) id: {
        var encoded: [content_id_bytes]u8 = undefined;
        try reader.readHashed(&encoded);
        break :id ContentId.decode(&encoded) orelse return error.Corrupt;
    } else null;

    const split = getInt(&header, 16, u32) == split_schema_revision;
    var metadata_hash = reader.hasher;
    if (split) reader.hasher = Sha256.init(.{});
    var conversation = Conversation.init(allocator);
    errdefer conversation.deinit();
    if (parsed.descriptor.conversation_mode == .projected) {
        if (summary) |bytes| try conversation.appendText(.assistant, bytes);
    }
    const message_start = reader.position;
    var inactive_bytes: u64 = 0;
    var message_index: u64 = 0;
    while (message_index < parsed.measurement.message_count) : (message_index += 1) {
        const item = try readMessage(
            &reader,
            allocator,
            parsed.messages_end,
            limits,
            parsed.measurement.has_message_extensions,
        );
        if (message_index + 1 == parsed.measurement.compact_boundary) inactive_bytes = reader.position - message_start;
        conversation.append(item) catch |err| switch (err) {
            error.OutOfMemory => {
                item.deinit(allocator);
                return error.OutOfMemory;
            },
        };
    }
    if (reader.position != parsed.messages_end) return error.Corrupt;
    if (parsed.measurement.has_message_extensions and !reader.message_extensions_seen) return error.Corrupt;
    if (parsed.descriptor.conversation_mode == .full)
        try conversation.restoreCompactState(@intCast(parsed.measurement.compact_boundary), summary);

    var expected_digest: [DIGEST_BYTES]u8 = undefined;
    const message_hasher = reader.hasher;
    reader.hasher.final(&expected_digest);
    if (split) {
        metadata_hash.update(&expected_digest);
        metadata_hash.final(&expected_digest);
    }
    var actual_digest: [DIGEST_BYTES]u8 = undefined;
    try reader.readUnhashed(&actual_digest);
    if (!std.mem.eql(u8, &expected_digest, &actual_digest))
        return error.Corrupt;
    var trailing: [1]u8 = undefined;
    const extra = source.read_fn(source.ctx, &trailing) catch
        return error.SourceFailed;
    if (extra != 0) return error.Corrupt;
    if (reader.position != parsed.measurement.total_bytes)
        return error.Corrupt;
    // Every byte has been hashed and the digest verified: the file is intact.
    // Only now may a withdrawn revision-16 document block (tag 7) turn the
    // result into "unsupported schema"; any earlier, the same answer could have
    // masked corruption. The decoded state is released by the errdefer chain.
    if (reader.withdrawn_blocks != 0) return error.UnsupportedSchema;

    return .{
        .allocator = allocator,
        .descriptor = parsed.descriptor,
        .saved = if (split) .{
            .messages = .{
                .count = conversation.len(),
                .bytes = parsed.measurement.message_bytes,
                .hasher = message_hasher,
                .has_message_extensions = parsed.measurement.has_message_extensions,
                .delivered_images = deliveredImagesFingerprint(conversation.messages.items),
            },
            .inactive_bytes = inactive_bytes,
            .digest = actual_digest,
        } else null,
        .model = model,
        .conversation = conversation,
        .skill_state = skill_state,
        .permission_state = permission_state,
        .mcp_state = mcp_state,
        .prompt_profile = prompt_profile,
        .goal = goal,
        .content_id = saved_content_id,
    };
}

fn snapshotMessages(snapshot: Snapshot) []const message.Message {
    return switch (snapshot.conversation_mode) {
        .projected => snapshot.conversation.activeMessages(),
        .full => snapshot.conversation.messages.items,
    };
}

fn measure(snapshot: Snapshot, limits: Limits) Error!Measurement {
    return measureWithPrefix(snapshot, limits, .{});
}

fn measureWithPrefix(snapshot: Snapshot, limits: Limits, saved: MessagePrefix) Error!Measurement {
    if (snapshot.checkpoint_generation == 0 or snapshot.model.len == 0 or
        !std.unicode.utf8ValidateSlice(snapshot.model))
        return error.Corrupt;
    try validateTerminal(snapshot);
    const model_bytes = try boundedLength(snapshot.model, limits);
    const summary_bytes = if (snapshot.conversation.compact_summary) |summary| blk: {
        if (!std.unicode.utf8ValidateSlice(summary)) return error.Corrupt;
        break :blk try boundedLength(summary, limits);
    } else 0;
    const skill_bytes = try boundedSection(snapshot.authority.skill, limits);
    const permission_bytes = try boundedSection(snapshot.authority.permission, limits);
    const mcp_bytes = try boundedSection(snapshot.authority.mcp, limits);
    const prompt_bytes = try boundedSection(snapshot.prompt_profile, limits);
    const goal_bytes = try boundedSection(snapshot.goal, limits);
    // Its length lives in the header's four spare bytes.
    if (goal_bytes > std.math.maxInt(u32)) return error.ResourceLimit;
    const active_messages = snapshotMessages(snapshot);
    const message_count: u64 = @intCast(active_messages.len);
    const restored_message_count = try checkedAdd(
        message_count,
        @intFromBool(snapshot.conversation_mode == .projected and snapshot.conversation.compact_summary != null),
    );
    if (restored_message_count > limits.max_messages) return error.ResourceLimit;
    const compact_boundary: u64 = if (snapshot.conversation_mode == .full) snapshot.conversation.compact_boundary else 0;
    if (compact_boundary > message_count) return error.Corrupt;
    if (saved.count > active_messages.len) return error.Corrupt;
    var message_bytes = saved.bytes;
    var has_message_extensions = saved.has_message_extensions;
    for (active_messages[saved.count..]) |item| {
        if (messageHasExtensions(item)) has_message_extensions = true;
        message_bytes = try checkedAdd(message_bytes, try measureMessage(item, limits));
    }
    if (message_bytes > limits.max_section_bytes) return error.ResourceLimit;
    var payload_bytes = try checkedAdd(model_bytes, summary_bytes);
    payload_bytes = try checkedAdd(payload_bytes, skill_bytes);
    payload_bytes = try checkedAdd(payload_bytes, permission_bytes);
    payload_bytes = try checkedAdd(payload_bytes, mcp_bytes);
    payload_bytes = try checkedAdd(payload_bytes, prompt_bytes);
    payload_bytes = try checkedAdd(payload_bytes, goal_bytes);
    if (snapshot.content_id != null) payload_bytes = try checkedAdd(payload_bytes, content_id_bytes);
    payload_bytes = try checkedAdd(payload_bytes, message_bytes);
    var total_bytes = try checkedAdd(HEADER_BYTES, payload_bytes);
    total_bytes = try checkedAdd(total_bytes, DIGEST_BYTES);
    if (total_bytes > limits.hard_bytes or
        total_bytes > ABSOLUTE_MAX_CHECKPOINT_BYTES)
        return error.ResourceLimit;
    return .{
        .total_bytes = total_bytes,
        .message_bytes = message_bytes,
        .message_count = message_count,
        .compact_boundary = compact_boundary,
        .model_bytes = model_bytes,
        .summary_bytes = summary_bytes,
        .skill_bytes = skill_bytes,
        .permission_bytes = permission_bytes,
        .mcp_bytes = mcp_bytes,
        .prompt_bytes = prompt_bytes,
        .goal_bytes = goal_bytes,
        .flags = if (snapshot.conversation.compact_summary != null)
            flag_has_compact_summary
        else
            0,
        .has_message_extensions = has_message_extensions,
        .has_content_id = snapshot.content_id != null,
    };
}

fn validateTerminal(snapshot: Snapshot) Error!void {
    try validateTerminalFields(
        snapshot.terminal_kind,
        snapshot.terminal_id,
        snapshot.last_run_id,
        snapshot.last_compact_id,
    );
}

fn validateTerminalFields(
    terminal_kind: TerminalKind,
    terminal_id: u64,
    last_run_id: u64,
    last_compact_id: u64,
) Error!void {
    switch (terminal_kind) {
        .none => if (terminal_id != 0 or last_run_id != 0 or
            last_compact_id != 0) return error.Corrupt,
        .run => if (terminal_id == 0 or
            terminal_id != last_run_id) return error.Corrupt,
        .compact => if (terminal_id == 0 or
            terminal_id != last_compact_id) return error.Corrupt,
        .budget_exhausted, .resource_limit => if (terminal_id == 0 or
            terminal_id != last_run_id) return error.Corrupt,
    }
}

fn boundedLength(bytes: []const u8, limits: Limits) Error!u64 {
    const value: u64 = @intCast(bytes.len);
    if (value > limits.max_string_bytes) return error.ResourceLimit;
    return value;
}

fn boundedSection(bytes: []const u8, limits: Limits) Error!u64 {
    const value: u64 = @intCast(bytes.len);
    if (value > limits.max_section_bytes) return error.ResourceLimit;
    return value;
}

fn messageNeedsTrailer(item: message.Message) bool {
    return item.unknown_origin.len > 0 or
        item.extra_json.len > 0 or
        item.block_extras.len > 0 or
        deliveredImageCount(item) != 0;
}

fn isImageResult(result: message.ToolResult) bool {
    return core.json.extractImageResult(result.content) != null;
}

fn isDeliveredImage(item: message.Message, block: message.Block) bool {
    return switch (block) {
        .image => item.delivered,
        .tool_result => |result| result.delivered and isImageResult(result),
        else => false,
    };
}

fn deliveredImageCount(item: message.Message) usize {
    var count: usize = 0;
    for (item.blocks) |block| count += @intFromBool(isDeliveredImage(item, block));
    return count;
}

pub fn deliveredImagesFingerprint(messages: []const message.Message) u64 {
    var hasher = std.hash.Wyhash.init(0);
    var any = false;
    for (messages, 0..) |item, message_index| for (item.blocks, 0..) |block, block_index| {
        if (!isDeliveredImage(item, block)) continue;
        any = true;
        hasher.update(std.mem.asBytes(&@as(u64, message_index)));
        hasher.update(std.mem.asBytes(&@as(u64, block_index)));
    };
    return if (any) hasher.final() | 1 else 0;
}

pub fn prefixDeliveryCurrent(snapshot: Snapshot, saved: MessagePrefix) bool {
    const messages = snapshotMessages(snapshot);
    if (saved.count > messages.len) return false;
    return saved.delivered_images == deliveredImagesFingerprint(messages[0..saved.count]);
}

fn messageHasExtensions(item: message.Message) bool {
    if (messageNeedsTrailer(item)) return true;
    for (item.blocks) |block| {
        if (block == .unknown) return true;
    }
    return false;
}

fn measureMessage(item: message.Message, limits: Limits) Error!u64 {
    const block_count: u64 = @intCast(item.blocks.len);
    if (block_count > limits.max_blocks_per_message) return error.ResourceLimit;
    var size: u64 = 1 + 4;
    for (item.blocks) |block| {
        size = try checkedAdd(size, 1);
        switch (block) {
            .text, .thinking => |bytes| {
                if (!std.unicode.utf8ValidateSlice(bytes)) return error.Corrupt;
                size = try addEncodedString(size, bytes, limits);
            },
            .tool_use => |tool| {
                if (!std.unicode.utf8ValidateSlice(tool.id) or
                    !std.unicode.utf8ValidateSlice(tool.name) or
                    !std.unicode.utf8ValidateSlice(tool.input))
                    return error.Corrupt;
                size = try addEncodedString(size, tool.id, limits);
                size = try addEncodedString(size, tool.name, limits);
                size = try addEncodedString(size, tool.input, limits);
            },
            .tool_result => |result| {
                if (!std.unicode.utf8ValidateSlice(result.tool_use_id) or
                    !std.unicode.utf8ValidateSlice(result.content))
                    return error.Corrupt;
                size = try addEncodedString(size, result.tool_use_id, limits);
                size = try addEncodedString(size, result.content, limits);
                size = try checkedAdd(size, 1);
            },
            .image => |image| {
                // 载荷是 base64(UTF-8 安全),复用字符串编码通道;原始图像字节绝不入 envelope。
                if (!std.unicode.utf8ValidateSlice(image.media_type) or
                    !std.unicode.utf8ValidateSlice(image.data))
                    return error.Corrupt;
                size = try addEncodedString(size, image.media_type, limits);
                size = try addEncodedString(size, image.data, limits);
            },
            .reasoning_item => |reasoning| {
                // Provider-private continuation JSON (UTF-8 by construction:
                // it is the server's own wire text) plus the model it belongs
                // to. Restored verbatim so a resumed Run can replay it.
                if (!std.unicode.utf8ValidateSlice(reasoning.model) or
                    !std.unicode.utf8ValidateSlice(reasoning.json))
                    return error.Corrupt;
                size = try addEncodedString(size, reasoning.model, limits);
                size = try addEncodedString(size, reasoning.json, limits);
            },
            .unknown => |bytes| {
                if (!std.unicode.utf8ValidateSlice(bytes)) return error.Corrupt;
                size = try addEncodedString(size, bytes, limits);
            },
        }
    }
    if (messageNeedsTrailer(item)) {
        size = try checkedAdd(size, 1);
        if (item.unknown_origin.len > 0) {
            if (!std.unicode.utf8ValidateSlice(item.unknown_origin)) return error.Corrupt;
            size = try addEncodedString(size, item.unknown_origin, limits);
        }
        if (item.extra_json.len > 0) {
            if (!std.unicode.utf8ValidateSlice(item.extra_json)) return error.Corrupt;
            size = try addEncodedString(size, item.extra_json, limits);
        }
        if (item.block_extras.len > 0) {
            if (item.block_extras.len > item.blocks.len) return error.Corrupt;
            size = try checkedAdd(size, 4);
            var prev_index: ?usize = null;
            for (item.block_extras) |be| {
                if (be.block_index >= item.blocks.len or be.extra_json.len == 0) return error.Corrupt;
                if (prev_index) |prev| if (be.block_index <= prev) return error.Corrupt;
                prev_index = be.block_index;
                if (!std.unicode.utf8ValidateSlice(be.extra_json)) return error.Corrupt;
                size = try checkedAdd(size, 4);
                size = try addEncodedString(size, be.extra_json, limits);
            }
        }
        const delivered = deliveredImageCount(item);
        if (delivered != 0) size = try checkedAdd(size, 4 + 4 * @as(u64, delivered));
    }
    return size;
}

fn addEncodedString(base: u64, bytes: []const u8, limits: Limits) Error!u64 {
    const length = try boundedLength(bytes, limits);
    return checkedAdd(try checkedAdd(base, 8), length);
}

fn encodeHeader(snapshot: Snapshot, measured: Measurement) [HEADER_BYTES]u8 {
    var out = [_]u8{0} ** HEADER_BYTES;
    @memcpy(out[0..magic.len], magic);
    putInt(&out, 16, u32, if (snapshot.conversation_mode == .full) FULL_STATE_SCHEMA_REVISION else STATE_SCHEMA_REVISION);
    const has_prompt_profile = measured.prompt_bytes != 0;
    const has_goal = measured.goal_bytes != 0;
    const has_message_extensions = measured.has_message_extensions;
    putInt(&out, 20, u32, if (measured.has_content_id)
        CONTENT_ID_COMPATIBILITY_MARKER
    else if (has_message_extensions)
        MESSAGE_EXTENSIONS_COMPATIBILITY_MARKER
    else if (has_goal)
        GOAL_COMPATIBILITY_MARKER
    else if (has_prompt_profile)
        PROMPT_PROFILE_COMPATIBILITY_MARKER
    else
        CHECKPOINT_COMPATIBILITY_MARKER);
    putInt(&out, 24, u32, measured.flags | if (measured.has_content_id and has_message_extensions) flag_has_message_extensions else 0);
    putInt(&out, 28, u32, if (measured.has_content_id)
        content_id_section_count
    else if (has_message_extensions or has_goal)
        goal_section_count
    else if (has_prompt_profile)
        prompt_profile_section_count
    else
        section_count);
    putInt(&out, 32, u64, snapshot.checkpoint_generation);
    putInt(&out, 40, u64, snapshot.last_run_id);
    putInt(&out, 48, u64, snapshot.last_compact_id);
    putInt(&out, 56, u64, snapshot.terminal_id);
    putInt(&out, 64, u64, measured.total_bytes);
    putInt(&out, 72, u64, measured.message_bytes);
    putInt(&out, 80, u64, measured.message_count);
    putInt(&out, 88, u64, measured.compact_boundary);
    putInt(&out, 96, u64, measured.model_bytes);
    putInt(&out, 104, u64, measured.summary_bytes);
    putInt(&out, 112, u64, measured.skill_bytes);
    putInt(&out, 120, u64, measured.permission_bytes);
    putInt(&out, 128, u64, measured.mcp_bytes);
    @memcpy(out[136..160], snapshot.session_id.asSlice());
    putInt(&out, 160, u32, @intFromEnum(snapshot.terminal_kind));
    putInt(&out, 164, u32, @intCast(measured.goal_bytes));
    putInt(&out, 168, u64, snapshot.policy_generation);
    putInt(&out, 176, u64, snapshot.catalog_generation);
    putInt(&out, 184, u64, measured.prompt_bytes);
    return out;
}

const ParsedHeader = struct {
    descriptor: Descriptor,
    measurement: Measurement,
    messages_end: u64,
    payload_end: u64,
};

fn parseHeader(header: *const [HEADER_BYTES]u8, limits: Limits) Error!ParsedHeader {
    if (!std.mem.eql(u8, header[0..magic.len], magic)) return error.Corrupt;
    const conversation_mode: ConversationMode = switch (getInt(header, 16, u32)) {
        STATE_SCHEMA_REVISION => .projected,
        FULL_STATE_SCHEMA_REVISION, split_schema_revision => .full,
        else => return error.UnsupportedSchema,
    };
    const marker = getInt(header, 20, u32);
    switch (marker) {
        CHECKPOINT_COMPATIBILITY_MARKER,
        PROMPT_PROFILE_COMPATIBILITY_MARKER,
        GOAL_COMPATIBILITY_MARKER,
        MESSAGE_EXTENSIONS_COMPATIBILITY_MARKER,
        CONTENT_ID_COMPATIBILITY_MARKER,
        => {},
        else => return error.IncompatibleAbi,
    }
    const flags = getInt(header, 24, u32);
    const prompt_bytes = getInt(header, 184, u64);
    const goal_bytes: u64 = getInt(header, 164, u32);
    const expected_sections: u32 = switch (marker) {
        CHECKPOINT_COMPATIBILITY_MARKER => section_count,
        PROMPT_PROFILE_COMPATIBILITY_MARKER => prompt_profile_section_count,
        CONTENT_ID_COMPATIBILITY_MARKER => content_id_section_count,
        else => goal_section_count,
    };
    const has_content_id = marker == CONTENT_ID_COMPATIBILITY_MARKER;
    const known_flags = flag_has_compact_summary | if (has_content_id) flag_has_message_extensions else 0;
    if ((flags & ~known_flags) != 0 or
        getInt(header, 28, u32) != expected_sections or
        (marker == PROMPT_PROFILE_COMPATIBILITY_MARKER and prompt_bytes == 0) or
        (marker == CHECKPOINT_COMPATIBILITY_MARKER and prompt_bytes != 0) or
        ((marker == CHECKPOINT_COMPATIBILITY_MARKER or marker == PROMPT_PROFILE_COMPATIBILITY_MARKER) and goal_bytes != 0) or
        (marker == GOAL_COMPATIBILITY_MARKER and goal_bytes == 0))
        return error.Corrupt;
    const total_bytes = getInt(header, 64, u64);
    const message_bytes = getInt(header, 72, u64);
    const message_count = getInt(header, 80, u64);
    const compact_boundary = getInt(header, 88, u64);
    const model_bytes = getInt(header, 96, u64);
    const summary_bytes = getInt(header, 104, u64);
    const skill_bytes = getInt(header, 112, u64);
    const permission_bytes = getInt(header, 120, u64);
    const mcp_bytes = getInt(header, 128, u64);
    const restored_message_count = try checkedAdd(
        message_count,
        @intFromBool(conversation_mode == .projected and (flags & flag_has_compact_summary) != 0),
    );
    if (total_bytes < HEADER_BYTES + DIGEST_BYTES or
        (conversation_mode == .projected and compact_boundary != 0) or compact_boundary > message_count or model_bytes == 0 or
        ((flags & flag_has_compact_summary) == 0 and summary_bytes != 0))
        return error.Corrupt;
    if (total_bytes > limits.hard_bytes or
        total_bytes > ABSOLUTE_MAX_CHECKPOINT_BYTES or
        message_bytes > limits.max_section_bytes or
        restored_message_count > limits.max_messages or
        model_bytes > limits.max_string_bytes or
        summary_bytes > limits.max_string_bytes or
        skill_bytes > limits.max_section_bytes or
        permission_bytes > limits.max_section_bytes or
        mcp_bytes > limits.max_section_bytes or
        prompt_bytes > limits.max_section_bytes or
        goal_bytes > limits.max_section_bytes)
        return error.ResourceLimit;
    var payload_bytes = try checkedAdd(model_bytes, summary_bytes);
    payload_bytes = try checkedAdd(payload_bytes, skill_bytes);
    payload_bytes = try checkedAdd(payload_bytes, permission_bytes);
    payload_bytes = try checkedAdd(payload_bytes, mcp_bytes);
    payload_bytes = try checkedAdd(payload_bytes, prompt_bytes);
    payload_bytes = try checkedAdd(payload_bytes, goal_bytes);
    if (has_content_id) payload_bytes = try checkedAdd(payload_bytes, content_id_bytes);
    payload_bytes = try checkedAdd(payload_bytes, message_bytes);
    const expected_total = try checkedAdd(
        try checkedAdd(HEADER_BYTES, payload_bytes),
        DIGEST_BYTES,
    );
    if (expected_total != total_bytes) return error.Corrupt;
    const session_id = SessionId.fromSlice(header[136..160]) orelse
        return error.Corrupt;
    const terminal_kind: TerminalKind = switch (getInt(header, 160, u32)) {
        0 => .none,
        1 => .run,
        2 => .compact,
        3 => .budget_exhausted,
        4 => .resource_limit,
        else => return error.Corrupt,
    };
    const descriptor = Descriptor{
        .conversation_mode = conversation_mode,
        .session_id = session_id,
        .checkpoint_generation = getInt(header, 32, u64),
        .total_bytes = total_bytes,
        .last_run_id = getInt(header, 40, u64),
        .last_compact_id = getInt(header, 48, u64),
        .terminal_id = getInt(header, 56, u64),
        .terminal_kind = terminal_kind,
        .policy_generation = getInt(header, 168, u64),
        .catalog_generation = getInt(header, 176, u64),
    };
    if (descriptor.checkpoint_generation == 0) return error.Corrupt;
    try validateTerminalFields(
        descriptor.terminal_kind,
        descriptor.terminal_id,
        descriptor.last_run_id,
        descriptor.last_compact_id,
    );
    const messages_end = total_bytes - DIGEST_BYTES;
    return .{
        .descriptor = descriptor,
        .measurement = .{
            .total_bytes = total_bytes,
            .message_bytes = message_bytes,
            .message_count = message_count,
            .compact_boundary = compact_boundary,
            .model_bytes = model_bytes,
            .summary_bytes = summary_bytes,
            .skill_bytes = skill_bytes,
            .permission_bytes = permission_bytes,
            .mcp_bytes = mcp_bytes,
            .prompt_bytes = prompt_bytes,
            .goal_bytes = goal_bytes,
            .flags = flags,
            .has_message_extensions = marker == MESSAGE_EXTENSIONS_COMPATIBILITY_MARKER or (flags & flag_has_message_extensions) != 0,
            .has_content_id = has_content_id,
        },
        .messages_end = messages_end,
        .payload_end = messages_end,
    };
}

const Writer = struct {
    sink: Sink,
    limits: Limits,
    expected_total: u64,
    written: u64 = 0,
    chunk_count: u64 = 0,
    hasher: std.crypto.hash.sha2.Sha256,

    fn init(sink: Sink, limits: Limits, expected_total: u64) Writer {
        return .{
            .sink = sink,
            .limits = limits,
            .expected_total = expected_total,
            .hasher = std.crypto.hash.sha2.Sha256.init(.{}),
        };
    }

    fn writeHashed(self: *Writer, bytes: []const u8) Error!void {
        try self.write(bytes, true);
    }

    fn writeDigest(self: *Writer, digest: *const [DIGEST_BYTES]u8) Error!void {
        try self.write(digest, false);
    }

    fn write(self: *Writer, bytes: []const u8, hash: bool) Error!void {
        var offset: usize = 0;
        while (offset < bytes.len) {
            const count = @min(
                bytes.len - offset,
                @as(usize, @intCast(self.limits.chunk_bytes)),
            );
            const part = bytes[offset..][0..count];
            const next = try checkedAdd(self.written, part.len);
            if (next > self.expected_total or next > self.limits.hard_bytes)
                return error.ResourceLimit;
            if (hash) self.hasher.update(part);
            self.sink.write_fn(self.sink.ctx, part) catch
                return error.SinkFailed;
            self.written = next;
            self.chunk_count = try checkedAdd(self.chunk_count, 1);
            offset += count;
        }
    }
};

const Reader = struct {
    source: Source,
    limits: Limits,
    expected_total: u64 = ABSOLUTE_MAX_CHECKPOINT_BYTES,
    position: u64 = 0,
    hasher: std.crypto.hash.sha2.Sha256,
    /// Revision-16 document blocks (tag 7) stepped over so far. Their schema
    /// verdict is delivered by `decodeFromSource` only after the digest verifies.
    withdrawn_blocks: u64 = 0,
    message_extensions_seen: bool = false,

    fn init(source: Source, limits: Limits) Reader {
        return .{
            .source = source,
            .limits = limits,
            .hasher = std.crypto.hash.sha2.Sha256.init(.{}),
        };
    }

    fn readHashed(self: *Reader, out: []u8) Error!void {
        try self.read(out, true);
    }

    fn readUnhashed(self: *Reader, out: []u8) Error!void {
        try self.read(out, false);
    }

    fn read(self: *Reader, out: []u8, hash: bool) Error!void {
        const next = try checkedAdd(self.position, out.len);
        if (next > self.expected_total or next > self.limits.hard_bytes)
            return error.ResourceLimit;
        var offset: usize = 0;
        while (offset < out.len) {
            const read_count = self.source.read_fn(
                self.source.ctx,
                out[offset..],
            ) catch return error.SourceFailed;
            if (read_count == 0 or read_count > out.len - offset)
                return error.Corrupt;
            if (hash) self.hasher.update(out[offset..][0..read_count]);
            offset += read_count;
        }
        self.position = next;
    }

    fn readOwned(
        self: *Reader,
        allocator: std.mem.Allocator,
        length: u64,
        section_end: u64,
    ) Error![]u8 {
        const next = try checkedAdd(self.position, length);
        if (next > section_end) return error.Corrupt;
        const count = std.math.cast(usize, length) orelse
            return error.ResourceLimit;
        const out = allocator.alloc(u8, count) catch return error.OutOfMemory;
        errdefer allocator.free(out);
        try self.readHashed(out);
        return out;
    }
};

pub fn representableEqual(a: []const message.Message, b: []const message.Message) bool {
    if (a.len != b.len) return false;
    for (a, b) |left, right| {
        if (left.role != right.role or
            !std.mem.eql(u8, left.unknown_origin, right.unknown_origin) or
            !std.mem.eql(u8, left.extra_json, right.extra_json) or
            !blockExtrasEqual(left.block_extras, right.block_extras) or
            left.blocks.len != right.blocks.len) return false;
        for (left.blocks, right.blocks) |x, y| if (!representableBlockEqual(x, y)) return false;
    }
    return true;
}

fn blockExtrasEqual(a: []const message.BlockExtra, b: []const message.BlockExtra) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| {
        if (x.block_index != y.block_index or !std.mem.eql(u8, x.extra_json, y.extra_json)) return false;
    }
    return true;
}

fn representableBlockEqual(a: message.Block, b: message.Block) bool {
    if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
    return switch (a) {
        .text => |bytes| std.mem.eql(u8, bytes, b.text),
        .tool_use => |tool| std.mem.eql(u8, tool.id, b.tool_use.id) and
            std.mem.eql(u8, tool.name, b.tool_use.name) and
            std.mem.eql(u8, tool.input, b.tool_use.input),
        .tool_result => |result| std.mem.eql(u8, result.tool_use_id, b.tool_result.tool_use_id) and
            std.mem.eql(u8, result.content, b.tool_result.content) and
            result.is_error == b.tool_result.is_error,
        .thinking => |bytes| std.mem.eql(u8, bytes, b.thinking),
        .image => |image| std.mem.eql(u8, image.media_type, b.image.media_type) and
            std.mem.eql(u8, image.data, b.image.data),
        .reasoning_item => |item| std.mem.eql(u8, item.model, b.reasoning_item.model) and
            std.mem.eql(u8, item.json, b.reasoning_item.json),
        .unknown => |bytes| std.mem.eql(u8, bytes, b.unknown),
    };
}

fn writeMessage(writer: *Writer, item: message.Message) Error!void {
    const needs_trailer = messageNeedsTrailer(item);
    const base_role: u8 = switch (item.role) {
        .user => 1,
        .assistant => 2,
    };
    try writeInt(writer, u8, if (needs_trailer) (base_role | role_ext_flag) else base_role);
    try writeInt(writer, u32, @intCast(item.blocks.len));
    for (item.blocks) |block| switch (block) {
        .text => |bytes| {
            try writeInt(writer, u8, 1);
            try writeString(writer, bytes);
        },
        .tool_use => |tool| {
            try writeInt(writer, u8, 2);
            try writeString(writer, tool.id);
            try writeString(writer, tool.name);
            try writeString(writer, tool.input);
        },
        .tool_result => |result| {
            try writeInt(writer, u8, 3);
            try writeString(writer, result.tool_use_id);
            try writeString(writer, result.content);
            try writeInt(writer, u8, @intFromBool(result.is_error));
        },
        .thinking => |bytes| {
            try writeInt(writer, u8, 4);
            try writeString(writer, bytes);
        },
        .image => |image| {
            try writeInt(writer, u8, 5);
            try writeString(writer, image.media_type);
            try writeString(writer, image.data);
        },
        .reasoning_item => |reasoning| {
            try writeInt(writer, u8, 6);
            try writeString(writer, reasoning.model);
            try writeString(writer, reasoning.json);
        },
        .unknown => |bytes| {
            try writeInt(writer, u8, 8);
            try writeString(writer, bytes);
        },
    };
    if (needs_trailer) {
        var ext_flags: u8 = 0;
        if (item.unknown_origin.len > 0) ext_flags |= ext_flag_unknown_origin;
        if (item.extra_json.len > 0) ext_flags |= ext_flag_extra_json;
        if (item.block_extras.len > 0) ext_flags |= ext_flag_block_extras;
        const delivered = deliveredImageCount(item);
        if (delivered != 0) ext_flags |= ext_flag_delivered_images;
        try writeInt(writer, u8, ext_flags);
        if (item.unknown_origin.len > 0) try writeString(writer, item.unknown_origin);
        if (item.extra_json.len > 0) try writeString(writer, item.extra_json);
        if (item.block_extras.len > 0) {
            try writeInt(writer, u32, @intCast(item.block_extras.len));
            for (item.block_extras) |be| {
                try writeInt(writer, u32, @intCast(be.block_index));
                try writeString(writer, be.extra_json);
            }
        }
        if (delivered != 0) {
            try writeInt(writer, u32, @intCast(delivered));
            for (item.blocks, 0..) |block, index| {
                if (isDeliveredImage(item, block)) try writeInt(writer, u32, @intCast(index));
            }
        }
    }
}

fn readMessage(
    reader: *Reader,
    allocator: std.mem.Allocator,
    messages_end: u64,
    limits: Limits,
    allow_message_extensions: bool,
) Error!message.Message {
    const role_value = try readInt(reader, u8, messages_end);
    const has_trailer = (role_value & role_ext_flag) != 0;
    if (has_trailer and !allow_message_extensions) return error.Corrupt;
    const role: message.Role = switch (role_value & ~role_ext_flag) {
        1 => .user,
        2 => .assistant,
        else => return error.Corrupt,
    };
    const block_count = try readInt(reader, u32, messages_end);
    if (block_count > limits.max_blocks_per_message)
        return error.ResourceLimit;
    const blocks = allocator.alloc(message.Block, block_count) catch
        return error.OutOfMemory;
    errdefer allocator.free(blocks);
    var initialized: usize = 0;
    errdefer for (blocks[0..initialized]) |block| block.deinit(allocator);
    while (initialized < blocks.len) : (initialized += 1) {
        const tag = try readInt(reader, u8, messages_end);
        blocks[initialized] = switch (tag) {
            1 => .{ .text = try readString(reader, allocator, messages_end, limits) },
            2 => tool_use: {
                const id = try readString(reader, allocator, messages_end, limits);
                errdefer allocator.free(id);
                const name = try readString(reader, allocator, messages_end, limits);
                errdefer allocator.free(name);
                const input = try readString(reader, allocator, messages_end, limits);
                break :tool_use .{ .tool_use = .{ .id = id, .name = name, .input = input } };
            },
            3 => tool_result: {
                const tool_use_id = try readString(reader, allocator, messages_end, limits);
                errdefer allocator.free(tool_use_id);
                const content = try readString(reader, allocator, messages_end, limits);
                errdefer allocator.free(content);
                const is_error = try readInt(reader, u8, messages_end);
                if (is_error > 1) return error.Corrupt;
                break :tool_result .{ .tool_result = .{
                    .tool_use_id = tool_use_id,
                    .content = content,
                    .is_error = is_error == 1,
                } };
            },
            4 => .{ .thinking = try readString(reader, allocator, messages_end, limits) },
            5 => image: {
                const media_type = try readString(reader, allocator, messages_end, limits);
                errdefer allocator.free(media_type);
                const data = try readString(reader, allocator, messages_end, limits);
                break :image .{ .image = .{ .media_type = media_type, .data = data } };
            },
            // Tag 7 was revision 16's document block, withdrawn together with
            // first-class PDF input. A checkpoint carrying it is intact, not
            // damaged, so it must not report Corrupt — that would send a Host
            // hunting for storage faults. It is a schema this build no longer
            // supports, and the tag stays permanently reserved: any build that
            // ran main between the two revisions could have written one, so
            // reusing 7 for a different block would silently misread those
            // files. (The ABI revision number itself could safely return to 15
            // because no bundle was ever published at 16; a checkpoint on disk
            // has the wider exposure of the two.)
            //
            // The verdict is not delivered here: a damaged file whose bytes
            // merely happen to read as tag 7 would then report Unsupported and
            // hide real corruption. The block is decoded exactly as revision 16
            // decoded it (three length-prefixed UTF-8 strings: media_type, data,
            // title; then a u32 page count) and discarded, so a malformed block
            // still reports Corrupt; decoding continues to the digest, and
            // `decodeFromSource` fails closed with UnsupportedSchema only once
            // integrity has been verified.
            7 => withdrawn: {
                allocator.free(try readString(reader, allocator, messages_end, limits));
                allocator.free(try readString(reader, allocator, messages_end, limits));
                allocator.free(try readString(reader, allocator, messages_end, limits));
                _ = try readInt(reader, u32, messages_end);
                reader.withdrawn_blocks += 1;
                // Placeholder keeps `blocks` fully initialized for the cleanup
                // chain; it is never observable because the decode cannot
                // succeed once a withdrawn block was seen.
                break :withdrawn .{ .text = allocator.dupe(u8, "") catch
                    return error.OutOfMemory };
            },
            6 => reasoning_item: {
                const model = try readString(reader, allocator, messages_end, limits);
                errdefer allocator.free(model);
                const payload = try readString(reader, allocator, messages_end, limits);
                break :reasoning_item .{ .reasoning_item = .{ .model = model, .json = payload } };
            },
            8 => unknown_blk: {
                if (!allow_message_extensions) return error.Corrupt;
                reader.message_extensions_seen = true;
                break :unknown_blk .{ .unknown = try readString(reader, allocator, messages_end, limits) };
            },
            else => return error.Corrupt,
        };
    }
    var origin: message.Message.Origin = .participant;
    var unknown_origin: []const u8 = "";
    errdefer if (unknown_origin.len > 0) allocator.free(unknown_origin);
    var extra_json: []const u8 = "";
    errdefer if (extra_json.len > 0) allocator.free(extra_json);
    var block_extras: []const message.BlockExtra = &.{};
    var delivered = false;
    errdefer if (block_extras.len > 0) {
        for (block_extras) |be| allocator.free(be.extra_json);
        allocator.free(block_extras);
    };
    if (has_trailer) {
        reader.message_extensions_seen = true;
        const ext_flags = try readInt(reader, u8, messages_end);
        if (ext_flags == 0 or (ext_flags & ~ext_flags_mask) != 0) return error.Corrupt;
        if ((ext_flags & ext_flag_unknown_origin) != 0) {
            const raw = try readString(reader, allocator, messages_end, limits);
            if (raw.len == 0) {
                allocator.free(raw);
                return error.Corrupt;
            }
            unknown_origin = raw;
            origin = .host;
        }
        if ((ext_flags & ext_flag_extra_json) != 0) {
            const raw = try readString(reader, allocator, messages_end, limits);
            if (raw.len == 0) {
                allocator.free(raw);
                return error.Corrupt;
            }
            extra_json = raw;
        }
        if ((ext_flags & ext_flag_block_extras) != 0) {
            const extra_count = try readInt(reader, u32, messages_end);
            if (extra_count == 0 or extra_count > blocks.len) return error.Corrupt;
            const list = allocator.alloc(message.BlockExtra, extra_count) catch return error.OutOfMemory;
            errdefer allocator.free(list);
            var extras_init: usize = 0;
            errdefer for (list[0..extras_init]) |be| allocator.free(be.extra_json);
            var prev_index: ?usize = null;
            while (extras_init < list.len) : (extras_init += 1) {
                const idx = try readInt(reader, u32, messages_end);
                if (idx >= blocks.len) return error.Corrupt;
                if (prev_index) |prev| if (idx <= prev) return error.Corrupt;
                prev_index = idx;
                const raw = try readString(reader, allocator, messages_end, limits);
                if (raw.len == 0) {
                    allocator.free(raw);
                    return error.Corrupt;
                }
                list[extras_init] = .{ .block_index = idx, .extra_json = raw };
            }
            block_extras = list;
        }
        if ((ext_flags & ext_flag_delivered_images) != 0) delivered = try readDeliveredImages(reader, blocks, messages_end);
    }
    return .{
        .role = role,
        .origin = origin,
        .unknown_origin = unknown_origin,
        .blocks = blocks,
        .extra_json = extra_json,
        .block_extras = block_extras,
        .delivered = delivered,
    };
}

fn readDeliveredImages(reader: *Reader, blocks: []message.Block, messages_end: u64) Error!bool {
    const count = try readInt(reader, u32, messages_end);
    if (count == 0 or count > blocks.len) return error.Corrupt;
    var images_listed: usize = 0;
    var previous: ?u32 = null;
    for (0..count) |_| {
        const index = try readInt(reader, u32, messages_end);
        if (index >= blocks.len) return error.Corrupt;
        if (previous) |prior| if (index <= prior) return error.Corrupt;
        previous = index;
        switch (blocks[index]) {
            .image => images_listed += 1,
            .tool_result => |*result| {
                if (!isImageResult(result.*)) return error.Corrupt;
                result.delivered = true;
            },
            else => return error.Corrupt,
        }
    }
    if (images_listed == 0) return false;
    var images: usize = 0;
    for (blocks) |block| images += @intFromBool(block == .image);
    if (images_listed != images) return error.Corrupt;
    return true;
}

fn writeString(writer: *Writer, bytes: []const u8) Error!void {
    try writeInt(writer, u64, @intCast(bytes.len));
    try writer.writeHashed(bytes);
}

fn readString(
    reader: *Reader,
    allocator: std.mem.Allocator,
    messages_end: u64,
    limits: Limits,
) Error![]u8 {
    const length = try readInt(reader, u64, messages_end);
    if (length > limits.max_string_bytes) return error.ResourceLimit;
    const bytes = try reader.readOwned(allocator, length, messages_end);
    if (!std.unicode.utf8ValidateSlice(bytes)) {
        allocator.free(bytes);
        return error.Corrupt;
    }
    return bytes;
}

fn writeInt(writer: *Writer, comptime T: type, value: T) Error!void {
    var encoded: [@sizeOf(T)]u8 = undefined;
    std.mem.writeInt(T, &encoded, value, .little);
    try writer.writeHashed(&encoded);
}

fn readInt(
    reader: *Reader,
    comptime T: type,
    section_end: u64,
) Error!T {
    const next = try checkedAdd(reader.position, @sizeOf(T));
    if (next > section_end) return error.Corrupt;
    var encoded: [@sizeOf(T)]u8 = undefined;
    try reader.readHashed(&encoded);
    return std.mem.readInt(T, &encoded, .little);
}

fn putInt(
    out: *[HEADER_BYTES]u8,
    offset: usize,
    comptime T: type,
    value: T,
) void {
    std.mem.writeInt(T, out[offset..][0..@sizeOf(T)], value, .little);
}

fn getInt(
    header: *const [HEADER_BYTES]u8,
    offset: usize,
    comptime T: type,
) T {
    return std.mem.readInt(T, header[offset..][0..@sizeOf(T)], .little);
}

fn checkedAdd(a: anytype, b: anytype) Error!u64 {
    return std.math.add(u64, @intCast(a), @intCast(b)) catch
        return error.ResourceLimit;
}

fn allZero(bytes: []const u8) bool {
    for (bytes) |byte| if (byte != 0) return false;
    return true;
}

const TestSink = struct {
    allocator: std.mem.Allocator,
    bytes: std.ArrayList(u8) = .empty,
    calls: usize = 0,
    max_chunk: usize = 0,

    fn write(raw: *anyopaque, bytes: []const u8) anyerror!void {
        const self: *TestSink = @ptrCast(@alignCast(raw));
        self.calls += 1;
        self.max_chunk = @max(self.max_chunk, bytes.len);
        try self.bytes.appendSlice(self.allocator, bytes);
    }

    fn deinit(self: *TestSink) void {
        self.bytes.deinit(self.allocator);
    }
};

const TestSource = struct {
    bytes: []const u8,
    offset: usize = 0,
    step: usize = std.math.maxInt(usize),

    fn read(raw: *anyopaque, out: []u8) anyerror!usize {
        const self: *TestSource = @ptrCast(@alignCast(raw));
        if (self.offset == self.bytes.len) return 0;
        const count = @min(@min(out.len, self.step), self.bytes.len - self.offset);
        @memcpy(out[0..count], self.bytes[self.offset..][0..count]);
        self.offset += count;
        return count;
    }
};

fn fullStateAllocationFailure(allocator: std.mem.Allocator) !void {
    const a = std.testing.allocator;
    var conversation = try testConversation(a);
    defer conversation.deinit();
    var sink = TestSink{ .allocator = a };
    defer sink.deinit();
    const limits = Limits{ .hard_bytes = 1024 * 1024 };
    const snapshot = Snapshot{
        .session_id = core.session_id.gen(),
        .checkpoint_generation = 1,
        .last_run_id = 0,
        .last_compact_id = 0,
        .terminal_kind = .none,
        .terminal_id = 0,
        .model = "full-state-model",
        .conversation = &conversation,
        .conversation_mode = .full,
    };
    const report = try exportToSink(snapshot, limits, .{ .ctx = &sink, .write_fn = TestSink.write });
    var source = TestSource{ .bytes = sink.bytes.items, .step = 7 };
    var decoded = try decodeFromSource(allocator, .{ .ctx = &source, .read_fn = TestSource.read }, limits);
    defer decoded.deinit();
    try std.testing.expectEqual(ConversationMode.full, decoded.descriptor.conversation_mode);
    try std.testing.expectEqualDeep(conversation.messages.items, decoded.conversation.messages.items);
    try std.testing.expectEqual(conversation.compact_boundary, decoded.conversation.compact_boundary);
    try std.testing.expectEqualStrings(conversation.compact_summary.?, decoded.conversation.compact_summary.?);
    var refused = TestSink{ .allocator = a };
    defer refused.deinit();
    var small = limits;
    small.hard_bytes = report.total_bytes - 1;
    try std.testing.expectError(error.ResourceLimit, exportToSink(snapshot, small, .{ .ctx = &refused, .write_fn = TestSink.write }));
    try std.testing.expectEqual(@as(usize, 0), refused.calls);
}

test "state initialization full snapshots preserve raw compact history and unwind decode allocation failures" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, fullStateAllocationFailure, .{});
}

fn testConversation(allocator: std.mem.Allocator) !Conversation {
    var conversation = Conversation.init(allocator);
    errdefer conversation.deinit();
    const blocks = try allocator.alloc(message.Block, 4);
    var initialized: usize = 0;
    errdefer for (blocks[0..initialized]) |block| block.deinit(allocator);
    errdefer allocator.free(blocks);
    blocks[0] = .{ .text = try allocator.dupe(u8, "hello") };
    initialized = 1;
    blocks[1] = .{ .thinking = try allocator.dupe(u8, "reasoning") };
    initialized = 2;
    blocks[2] = .{ .tool_use = .{
        .id = try allocator.dupe(u8, "call-1"),
        .name = try allocator.dupe(u8, "Read"),
        .input = try allocator.dupe(u8, "{\"path\":\"a\"}"),
    } };
    initialized = 3;
    blocks[3] = .{ .tool_result = .{
        .tool_use_id = try allocator.dupe(u8, "call-1"),
        .content = try allocator.dupe(u8, "ok"),
        .is_error = false,
    } };
    initialized = 4;
    try conversation.append(.{ .role = .assistant, .blocks = blocks });
    try conversation.restoreCompactState(1, "summary");
    return conversation;
}

test "Revision 6 checkpoint streams and round-trips canonical Conversation" {
    const allocator = std.testing.allocator;
    var conversation = try testConversation(allocator);
    defer conversation.deinit();
    const id = core.session_id.gen();
    var sink = TestSink{ .allocator = allocator };
    defer sink.deinit();
    const limits = Limits{ .hard_bytes = 1024 * 1024, .chunk_bytes = 7 };
    const report = try exportToSink(.{
        .session_id = id,
        .checkpoint_generation = 4,
        .last_run_id = 9,
        .last_compact_id = 3,
        .terminal_kind = .compact,
        .terminal_id = 3,
        .model = "test-model",
        .conversation = &conversation,
        .policy_generation = 2,
        .catalog_generation = 5,
        .authority = .{
            .skill = "skill-state",
            .permission = "permission-state",
            .mcp = "mcp-state",
        },
    }, limits, .{ .ctx = &sink, .write_fn = TestSink.write });
    try std.testing.expectEqual(@as(u64, sink.bytes.items.len), report.total_bytes);
    try std.testing.expect(sink.calls > 10);
    try std.testing.expect(sink.max_chunk <= 7);

    var source = TestSource{ .bytes = sink.bytes.items, .step = 3 };
    var decoded = try decodeFromSource(
        allocator,
        .{ .ctx = &source, .read_fn = TestSource.read },
        limits,
    );
    defer decoded.deinit();
    try std.testing.expectEqualStrings(id.asSlice(), decoded.descriptor.session_id.asSlice());
    try std.testing.expectEqual(@as(u64, 4), decoded.descriptor.checkpoint_generation);
    try std.testing.expectEqual(@as(u64, 9), decoded.descriptor.last_run_id);
    try std.testing.expectEqualStrings("test-model", decoded.model);
    try std.testing.expectEqual(@as(usize, 1), decoded.conversation.messages.items.len);
    try std.testing.expectEqualStrings(
        "summary",
        decoded.conversation.messages.items[0].blocks[0].text,
    );
    try std.testing.expect(decoded.conversation.compact_summary == null);
    try std.testing.expectEqual(@as(usize, 0), decoded.conversation.compact_boundary);
    try std.testing.expectEqualStrings("permission-state", decoded.permission_state);
}

test "Revision 6 checkpoint counts compact summary in restored message limit" {
    const allocator = std.testing.allocator;
    var conversation = Conversation.init(allocator);
    defer conversation.deinit();
    try conversation.appendText(.user, "hidden-prefix");
    try conversation.restoreCompactState(1, "summary");
    try conversation.appendText(.user, "active");

    var sink = TestSink{ .allocator = allocator };
    defer sink.deinit();
    const limits = Limits{
        .hard_bytes = 1024 * 1024,
        .max_messages = 1,
    };
    try std.testing.expectError(error.ResourceLimit, exportToSink(.{
        .session_id = core.session_id.gen(),
        .checkpoint_generation = 1,
        .last_run_id = 0,
        .last_compact_id = 0,
        .terminal_kind = .none,
        .terminal_id = 0,
        .model = "test-model",
        .conversation = &conversation,
    }, limits, .{ .ctx = &sink, .write_fn = TestSink.write }));
    try std.testing.expectEqual(@as(usize, 0), sink.calls);
}

test "Revision 6 checkpoint long Conversation honors exact byte and chunk budgets" {
    const allocator = std.testing.allocator;
    var conversation = Conversation.init(allocator);
    defer conversation.deinit();

    const message_count = 4096;
    var index: usize = 0;
    while (index < message_count) : (index += 1) {
        var buffer: [128]u8 = undefined;
        const text = try std.fmt.bufPrint(
            &buffer,
            "message-{d}-payload-for-streaming-checkpoint-conformance",
            .{index},
        );
        try conversation.appendText(
            if (index % 2 == 0) .user else .assistant,
            text,
        );
    }
    try conversation.restoreCompactState(message_count / 2, "long-summary");

    const snapshot = Snapshot{
        .session_id = core.session_id.gen(),
        .checkpoint_generation = 11,
        .last_run_id = 37,
        .last_compact_id = 4,
        .terminal_kind = .run,
        .terminal_id = 37,
        .model = "long-session-model",
        .conversation = &conversation,
    };
    const roomy_limits = Limits{
        .hard_bytes = 16 * 1024 * 1024,
        .chunk_bytes = 31,
    };
    var measured_sink = TestSink{ .allocator = allocator };
    defer measured_sink.deinit();
    const measured = try exportToSink(
        snapshot,
        roomy_limits,
        .{ .ctx = &measured_sink, .write_fn = TestSink.write },
    );
    try std.testing.expect(measured.total_bytes > 100 * 1024);
    try std.testing.expect(measured.chunk_count > 1000);
    try std.testing.expect(measured_sink.max_chunk <= roomy_limits.chunk_bytes);

    var exact_sink = TestSink{ .allocator = allocator };
    defer exact_sink.deinit();
    const exact_limits = Limits{
        .hard_bytes = measured.total_bytes,
        .chunk_bytes = roomy_limits.chunk_bytes,
    };
    const exact = try exportToSink(
        snapshot,
        exact_limits,
        .{ .ctx = &exact_sink, .write_fn = TestSink.write },
    );
    try std.testing.expectEqual(measured.total_bytes, exact.total_bytes);

    var undersized_sink = TestSink{ .allocator = allocator };
    defer undersized_sink.deinit();
    var undersized_limits = exact_limits;
    undersized_limits.hard_bytes -= 1;
    try std.testing.expectError(error.ResourceLimit, exportToSink(
        snapshot,
        undersized_limits,
        .{ .ctx = &undersized_sink, .write_fn = TestSink.write },
    ));
    try std.testing.expectEqual(@as(usize, 0), undersized_sink.calls);

    var source = TestSource{ .bytes = exact_sink.bytes.items, .step = 13 };
    var decoded = try decodeFromSource(
        allocator,
        .{ .ctx = &source, .read_fn = TestSource.read },
        exact_limits,
    );
    defer decoded.deinit();
    try std.testing.expectEqual(@as(usize, message_count / 2 + 1), decoded.conversation.len());
    try std.testing.expectEqual(@as(usize, 0), decoded.conversation.compact_boundary);
    try std.testing.expect(decoded.conversation.compact_summary == null);
    try std.testing.expectEqualStrings(
        "long-summary",
        decoded.conversation.messages.items[0].blocks[0].text,
    );
    try std.testing.expectEqualStrings(
        "message-4095-payload-for-streaming-checkpoint-conformance",
        decoded.conversation.messages.items[decoded.conversation.len() - 1].blocks[0].text,
    );

    var oversized_source = TestSource{ .bytes = exact_sink.bytes.items, .step = 17 };
    try std.testing.expectError(error.ResourceLimit, decodeFromSource(
        allocator,
        .{ .ctx = &oversized_source, .read_fn = TestSource.read },
        undersized_limits,
    ));
}

test "Revision 6 checkpoint snapshot surface excludes runtime capabilities" {
    const expected_fields = [_][]const u8{
        "session_id",
        "checkpoint_generation",
        "last_run_id",
        "last_compact_id",
        "terminal_kind",
        "terminal_id",
        "model",
        "conversation",
        "policy_generation",
        "catalog_generation",
        "authority",
        "prompt_profile",
        "goal",
        "content_id",
        "conversation_mode",
    };
    const fields = @typeInfo(Snapshot).@"struct".fields;
    try std.testing.expectEqual(expected_fields.len, fields.len);
    inline for (fields, 0..) |field, field_index| {
        try std.testing.expectEqualStrings(expected_fields[field_index], field.name);
    }
}

test "Revision 6 checkpoint rejects budget before first sink write" {
    const allocator = std.testing.allocator;
    var conversation = Conversation.init(allocator);
    defer conversation.deinit();
    try conversation.appendText(.user, "payload");
    var sink = TestSink{ .allocator = allocator };
    defer sink.deinit();
    try std.testing.expectError(error.ResourceLimit, exportToSink(.{
        .session_id = core.session_id.gen(),
        .checkpoint_generation = 1,
        .last_run_id = 1,
        .last_compact_id = 0,
        .terminal_kind = .run,
        .terminal_id = 1,
        .model = "model",
        .conversation = &conversation,
    }, .{ .hard_bytes = MIN_CHECKPOINT_BUDGET }, .{
        .ctx = &sink,
        .write_fn = TestSink.write,
    }));
    try std.testing.expectEqual(@as(usize, 0), sink.calls);
}

test "Revision 6 checkpoint distinguishes unsupported schema and corruption" {
    const allocator = std.testing.allocator;
    var conversation = Conversation.init(allocator);
    defer conversation.deinit();
    var sink = TestSink{ .allocator = allocator };
    defer sink.deinit();
    const limits = Limits{ .hard_bytes = 1024 * 1024 };
    _ = try exportToSink(.{
        .session_id = core.session_id.gen(),
        .checkpoint_generation = 1,
        .last_run_id = 0,
        .last_compact_id = 0,
        .terminal_kind = .none,
        .terminal_id = 0,
        .model = "model",
        .conversation = &conversation,
    }, limits, .{ .ctx = &sink, .write_fn = TestSink.write });

    const unsupported = try allocator.dupe(u8, sink.bytes.items);
    defer allocator.free(unsupported);
    std.mem.writeInt(u32, unsupported[16..20], 99, .little);
    var unsupported_source = TestSource{ .bytes = unsupported };
    try std.testing.expectError(error.UnsupportedSchema, decodeFromSource(
        allocator,
        .{ .ctx = &unsupported_source, .read_fn = TestSource.read },
        limits,
    ));

    const corrupt = try allocator.dupe(u8, sink.bytes.items);
    defer allocator.free(corrupt);
    corrupt[HEADER_BYTES] ^= 0xff;
    var corrupt_source = TestSource{ .bytes = corrupt };
    try std.testing.expectError(error.Corrupt, decodeFromSource(
        allocator,
        .{ .ctx = &corrupt_source, .read_fn = TestSource.read },
        limits,
    ));
}

test "a goal section rides marker 10, and the marker and the goal must agree (#277)" {
    const allocator = std.testing.allocator;
    var conversation = Conversation.init(allocator);
    defer conversation.deinit();
    try conversation.appendText(.user, "hello");
    const limits = Limits{ .hard_bytes = 1024 * 1024 };
    const Case = struct { prompt: []const u8, goal: []const u8, marker: u32 };
    for ([_]Case{
        .{ .prompt = "", .goal = "", .marker = CHECKPOINT_COMPATIBILITY_MARKER },
        .{ .prompt = "PROFILE", .goal = "", .marker = PROMPT_PROFILE_COMPATIBILITY_MARKER },
        .{ .prompt = "", .goal = "GOALSECTION", .marker = GOAL_COMPATIBILITY_MARKER },
        .{ .prompt = "PROFILE", .goal = "GOALSECTION", .marker = GOAL_COMPATIBILITY_MARKER },
    }) |case| {
        var sink = TestSink{ .allocator = allocator };
        defer sink.deinit();
        _ = try exportToSink(.{
            .session_id = core.session_id.gen(),
            .checkpoint_generation = 1,
            .last_run_id = 0,
            .last_compact_id = 0,
            .terminal_kind = .none,
            .terminal_id = 0,
            .model = "model",
            .conversation = &conversation,
            .prompt_profile = case.prompt,
            .goal = case.goal,
        }, limits, .{ .ctx = &sink, .write_fn = TestSink.write });
        try std.testing.expectEqual(case.marker, getInt(sink.bytes.items[0..HEADER_BYTES], 20, u32));
        try std.testing.expectEqual(@as(u32, @intCast(case.goal.len)), getInt(sink.bytes.items[0..HEADER_BYTES], 164, u32));
        var source = TestSource{ .bytes = sink.bytes.items, .step = 5 };
        var decoded = try decodeFromSource(allocator, .{ .ctx = &source, .read_fn = TestSource.read }, limits);
        defer decoded.deinit();
        try std.testing.expectEqualStrings(case.prompt, decoded.prompt_profile);
        try std.testing.expectEqualStrings(case.goal, decoded.goal);
        try std.testing.expectEqualStrings("hello", decoded.conversation.messages.items[0].blocks[0].text);

        // A header whose marker disagrees with its goal section is corrupt,
        // even with a valid digest; an unknown marker is a newer library's.
        const Tamper = struct { marker: u32, expected: Error };
        const tampers: []const Tamper = if (case.goal.len != 0) &.{
            .{ .marker = PROMPT_PROFILE_COMPATIBILITY_MARKER, .expected = error.Corrupt },
            .{ .marker = CHECKPOINT_COMPATIBILITY_MARKER, .expected = error.Corrupt },
            .{ .marker = MESSAGE_EXTENSIONS_COMPATIBILITY_MARKER, .expected = error.Corrupt },
            .{ .marker = CONTENT_ID_COMPATIBILITY_MARKER, .expected = error.Corrupt },
            .{ .marker = CONTENT_ID_COMPATIBILITY_MARKER + 1, .expected = error.IncompatibleAbi },
        } else &.{
            .{ .marker = GOAL_COMPATIBILITY_MARKER, .expected = error.Corrupt },
            .{ .marker = MESSAGE_EXTENSIONS_COMPATIBILITY_MARKER, .expected = error.Corrupt },
        };
        for (tampers) |tamper| {
            const bytes = try allocator.dupe(u8, sink.bytes.items);
            defer allocator.free(bytes);
            std.mem.writeInt(u32, bytes[20..24], tamper.marker, .little);
            if (tamper.marker == GOAL_COMPATIBILITY_MARKER or tamper.marker == MESSAGE_EXTENSIONS_COMPATIBILITY_MARKER)
                std.mem.writeInt(u32, bytes[28..32], goal_section_count, .little);
            if (tamper.marker == PROMPT_PROFILE_COMPATIBILITY_MARKER)
                std.mem.writeInt(u32, bytes[28..32], prompt_profile_section_count, .little);
            if (tamper.marker == CHECKPOINT_COMPATIBILITY_MARKER)
                std.mem.writeInt(u32, bytes[28..32], section_count, .little);
            // A valid digest, so only the header rule can refuse it.
            rehashFixture(bytes);
            var tampered = TestSource{ .bytes = bytes };
            try std.testing.expectError(tamper.expected, decodeFromSource(allocator, .{ .ctx = &tampered, .read_fn = TestSource.read }, limits));
        }
    }
}

test "checkpoint round-trips image blocks (tag 5, issue #10)" {
    // 图像语义(MIME + base64 载荷 + 块顺序)在 export/restore 后原样保留。
    const allocator = std.testing.allocator;
    var conversation = Conversation.init(allocator);
    defer conversation.deinit();
    const blocks = try allocator.alloc(message.Block, 3);
    blocks[0] = .{ .text = try allocator.dupe(u8, "看这张截图") };
    blocks[1] = .{ .image = .{
        .media_type = try allocator.dupe(u8, "image/png"),
        .data = try allocator.dupe(u8, "UE5HREFUQQ=="),
    } };
    blocks[2] = .{ .image = .{
        .media_type = try allocator.dupe(u8, "image/jpeg"),
        .data = try allocator.dupe(u8, "SlBFRw=="),
    } };
    try conversation.append(.{ .role = .user, .blocks = blocks });

    const id = core.session_id.gen();
    var sink = TestSink{ .allocator = allocator };
    defer sink.deinit();
    const limits = Limits{ .hard_bytes = 1024 * 1024 };
    _ = try exportToSink(.{
        .session_id = id,
        .checkpoint_generation = 1,
        .last_run_id = 1,
        .last_compact_id = 0,
        .terminal_kind = .run,
        .terminal_id = 1,
        .model = "claude-sonnet-4",
        .conversation = &conversation,
        .policy_generation = 1,
        .catalog_generation = 1,
        .authority = .{ .skill = "", .permission = "", .mcp = "" },
    }, limits, .{ .ctx = &sink, .write_fn = TestSink.write });

    var source = TestSource{ .bytes = sink.bytes.items, .step = 5 };
    var decoded = try decodeFromSource(
        allocator,
        .{ .ctx = &source, .read_fn = TestSource.read },
        limits,
    );
    defer decoded.deinit();
    const restored = decoded.conversation.messages.items[0].blocks;
    try std.testing.expectEqual(@as(usize, 3), restored.len);
    try std.testing.expectEqualStrings("看这张截图", restored[0].text);
    try std.testing.expectEqualStrings("image/png", restored[1].image.media_type);
    try std.testing.expectEqualStrings("UE5HREFUQQ==", restored[1].image.data);
    try std.testing.expectEqualStrings("image/jpeg", restored[2].image.media_type);
    try std.testing.expectEqualStrings("SlBFRw==", restored[2].image.data);
}

test "checkpoint round-trips reasoning_item blocks (tag 6, issue #23)" {
    // A restored Run must still be able to replay the provider's encrypted
    // reasoning state, so both the owning model and the verbatim item survive.
    const allocator = std.testing.allocator;
    var conversation = Conversation.init(allocator);
    defer conversation.deinit();
    const item_json =
        "{\"type\":\"reasoning\",\"id\":\"rs_ckpt_1\",\"summary\":[],\"encrypted_content\":\"opaque\"}";
    const blocks = try allocator.alloc(message.Block, 2);
    blocks[0] = .{ .reasoning_item = .{
        .model = try allocator.dupe(u8, "gpt-5.2"),
        .json = try allocator.dupe(u8, item_json),
    } };
    blocks[1] = .{ .tool_use = .{
        .id = try allocator.dupe(u8, "call_ckpt_1"),
        .name = try allocator.dupe(u8, "get_time"),
        .input = try allocator.dupe(u8, "{}"),
    } };
    try conversation.append(.{ .role = .assistant, .blocks = blocks });

    const id = core.session_id.gen();
    var sink = TestSink{ .allocator = allocator };
    defer sink.deinit();
    const limits = Limits{ .hard_bytes = 1024 * 1024 };
    _ = try exportToSink(.{
        .session_id = id,
        .checkpoint_generation = 1,
        .last_run_id = 1,
        .last_compact_id = 0,
        .terminal_kind = .run,
        .terminal_id = 1,
        .model = "gpt-5.2",
        .conversation = &conversation,
        .policy_generation = 1,
        .catalog_generation = 1,
        .authority = .{ .skill = "", .permission = "", .mcp = "" },
    }, limits, .{ .ctx = &sink, .write_fn = TestSink.write });

    var source = TestSource{ .bytes = sink.bytes.items, .step = 5 };
    var decoded = try decodeFromSource(
        allocator,
        .{ .ctx = &source, .read_fn = TestSource.read },
        limits,
    );
    defer decoded.deinit();
    const restored = decoded.conversation.messages.items[0].blocks;
    try std.testing.expectEqual(@as(usize, 2), restored.len);
    try std.testing.expectEqualStrings("gpt-5.2", restored[0].reasoning_item.model);
    try std.testing.expectEqualStrings(item_json, restored[0].reasoning_item.json);
    try std.testing.expectEqualStrings("call_ckpt_1", restored[1].tool_use.id);
}

test "encodedUserPartsMessageBytes 与真实编码字节精确一致(多模态预留=提交)" {
    const allocator = std.testing.allocator;
    var conversation = Conversation.init(allocator);
    defer conversation.deinit();
    const parts = [_]message.UserContentPart{
        .{ .text = "看这张截图" },
        .{ .image = .{ .media_type = "image/png", .data = "UE5HREFUQQ==" } },
        .{ .text = "以及后记" },
    };
    try conversation.appendUserParts(&parts);
    const limits = Limits{ .hard_bytes = 1024 * 1024 };
    const usage = try measureSnapshot(.{
        .session_id = core.session_id.gen(),
        .checkpoint_generation = 1,
        .last_run_id = 1,
        .last_compact_id = 0,
        .terminal_kind = .run,
        .terminal_id = 1,
        .model = "claude-sonnet-4",
        .conversation = &conversation,
        .policy_generation = 1,
        .catalog_generation = 1,
        .authority = .{ .skill = "", .permission = "", .mcp = "" },
    }, limits);
    try std.testing.expectEqual(
        try encodedUserPartsMessageBytes(&parts),
        usage.message_bytes,
    );
    // 单 text part 与既有 text 根记录公式一致(5+1+8+len == 14+len)。
    const text_only = [_]message.UserContentPart{.{ .text = "hello" }};
    try std.testing.expectEqual(
        try encodedTextMessageBytes("hello"),
        try encodedUserPartsMessageBytes(&text_only),
    );
    try std.testing.expectError(error.Corrupt, encodedUserPartsMessageBytes(&.{}));
}

test "tag 字节损坏成 7 但 digest 不符 → Corrupt(完整性判定先于 schema 判定)" {
    // 同一份改动在 review 之前会得到 UnsupportedSchema:tag 7 一出现就返回,
    // 从未走到 digest 校验,于是"文件坏了"被伪装成"schema 不支持"。
    const allocator = std.testing.allocator;
    var conversation = Conversation.init(allocator);
    defer conversation.deinit();
    const blocks = try allocator.alloc(message.Block, 1);
    blocks[0] = .{ .text = try allocator.dupe(u8, "placeholder") };
    try conversation.append(.{ .role = .user, .blocks = blocks });

    var sink = TestSink{ .allocator = allocator };
    defer sink.deinit();
    const limits = Limits{ .hard_bytes = 1024 * 1024 };
    _ = try exportToSink(.{
        .session_id = core.session_id.gen(),
        .checkpoint_generation = 1,
        .last_run_id = 1,
        .last_compact_id = 0,
        .terminal_kind = .run,
        .terminal_id = 1,
        .model = "claude-sonnet-4",
        .conversation = &conversation,
        .policy_generation = 1,
        .catalog_generation = 1,
        .authority = .{ .skill = "", .permission = "", .mcp = "" },
    }, limits, .{ .ctx = &sink, .write_fn = TestSink.write });

    var patched = try allocator.dupe(u8, sink.bytes.items);
    defer allocator.free(patched);
    const needle = "placeholder";
    const at = std.mem.indexOf(u8, patched, needle) orelse return error.SkipZigTest;
    patched[at - 9] = 7; // tag byte 在 8 字节长度前缀之前;digest 未重算

    var source = TestSource{ .bytes = patched, .step = 7 };
    try std.testing.expectError(error.Corrupt, decodeFromSource(
        allocator,
        .{ .ctx = &source, .read_fn = TestSource.read },
        limits,
    ));
}

/// 测试用:导出一份两条消息的 checkpoint,把第一条的 48 字节 text block 原地改写成
/// rev-16 的 tag-7 document 块(media_type "application/pdf" / data "JVBERi0=" /
/// 5 字节 title / pages=2;编码等长 57 字节,头部尺寸照旧成立),再重算尾部 digest。
/// 返回 owned 字节;调用方可继续改动后再决定是否重算 digest。
fn revision16TagSevenFixture(allocator: std.mem.Allocator, title: *const [5]u8) ![]u8 {
    var conversation = Conversation.init(allocator);
    defer conversation.deinit();
    const needle = "p" ** 48;
    try conversation.appendText(.user, needle);
    // 第二条消息紧跟在被撤回块之后:块若少读/多读一个字节,这里会先报 Corrupt。
    try conversation.appendText(.assistant, "after the withdrawn block");

    var sink = TestSink{ .allocator = allocator };
    defer sink.deinit();
    const limits = Limits{ .hard_bytes = 1024 * 1024 };
    _ = try exportToSink(.{
        .session_id = core.session_id.gen(),
        .checkpoint_generation = 1,
        .last_run_id = 1,
        .last_compact_id = 0,
        .terminal_kind = .run,
        .terminal_id = 1,
        .model = "claude-sonnet-4",
        .conversation = &conversation,
        .policy_generation = 1,
        .catalog_generation = 1,
        .authority = .{ .skill = "", .permission = "", .mcp = "" },
    }, limits, .{ .ctx = &sink, .write_fn = TestSink.write });

    const patched = try allocator.dupe(u8, sink.bytes.items);
    errdefer allocator.free(patched);
    const at = std.mem.indexOf(u8, patched, needle) orelse return error.FixtureNeedleMissing;
    var w = at - 9; // tag byte 在 8 字节长度前缀之前
    patched[w] = 7;
    w += 1;
    const fields = [_][]const u8{ "application/pdf", "JVBERi0=", title };
    for (fields) |field| {
        std.mem.writeInt(u64, patched[w..][0..8], @intCast(field.len), .little);
        w += 8;
        @memcpy(patched[w..][0..field.len], field);
        w += field.len;
    }
    std.mem.writeInt(u32, patched[w..][0..4], 2, .little);
    w += 4;
    std.debug.assert(w == at + needle.len); // 等长替换,后续消息未移位
    rehashFixture(patched);
    return patched;
}

/// digest 覆盖尾部 32 字节之前的全部内容(header 起全部 hashed):重算即可让文件在
/// 完整性上无可挑剔。
fn rehashFixture(bytes: []u8) void {
    const body = bytes[0 .. bytes.len - DIGEST_BYTES];
    std.crypto.hash.sha2.Sha256.hash(body, bytes[bytes.len - DIGEST_BYTES ..][0..DIGEST_BYTES], .{});
}

fn decodeFixture(allocator: std.mem.Allocator, bytes: []const u8) Error!Decoded {
    var source = TestSource{ .bytes = bytes, .step = 7 };
    return decodeFromSource(
        allocator,
        .{ .ctx = &source, .read_fn = TestSource.read },
        .{ .hard_bytes = 1024 * 1024 },
    );
}

test "完整的 revision-16 checkpoint(tag 7,digest 正确)→ UnsupportedSchema,跳过后流仍对齐" {
    const allocator = std.testing.allocator;
    const fixture = try revision16TagSevenFixture(allocator, "r.pdf");
    defer allocator.free(fixture);
    try std.testing.expectError(error.UnsupportedSchema, decodeFixture(allocator, fixture));
}

test "结构合法的 tag-7 块之后一个字节损坏且未重算 digest → Corrupt(判定确实晚于 digest 校验)" {
    const allocator = std.testing.allocator;
    const fixture = try revision16TagSevenFixture(allocator, "r.pdf");
    defer allocator.free(fixture);
    // 翻转第二条消息正文的首字节('a'→'b'):仍是合法 UTF-8、结构照旧解析得过,
    // 只有 digest 不再匹配。若判定在 digest 之前就下,这里会错报 UnsupportedSchema。
    const later = std.mem.indexOf(u8, fixture, "after the withdrawn block") orelse return error.SkipZigTest;
    fixture[later] = 'b';
    try std.testing.expectError(error.Corrupt, decodeFixture(allocator, fixture));
}

test "tag-7 块内的非法 UTF-8 → Corrupt(与 rev-16 解码器一致,不冒充完整的不支持文件)" {
    const allocator = std.testing.allocator;
    // title 第二字节 0xff:rev-16 的 readString 会拒绝它,跳过路径也必须拒绝。
    const fixture = try revision16TagSevenFixture(allocator, "r\xff.pd");
    defer allocator.free(fixture);
    try std.testing.expectError(error.Corrupt, decodeFixture(allocator, fixture));
}

const RepresentableVariant = enum {
    base,
    unrepresented,
    role,
    unknown_origin,
    extra_json,
    block_extra_index,
    block_extra_json,
    block_count,
    tag,
    text,
    tool_use_id,
    tool_name,
    tool_input,
    result_id,
    result_content,
    result_error,
    thinking,
    image_type,
    image_data,
    reasoning_model,
    reasoning_json,
    unknown_block,
    message_count,
};

fn representableFixture(allocator: std.mem.Allocator, variant: RepresentableVariant) !Conversation {
    var conversation = Conversation.init(allocator);
    errdefer conversation.deinit();
    var first = [_]message.Block{
        .{ .text = if (variant == .text) "hellO" else "hello" },
        .{ .unknown = if (variant == .unknown_block) "{\"type\":\"future\",\"v\":2}" else "{\"type\":\"future\",\"v\":1}" },
    };
    var first_extras = [_]message.BlockExtra{.{
        .block_index = if (variant == .block_extra_index) 1 else 0,
        .extra_json = if (variant == .block_extra_json) "\"b\":2" else "\"b\":1",
    }};
    var second = [_]message.Block{
        if (variant == .tag) .{ .text = "reasoning" } else .{ .thinking = if (variant == .thinking) "reasoninG" else "reasoning" },
        .{ .tool_use = .{
            .id = if (variant == .tool_use_id) "call-2" else "call-1",
            .name = if (variant == .tool_name) "Write" else "Read",
            .input = if (variant == .tool_input) "{\"path\":\"b\"}" else "{\"path\":\"a\"}",
        } },
        .{ .reasoning_item = .{
            .model = if (variant == .reasoning_model) "model-b" else "model-a",
            .json = if (variant == .reasoning_json) "{\"id\":2}" else "{\"id\":1}",
        } },
    };
    var third = [_]message.Block{
        .{ .tool_result = .{
            .tool_use_id = if (variant == .result_id) "call-2" else "call-1",
            .content = if (variant == .result_content) "fail" else "ok",
            .is_error = variant == .result_error,
            .delivered = variant == .unrepresented,
        } },
        .{ .image = .{
            .media_type = if (variant == .image_type) "image/jpeg" else "image/png",
            .data = if (variant == .image_data) "QkFE" else "R09P",
        } },
    };
    const items = [_]message.Message{
        .{
            .role = if (variant == .role) .assistant else .user,
            .blocks = &first,
            .delivered = variant == .unrepresented,
            .origin = if (variant == .unrepresented) .host else .participant,
            .unknown_origin = if (variant == .unknown_origin) "plugin" else "",
            .extra_json = if (variant == .extra_json) "\"k\":2" else "\"k\":1",
            .block_extras = &first_extras,
        },
        .{ .role = .assistant, .blocks = if (variant == .block_count) second[0..2] else &second, .delivered = variant == .unrepresented },
        .{ .role = .user, .blocks = &third },
    };
    for (items[0..if (variant == .message_count) 2 else 3]) |item| {
        const owned = try item.dupe(allocator);
        conversation.append(owned) catch |err| {
            owned.deinit(allocator);
            return err;
        };
    }
    return conversation;
}

test "representableEqual ignores what the checkpoint codec drops and compares everything it keeps" {
    const allocator = std.testing.allocator;
    var base = try representableFixture(allocator, .base);
    defer base.deinit();
    for (std.enums.values(RepresentableVariant)) |variant| {
        var other = try representableFixture(allocator, variant);
        defer other.deinit();
        const expect_equal = variant == .base or variant == .unrepresented;
        try std.testing.expectEqual(expect_equal, representableEqual(base.messages.items, other.messages.items));
        try std.testing.expectEqual(expect_equal, representableEqual(other.messages.items, base.messages.items));
    }
}

test "a checkpoint keeps an image reference on a text and a tool result block to the byte, and tells one from another" {
    const a = std.testing.allocator;
    const Fixture = struct {
        fn build(on_text: []const u8, on_result: []const u8) !Conversation {
            var conversation = Conversation.init(a);
            errdefer conversation.deinit();
            var user = [_]message.Block{ .{ .text = "What is wrong here?" }, .{ .text = "[An image is kept in the session.]" } };
            var user_extras = [_]message.BlockExtra{.{ .block_index = 1, .extra_json = on_text }};
            var call = [_]message.Block{.{ .tool_use = .{ .id = "toolu_01", .name = "Read", .input = "{}" } }};
            var result = [_]message.Block{.{ .tool_result = .{ .tool_use_id = "toolu_01", .content = "[The image is kept in the session.]", .is_error = false } }};
            var result_extras = [_]message.BlockExtra{.{ .block_index = 0, .extra_json = on_result }};
            for ([_]message.Message{
                .{ .role = .user, .blocks = &user, .block_extras = &user_extras },
                .{ .role = .assistant, .blocks = &call },
                .{ .role = .user, .blocks = &result, .block_extras = &result_extras },
            }) |item| try conversation.append(try item.dupe(a));
            return conversation;
        }
    };
    const on_text = "\"image_ref\":{\"artifact_id\":\"sha256:" ++ "a" ** 64 ++ "\",\"media_type\":\"image/png\",\"bytes\":70,\"withheld\":\"provider_rejected\",\"later\":{\"b\":2,  \"a\":1}}";
    const on_result = "\"image_ref\":{\"artifact_id\":\"sha256:" ++ "b" ** 64 ++ "\",\"media_type\":\"image/png\",\"bytes\":70}";
    var conversation = try Fixture.build(on_text, on_result);
    defer conversation.deinit();
    var sink: TestSink = .{ .allocator = a };
    defer sink.deinit();
    _ = try exportToSink(.{
        .session_id = core.session_id.gen(),
        .checkpoint_generation = 1,
        .last_run_id = 1,
        .last_compact_id = 0,
        .terminal_id = 1,
        .terminal_kind = .run,
        .model = "image-model",
        .conversation = &conversation,
        .conversation_mode = .full,
    }, .{ .hard_bytes = 1024 * 1024 }, .{ .ctx = &sink, .write_fn = TestSink.write });
    var decoded = try decodeFixture(a, sink.bytes.items);
    defer decoded.deinit();
    const restored = decoded.conversation.messages.items;
    try std.testing.expect(representableEqual(conversation.messages.items, restored));
    try std.testing.expectEqualStrings(on_text, restored[0].blockExtraJson(1).?);
    try std.testing.expectEqualStrings(on_result, restored[2].blockExtraJson(0).?);
    var changed = try Fixture.build(on_text, on_text);
    defer changed.deinit();
    try std.testing.expect(!representableEqual(changed.messages.items, restored));
}

test "representableEqual covers every field of the types the checkpoint codec writes" {
    const Expect = struct {
        fn fields(comptime T: type, comptime names: []const []const u8) !void {
            const actual = std.meta.fieldNames(T);
            try std.testing.expectEqual(names.len, actual.len);
            inline for (names, actual) |name, field| try std.testing.expectEqualStrings(name, field);
        }
    };
    try Expect.fields(message.Message, &.{ "role", "blocks", "delivered", "origin", "unknown_origin", "extra_json", "block_extras" });
    try Expect.fields(message.Block, &.{ "text", "tool_use", "tool_result", "thinking", "image", "reasoning_item", "unknown" });
    try Expect.fields(message.BlockExtra, &.{ "block_index", "extra_json" });
    try Expect.fields(message.ToolUse, &.{ "id", "name", "input" });
    try Expect.fields(message.ToolResult, &.{ "tool_use_id", "content", "is_error", "delivered" });
    try Expect.fields(message.Image, &.{ "media_type", "data" });
    try Expect.fields(message.ReasoningItem, &.{ "model", "json" });
}

test "cleared user image drops durable checkpoint usage and roundtrips as text placeholder" {
    const allocator = std.testing.allocator;
    var conversation = Conversation.init(allocator);
    defer conversation.deinit();
    const img_data = "A" ** 8192;
    try conversation.appendUserParts(&.{
        .{ .text = "screenshot 1" },
        .{ .image = .{ .media_type = "image/png", .data = img_data } },
    });
    try conversation.appendText(.assistant, "noted");
    conversation.markDelivered(.{ .image_placeholder_ids = &.{} });
    try conversation.appendUserParts(&.{
        .{ .text = "screenshot 2" },
        .{ .image = .{ .media_type = "image/png", .data = "B" ** 8192 } },
    });

    const limits = Limits{ .hard_bytes = 1024 * 1024 };
    const snap = Snapshot{
        .session_id = core.session_id.gen(),
        .checkpoint_generation = 1,
        .last_run_id = 1,
        .last_compact_id = 0,
        .terminal_kind = .run,
        .terminal_id = 1,
        .model = "claude-sonnet-4",
        .conversation = &conversation,
        .policy_generation = 1,
        .catalog_generation = 1,
        .authority = .{ .skill = "", .permission = "", .mcp = "" },
    };
    const before = try measureSnapshot(snap, limits);
    const trimmed = core.result_projection.trimDeliveredImageBytes(&conversation, 8192 + 128);
    try std.testing.expectEqual(@as(usize, 1), trimmed.reduction.cleared);
    const after = try measureSnapshot(snap, limits);
    try std.testing.expect(before.total_bytes - after.total_bytes > 7500);

    var sink = TestSink{ .allocator = allocator };
    defer sink.deinit();
    _ = try exportToSink(snap, limits, .{ .ctx = &sink, .write_fn = TestSink.write });
    var decoded = try decodeFixture(allocator, sink.bytes.items);
    defer decoded.deinit();
    try std.testing.expect(decoded.conversation.messages.items[0].blocks[1] == .text);
    try std.testing.expectEqualStrings(
        core.conversation.USER_IMAGE_CLEARED_STUB,
        decoded.conversation.messages.items[0].blocks[1].text,
    );
    try std.testing.expect(decoded.conversation.messages.items[2].blocks[1] == .image);
}

test "incremental checkpoint exports the same suffix for short and long histories and verifies the retained prefix" {
    const a = std.testing.allocator;
    const limits: Limits = .{ .hard_bytes = 4 * 1024 * 1024 };
    for ([_]usize{ 1, 1024 }) |history_count| {
        var conversation = Conversation.init(a);
        defer conversation.deinit();
        for (0..history_count) |_| try conversation.appendText(.user, "prior message");
        var snapshot: Snapshot = .{
            .session_id = core.session_id.gen(),
            .checkpoint_generation = 1,
            .last_run_id = 0,
            .last_compact_id = 0,
            .terminal_id = 0,
            .terminal_kind = .none,
            .model = "incremental",
            .conversation = &conversation,
            .conversation_mode = .full,
        };
        var meta: TestSink = .{ .allocator = a };
        defer meta.deinit();
        var log: TestSink = .{ .allocator = a };
        defer log.deinit();
        const metadata_sink: Sink = .{ .ctx = &meta, .write_fn = TestSink.write };
        const message_sink: Sink = .{ .ctx = &log, .write_fn = TestSink.write };
        const base = try exportIncrement(snapshot, limits, metadata_sink, message_sink, .{});
        const old_bytes = log.bytes.items.len;
        snapshot.checkpoint_generation += 1;
        try conversation.appendText(.user, "hello");
        try conversation.appendText(.assistant, "world");
        meta.bytes.clearRetainingCapacity();
        const appended = try exportIncrement(snapshot, limits, metadata_sink, message_sink, base.messages);
        try std.testing.expectEqual(@as(usize, 38), log.bytes.items.len - old_bytes);
        try meta.bytes.appendSlice(a, log.bytes.items);
        try meta.bytes.appendSlice(a, &appended.report.digest);
        try std.testing.expectEqual(appended.report.total_bytes, meta.bytes.items.len);
        var source: TestSource = .{ .bytes = meta.bytes.items, .step = 5 };
        var decoded = try decodeFromSource(a, .{ .ctx = &source, .read_fn = TestSource.read }, limits);
        defer decoded.deinit();
        try std.testing.expectEqualDeep(conversation.messages.items, decoded.conversation.messages.items);
        meta.bytes.items[meta.bytes.items.len - DIGEST_BYTES - log.bytes.items.len + 14] ^= 1;
        source.offset = 0;
        try std.testing.expectError(error.Corrupt, decodeFromSource(a, .{ .ctx = &source, .read_fn = TestSource.read }, limits));
    }
}

test "checkpoint preserves message extensions across full and incremental export while keeping plain checkpoints on legacy marker" {
    const a = std.testing.allocator;
    const limits: Limits = .{ .hard_bytes = 4 * 1024 * 1024 };

    var plain_conv = Conversation.init(a);
    defer plain_conv.deinit();
    try plain_conv.appendText(.user, "plain");
    const plain_snap: Snapshot = .{
        .session_id = core.session_id.gen(),
        .checkpoint_generation = 1,
        .last_run_id = 1,
        .last_compact_id = 0,
        .terminal_id = 1,
        .terminal_kind = .run,
        .model = "plain-model",
        .conversation = &plain_conv,
        .conversation_mode = .full,
    };
    var plain_sink: TestSink = .{ .allocator = a };
    defer plain_sink.deinit();
    _ = try exportToSink(plain_snap, limits, .{ .ctx = &plain_sink, .write_fn = TestSink.write });
    try std.testing.expectEqual(CHECKPOINT_COMPATIBILITY_MARKER, getInt(plain_sink.bytes.items[0..HEADER_BYTES], 20, u32));

    var ext_conv = Conversation.init(a);
    defer ext_conv.deinit();
    var b0 = [_]message.Block{
        .{ .text = "hi" },
        .{ .unknown = "{\"type\":\"audio_clip\",\"ms\":420}" },
    };
    var be0 = [_]message.BlockExtra{.{ .block_index = 0, .extra_json = "\"citation\":{\"line\":7}" }};
    const m0 = try (message.Message{
        .role = .user,
        .blocks = &b0,
        .origin = .host,
        .extra_json = "\"trace_id\":\"tr-ckpt\"",
        .block_extras = &be0,
    }).dupe(a);
    try ext_conv.append(m0);

    var b1 = [_]message.Block{.{ .text = "auto" }};
    const m1 = try (message.Message{
        .role = .assistant,
        .blocks = &b1,
        .origin = .participant,
        .unknown_origin = "automation_bot",
        .extra_json = "\"server_hint\":{\"tier\":\"fast\"}",
    }).dupe(a);
    try ext_conv.append(m1);

    var ext_snap: Snapshot = .{
        .session_id = core.session_id.gen(),
        .checkpoint_generation = 1,
        .last_run_id = 1,
        .last_compact_id = 0,
        .terminal_id = 1,
        .terminal_kind = .run,
        .model = "ext-model",
        .conversation = &ext_conv,
        .conversation_mode = .full,
    };
    var full_sink: TestSink = .{ .allocator = a };
    defer full_sink.deinit();
    _ = try exportToSink(ext_snap, limits, .{ .ctx = &full_sink, .write_fn = TestSink.write });
    try std.testing.expectEqual(MESSAGE_EXTENSIONS_COMPATIBILITY_MARKER, getInt(full_sink.bytes.items[0..HEADER_BYTES], 20, u32));
    var decoded_full = try decodeFixture(a, full_sink.bytes.items);
    defer decoded_full.deinit();
    try std.testing.expect(representableEqual(ext_conv.messages.items, decoded_full.conversation.messages.items));
    try std.testing.expectEqualStrings("\"trace_id\":\"tr-ckpt\"", decoded_full.conversation.messages.items[0].extra_json);
    try std.testing.expectEqualStrings("\"citation\":{\"line\":7}", decoded_full.conversation.messages.items[0].blockExtraJson(0).?);
    try std.testing.expectEqualStrings("{\"type\":\"audio_clip\",\"ms\":420}", decoded_full.conversation.messages.items[0].blocks[1].unknown);
    try std.testing.expectEqual(message.Message.Origin.host, decoded_full.conversation.messages.items[1].origin);
    try std.testing.expectEqualStrings("automation_bot", decoded_full.conversation.messages.items[1].unknown_origin);
    try std.testing.expectEqualStrings("\"server_hint\":{\"tier\":\"fast\"}", decoded_full.conversation.messages.items[1].extra_json);

    var meta_sink: TestSink = .{ .allocator = a };
    defer meta_sink.deinit();
    var log_sink: TestSink = .{ .allocator = a };
    defer log_sink.deinit();
    const base_inc = try exportIncrement(
        ext_snap,
        limits,
        .{ .ctx = &meta_sink, .write_fn = TestSink.write },
        .{ .ctx = &log_sink, .write_fn = TestSink.write },
        .{},
    );
    ext_snap.checkpoint_generation += 1;
    var b2 = [_]message.Block{.{ .unknown = "{\"type\":\"citation_card\",\"id\":9}" }};
    const m2 = try (message.Message{
        .role = .assistant,
        .blocks = &b2,
        .unknown_origin = "plugin_v2",
    }).dupe(a);
    try ext_conv.append(m2);
    meta_sink.bytes.clearRetainingCapacity();
    const next_inc = try exportIncrement(
        ext_snap,
        limits,
        .{ .ctx = &meta_sink, .write_fn = TestSink.write },
        .{ .ctx = &log_sink, .write_fn = TestSink.write },
        base_inc.messages,
    );
    try std.testing.expectEqual(MESSAGE_EXTENSIONS_COMPATIBILITY_MARKER, getInt(meta_sink.bytes.items[0..HEADER_BYTES], 20, u32));
    try meta_sink.bytes.appendSlice(a, log_sink.bytes.items);
    try meta_sink.bytes.appendSlice(a, &next_inc.report.digest);
    var decoded_inc = try decodeFixture(a, meta_sink.bytes.items);
    defer decoded_inc.deinit();
    try std.testing.expect(representableEqual(ext_conv.messages.items, decoded_inc.conversation.messages.items));

    var tampered = try a.dupe(u8, full_sink.bytes.items);
    defer a.free(tampered);
    putInt(tampered[0..HEADER_BYTES], 20, u32, CHECKPOINT_COMPATIBILITY_MARKER);
    putInt(tampered[0..HEADER_BYTES], 28, u32, section_count);
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    h.update(tampered[0 .. tampered.len - DIGEST_BYTES]);
    var digest: [DIGEST_BYTES]u8 = undefined;
    h.final(&digest);
    @memcpy(tampered[tampered.len - DIGEST_BYTES ..], &digest);
    try std.testing.expectError(error.Corrupt, decodeFixture(a, tampered));
}

const DELIVERY_TEST_PNG = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==";
const DELIVERY_TEST_RESULT = "{\"type\":\"image\",\"media_type\":\"image/png\",\"data\":\"" ++ DELIVERY_TEST_PNG ++ "\"}";

fn appendDeliveryFixture(conversation: *Conversation, image_delivered: bool, text_delivered: bool) !void {
    const a = conversation.allocator;
    var prompt = [_]message.Block{.{ .text = "look" }};
    try conversation.append(try (message.Message{ .role = .user, .blocks = &prompt, .delivered = text_delivered }).dupe(a));
    var use = [_]message.Block{
        .{ .tool_use = .{ .id = "t1", .name = "Read", .input = "{}" } },
        .{ .tool_use = .{ .id = "t2", .name = "Read", .input = "{}" } },
    };
    try conversation.append(try (message.Message{ .role = .assistant, .blocks = &use, .delivered = text_delivered }).dupe(a));
    var results = [_]message.Block{
        .{ .tool_result = .{ .tool_use_id = "t1", .content = DELIVERY_TEST_RESULT, .delivered = image_delivered } },
        .{ .tool_result = .{ .tool_use_id = "t2", .content = "plain text", .delivered = text_delivered } },
    };
    try conversation.append(try (message.Message{ .role = .user, .blocks = &results, .delivered = image_delivered }).dupe(a));
    var picture = [_]message.Block{
        .{ .text = "and this" },
        .{ .image = .{ .media_type = "image/png", .data = DELIVERY_TEST_PNG } },
    };
    try conversation.append(try (message.Message{ .role = .user, .blocks = &picture, .delivered = image_delivered }).dupe(a));
    var later = [_]message.Block{.{ .image = .{ .media_type = "image/png", .data = DELIVERY_TEST_PNG } }};
    try conversation.append(try (message.Message{ .role = .user, .blocks = &later }).dupe(a));
}

fn deliverySnapshot(conversation: *Conversation) Snapshot {
    return .{
        .session_id = core.session_id.gen(),
        .checkpoint_generation = 1,
        .last_run_id = 1,
        .last_compact_id = 0,
        .terminal_id = 1,
        .terminal_kind = .run,
        .model = "delivery-model",
        .conversation = conversation,
        .conversation_mode = .full,
    };
}

test "a checkpoint without a delivered image is byte for byte the one written before image delivery was persisted" {
    const a = std.testing.allocator;
    const limits: Limits = .{ .hard_bytes = 4 * 1024 * 1024 };
    var flagged = Conversation.init(a);
    defer flagged.deinit();
    try appendDeliveryFixture(&flagged, false, true);
    var cleared = Conversation.init(a);
    defer cleared.deinit();
    try appendDeliveryFixture(&cleared, false, false);
    const flagged_snapshot = deliverySnapshot(&flagged);
    var cleared_snapshot = deliverySnapshot(&cleared);
    cleared_snapshot.session_id = flagged_snapshot.session_id;
    var flagged_sink: TestSink = .{ .allocator = a };
    defer flagged_sink.deinit();
    var cleared_sink: TestSink = .{ .allocator = a };
    defer cleared_sink.deinit();
    _ = try exportToSink(flagged_snapshot, limits, .{ .ctx = &flagged_sink, .write_fn = TestSink.write });
    _ = try exportToSink(cleared_snapshot, limits, .{ .ctx = &cleared_sink, .write_fn = TestSink.write });
    try std.testing.expectEqual(CHECKPOINT_COMPATIBILITY_MARKER, getInt(flagged_sink.bytes.items[0..HEADER_BYTES], 20, u32));
    try std.testing.expectEqualSlices(u8, cleared_sink.bytes.items, flagged_sink.bytes.items);
    try std.testing.expectEqual(@as(u64, 0), deliveredImagesFingerprint(flagged.messages.items));
}

test "delivered images survive full and incremental export, and a prefix whose delivery changed is not reused" {
    const a = std.testing.allocator;
    const limits: Limits = .{ .hard_bytes = 4 * 1024 * 1024 };
    var conversation = Conversation.init(a);
    defer conversation.deinit();
    try appendDeliveryFixture(&conversation, true, true);
    const snapshot = deliverySnapshot(&conversation);

    var full_sink: TestSink = .{ .allocator = a };
    defer full_sink.deinit();
    _ = try exportToSink(snapshot, limits, .{ .ctx = &full_sink, .write_fn = TestSink.write });
    try std.testing.expectEqual(MESSAGE_EXTENSIONS_COMPATIBILITY_MARKER, getInt(full_sink.bytes.items[0..HEADER_BYTES], 20, u32));
    var decoded = try decodeFixture(a, full_sink.bytes.items);
    defer decoded.deinit();
    const items = decoded.conversation.messages.items;
    try std.testing.expect(items[2].blocks[0].tool_result.delivered);
    try std.testing.expect(!items[2].blocks[1].tool_result.delivered);
    try std.testing.expect(items[3].delivered);
    try std.testing.expect(!items[4].delivered);
    try std.testing.expect(!items[0].delivered and !items[1].delivered);
    try std.testing.expect(representableEqual(conversation.messages.items, items));

    var fresh = Conversation.init(a);
    defer fresh.deinit();
    try appendDeliveryFixture(&fresh, false, false);
    var fresh_snapshot = deliverySnapshot(&fresh);
    var meta_sink: TestSink = .{ .allocator = a };
    defer meta_sink.deinit();
    var log_sink: TestSink = .{ .allocator = a };
    defer log_sink.deinit();
    const base = try exportIncrement(fresh_snapshot, limits, .{ .ctx = &meta_sink, .write_fn = TestSink.write }, .{ .ctx = &log_sink, .write_fn = TestSink.write }, .{});
    try std.testing.expectEqual(CHECKPOINT_COMPATIBILITY_MARKER, getInt(meta_sink.bytes.items[0..HEADER_BYTES], 20, u32));
    try std.testing.expect(prefixDeliveryCurrent(fresh_snapshot, base.messages));
    fresh.markDelivered(.{ .image_placeholder_ids = &.{} });
    try std.testing.expect(!prefixDeliveryCurrent(fresh_snapshot, base.messages));

    fresh_snapshot.checkpoint_generation += 1;
    meta_sink.bytes.clearRetainingCapacity();
    log_sink.bytes.clearRetainingCapacity();
    const next = try exportIncrement(fresh_snapshot, limits, .{ .ctx = &meta_sink, .write_fn = TestSink.write }, .{ .ctx = &log_sink, .write_fn = TestSink.write }, .{});
    try std.testing.expectEqual(MESSAGE_EXTENSIONS_COMPATIBILITY_MARKER, getInt(meta_sink.bytes.items[0..HEADER_BYTES], 20, u32));
    try std.testing.expect(prefixDeliveryCurrent(fresh_snapshot, next.messages));
    try meta_sink.bytes.appendSlice(a, log_sink.bytes.items);
    try meta_sink.bytes.appendSlice(a, &next.report.digest);
    var decoded_increment = try decodeFixture(a, meta_sink.bytes.items);
    defer decoded_increment.deinit();
    const restored = decoded_increment.conversation.messages.items;
    try std.testing.expect(restored[2].blocks[0].tool_result.delivered);
    try std.testing.expect(restored[3].delivered and restored[4].delivered);
    try std.testing.expectEqual(next.messages.delivered_images, decoded_increment.saved.?.messages.delivered_images);
}

test "pendingImageDeliveryBytes and userPartsDeliveryTrailerBytes match exact markDelivered checkpoint growth" {
    const a = std.testing.allocator;
    const limits: Limits = .{ .hard_bytes = 4 * 1024 * 1024 };

    try std.testing.expectEqual(@as(u64, 0), try userPartsDeliveryTrailerBytes(&.{.{ .text = "only text" }}));
    try std.testing.expectEqual(
        SINGLE_IMAGE_DELIVERY_TRAILER_BYTES,
        try userPartsDeliveryTrailerBytes(&.{
            .{ .text = "one" },
            .{ .image = .{ .media_type = "image/png", .data = "AAAA" } },
        }),
    );
    try std.testing.expectEqual(
        @as(u64, 5 + 4 * 3),
        try userPartsDeliveryTrailerBytes(&.{
            .{ .image = .{ .media_type = "image/png", .data = "AAAA" } },
            .{ .text = "mid" },
            .{ .image = .{ .media_type = "image/png", .data = "BBBB" } },
            .{ .image = .{ .media_type = "image/png", .data = "CCCC" } },
        }),
    );

    var conv = Conversation.init(a);
    defer conv.deinit();
    const img_json = "{\"type\":\"image\",\"media_type\":\"image/png\",\"data\":\"AAAA\"}";
    const img_json_2 = "{\"type\":\"image\",\"media_type\":\"image/png\",\"data\":\"BBBB\"}";

    try conv.appendUserParts(&.{
        .{ .text = "archived" },
        .{ .image = .{ .media_type = "image/png", .data = "AAAA" } },
    });
    conv.compact_boundary = 1;

    try conv.appendUserParts(&.{
        .{ .text = "plain multi" },
        .{ .image = .{ .media_type = "image/png", .data = "AAAA" } },
        .{ .image = .{ .media_type = "image/png", .data = "BBBB" } },
    });

    try conv.appendUserParts(&.{
        .{ .text = "already delivered" },
        .{ .image = .{ .media_type = "image/png", .data = "AAAA" } },
    });
    conv.messages.items[conv.messages.items.len - 1].delivered = true;

    try conv.appendUserParts(&.{
        .{ .text = "has extra_json" },
        .{ .image = .{ .media_type = "image/png", .data = "AAAA" } },
    });
    conv.messages.items[conv.messages.items.len - 1].extra_json = try a.dupe(u8, "{\"k\":1}");

    const tool_blocks = try a.alloc(message.Block, 3);
    tool_blocks[0] = .{ .tool_result = .{
        .tool_use_id = try a.dupe(u8, "tu_1"),
        .content = try a.dupe(u8, img_json),
        .is_error = false,
        .delivered = true,
    } };
    tool_blocks[1] = .{ .tool_result = .{
        .tool_use_id = try a.dupe(u8, "tu_2"),
        .content = try a.dupe(u8, img_json_2),
        .is_error = false,
        .delivered = false,
    } };
    tool_blocks[2] = .{ .tool_result = .{
        .tool_use_id = try a.dupe(u8, "tu_3"),
        .content = try a.dupe(u8, "plain text"),
        .is_error = false,
        .delivered = false,
    } };
    try conv.messages.append(a, .{ .role = .user, .blocks = tool_blocks });

    const expected_pending: u64 = (5 + 4 * 2) + 0 + (4 + 4 * 1) + (4 * 1);
    try std.testing.expectEqual(expected_pending, try pendingImageDeliveryBytes(&conv));

    const snapshot = Snapshot{
        .session_id = SessionId.fromSlice("0123456789abcdef01234567").?,
        .checkpoint_generation = 1,
        .last_run_id = 1,
        .last_compact_id = 0,
        .terminal_kind = .run,
        .terminal_id = 1,
        .model = "claude-sonnet-4-20250514",
        .conversation = &conv,
    };
    const before = try measureSnapshot(snapshot, limits);
    conv.markDelivered(.{ .image_placeholder_ids = &.{} });
    const after = try measureSnapshot(snapshot, limits);
    try std.testing.expectEqual(expected_pending, after.total_bytes - before.total_bytes);
    try std.testing.expectEqual(@as(u64, 0), try pendingImageDeliveryBytes(&conv));
}

const Revision37Header = struct {
    const Refusal = error{ Corrupt, UnsupportedSchema, IncompatibleAbi };

    fn check(header: *const [HEADER_BYTES]u8) Refusal!void {
        if (!std.mem.eql(u8, header[0..16], "METASK-R6-CKPT\x00\x00")) return error.Corrupt;
        switch (std.mem.readInt(u32, header[16..20], .little)) {
            1, 2, 3 => {},
            else => return error.UnsupportedSchema,
        }
        switch (std.mem.readInt(u32, header[20..24], .little)) {
            8, 9, 10, 11 => {},
            else => return error.IncompatibleAbi,
        }
    }
};

test "a content id rides marker 12 with every other section, and revision 37 refuses it as incompatible, not as corrupt" {
    const allocator = std.testing.allocator;
    var conversation = Conversation.init(allocator);
    defer conversation.deinit();
    try conversation.appendText(.user, "hello");
    try conversation.appendHostText("from the host");
    conversation.messages.items[1].unknown_origin = try allocator.dupe(u8, "later_origin");
    const limits = Limits{ .hard_bytes = 1024 * 1024 };
    const version = core.content_id.Transcript.of("{}\n").with(1, "what came before");
    for ([_]?ContentId{ null, .none, version }) |content| for ([_][]const u8{ "", "GOALSECTION" }) |goal| {
        var sink = TestSink{ .allocator = allocator };
        defer sink.deinit();
        const report = try exportToSink(.{
            .session_id = core.session_id.gen(),
            .checkpoint_generation = 1,
            .last_run_id = 0,
            .last_compact_id = 0,
            .terminal_kind = .none,
            .terminal_id = 0,
            .model = "model",
            .conversation = &conversation,
            .prompt_profile = "PROFILE",
            .goal = goal,
            .content_id = content,
            .conversation_mode = .full,
        }, limits, .{ .ctx = &sink, .write_fn = TestSink.write });
        try std.testing.expectEqual(report.total_bytes, sink.bytes.items.len);
        const marker = getInt(sink.bytes.items[0..HEADER_BYTES], 20, u32);
        var source = TestSource{ .bytes = sink.bytes.items, .step = 7 };
        var decoded = try decodeFromSource(allocator, .{ .ctx = &source, .read_fn = TestSource.read }, limits);
        defer decoded.deinit();
        try std.testing.expectEqualStrings("PROFILE", decoded.prompt_profile);
        try std.testing.expectEqualStrings(goal, decoded.goal);
        try std.testing.expect(representableEqual(conversation.messages.items, decoded.conversation.messages.items));
        if (content) |expected| {
            try std.testing.expectEqual(CONTENT_ID_COMPATIBILITY_MARKER, marker);
            try std.testing.expect(decoded.content_id.?.eql(expected));
            try std.testing.expectError(error.IncompatibleAbi, Revision37Header.check(sink.bytes.items[0..HEADER_BYTES]));
        } else {
            try std.testing.expectEqual(MESSAGE_EXTENSIONS_COMPATIBILITY_MARKER, marker);
            try std.testing.expect(decoded.content_id == null);
            try Revision37Header.check(sink.bytes.items[0..HEADER_BYTES]);
        }
    };
}
