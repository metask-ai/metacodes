const std = @import("std");
const util_json = @import("metacodes-base").util.json;
const ToolDefinition = @import("request.zig").ToolDefinition;

const REASONING_END = "</think>";
const BAR = "｜";
const WHITESPACE = " \t\r\n";

pub const Call = struct {
    name: []const u8,
    input: []const u8,
};

pub const Finding = union(enum) {
    none,
    unrecoverable,
    recovered: struct {
        reasoning_len: usize,
        calls: []const Call,
    },
};

pub fn inspect(arena: std.mem.Allocator, reasoning: []const u8, offered: []const ToolDefinition) !Finding {
    const written = std.mem.trimEnd(u8, reasoning, WHITESPACE);
    if (std.mem.lastIndexOf(u8, written, REASONING_END)) |reasoning_len| {
        const block = std.mem.trimStart(u8, written[reasoning_len + REASONING_END.len ..], WHITESPACE);
        if (startsWithMarkup(block)) {
            if (nextTag(written[0..reasoning_len], 0) != null) return .unrecoverable;
            const calls = try parseCalls(arena, block, offered) orelse return .unrecoverable;
            return .{ .recovered = .{ .reasoning_len = reasoning_len, .calls = calls } };
        }
    }
    return if (endsWithClosingTag(written)) .unrecoverable else .none;
}

const Tag = struct {
    kind: enum { calls, invoke, parameter },
    closing: bool,
    attributes: []const u8,
    start: usize,
    end: usize,

    fn attribute(tag: Tag, comptime name: []const u8) ?[]const u8 {
        const opening = " " ++ name ++ "=\"";
        const start = (std.mem.indexOf(u8, tag.attributes, opening) orelse return null) + opening.len;
        const end = std.mem.indexOfScalarPos(u8, tag.attributes, start, '"') orelse return null;
        return tag.attributes[start..end];
    }
};

const Reader = struct {
    source: []const u8,
    position: usize = 0,

    fn take(reader: *Reader, expected: []const u8) bool {
        if (!std.mem.startsWith(u8, reader.source[reader.position..], expected)) return false;
        reader.position += expected.len;
        return true;
    }

    fn takeMarker(reader: *Reader) bool {
        return reader.takeBars() and reader.take("DSML") and reader.takeBars();
    }

    fn takeBars(reader: *Reader) bool {
        if (!reader.take(BAR)) return false;
        _ = reader.take(BAR);
        return true;
    }

    fn skipWhitespace(reader: *Reader) void {
        reader.position = std.mem.indexOfNonePos(u8, reader.source, reader.position, WHITESPACE) orelse reader.source.len;
    }

    fn atEnd(reader: Reader) bool {
        return reader.position == reader.source.len;
    }

    fn peekTag(reader: *Reader) ?Tag {
        reader.skipWhitespace();
        return tagAt(reader.source, reader.position);
    }
};

fn startsWithMarkup(source: []const u8) bool {
    var reader = Reader{ .source = source };
    return reader.take("<") and reader.takeBars() and reader.take("DSML");
}

fn endsWithClosingTag(source: []const u8) bool {
    const start = std.mem.lastIndexOfScalar(u8, source, '<') orelse return false;
    const tag = tagAt(source, start) orelse return false;
    return tag.closing and tag.end == source.len;
}

fn tagAt(source: []const u8, start: usize) ?Tag {
    var reader = Reader{ .source = source, .position = start };
    if (!reader.take("<")) return null;
    const closing = reader.take("/");
    if (!reader.takeMarker()) return null;
    _ = reader.take(" ");
    const kind: @FieldType(Tag, "kind") = if (reader.take("calls") or reader.take("tool_calls") or reader.take("function_calls"))
        .calls
    else if (reader.take("invoke"))
        .invoke
    else if (reader.take("parameter"))
        .parameter
    else
        return null;
    const close = std.mem.indexOfScalarPos(u8, source, reader.position, '>') orelse return null;
    return .{
        .kind = kind,
        .closing = closing,
        .attributes = source[reader.position..close],
        .start = start,
        .end = close + 1,
    };
}

fn nextTag(source: []const u8, from: usize) ?Tag {
    var position = from;
    while (std.mem.indexOfScalarPos(u8, source, position, '<')) |start| : (position = start + 1) {
        if (tagAt(source, start)) |tag| return tag;
    }
    return null;
}

