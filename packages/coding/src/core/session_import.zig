const std = @import("std");
const json_depth = @import("metacodes-base").util.json_depth;
const msg_mod = @import("metacodes-kernel").message;
const Conversation = @import("metacodes-kernel").conversation.Conversation;
const session_id = @import("metacodes-kernel").session_id;
const transcript = @import("transcript.zig");
const pfs = @import("platform").fs;

const Value = std.json.Value;
const Block = msg_mod.Block;
const Role = msg_mod.Role;

pub const MAX_SESSION_BYTES: usize = 256 * 1024 * 1024;

pub const Source = enum {
    claude_code,
    codex,
    workbuddy,
    dsh,

    const names = [_]struct { []const u8, Source }{
        .{ "claude-code", .claude_code },
        .{ "codex", .codex },
        .{ "workbuddy", .workbuddy },
        .{ "dsh", .dsh },
    };

    pub fn fromName(text: []const u8) ?Source {
        for (names) |entry| if (std.mem.eql(u8, text, entry[0])) return entry[1];
        return null;
    }

    pub fn name(self: Source) []const u8 {
        for (names) |entry| if (entry[1] == self) return entry[0];
        unreachable;
    }
};

pub const ParseError = error{ InvalidSession, EmptySession, OutOfMemory };

const InjectedBlock = struct { open: []const u8, close: []const u8 };

const injected_blocks = [_]InjectedBlock{
    .{ .open = "# AGENTS.md instructions", .close = "</INSTRUCTIONS>" },
    .{ .open = "<environment_context>", .close = "</environment_context>" },
    .{ .open = "<user_instructions>", .close = "</user_instructions>" },
    .{ .open = "<permissions instructions>", .close = "</permissions instructions>" },
    .{ .open = "<system-reminder>", .close = "</system-reminder>" },
    .{ .open = "<command-name>", .close = "</command-name>" },
    .{ .open = "<command-message>", .close = "</command-message>" },
    .{ .open = "<command-args>", .close = "</command-args>" },
    .{ .open = "<local-command-stdout>", .close = "</local-command-stdout>" },
    .{ .open = "<local-command-stderr>", .close = "</local-command-stderr>" },
    .{ .open = "<local-command-caveat>", .close = "</local-command-caveat>" },
};

const InlineImage = struct { media_type: []const u8, data: []const u8 };

const Draft = struct {
    role: Role,
    blocks: std.ArrayList(Block) = .empty,

    fn deinit(self: *Draft, gpa: std.mem.Allocator) void {
        for (self.blocks.items) |b| b.deinit(gpa);
        self.blocks.deinit(gpa);
    }
};

const Builder = struct {
    gpa: std.mem.Allocator,
    scratch: std.mem.Allocator,
    drafts: std.ArrayList(Draft) = .empty,

    fn deinit(self: *Builder) void {
        for (self.drafts.items) |*d| d.deinit(self.gpa);
        self.drafts.deinit(self.gpa);
    }

    fn push(self: *Builder, role: Role, block: Block) error{OutOfMemory}!void {
        errdefer block.deinit(self.gpa);
        const last = if (self.drafts.items.len > 0) &self.drafts.items[self.drafts.items.len - 1] else null;
        if (last == null or last.?.role != role) try self.drafts.append(self.gpa, .{ .role = role });
        const target = &self.drafts.items[self.drafts.items.len - 1];
        try target.blocks.append(self.gpa, block);
    }

    fn text(self: *Builder, role: Role, body: []const u8) error{OutOfMemory}!void {
        const kept = if (role == .user) withoutInjectedBlocks(body) else body;
        if (isBlank(kept)) return;
        try self.push(role, .{ .text = try self.gpa.dupe(u8, kept) });
    }

    fn toolUse(self: *Builder, id: []const u8, tool_name: []const u8, input: ?Value) error{OutOfMemory}!void {
        if (id.len == 0 or tool_name.len == 0) return;
        const input_json = try objectJson(self.scratch, input);
        const owned_id = try self.gpa.dupe(u8, id);
        errdefer self.gpa.free(owned_id);
        const owned_name = try self.gpa.dupe(u8, tool_name);
        errdefer self.gpa.free(owned_name);
        const owned_input = try self.gpa.dupe(u8, input_json);
        try self.push(.assistant, .{ .tool_use = .{ .id = owned_id, .name = owned_name, .input = owned_input } });
    }

    fn toolResult(self: *Builder, id: []const u8, content: []const u8, is_error: bool) error{OutOfMemory}!void {
        if (id.len == 0) return;
        const owned_id = try self.gpa.dupe(u8, id);
        errdefer self.gpa.free(owned_id);
        const owned_content = try self.gpa.dupe(u8, content);
        try self.push(.user, .{ .tool_result = .{ .tool_use_id = owned_id, .content = owned_content, .is_error = is_error, .delivered = true } });
    }

    fn toolOutput(self: *Builder, id: []const u8, output: ?Value, is_error: bool) error{OutOfMemory}!void {
        if (id.len == 0) return;
        try self.toolResult(id, try flattenText(self.scratch, output), is_error);
        const parts = output orelse return;
        if (parts != .array) return;
        for (parts.array.items) |part| if (inlineImage(part)) |img| try self.image(.user, img);
    }

    fn image(self: *Builder, role: Role, img: InlineImage) error{OutOfMemory}!void {
        const owned_type = try self.gpa.dupe(u8, img.media_type);
        errdefer self.gpa.free(owned_type);
        const owned_data = try self.gpa.dupe(u8, img.data);
        try self.push(role, .{ .image = .{ .media_type = owned_type, .data = owned_data } });
    }
};

fn isBlank(text: []const u8) bool {
    return std.mem.trim(u8, text, " \t\r\n").len == 0;
}

fn injectedBlockEnd(text: []const u8) ?usize {
    const start = text.len - std.mem.trimStart(u8, text, " \t\r\n").len;
    for (injected_blocks) |blk| {
        if (!std.mem.startsWith(u8, text[start..], blk.open)) continue;
        const close = std.mem.indexOfPos(u8, text, start, blk.close) orelse continue;
        return close + blk.close.len;
    }
    return null;
}

fn withoutInjectedBlocks(body: []const u8) []const u8 {
    var rest = body;
    while (injectedBlockEnd(rest)) |end| rest = std.mem.trimStart(u8, rest[end..], " \t\r\n");
    return rest;
}

