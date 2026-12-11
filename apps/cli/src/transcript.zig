const std = @import("std");
const sdk = @import("agentcore-sdk");

pub const Block = union(enum) {
    text: struct { text: []const u8, host_injected: bool },
    thinking: []const u8,
    image: struct { media_type: []const u8, data: []const u8 },
    tool_use: struct { id: []const u8, name: []const u8, input: []const u8 },
    tool_result: struct { tool_use_id: []const u8, content: []const u8, is_error: bool },
    reasoning_item: struct { model: []const u8 },
    unknown: []const u8,
};

pub const Message = struct {
    index: usize,
    role: enum { user, assistant },
    origin: enum { participant, host },
    blocks: []const Block,
};

pub const Error = error{ OutOfMemory, Refused, InvalidTranscript };

pub const Snapshot = struct {
    arena: std.heap.ArenaAllocator,
    session_id: []const u8,
    messages: []const Message,
    compact_boundary: usize,
    compact_summary: ?[]const u8,

    pub fn read(gpa: std.mem.Allocator, api: sdk.Api, runtime: *sdk.types.RuntimeHandle, cwd: []const u8, session_id: []const u8, page_size: usize) Error!Snapshot {
        if (page_size == 0 or page_size > 1000) return error.InvalidTranscript;
        var arena = std.heap.ArenaAllocator.init(gpa);
        errdefer arena.deinit();
        const scratch = arena.allocator();
        const id = try scratch.dupe(u8, session_id);
        var messages: std.ArrayList(Message) = .empty;
        var first: ?Page = null;
        var after_invocation = false;
        while (true) {
            const request = try std.json.Stringify.valueAlloc(scratch, .{
                .cwd = cwd,
                .session_id = id,
                .offset = messages.items.len,
                .limit = page_size,
            }, .{});
            var out = std.mem.zeroes(sdk.types.OwnedBytesV1);
            defer api.bufferRelease()(&out);
            var diagnostic = std.mem.zeroes(sdk.types.OwnedBytesV1);
            defer api.bufferRelease()(&diagnostic);
            const status = api.transcript().readMessages()(runtime, sdk.bytesView(request), &out, &diagnostic);
            if (status != sdk.types.STATUS_OK) return error.Refused;
            const bytes = if (out.ptr) |ptr| ptr[0..@intCast(out.len)] else return error.InvalidTranscript;
            const page = std.json.parseFromSliceLeaky(Page, scratch, bytes, .{
                .allocate = .alloc_always,
                .ignore_unknown_fields = true,
            }) catch |err| return switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                else => error.InvalidTranscript,
            };
            try validatePage(first, page, id, messages.items.len, page_size);
            if (first == null) first = page;
            for (page.messages) |message| {
                const blocks = try scratch.alloc(Block, message.blocks.len);
                var invocation = false;
                for (message.blocks, blocks) |block, *slot| {
                    slot.* = try block.decode();
                    if (message.role != .user or slot.* != .text) continue;
                    if (after_invocation) slot.text.host_injected = true;
                    if (try skillInvocationLine(scratch, slot.text.text)) |line| {
                        slot.text.text = line;
                        invocation = true;
                    }
                }
                after_invocation = invocation;
                try messages.append(scratch, .{
                    .index = message.index,
                    .role = message.role,
                    .origin = if (std.mem.eql(u8, message.origin, "host")) .host else .participant,
                    .blocks = blocks,
                });
            }
            if (page.next_offset == null) break;
        }
        return .{
            .arena = arena,
            .session_id = id,
            .messages = try messages.toOwnedSlice(scratch),
            .compact_boundary = first.?.compact_boundary,
            .compact_summary = first.?.compact_summary,
        };
    }

    pub fn deinit(self: *Snapshot) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

const skill_invocation_type = "metask.skill-invocation/v1";

pub fn skillInvocationLine(arena: std.mem.Allocator, text: []const u8) error{OutOfMemory}!?[]const u8 {
    if (std.mem.indexOf(u8, text, skill_invocation_type) == null) return null;
    const record = std.json.parseFromSliceLeaky(struct {
        type: []const u8,
        invocation_name: []const u8,
        arguments: struct { values: []const []const u8 = &.{} } = .{},
    }, arena, text, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => null,
    };
    if (!std.mem.eql(u8, record.type, skill_invocation_type)) return null;
    var line: std.Io.Writer.Allocating = .init(arena);
    line.writer.print("/{s}", .{record.invocation_name}) catch return error.OutOfMemory;
    for (record.arguments.values) |value| {
        const plain = value.len > 0 and std.mem.indexOfAny(u8, value, " \t\n\"'\\") == null;
        if (plain) {
            line.writer.print(" {s}", .{value}) catch return error.OutOfMemory;
        } else {
            line.writer.writeByte(' ') catch return error.OutOfMemory;
            std.json.Stringify.encodeJsonString(value, .{}, &line.writer) catch return error.OutOfMemory;
        }
    }
    return line.written();
}