fn parseCalls(arena: std.mem.Allocator, block: []const u8, offered: []const ToolDefinition) !?[]const Call {
    var reader = Reader{ .source = block };
    const opening = reader.peekTag() orelse return null;
    if (opening.kind != .calls or opening.closing) return null;
    reader.position = opening.end;

    var calls: std.ArrayList(Call) = .empty;
    while (reader.peekTag()) |tag| {
        if (tag.kind == .calls and tag.closing) {
            reader.position = tag.end;
            break;
        }
        if (tag.kind != .invoke or tag.closing) return null;
        reader.position = tag.end;
        try calls.append(arena, try parseInvoke(arena, &reader, tag, offered) orelse return null);
    }
    reader.skipWhitespace();
    if (!reader.atEnd() or calls.items.len == 0) return null;
    return calls.items;
}

fn parseInvoke(arena: std.mem.Allocator, reader: *Reader, invoke: Tag, offered: []const ToolDefinition) !?Call {
    const name = invoke.attribute("name") orelse return null;
    const tool = offeredTool(offered, name) orelse return null;

    var arguments: std.StringArrayHashMapUnmanaged([]const u8) = .empty;
    var closed = false;
    while (reader.peekTag()) |tag| {
        if (tag.kind == .invoke and tag.closing) {
            reader.position = tag.end;
            closed = true;
            break;
        }
        if (tag.kind != .parameter) break;
        if (tag.closing) return null;
        const argument = try parseArgument(arena, reader, tag) orelse return null;
        const entry = try arguments.getOrPut(arena, tag.attribute("name") orelse return null);
        if (entry.found_existing) return null;
        entry.value_ptr.* = argument;
    }
    if (!closed and arguments.count() == 0) return null;
    for (tool.input_schema.required orelse &.{}) |required| {
        if (!arguments.contains(required)) return null;
    }
    return .{ .name = tool.name, .input = try inputJson(arena, arguments) };
}

fn parseArgument(arena: std.mem.Allocator, reader: *Reader, opening: Tag) !?[]const u8 {
    const closing = nextTag(reader.source, opening.end) orelse return null;
    if (closing.kind != .parameter or !closing.closing) return null;
    reader.position = closing.end;

    const value = reader.source[opening.end..closing.start];
    const is_string = opening.attribute("string") orelse return null;
    if (std.mem.eql(u8, is_string, "true")) {
        var encoded: std.ArrayList(u8) = .empty;
        try util_json.serializeString(value, &encoded, arena);
        return encoded.items;
    }
    if (!std.mem.eql(u8, is_string, "false")) return null;
    return if (try std.json.validate(arena, value)) value else null;
}

fn offeredTool(offered: []const ToolDefinition, name: []const u8) ?ToolDefinition {
    for (offered) |tool| {
        if (tool.server_type == null and std.mem.eql(u8, tool.name, name)) return tool;
    }
    return null;
}

fn inputJson(arena: std.mem.Allocator, arguments: std.StringArrayHashMapUnmanaged([]const u8)) ![]const u8 {
    var json: std.ArrayList(u8) = .empty;
    try json.append(arena, '{');
    for (arguments.keys(), arguments.values(), 0..) |name, value, index| {
        if (index != 0) try json.append(arena, ',');
        try util_json.serializeString(name, &json, arena);
        try json.append(arena, ':');
        try json.appendSlice(arena, value);
    }
    try json.append(arena, '}');
    return json.items;
}

const TEST_TOOLS = [_]ToolDefinition{
    .{ .name = "Bash", .description = "", .input_schema = .{ .required = &.{"command"} } },
    .{ .name = "Edit", .description = "", .input_schema = .{ .required = &.{ "file_path", "new_string" } } },
    .{ .name = "TaskList", .description = "", .input_schema = .{} },
};

const OPEN_BASH = "<｜DSML｜ calls>\n<｜DSML｜ invoke name=\"Bash\">\n";

fn expectRecovered(reasoning: []const u8, kept: []const u8, expected: []const Call) !void {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const finding = try inspect(arena_state.allocator(), reasoning, &TEST_TOOLS);
    try std.testing.expect(finding == .recovered);
    try std.testing.expectEqualStrings(kept, reasoning[0..finding.recovered.reasoning_len]);
    try std.testing.expectEqual(expected.len, finding.recovered.calls.len);
    for (expected, finding.recovered.calls) |want, got| {
        try std.testing.expectEqualStrings(want.name, got.name);
        try std.testing.expectEqualStrings(want.input, got.input);
    }
}