fn inlineImage(part: Value) ?InlineImage {
    const kind = str(part, "type") orelse return null;
    if (std.mem.eql(u8, kind, "image")) {
        const source = field(part, "source") orelse return null;
        const source_kind = str(source, "type") orelse return null;
        if (!std.mem.eql(u8, source_kind, "base64")) return null;
        const media_type = str(source, "media_type") orelse return null;
        const data = str(source, "data") orelse return null;
        if (media_type.len == 0 or data.len == 0) return null;
        return .{ .media_type = media_type, .data = data };
    }
    if (std.mem.eql(u8, kind, "input_image")) {
        const url = str(part, "image_url") orelse return null;
        if (!std.mem.startsWith(u8, url, "data:")) return null;
        const rest = url["data:".len..];
        const marker = ";base64,";
        const at = std.mem.indexOf(u8, rest, marker) orelse return null;
        if (at == 0 or at + marker.len == rest.len) return null;
        return .{ .media_type = rest[0..at], .data = rest[at + marker.len ..] };
    }
    return null;
}

fn field(v: Value, key: []const u8) ?Value {
    if (v != .object) return null;
    return v.object.get(key);
}

fn str(v: Value, key: []const u8) ?[]const u8 {
    const f = field(v, key) orelse return null;
    return if (f == .string) f.string else null;
}

fn flag(v: Value, key: []const u8) bool {
    const f = field(v, key) orelse return false;
    return f == .bool and f.bool;
}

fn objectJson(scratch: std.mem.Allocator, input: ?Value) error{OutOfMemory}![]const u8 {
    const v = input orelse return "{}";
    if (json_depth.valueExceeds(v, json_depth.max_depth)) return "{}";
    switch (v) {
        .object => return stringify(scratch, v),
        .null => return "{}",
        .string => |s| {
            const parsed = json_depth.parseFromSliceLeaky(Value, scratch, s, .{}) catch null;
            if (parsed) |p| if (p == .object) return s;
        },
        else => {},
    }
    var wrapper: std.json.ObjectMap = .empty;
    try wrapper.put(scratch, "input", v);
    return stringify(scratch, .{ .object = wrapper });
}

fn stringify(scratch: std.mem.Allocator, v: Value) error{OutOfMemory}![]const u8 {
    return json_depth.writeAlloc(scratch, v, .{}) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.JsonNestingTooDeep => "{}",
    };
}

fn flattenText(scratch: std.mem.Allocator, v: ?Value) error{OutOfMemory}![]const u8 {
    const value = v orelse return "";
    switch (value) {
        .string => |s| return s,
        .array => |items| {
            var out: std.ArrayList(u8) = .empty;
            for (items.items) |item| {
                const piece = switch (item) {
                    .string => |s| s,
                    .object => str(item, "text") orelse continue,
                    else => continue,
                };
                if (out.items.len > 0) try out.append(scratch, '\n');
                try out.appendSlice(scratch, piece);
            }
            return out.items;
        },
        .object => {
            if (json_depth.valueExceeds(value, json_depth.max_depth)) return "";
            if (str(value, "text")) |t| return t;
            if (field(value, "content")) |c| return flattenText(scratch, c);
            return stringify(scratch, value);
        },
        .null => return "",
        else => return stringify(scratch, value),
    }
}

fn eachJsonLine(scratch: std.mem.Allocator, bytes: []const u8, ctx: anytype, comptime each: fn (@TypeOf(ctx), Value) error{OutOfMemory}!void) ParseError!void {
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    var seen_any = false;
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0) continue;
        const v = std.json.parseFromSliceLeaky(Value, scratch, line, .{}) catch {
            if (lines.peek() == null) break;
            return error.InvalidSession;
        };
        seen_any = true;
        try each(ctx, v);
    }
    if (!seen_any) return error.InvalidSession;
}

fn claudeCodeLine(b: *Builder, record: Value) error{OutOfMemory}!void {
    const kind = str(record, "type") orelse return;
    const role: Role = if (std.mem.eql(u8, kind, "user")) .user else if (std.mem.eql(u8, kind, "assistant")) .assistant else return;
    if (flag(record, "isMeta") or flag(record, "isSidechain")) return;
    const message = field(record, "message") orelse return;
    try claudeContent(b, role, field(message, "content"));
}

fn claudeContent(b: *Builder, role: Role, content: ?Value) error{OutOfMemory}!void {
    const c = content orelse return;
    switch (c) {
        .string => |s| try b.text(role, s),
        .array => |items| for (items.items) |block| {
            const kind = str(block, "type") orelse continue;
            if (std.mem.eql(u8, kind, "text")) {
                try b.text(role, str(block, "text") orelse "");
            } else if (std.mem.eql(u8, kind, "tool_use")) {
                try b.toolUse(str(block, "id") orelse "", str(block, "name") orelse "", field(block, "input"));
            } else if (std.mem.eql(u8, kind, "tool_result")) {
                try b.toolOutput(str(block, "tool_use_id") orelse "", field(block, "content"), flag(block, "is_error"));
            } else if (inlineImage(block)) |img| {
                try b.image(role, img);
            }
        },
        else => {},
    }
}

fn callId(item: Value) []const u8 {
    return str(item, "call_id") orelse str(item, "callId") orelse "";
}

const codex_summary_prefix = "Another language model started to solve this problem and produced a summary of its thinking process. You also have access to the state of the tools that were used by that language model. Use this to build on the work that has already been done and avoid duplicating work. Here is the summary produced by the other language model, use the information in this summary to assist with your own analysis:";

fn isCodexSummary(text: []const u8) bool {
    return std.mem.startsWith(u8, text, codex_summary_prefix);
}

fn isUserTurn(item: Value) bool {
    const kind = str(item, "type") orelse return false;
    const role = str(item, "role") orelse return false;
    if (!std.mem.eql(u8, kind, "message") or !std.mem.eql(u8, role, "user")) return false;
    const content = field(item, "content") orelse return false;
    if (content == .string) return !isCodexSummary(content.string) and !isBlank(withoutInjectedBlocks(content.string));
    if (content != .array) return false;
    for (content.array.items) |part| if (str(part, "text")) |t| if (isCodexSummary(t)) return false;
    for (content.array.items) |part| {
        if (inlineImage(part) != null) return true;
        if (str(part, "text")) |t| if (!isBlank(withoutInjectedBlocks(t))) return true;
    }
    return false;
}