const RawBlock = struct {
    type: []const u8,
    text: ?[]const u8 = null,
    host_injected: ?bool = null,
    thinking: ?[]const u8 = null,
    media_type: ?[]const u8 = null,
    data: ?[]const u8 = null,
    id: ?[]const u8 = null,
    name: ?[]const u8 = null,
    input: ?[]const u8 = null,
    tool_use_id: ?[]const u8 = null,
    content: ?[]const u8 = null,
    is_error: ?bool = null,
    model: ?[]const u8 = null,

    fn decode(self: RawBlock) Error!Block {
        if (std.mem.eql(u8, self.type, "text")) {
            return .{ .text = .{ .text = self.text orelse return error.InvalidTranscript, .host_injected = self.host_injected orelse return error.InvalidTranscript } };
        }
        if (std.mem.eql(u8, self.type, "thinking")) {
            return .{ .thinking = self.thinking orelse return error.InvalidTranscript };
        }
        if (std.mem.eql(u8, self.type, "image")) {
            return .{ .image = .{ .media_type = self.media_type orelse return error.InvalidTranscript, .data = self.data orelse return error.InvalidTranscript } };
        }
        if (std.mem.eql(u8, self.type, "tool_use")) {
            return .{ .tool_use = .{ .id = self.id orelse return error.InvalidTranscript, .name = self.name orelse return error.InvalidTranscript, .input = self.input orelse return error.InvalidTranscript } };
        }
        if (std.mem.eql(u8, self.type, "tool_result")) {
            return .{ .tool_result = .{ .tool_use_id = self.tool_use_id orelse return error.InvalidTranscript, .content = self.content orelse return error.InvalidTranscript, .is_error = self.is_error orelse return error.InvalidTranscript } };
        }
        if (std.mem.eql(u8, self.type, "reasoning_item")) {
            return .{ .reasoning_item = .{ .model = self.model orelse return error.InvalidTranscript } };
        }
        return .{ .unknown = self.type };
    }
};

const Page = struct {
    session_id: []const u8,
    total: usize,
    offset: usize,
    next_offset: ?usize,
    compact_boundary: usize,
    compact_summary: ?[]const u8,
    messages: []const struct {
        index: usize,
        role: @FieldType(Message, "role"),
        origin: []const u8,
        blocks: []const RawBlock,
    },
};

fn validatePage(first: ?Page, page: Page, id: []const u8, offset: usize, page_size: usize) Error!void {
    if (!std.mem.eql(u8, page.session_id, id) or page.offset != offset or page.messages.len > page_size or
        offset > page.total or page.messages.len > page.total - offset or page.compact_boundary > page.total)
        return error.InvalidTranscript;
    if (first) |previous| {
        if (page.total != previous.total or page.compact_boundary != previous.compact_boundary or
            !optionalTextEqual(page.compact_summary, previous.compact_summary)) return error.InvalidTranscript;
    }
    for (page.messages, offset..) |message, index| if (message.index != index) return error.InvalidTranscript;
    const end = offset + page.messages.len;
    if (page.next_offset) |next| {
        if (page.messages.len == 0 or next != end or next >= page.total) return error.InvalidTranscript;
    } else if (end != page.total) return error.InvalidTranscript;
}

fn optionalTextEqual(a: ?[]const u8, b: ?[]const u8) bool {
    if (a) |text| return if (b) |other| std.mem.eql(u8, text, other) else false;
    return b == null;
}

test "abi_session transcript rejects missing, repeated and changing pages" {
    const a = std.testing;
    const first: Page = .{
        .session_id = "session",
        .total = 2,
        .offset = 0,
        .next_offset = 1,
        .compact_boundary = 0,
        .compact_summary = null,
        .messages = &.{.{ .index = 0, .role = .user, .origin = "participant", .blocks = &.{} }},
    };
    try validatePage(null, first, "session", 0, 1);
    try a.expectError(error.InvalidTranscript, validatePage(first, first, "session", 1, 1));
    var skipped = first;
    skipped.next_offset = 2;
    try a.expectError(error.InvalidTranscript, validatePage(null, skipped, "session", 0, 1));
    var changed = first;
    changed.total = 3;
    try a.expectError(error.InvalidTranscript, validatePage(first, changed, "session", 0, 1));
}