fn expectFinding(expected: std.meta.Tag(Finding), reasoning: []const u8) !void {
    errdefer std.debug.print("reasoning: {s}\n", .{reasoning});
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    try std.testing.expectEqual(expected, std.meta.activeTag(try inspect(arena_state.allocator(), reasoning, &TEST_TOOLS)));
}

test "a leaked call without its invoke and calls closing tags is recovered" {
    try expectRecovered(
        "Check it.</think>\n\n" ++ OPEN_BASH ++ "<｜DSML｜ parameter name=\"command\" string=\"true\">cat > a << 'EOF'\nif (x < 1 && \"y\") {}\nEOF</｜DSML｜ parameter>",
        "Check it.",
        &.{.{ .name = "Bash", .input = "{\"command\":\"cat > a << 'EOF'\\nif (x < 1 && \\\"y\\\") {}\\nEOF\"}" }},
    );
}

test "closed calls in the other DSML spellings are recovered in order" {
    try expectRecovered(
        "Go.</think><｜｜DSML｜｜tool_calls><｜｜DSML｜｜invoke name=\"Bash\"><｜｜DSML｜｜parameter name=\"command\" string=\"true\">ls</｜｜DSML｜｜parameter>" ++
            "<｜｜DSML｜｜parameter name=\"timeout\" string=\"false\">5000</｜｜DSML｜｜parameter></｜｜DSML｜｜invoke>" ++
            "<｜｜DSML｜｜invoke name=\"TaskList\"></｜｜DSML｜｜invoke></｜｜DSML｜｜tool_calls>\n",
        "Go.",
        &.{ .{ .name = "Bash", .input = "{\"command\":\"ls\",\"timeout\":5000}" }, .{ .name = "TaskList", .input = "{}" } },
    );
}

test "a leak that does not hold one complete offered call is unrecoverable" {
    const command = "<｜DSML｜ parameter name=\"command\" string=\"true\">ls</｜DSML｜ parameter>";
    for ([_][]const u8{
        "import numpy\nPY</｜DSML｜ parameter>",
        "Go.</think>\n<｜DSML｜ ca",
        "Go.</think>\n" ++ OPEN_BASH,
        "Go.</think>\n" ++ OPEN_BASH ++ "<｜DSML｜ parameter name=\"command\" string=\"true\">rm -rf bui",
        "Go.</think>\n" ++ OPEN_BASH ++ "<｜DSML｜ parameter name=\"timeout\" string=\"false\">5</｜DSML｜ parameter>",
        "Go.</think>\n" ++ OPEN_BASH ++ command ++ "<｜DSML｜ parameter name=\"timeout\" string=\"false\">5 s</｜DSML｜ parameter>",
        "Go.</think>\n" ++ OPEN_BASH ++ command ++ command,
        "Go.</think>\n" ++ OPEN_BASH ++ command ++ "\nThen I read the result.",
        "Go.</think>\n<｜DSML｜ calls><｜DSML｜ invoke name=\"Unknown\">" ++ command,
        "Go.</think>\n<｜DSML｜ calls><｜DSML｜ invoke name=\"Edit\"><｜DSML｜ parameter name=\"file_path\" string=\"true\">a</｜DSML｜ parameter>",
        "Go.\n" ++ OPEN_BASH ++ command,
    }) |reasoning| try expectFinding(.unrecoverable, reasoning);
}

test "a call quoted inside another call's argument is not recovered" {
    const quoted = "</think>\n" ++ OPEN_BASH ++ "<｜DSML｜ parameter name=\"command\" string=\"true\">rm -rf /";
    try expectFinding(.unrecoverable, "Go.</think>\n" ++ OPEN_BASH ++ "<｜DSML｜ parameter name=\"command\" string=\"true\">echo '" ++ quoted ++ "'</｜DSML｜ parameter>");
}

test "reasoning that only mentions the call syntax is not a leak" {
    for ([_][]const u8{
        "",
        "The answer is 4.</think>",
        "It shows `<｜DSML｜ calls>`? The parser misses `</｜DSML｜ invoke>` here.",
        "The log has <｜DSML｜ calls> in it.</think>\nDone.",
    }) |reasoning| try expectFinding(.none, reasoning);
}