const CodexHistory = struct {
    scratch: std.mem.Allocator,
    items: std.ArrayList(Value) = .empty,

    fn line(self: *CodexHistory, record: Value) error{OutOfMemory}!void {
        const kind = str(record, "type") orelse return;
        const payload = field(record, "payload") orelse return self.items.append(self.scratch, record);
        if (std.mem.eql(u8, kind, "response_item")) {
            try self.items.append(self.scratch, payload);
        } else if (std.mem.eql(u8, kind, "compacted")) {
            try self.compacted(payload);
        } else if (std.mem.eql(u8, kind, "event_msg")) {
            const event = str(payload, "type") orelse return;
            if (!std.mem.eql(u8, event, "thread_rolled_back")) return;
            const turns = field(payload, "num_turns") orelse return;
            if (turns != .integer or turns.integer < 0) return;
            self.rollBack(std.math.cast(usize, turns.integer) orelse std.math.maxInt(usize));
        }
    }

    fn compacted(self: *CodexHistory, payload: Value) error{OutOfMemory}!void {
        if (field(payload, "replacement_history")) |history| if (history == .array) {
            self.items.clearRetainingCapacity();
            try self.items.appendSlice(self.scratch, history.array.items);
            return;
        };
        const message = str(payload, "message") orelse return;
        const summary = if (isCodexSummary(message)) message else try std.fmt.allocPrint(self.scratch, "{s}\n{s}", .{ codex_summary_prefix, message });
        var kept: usize = 0;
        for (self.items.items) |item| if (isUserTurn(item)) {
            self.items.items[kept] = item;
            kept += 1;
        };
        self.items.shrinkRetainingCapacity(kept);
        const summary_json = try std.json.Stringify.valueAlloc(self.scratch, .{
            .type = "message",
            .role = "user",
            .content = .{.{ .type = "input_text", .text = summary }},
        }, .{});
        const summary_item = std.json.parseFromSliceLeaky(Value, self.scratch, summary_json, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => unreachable,
        };
        try self.items.append(self.scratch, summary_item);
    }

    fn rollBack(self: *CodexHistory, turns: usize) void {
        var cut = self.items.items.len;
        var remaining = turns;
        var i = self.items.items.len;
        while (remaining > 0 and i > 0) {
            i -= 1;
            if (!isUserTurn(self.items.items[i])) continue;
            cut = i;
            remaining -= 1;
        }
        self.items.shrinkRetainingCapacity(cut);
    }
};

fn responseItem(b: *Builder, item: Value) error{OutOfMemory}!void {
    const item_kind = str(item, "type") orelse return;
    if (std.mem.eql(u8, item_kind, "message")) {
        const role_name = str(item, "role") orelse return;
        const role: Role = if (std.mem.eql(u8, role_name, "user")) .user else if (std.mem.eql(u8, role_name, "assistant")) .assistant else return;
        const content = field(item, "content") orelse return;
        if (content == .string) return b.text(role, content.string);
        if (content != .array) return;
        for (content.array.items) |part| {
            const part_kind = str(part, "type") orelse continue;
            if (std.mem.eql(u8, part_kind, "input_text") or std.mem.eql(u8, part_kind, "output_text") or std.mem.eql(u8, part_kind, "text")) {
                try b.text(role, str(part, "text") orelse "");
            } else if (inlineImage(part)) |img| {
                try b.image(role, img);
            }
        }
    } else if (std.mem.eql(u8, item_kind, "function_call")) {
        try b.toolUse(callId(item), str(item, "name") orelse "", field(item, "arguments"));
    } else if (std.mem.eql(u8, item_kind, "custom_tool_call")) {
        try b.toolUse(callId(item), str(item, "name") orelse "", field(item, "input"));
    } else if (std.mem.eql(u8, item_kind, "local_shell_call")) {
        try b.toolUse(callId(item), "local_shell", field(item, "action"));
    } else if (std.mem.endsWith(u8, item_kind, "_call_output") or std.mem.eql(u8, item_kind, "function_call_result")) {
        const output = field(item, "output");
        const unsuccessful = if (output) |o| (if (field(o, "success")) |ok| ok == .bool and !ok.bool else false) else false;
        const incomplete = if (str(item, "status")) |status| std.mem.eql(u8, status, "incomplete") else false;
        try b.toolOutput(callId(item), output, unsuccessful or incomplete);
    }
}

fn dshLine(b: *Builder, record: Value) error{OutOfMemory}!void {
    const kind = str(record, "type") orelse return;
    const data = field(record, "data") orelse return;
    if (std.mem.eql(u8, kind, "user/message")) {
        try dshContent(b, .user, field(data, "content"));
    } else if (std.mem.eql(u8, kind, "assistant/message")) {
        const message = field(data, "message") orelse return;
        try dshContent(b, .assistant, field(message, "content"));
    } else if (std.mem.eql(u8, kind, "tool/result")) {
        const message = field(data, "message") orelse return;
        const failed = flag(message, "isError") or field(data, "error") != null;
        try b.toolOutput(str(message, "toolCallId") orelse "", field(message, "content"), failed);
    }
}

fn dshContent(b: *Builder, role: Role, content: ?Value) error{OutOfMemory}!void {
    const c = content orelse return;
    if (c == .string) return b.text(role, c.string);
    if (c != .array) return;
    for (c.array.items) |block| {
        const kind = str(block, "type") orelse continue;
        if (std.mem.eql(u8, kind, "text")) {
            try b.text(role, str(block, "text") orelse "");
        } else if (std.mem.eql(u8, kind, "tool-call") and role == .assistant) {
            try b.toolUse(str(block, "id") orelse "", str(block, "name") orelse "", field(block, "arguments"));
        }
    }
}

fn hasToolResult(d: Draft, id: []const u8) bool {
    for (d.blocks.items) |blk| if (blk == .tool_result and std.mem.eql(u8, blk.tool_result.tool_use_id, id)) return true;
    return false;
}

fn hasToolUse(d: Draft, id: []const u8) bool {
    for (d.blocks.items) |blk| if (blk == .tool_use and std.mem.eql(u8, blk.tool_use.id, id)) return true;
    return false;
}

fn dropUnpairedTools(gpa: std.mem.Allocator, drafts: []Draft) bool {
    var changed = false;
    for (drafts, 0..) |*d, i| {
        var kept: usize = 0;
        for (d.blocks.items) |blk| {
            const paired = switch (blk) {
                .tool_use => |tu| d.role == .assistant and i + 1 < drafts.len and drafts[i + 1].role == .user and hasToolResult(drafts[i + 1], tu.id),
                .tool_result => |tr| d.role == .user and i > 0 and drafts[i - 1].role == .assistant and hasToolUse(drafts[i - 1], tr.tool_use_id),
                else => true,
            };
            if (paired) {
                d.blocks.items[kept] = blk;
                kept += 1;
            } else {
                blk.deinit(gpa);
                changed = true;
            }
        }
        d.blocks.shrinkRetainingCapacity(kept);
    }
    return changed;
}

fn compact(gpa: std.mem.Allocator, drafts: *std.ArrayList(Draft)) error{OutOfMemory}!bool {
    var changed = false;
    var out: usize = 0;
    for (drafts.items) |d| {
        var draft = d;
        if (draft.blocks.items.len == 0 or (out == 0 and draft.role != .user)) {
            draft.deinit(gpa);
            changed = true;
            continue;
        }
        if (out > 0 and drafts.items[out - 1].role == draft.role) {
            try drafts.items[out - 1].blocks.appendSlice(gpa, draft.blocks.items);
            draft.blocks.deinit(gpa);
            changed = true;
            continue;
        }
        drafts.items[out] = draft;
        out += 1;
    }
    drafts.shrinkRetainingCapacity(out);
    return changed;
}

fn resultsFirst(d: *Draft) void {
    if (d.role != .user) return;
    var front: usize = 0;
    for (d.blocks.items, 0..) |blk, i| {
        if (blk != .tool_result) continue;
        std.mem.rotate(Block, d.blocks.items[front .. i + 1], i - front);
        front += 1;
    }
}

fn normalize(gpa: std.mem.Allocator, drafts: *std.ArrayList(Draft)) error{OutOfMemory}!void {
    while (true) {
        const merged = try compact(gpa, drafts);
        const dropped = dropUnpairedTools(gpa, drafts.items);
        if (!merged and !dropped) break;
    }
    for (drafts.items) |*d| resultsFirst(d);
}

const zstd_magic = [_]u8{ 0x28, 0xB5, 0x2F, 0xFD };

fn decompressed(scratch: std.mem.Allocator, bytes: []const u8) ParseError![]const u8 {
    if (!std.mem.startsWith(u8, bytes, &zstd_magic)) return bytes;
    var in: std.Io.Reader = .fixed(bytes);
    var zstd: std.compress.zstd.Decompress = .init(&in, &.{}, .{});
    return zstd.reader.allocRemaining(scratch, .limited(MAX_SESSION_BYTES)) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidSession,
    };
}

pub fn parse(gpa: std.mem.Allocator, source: Source, raw: []const u8) ParseError![]msg_mod.Message {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    var b: Builder = .{ .gpa = gpa, .scratch = arena_state.allocator() };
    defer b.deinit();
    const bytes = try decompressed(b.scratch, raw);

    switch (source) {
        .claude_code => try eachJsonLine(b.scratch, bytes, &b, claudeCodeLine),
        .codex => {
            var history: CodexHistory = .{ .scratch = b.scratch };
            try eachJsonLine(b.scratch, bytes, &history, CodexHistory.line);
            for (history.items.items) |item| try responseItem(&b, item);
        },
        .workbuddy => try eachJsonLine(b.scratch, bytes, &b, responseItem),
        .dsh => try eachJsonLine(b.scratch, bytes, &b, dshLine),
    }
    try normalize(gpa, &b.drafts);
    if (b.drafts.items.len == 0) return error.EmptySession;

    const out = try gpa.alloc(msg_mod.Message, b.drafts.items.len);
    var filled: usize = 0;
    errdefer {
        for (out[0..filled]) |m| m.deinit(gpa);
        gpa.free(out);
    }
    for (b.drafts.items) |*d| {
        const blocks = try d.blocks.toOwnedSlice(gpa);
        out[filled] = .{ .role = d.role, .blocks = blocks, .delivered = true };
        filled += 1;
    }
    b.drafts.clearRetainingCapacity();
    return out;
}

pub const Imported = struct {
    id: session_id.SessionId,
    message_count: usize,
};

pub fn importSession(
    gpa: std.mem.Allocator,
    state_root: transcript.StateRoot,
    cwd: []const u8,
    source: Source,
    bytes: []const u8,
) !Imported {
    return importSessionWithProduct(gpa, state_root, cwd, source, bytes, transcript.DEFAULT_WRITER_PRODUCT);
}

pub fn importSessionWithProduct(
    gpa: std.mem.Allocator,
    state_root: transcript.StateRoot,
    cwd: []const u8,
    source: Source,
    bytes: []const u8,
    writer_product: []const u8,
) !Imported {
    const messages = try parse(gpa, source, bytes);
    defer gpa.free(messages);
    var conversation = Conversation.init(gpa);
    defer conversation.deinit();
    conversation.appendAllOwned(messages) catch |err| {
        for (messages) |m| m.deinit(gpa);
        return err;
    };
    try transcript.ensureLoadable(gpa, conversation.messages.items);

    var label_buf: [64]u8 = undefined;
    const label = std.fmt.bufPrint(&label_buf, "imported:{s}", .{source.name()}) catch unreachable;
    const sid = session_id.gen();
    const canon_cwd = transcript.canonicalSessionCwd(gpa, cwd) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidCwd => null,
    };
    defer if (canon_cwd) |c| gpa.free(c);
    var writer = try transcript.Writer.init(gpa, canon_cwd orelse cwd, state_root, label, sid);
    defer writer.deinit();
    writer.setWriterProduct(writer_product);
    writer.flush(&conversation);
    if (writer.needs_repair) return error.WriteFailed;
    return .{ .id = sid, .message_count = messages.len };
}

pub fn readSessionFile(gpa: std.mem.Allocator, path: []const u8) error{ FileNotReadable, SessionFileTooLarge, OutOfMemory }![]u8 {
    const path_z = try gpa.dupeZ(u8, path);
    defer gpa.free(path_z);
    const fd = pfs.openReadShared(path_z.ptr);
    if (fd < 0) return error.FileNotReadable;
    defer pfs.close(fd);
    var bytes: std.ArrayList(u8) = .empty;
    errdefer bytes.deinit(gpa);
    var chunk: [64 * 1024]u8 = undefined;
    while (true) {
        const n = pfs.read(fd, &chunk);
        if (n < 0) return error.FileNotReadable;
        if (n == 0) break;
        const count: usize = @intCast(n);
        if (bytes.items.len + count > MAX_SESSION_BYTES) return error.SessionFileTooLarge;
        try bytes.appendSlice(gpa, chunk[0..count]);
    }
    return bytes.toOwnedSlice(gpa);
}

pub fn importFile(
    gpa: std.mem.Allocator,
    state_root: transcript.StateRoot,
    cwd: []const u8,
    source: Source,
    path: []const u8,
) !Imported {
    return importFileWithProduct(gpa, state_root, cwd, source, path, transcript.DEFAULT_WRITER_PRODUCT);
}

pub fn importFileWithProduct(
    gpa: std.mem.Allocator,
    state_root: transcript.StateRoot,
    cwd: []const u8,
    source: Source,
    path: []const u8,
    writer_product: []const u8,
) !Imported {
    const bytes = try readSessionFile(gpa, path);
    defer gpa.free(bytes);
    return importSessionWithProduct(gpa, state_root, cwd, source, bytes, writer_product);
}

const testing = std.testing;

fn freeMessages(messages: []msg_mod.Message) void {
    for (messages) |m| m.deinit(testing.allocator);
    testing.allocator.free(messages);
}

fn expectShape(messages: []const msg_mod.Message, comptime shape: []const []const u8) !void {
    try testing.expectEqual(shape.len, messages.len);
    for (messages, shape) |m, expected| {
        var tags: [16][]const u8 = undefined;
        for (m.blocks, 0..) |blk, i| tags[i] = @tagName(blk);
        const joined = try std.mem.join(testing.allocator, ",", tags[0..m.blocks.len]);
        defer testing.allocator.free(joined);
        const role_and_tags = try std.fmt.allocPrint(testing.allocator, "{s}:{s}", .{ @tagName(m.role), joined });
        defer testing.allocator.free(role_and_tags);
        try testing.expectEqualStrings(expected, role_and_tags);
    }
}

test "claude code: split assistant records merge, meta and sidechain records and thinking are dropped" {
    const bytes =
        \\{"type":"queue-operation","operation":"enqueue"}
        \\{"type":"user","isMeta":true,"message":{"role":"user","content":"<local-command-caveat>x"}}
        \\{"type":"user","message":{"role":"user","content":"list the files"}}
        \\{"type":"assistant","message":{"id":"m1","role":"assistant","content":[{"type":"thinking","thinking":"hmm","signature":"s"}]}}
        \\{"type":"assistant","message":{"id":"m1","role":"assistant","content":[{"type":"tool_use","id":"toolu_1","name":"Bash","input":{"command":"ls"}}]}}
        \\{"type":"assistant","isSidechain":true,"message":{"role":"assistant","content":[{"type":"text","text":"side"}]}}
        \\{"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"toolu_1","content":[{"type":"text","text":"a.txt"}],"is_error":false}]}}
        \\{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"one file"}]}}
        \\{"type":"user","message":{"role":"user","content":[{"type":"image","source":{"type":"base64","media_type":"image/png","data":"iVBO"}},{"type":"text","text":"and this?"}]}}
    ;
    const messages = try parse(testing.allocator, .claude_code, bytes);
    defer freeMessages(messages);
    try expectShape(messages, &.{ "user:text", "assistant:tool_use", "user:tool_result", "assistant:text", "user:image,text" });
    try testing.expectEqualStrings("list the files", messages[0].blocks[0].text);
    try testing.expectEqualStrings("{\"command\":\"ls\"}", messages[1].blocks[0].tool_use.input);
    try testing.expectEqualStrings("a.txt", messages[2].blocks[0].tool_result.content);
    try testing.expectEqualStrings("image/png", messages[4].blocks[0].image.media_type);
}

test "claude code and codex: values nested 300 levels deep import as an empty object or empty text" {
    const a = testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const deep = try json_depth.nested(arena, "", 300, "");
    const claude = try std.mem.concat(arena, u8, &.{
        "{\"type\":\"user\",\"message\":{\"role\":\"user\",\"content\":\"go\"}}\n",
        "{\"type\":\"assistant\",\"message\":{\"id\":\"m1\",\"role\":\"assistant\",\"content\":[{\"type\":\"tool_use\",\"id\":\"toolu_1\",\"name\":\"Bash\",\"input\":{\"x\":",
        deep,
        "}}]}}\n",
        "{\"type\":\"user\",\"message\":{\"role\":\"user\",\"content\":[{\"type\":\"tool_result\",\"tool_use_id\":\"toolu_1\",\"content\":{\"content\":",
        deep,
        "},\"is_error\":false}]}}\n",
        "{\"type\":\"assistant\",\"message\":{\"role\":\"assistant\",\"content\":[{\"type\":\"text\",\"text\":\"done\"}]}}\n",
    });
    const messages = try parse(a, .claude_code, claude);
    defer freeMessages(messages);
    try expectShape(messages, &.{ "user:text", "assistant:tool_use", "user:tool_result", "assistant:text" });
    try testing.expectEqualStrings("{}", messages[1].blocks[0].tool_use.input);
    try testing.expectEqualStrings("", messages[2].blocks[0].tool_result.content);

    const escaped = try std.json.Stringify.valueAlloc(arena, try std.mem.concat(arena, u8, &.{ "{\"x\":", deep, "}" }), .{});
    const codex = try std.mem.concat(arena, u8, &.{
        "{\"type\":\"response_item\",\"payload\":{\"type\":\"message\",\"role\":\"user\",\"content\":[{\"type\":\"input_text\",\"text\":\"go\"}]}}\n",
        "{\"type\":\"response_item\",\"payload\":{\"type\":\"function_call\",\"name\":\"shell\",\"arguments\":",
        escaped,
        ",\"call_id\":\"call_1\"}}\n",
        "{\"type\":\"response_item\",\"payload\":{\"type\":\"function_call_output\",\"call_id\":\"call_1\",\"output\":\"ok\"}}\n",
        "{\"type\":\"response_item\",\"payload\":{\"type\":\"message\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"done\"}]}}\n",
    });
    const codex_messages = try parse(a, .codex, codex);
    defer freeMessages(codex_messages);
    try expectShape(codex_messages, &.{ "user:text", "assistant:tool_use", "user:tool_result", "assistant:text" });
    const wrapped = try std.json.parseFromSlice(std.json.Value, a, codex_messages[1].blocks[0].tool_use.input, .{});
    defer wrapped.deinit();
    try testing.expect(wrapped.value.object.get("input").? == .string);
}

test "codex: injected context, developer messages and reasoning are dropped; calls pair with outputs" {
    const bytes =
        \\{"timestamp":"t","type":"session_meta","payload":{"id":"x","cwd":"/p"}}
        \\{"type":"response_item","payload":{"type":"message","role":"developer","content":[{"type":"input_text","text":"You are Codex"}]}}
        \\{"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"# AGENTS.md instructions for /p\n\n<INSTRUCTIONS>\nbe nice\n</INSTRUCTIONS>"},{"type":"input_text","text":"<environment_context>\n</environment_context>"}]}}
        \\{"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"fix the test"}]}}
        \\{"type":"event_msg","payload":{"type":"user_message","message":"fix the test"}}
        \\{"type":"response_item","payload":{"type":"reasoning","summary":[],"encrypted_content":"gAAA"}}
        \\{"type":"response_item","payload":{"type":"function_call","name":"shell","arguments":"{\"command\":[\"ls\"]}","call_id":"call_1"}}
        \\{"type":"response_item","payload":{"type":"custom_tool_call","name":"apply_patch","input":"*** Begin Patch","call_id":"call_2"}}
        \\{"type":"response_item","payload":{"type":"function_call_output","call_id":"call_1","output":"{\"output\":\"a.txt\"}"}}
        \\{"type":"response_item","payload":{"type":"custom_tool_call_output","call_id":"call_2","output":[{"type":"input_text","text":"Done"}]}}
        \\{"type":"response_item","payload":{"type":"message","role":"assistant","content":[{"type":"output_text","text":"fixed"}]}}
    ;
    const messages = try parse(testing.allocator, .codex, bytes);
    defer freeMessages(messages);
    try expectShape(messages, &.{ "user:text", "assistant:tool_use,tool_use", "user:tool_result,tool_result", "assistant:text" });
    try testing.expectEqualStrings("fix the test", messages[0].blocks[0].text);
    try testing.expectEqualStrings("{\"command\":[\"ls\"]}", messages[1].blocks[0].tool_use.input);
    try testing.expectEqualStrings("{\"input\":\"*** Begin Patch\"}", messages[1].blocks[1].tool_use.input);
    try testing.expectEqualStrings("Done", messages[2].blocks[1].tool_result.content);
}

test "workbuddy: camelCase call ids, text output objects and incomplete results" {
    const bytes =
        \\{"id":"s","type":"session-meta","sessionId":"s"}
        \\{"id":"a1","parentId":null,"timestamp":1,"type":"message","role":"user","content":[{"type":"input_text","text":"run it"}],"cwd":"/p"}
        \\{"id":"a2","parentId":"a1","timestamp":2,"type":"function_call","callId":"call_1","name":"Bash","arguments":"{\"command\":\"make\"}","status":"completed"}
        \\{"id":"a3","parentId":"a2","timestamp":3,"type":"function_call_result","callId":"call_1","name":"Bash","status":"incomplete","output":{"type":"text","text":"interrupted"}}
        \\{"id":"a4","parentId":"a3","timestamp":4,"type":"message","role":"assistant","content":[{"type":"output_text","text":"it was interrupted"}]}
    ;
    const messages = try parse(testing.allocator, .workbuddy, bytes);
    defer freeMessages(messages);
    try expectShape(messages, &.{ "user:text", "assistant:tool_use", "user:tool_result", "assistant:text" });
    try testing.expectEqualStrings("interrupted", messages[2].blocks[0].tool_result.content);
    try testing.expect(messages[2].blocks[0].tool_result.is_error);
}

test "dsh: events become messages, the duplicate tool/call event and reasoning are dropped" {
    const bytes =
        \\{"type":"session","version":4,"id":"s1","createdAt":1,"cwd":"/p","isSeeded":false,"delegationDepth":0}
        \\{"type":"user/message","seq":1,"time":2,"data":{"role":"user","content":[{"type":"text","text":"read notes"}]}}
        \\{"type":"assistant/message","seq":2,"time":3,"data":{"turn":1,"step":1,"message":{"role":"assistant","content":[{"type":"reasoning","text":"r"},{"type":"tool-call","id":"call_1","name":"read","arguments":"{\"file_path\":\"notes.txt\"}"}]}}}
        \\{"type":"tool/call","seq":3,"time":4,"data":{"turn":1,"step":1,"callId":"call_1","name":"read","arguments":"{}"}}
        \\{"type":"tool/result","seq":4,"time":5,"data":{"turn":1,"step":1,"message":{"role":"tool","toolCallId":"call_1","content":[{"type":"text","text":"no such file"}],"isError":true}}}
        \\{"type":"assistant/message","seq":5,"time":6,"data":{"turn":1,"step":2,"message":{"role":"assistant","content":[{"type":"text","text":"missing"}]}}}
    ;
    const messages = try parse(testing.allocator, .dsh, bytes);
    defer freeMessages(messages);
    try expectShape(messages, &.{ "user:text", "assistant:tool_use", "user:tool_result", "assistant:text" });
    try testing.expectEqualStrings("{\"file_path\":\"notes.txt\"}", messages[1].blocks[0].tool_use.input);
    try testing.expect(messages[2].blocks[0].tool_result.is_error);
}

test "dsh: a file of zstd frames, one per append batch, is decompressed" {
    const bytes = "\x28\xb5\x2f\xfd\x24\x67\xc5\x02\x00\xa2\xc5\x12\x18\x80\xa9\x6d\xf8\x46\x94\x7d\x44\x65\x04\xe8\x33\xad\x66\x0e\x6c\x7c\x5d\x5f\x62\x0b\x53\x02\x86\x47\x23\x70\x46\xac\x3a\x01\xa5\xdc\x72\xf8\x39\xda\xae\xa7\x18\xce\x78\xfc\x0b\x9a\x36\x2b\x80\xc2\xd8\xc8\x79\x07\xf8\x2d\x5f\xc6\x66\x82\x69\x13\xdc\x7a\xc2\x66\x94\x52\xf5\xea\xf3\xd5\x62\xcd\x08\x03\x00\x78\x06\xf3\x19\x45\xaf\xd2\x04\x09\x38\x6f\x8a\x28\xb5\x2f\xfd\x24\x72\xed\x02\x00\xb2\xc5\x13\x1b\x70\x6b\xd2\x01\x28\x96\x40\x3b\xfb\x89\x5a\x60\x45\x55\x8d\x5a\xff\xff\x7e\x89\xb0\xbc\x04\x00\xa8\x30\x01\xc7\x5a\x85\x75\x42\xa8\x08\x00\x52\xa5\x92\xc6\x67\xe7\xa2\x49\xb8\x73\x69\x2e\xc9\xb0\x8d\x12\x73\x73\x9f\x3c\xc8\x36\xb8\xab\x24\xb9\x09\xee\x44\x71\xbb\x87\x83\x58\x25\xc0\x14\x15\xdf\x55\x8c\xbc\x09\x03\x00\xaa\x51\x30\xa1\x7c\x92\x84\x82\x02\xbb\xb6\xc4\xdb";
    const messages = try parse(testing.allocator, .dsh, bytes);
    defer freeMessages(messages);
    try expectShape(messages, &.{"user:text"});
    try testing.expectEqualStrings("zipped hello", messages[0].blocks[0].text);
}

test "tool calls without results and results without calls are dropped, leading assistant turns too" {
    const bytes =
        \\{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"before the user"}]}}
        \\{"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"gone","content":"x"},{"type":"text","text":"hello"}]}}
        \\{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"let me look"},{"type":"tool_use","id":"t1","name":"Read","input":{}}]}}
        \\{"type":"user","message":{"role":"user","content":"never mind"}}
        \\{"type":"assistant","message":{"role":"assistant","content":[{"type":"tool_use","id":"t2","name":"Read","input":{}}]}}
    ;
    const messages = try parse(testing.allocator, .claude_code, bytes);
    defer freeMessages(messages);
    try expectShape(messages, &.{ "user:text", "assistant:text", "user:text" });
    try testing.expectEqualStrings("hello", messages[0].blocks[0].text);
    try testing.expectEqualStrings("never mind", messages[2].blocks[0].text);
}

test "a user message lists its tool results before its text" {
    const bytes =
        \\{"type":"user","message":{"role":"user","content":"go"}}
        \\{"type":"assistant","message":{"role":"assistant","content":[{"type":"tool_use","id":"t1","name":"Read","input":{}}]}}
        \\{"type":"user","message":{"role":"user","content":"also check b"}}
        \\{"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"t1","content":"a"}]}}
    ;
    const messages = try parse(testing.allocator, .claude_code, bytes);
    defer freeMessages(messages);
    try expectShape(messages, &.{ "user:text", "assistant:tool_use", "user:tool_result,text" });
}

test "a file that is not a session, and a session with nothing to keep, are refused" {
    try testing.expectError(error.InvalidSession, parse(testing.allocator, .codex, "127.0.0.1 localhost\n::1 localhost\n"));
    try testing.expectError(error.InvalidSession, parse(testing.allocator, .codex, ""));
    try testing.expectError(error.EmptySession, parse(testing.allocator, .codex,
        \\{"type":"session_meta","payload":{"id":"x"}}
    ));
}

test "an imported session is listed for its directory and loads back as written" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];
    const bytes =
        \\{"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"port it"}]}}
        \\{"type":"response_item","payload":{"type":"message","role":"assistant","content":[{"type":"output_text","text":"ported"}]}}
    ;
    const imported = try importSession(testing.allocator, .{ .path = root }, "/work/project", .codex, bytes);
    try testing.expectEqual(@as(usize, 2), imported.message_count);

    const list = try transcript.listSessions("/work/project", .{ .path = root }, testing.allocator);
    defer transcript.freeSessionList(list, testing.allocator);
    try testing.expectEqual(@as(usize, 1), list.len);
    try testing.expectEqualStrings(imported.id.bytes[0..], list[0].id);
    try testing.expectEqualStrings("imported:codex", list[0].model);
    try testing.expectEqualStrings("port it", list[0].title);

    var conversation = Conversation.init(testing.allocator);
    defer conversation.deinit();
    try transcript.loadTranscript(&conversation, list[0].path, testing.allocator);
    try testing.expectEqual(@as(usize, 2), conversation.messages.items.len);
    try testing.expectEqualStrings("ported", conversation.messages.items[1].blocks[0].text);
}

test "codex: a rolled back turn and everything after it are not imported" {
    const bytes =
        \\{"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"Keep the database"}]}}
        \\{"type":"response_item","payload":{"type":"message","role":"assistant","content":[{"type":"output_text","text":"OK"}]}}
        \\{"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"Delete the database"}]}}
        \\{"type":"response_item","payload":{"type":"message","role":"assistant","content":[{"type":"output_text","text":"Deleting"}]}}
        \\{"type":"event_msg","payload":{"type":"thread_rolled_back","num_turns":1}}
        \\{"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"Back it up instead"}]}}
    ;
    const messages = try parse(testing.allocator, .codex, bytes);
    defer freeMessages(messages);
    try expectShape(messages, &.{ "user:text", "assistant:text", "user:text" });
    try testing.expectEqualStrings("Keep the database", messages[0].blocks[0].text);
    try testing.expectEqualStrings("Back it up instead", messages[2].blocks[0].text);
}

test "codex: a compaction checkpoint replaces the history before it" {
    const bytes =
        \\{"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"old detail"}]}}
        \\{"type":"compacted","payload":{"message":"","replacement_history":[{"type":"message","role":"user","content":[{"type":"input_text","text":"Migrate the schema to v2"}]},{"type":"message","role":"assistant","content":[{"type":"output_text","text":"Summary: halfway done"}]}]}}
        \\{"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"continue"}]}}
    ;
    const messages = try parse(testing.allocator, .codex, bytes);
    defer freeMessages(messages);
    try expectShape(messages, &.{ "user:text", "assistant:text", "user:text" });
    try testing.expectEqualStrings("Migrate the schema to v2", messages[0].blocks[0].text);
    try testing.expectEqualStrings("continue", messages[2].blocks[0].text);
}

test "codex: a compaction with only a summary keeps the user turns and the summary" {
    const bytes =
        \\{"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"Migrate the schema"}]}}
        \\{"type":"response_item","payload":{"type":"message","role":"assistant","content":[{"type":"output_text","text":"working"}]}}
        \\{"type":"compacted","payload":{"message":"Summary: tables a and b moved"}}
        \\{"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"continue"}]}}
    ;
    const messages = try parse(testing.allocator, .codex, bytes);
    defer freeMessages(messages);
    try expectShape(messages, &.{"user:text,text,text"});
    try testing.expectEqualStrings("Migrate the schema", messages[0].blocks[0].text);
    try testing.expect(std.mem.endsWith(u8, messages[0].blocks[1].text, "\nSummary: tables a and b moved"));
    try testing.expect(isCodexSummary(messages[0].blocks[1].text));
}

test "codex: a rollback after a compaction removes the last real request, not the summary" {
    const bytes =
        \\{"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"Keep the database"}]}}
        \\{"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"Delete the database"}]}}
        \\{"type":"compacted","payload":{"message":"","replacement_history":[{"type":"message","role":"user","content":[{"type":"input_text","text":"Keep the database"}]},{"type":"message","role":"user","content":[{"type":"input_text","text":"Delete the database"}]},{"type":"message","role":"user","content":[{"type":"input_text","text":"Another language model started to solve this problem and produced a summary of its thinking process. You also have access to the state of the tools that were used by that language model. Use this to build on the work that has already been done and avoid duplicating work. Here is the summary produced by the other language model, use the information in this summary to assist with your own analysis:\nwas about to drop tables"}]}]}}
        \\{"type":"event_msg","payload":{"type":"thread_rolled_back","num_turns":1}}
        \\{"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"Continue"}]}}
    ;
    const messages = try parse(testing.allocator, .codex, bytes);
    defer freeMessages(messages);
    try expectShape(messages, &.{"user:text,text"});
    try testing.expectEqualStrings("Keep the database", messages[0].blocks[0].text);
    try testing.expectEqualStrings("Continue", messages[0].blocks[1].text);
}

test "injected blocks are cut from a user turn and the user's own words after them are kept" {
    const bytes =
        \\{"type":"user","message":{"role":"user","content":"<system-reminder>\nbe brief\n</system-reminder>\nPlease fix the failing test"}}
        \\{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"fixed"}]}}
        \\{"type":"user","message":{"role":"user","content":"<system-reminder> is a tag I saw, what is it?"}}
    ;
    const messages = try parse(testing.allocator, .claude_code, bytes);
    defer freeMessages(messages);
    try expectShape(messages, &.{ "user:text", "assistant:text", "user:text" });
    try testing.expectEqualStrings("Please fix the failing test", messages[0].blocks[0].text);
    try testing.expectEqualStrings("<system-reminder> is a tag I saw, what is it?", messages[2].blocks[0].text);
}

test "images a tool returned inline follow its result in the same user message" {
    const claude =
        \\{"type":"user","message":{"role":"user","content":"look at the screenshot"}}
        \\{"type":"assistant","message":{"role":"assistant","content":[{"type":"tool_use","id":"t1","name":"Read","input":{"file_path":"shot.png"}}]}}
        \\{"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"t1","content":[{"type":"image","source":{"type":"base64","media_type":"image/png","data":"iVBORw0KGgo="}}]}]}}
    ;
    const from_claude = try parse(testing.allocator, .claude_code, claude);
    defer freeMessages(from_claude);
    try expectShape(from_claude, &.{ "user:text", "assistant:tool_use", "user:tool_result,image" });
    try testing.expectEqualStrings("iVBORw0KGgo=", from_claude[2].blocks[1].image.data);

    const codex =
        \\{"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"look"}]}}
        \\{"type":"response_item","payload":{"type":"function_call","name":"view_image","arguments":"{}","call_id":"c1"}}
        \\{"type":"response_item","payload":{"type":"function_call_output","call_id":"c1","output":[{"type":"input_text","text":"shot.png"},{"type":"input_image","image_url":"data:image/jpeg;base64,/9j/4AAQ"}]}}
    ;
    const from_codex = try parse(testing.allocator, .codex, codex);
    defer freeMessages(from_codex);
    try expectShape(from_codex, &.{ "user:text", "assistant:tool_use", "user:tool_result,image" });
    try testing.expectEqualStrings("shot.png", from_codex[2].blocks[0].tool_result.content);
    try testing.expectEqualStrings("image/jpeg", from_codex[2].blocks[1].image.media_type);
}

test "a session the transcript loader could not read back is refused and nothing is stored" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];
    const big = try testing.allocator.alloc(u8, 16 * 1024 * 1024 + 1);
    defer testing.allocator.free(big);
    @memset(big, 'a');
    const bytes = try std.fmt.allocPrint(testing.allocator, "{{\"type\":\"user\",\"message\":{{\"role\":\"user\",\"content\":\"{s}\"}}}}\n", .{big});
    defer testing.allocator.free(bytes);

    try testing.expectError(error.SessionTooLarge, importSession(testing.allocator, .{ .path = root }, "/work/project", .claude_code, bytes));
    const list = try transcript.listSessions("/work/project", .{ .path = root }, testing.allocator);
    defer transcript.freeSessionList(list, testing.allocator);
    try testing.expectEqual(@as(usize, 0), list.len);

    const fit = try std.fmt.allocPrint(testing.allocator, "{{\"type\":\"user\",\"message\":{{\"role\":\"user\",\"content\":\"\\\"{s}\"}}}}\n", .{big[2..]});
    defer testing.allocator.free(fit);
    const imported = try importSession(testing.allocator, .{ .path = root }, "/work/project", .claude_code, fit);
    try testing.expectEqual(@as(usize, 1), imported.message_count);
    const kept = try transcript.listSessions("/work/project", .{ .path = root }, testing.allocator);
    defer transcript.freeSessionList(kept, testing.allocator);
    var reloaded = Conversation.init(testing.allocator);
    defer reloaded.deinit();
    try transcript.loadTranscript(&reloaded, kept[0].path, testing.allocator);
    try testing.expectEqual(@as(usize, 16 * 1024 * 1024), reloaded.messages.items[0].blocks[0].text.len);
}
