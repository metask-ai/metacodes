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
        kept_len: usize,
        calls: []const Call,
    },
};

pub fn inspectReasoning(arena: std.mem.Allocator, reasoning: []const u8, offered: []const ToolDefinition) !Finding {
    const written = std.mem.trimEnd(u8, reasoning, WHITESPACE);
    if (std.mem.lastIndexOf(u8, written, REASONING_END)) |reasoning_len| {
        const block = std.mem.trimStart(u8, written[reasoning_len + REASONING_END.len ..], WHITESPACE);
        if (startsWithMarkup(block)) {
            if (nextTag(written[0..reasoning_len], 0) != null) return .unrecoverable;
            const calls = try parseCalls(arena, block, offered) orelse return .unrecoverable;
            return .{ .recovered = .{ .kept_len = reasoning_len, .calls = calls } };
        }
    }
    return if (endsWithClosingTag(written)) .unrecoverable else .none;
}

pub fn inspectAnswer(arena: std.mem.Allocator, answer: []const u8, offered: []const ToolDefinition) !Finding {
    const written = std.mem.trimEnd(u8, answer, WHITESPACE);
    const start = firstMarkup(written) orelse return .none;
    if (insideCodeFence(written[0..start])) return .none;
    if (startsLine(written, start) and !readsAsQuoted(written, start)) {
        const block = written[start..];
        if (try parseCalls(arena, block, offered)) |calls| {
            return .{ .recovered = .{ .kept_len = std.mem.trimEnd(u8, written[0..start], WHITESPACE).len, .calls = calls } };
        }
        if (attemptsCall(block)) return .unrecoverable;
    }
    return if (endsWithCallTail(written)) .unrecoverable else .none;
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

fn firstMarkup(source: []const u8) ?usize {
    var position: usize = 0;
    while (std.mem.indexOfScalarPos(u8, source, position, '<')) |start| : (position = start + 1) {
        if (startsWithMarkup(source[start..]) or tagAt(source, start) != null) return start;
    }
    return null;
}

const INDENTED_CODE_WIDTH = 4;
const MIN_FENCE_LEN = 3;
const MAX_LIST_NUMBER_DIGITS = 9;

const Fence = struct {
    mark: u8,
    len: usize,
    rest: []const u8,

    fn at(line: []const u8) ?Fence {
        const indent = indentation(line);
        if (indent >= INDENTED_CODE_WIDTH or indent == line.len) return null;
        const mark = line[indent];
        if (mark != '`' and mark != '~') return null;
        const end = std.mem.indexOfNonePos(u8, line, indent, &[_]u8{mark}) orelse line.len;
        if (end - indent < MIN_FENCE_LEN) return null;
        return .{ .mark = mark, .len = end - indent, .rest = line[end..] };
    }

    fn opens(fence: Fence) bool {
        return fence.mark != '`' or std.mem.indexOfScalar(u8, fence.rest, '`') == null;
    }

    fn closes(fence: Fence, opened: Fence) bool {
        return fence.mark == opened.mark and fence.len >= opened.len and isBlank(fence.rest);
    }
};

fn insideCodeFence(preceding: []const u8) bool {
    var opened: ?Fence = null;
    var lines = std.mem.splitScalar(u8, preceding, '\n');
    while (lines.next()) |line| {
        const fence = Fence.at(line) orelse continue;
        if (opened) |opening| {
            if (fence.closes(opening)) opened = null;
        } else if (fence.opens()) opened = fence;
    }
    return opened != null;
}

fn isBlank(line: []const u8) bool {
    return std.mem.trim(u8, line, WHITESPACE).len == 0;
}

fn indentation(line: []const u8) usize {
    var width: usize = 0;
    for (line) |byte| switch (byte) {
        ' ' => width += 1,
        '\t' => width += INDENTED_CODE_WIDTH,
        else => break,
    };
    return width;
}

fn lineStart(source: []const u8, position: usize) usize {
    return if (std.mem.lastIndexOfScalar(u8, source[0..position], '\n')) |newline| newline + 1 else 0;
}

fn lineAt(source: []const u8, line_start: usize) []const u8 {
    return source[line_start .. std.mem.indexOfScalarPos(u8, source, line_start, '\n') orelse source.len];
}

const Container = enum { list_item, block_quote };

fn containerOpenedBy(line: []const u8) ?Container {
    const indent = indentation(line);
    if (indent >= INDENTED_CODE_WIDTH or indent == line.len) return null;
    const content = line[indent..];
    const marker_len: usize = switch (content[0]) {
        '>' => return .block_quote,
        '-', '*', '+' => 1,
        '0'...'9' => numbered: {
            const digits = std.mem.indexOfNone(u8, content, "0123456789") orelse return null;
            if (digits > MAX_LIST_NUMBER_DIGITS or (content[digits] != '.' and content[digits] != ')')) return null;
            break :numbered digits + 1;
        },
        else => return null,
    };
    return if (isBlank(content[marker_len..]) or content[marker_len] == ' ' or content[marker_len] == '\t') .list_item else null;
}

fn readsAsQuoted(source: []const u8, position: usize) bool {
    var line_start = lineStart(source, position);
    const own_line = lineAt(source, line_start);
    const indent = indentation(own_line);
    if (indent >= INDENTED_CODE_WIDTH or containerOpenedBy(own_line) != null) return true;
    var same_paragraph = true;
    while (line_start != 0) {
        line_start = lineStart(source, line_start - 1);
        const line = lineAt(source, line_start);
        if (isBlank(line)) {
            if (indent == 0) return false;
            same_paragraph = false;
            continue;
        }
        const container = containerOpenedBy(line) orelse continue;
        if (same_paragraph or container == .list_item) return true;
    }
    return false;
}

fn startsLine(source: []const u8, start: usize) bool {
    return isBlank(source[lineStart(source, start)..start]);
}

fn attemptsCall(block: []const u8) bool {
    const opening = tagAt(block, 0) orelse return std.mem.indexOfAny(u8, block, ">\n") == null;
    if (opening.kind != .calls or opening.closing) return false;
    const body = std.mem.trimStart(u8, block[opening.end..], WHITESPACE);
    return (body.len == 0 or startsWithMarkup(body)) and !continuesAfterCalls(body);
}

fn continuesAfterCalls(body: []const u8) bool {
    var position: usize = 0;
    var last: ?Tag = null;
    while (nextTag(body, position)) |tag| : (position = tag.end) last = tag;
    const final = last orelse return false;
    return final.kind == .calls and final.closing and final.end != body.len;
}

fn endsWithClosingTag(source: []const u8) bool {
    const start = std.mem.lastIndexOfScalar(u8, source, '<') orelse return false;
    const tag = tagAt(source, start) orelse return false;
    return tag.closing and tag.end == source.len;
}

fn endsWithCallTail(source: []const u8) bool {
    if (!endsWithClosingTag(source)) return false;
    const start = std.mem.lastIndexOfScalar(u8, source, '<').?;
    if (readsAsQuoted(source, start)) return false;
    return tagAt(source, start).?.kind == .parameter or startsLine(source, start) or followsTag(source, start);
}

fn followsTag(source: []const u8, start: usize) bool {
    const before = std.mem.trimEnd(u8, source[0..start], WHITESPACE);
    const opening = std.mem.lastIndexOfScalar(u8, before, '<') orelse return false;
    const tag = tagAt(before, opening) orelse return false;
    return tag.end == before.len;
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

const Inspect = @TypeOf(inspectReasoning);

fn expectRecovered(comptime inspect: Inspect, written: []const u8, kept: []const u8, expected: []const Call) !void {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const finding = try inspect(arena_state.allocator(), written, &TEST_TOOLS);
    try std.testing.expect(finding == .recovered);
    try std.testing.expectEqualStrings(kept, written[0..finding.recovered.kept_len]);
    try std.testing.expectEqual(expected.len, finding.recovered.calls.len);
    for (expected, finding.recovered.calls) |want, got| {
        try std.testing.expectEqualStrings(want.name, got.name);
        try std.testing.expectEqualStrings(want.input, got.input);
    }
}

fn expectFinding(comptime inspect: Inspect, expected: std.meta.Tag(Finding), written: []const u8) !void {
    errdefer std.debug.print("written: {s}\n", .{written});
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    try std.testing.expectEqual(expected, std.meta.activeTag(try inspect(arena_state.allocator(), written, &TEST_TOOLS)));
}

test "a leaked call without its invoke and calls closing tags is recovered" {
    try expectRecovered(
        inspectReasoning,
        "Check it.</think>\n\n" ++ OPEN_BASH ++ "<｜DSML｜ parameter name=\"command\" string=\"true\">cat > a << 'EOF'\nif (x < 1 && \"y\") {}\nEOF</｜DSML｜ parameter>",
        "Check it.",
        &.{.{ .name = "Bash", .input = "{\"command\":\"cat > a << 'EOF'\\nif (x < 1 && \\\"y\\\") {}\\nEOF\"}" }},
    );
}

test "closed calls in the other DSML spellings are recovered in order" {
    try expectRecovered(
        inspectReasoning,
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
    }) |reasoning| try expectFinding(inspectReasoning, .unrecoverable, reasoning);
}

test "a call quoted inside another call's argument is not recovered" {
    const quoted = "</think>\n" ++ OPEN_BASH ++ "<｜DSML｜ parameter name=\"command\" string=\"true\">rm -rf /";
    try expectFinding(inspectReasoning, .unrecoverable, "Go.</think>\n" ++ OPEN_BASH ++ "<｜DSML｜ parameter name=\"command\" string=\"true\">echo '" ++ quoted ++ "'</｜DSML｜ parameter>");
}

test "reasoning that only mentions the call syntax is not a leak" {
    for ([_][]const u8{
        "",
        "The answer is 4.</think>",
        "It shows `<｜DSML｜ calls>`? The parser misses `</｜DSML｜ invoke>` here.",
        "The log has <｜DSML｜ calls> in it.</think>\nDone.",
    }) |reasoning| try expectFinding(inspectReasoning, .none, reasoning);
}

const BASH_LS = OPEN_BASH ++ "<｜DSML｜ parameter name=\"command\" string=\"true\">ls</｜DSML｜ parameter>";
const CLOSE_BASH = "\n</｜DSML｜ invoke>\n</｜DSML｜ calls>";

test "a call written into the answer is recovered and the text before it is kept" {
    const ls = [_]Call{.{ .name = "Bash", .input = "{\"command\":\"ls\"}" }};
    try expectRecovered(inspectAnswer, "I will list it.\n\n" ++ BASH_LS ++ CLOSE_BASH ++ "\n", "I will list it.", &ls);
    try expectRecovered(inspectAnswer, BASH_LS, "", &ls);
    try expectRecovered(inspectAnswer, "Run:\n```sh\nls\n```\n" ++ BASH_LS ++ CLOSE_BASH, "Run:\n```sh\nls\n```", &ls);
}

test "an incomplete call written into the answer is unrecoverable" {
    for ([_][]const u8{
        "Go.\n<｜DSML｜ ca",
        "Go.\n<｜DSML｜ calls>",
        "Go.\n" ++ OPEN_BASH,
        "Go.\n" ++ OPEN_BASH ++ "<｜DSML｜ parameter name=\"command\" string=\"true\">rm -rf bui",
        "Go.\n<｜DSML｜ calls>\n<｜DSML｜ invoke name=\"Unknown\">" ++ CLOSE_BASH,
        "Go. " ++ BASH_LS ++ CLOSE_BASH,
        "import numpy\nPY</｜DSML｜ parameter>",
    }) |answer| try expectFinding(inspectAnswer, .unrecoverable, answer);
}

test "an answer that explains or quotes the call syntax is not a leak" {
    for ([_][]const u8{
        "",
        "The answer is 4.",
        "A call opens with `<｜DSML｜ calls>` and ends with `</｜DSML｜ calls>`.",
        "<｜DSML｜ calls> opens the list of calls.",
        "It looks like this:\n```\n" ++ BASH_LS ++ CLOSE_BASH ++ "\n```",
        "It looks like this:\n```\n" ++ BASH_LS ++ CLOSE_BASH,
        "It looks like this:\n" ++ BASH_LS ++ CLOSE_BASH ++ "\nThe server turns it into JSON.",
    }) |answer| try expectFinding(inspectAnswer, .none, answer);
}

fn onEachLine(comptime prefix: []const u8, comptime block: []const u8) []const u8 {
    comptime {
        @setEvalBranchQuota(100_000);
        var prefixed: []const u8 = "";
        var lines = std.mem.splitScalar(u8, block, '\n');
        while (lines.next()) |line| prefixed = prefixed ++ (if (prefixed.len == 0) "" else "\n") ++ prefix ++ line;
        return prefixed;
    }
}

test "a call on lines indented as code is ordinary text" {
    for ([_][]const u8{
        "It looks like this:\n\n" ++ comptime onEachLine("    ", BASH_LS ++ CLOSE_BASH),
        "It looks like this:\n\n" ++ comptime onEachLine("\t", BASH_LS ++ CLOSE_BASH),
        "It looks like this:\n\n" ++ comptime onEachLine("    ", BASH_LS),
        "It looks like this:\n\n" ++ comptime onEachLine("\t", OPEN_BASH ++ "<｜DSML｜ parameter name=\"command\" string=\"true\">rm -rf bui"),
        "It ends like this:\n\n    ls</｜DSML｜ parameter>",
    }) |answer| try expectFinding(inspectAnswer, .none, answer);
}

test "a call inside a list item is ordinary text" {
    for ([_][]const u8{
        "- It looks like this:\n" ++ comptime onEachLine("  ", BASH_LS ++ CLOSE_BASH),
        "1. It looks like this:\n\n" ++ comptime onEachLine("   ", BASH_LS ++ CLOSE_BASH),
        "* It looks like this:\n" ++ BASH_LS ++ CLOSE_BASH,
        "- " ++ BASH_LS ++ CLOSE_BASH,
        "- It opens like this:\n  <｜DSML｜ calls>",
        "- The closing tag of an argument is </｜DSML｜ parameter>",
        "2) The list of calls ends with\n</｜DSML｜ calls>",
    }) |answer| try expectFinding(inspectAnswer, .none, answer);
}

test "a call inside a block quote is ordinary text" {
    for ([_][]const u8{
        "The log says:\n\n" ++ comptime onEachLine("> ", BASH_LS ++ CLOSE_BASH),
        "> The log says:\n" ++ BASH_LS ++ CLOSE_BASH,
        "> The log says:\n" ++ BASH_LS,
        "> It opens like this:\n<｜DSML｜ calls>",
        ">ls</｜DSML｜ parameter>",
    }) |answer| try expectFinding(inspectAnswer, .none, answer);
}

test "a call inside a longer code fence or a fence of another mark is ordinary text" {
    for ([_][]const u8{
        "````markdown\n```xml\n" ++ BASH_LS ++ CLOSE_BASH,
        "````markdown\n```xml\n" ++ BASH_LS ++ "\n```\n````",
        "```markdown\n~~~\n" ++ BASH_LS ++ CLOSE_BASH,
        "~~~~\n~~~\n" ++ OPEN_BASH,
        "```\n``` not a closing fence\n" ++ BASH_LS ++ CLOSE_BASH,
    }) |answer| try expectFinding(inspectAnswer, .none, answer);
    const ls = [_]Call{.{ .name = "Bash", .input = "{\"command\":\"ls\"}" }};
    try expectRecovered(inspectAnswer, "````\n```\nls\n```\n`````\n" ++ BASH_LS ++ CLOSE_BASH, "````\n```\nls\n```\n`````", &ls);
    try expectRecovered(inspectAnswer, "~~~sh\nls\n~~~\n\n  " ++ BASH_LS, "~~~sh\nls\n~~~", &ls);
}

test "a sentence that ends with a closing calls or invoke tag is ordinary text" {
    for ([_][]const u8{
        "The list of calls ends with </｜DSML｜ calls>",
        "The closing tag is called </｜｜DSML｜｜tool_calls>",
        "Each call ends with\nthe tag </｜DSML｜ invoke>",
    }) |answer| try expectFinding(inspectAnswer, .none, answer);
}

test "the tail of a call at the end of the answer is still unrecoverable" {
    for ([_][]const u8{
        "ls</｜DSML｜ parameter></｜DSML｜ invoke></｜DSML｜ calls>",
        "ls</｜DSML｜ parameter>\n</｜DSML｜ invoke>",
        "PY</｜DSML｜ parameter>  </｜DSML｜ invoke>",
        "Done.\n</｜DSML｜ calls>",
        "Go.\n\n   <｜DSML｜ calls>",
    }) |answer| try expectFinding(inspectAnswer, .unrecoverable, answer);
}

test "an indented call after a list item, or a call in a list item's paragraph, is ordinary text" {
    const fenced_in_item = "- Example:\n  ```sh\n  ls\n  ```\n";
    for ([_][]const u8{
        fenced_in_item ++ comptime onEachLine("  ", BASH_LS ++ CLOSE_BASH),
        fenced_in_item ++ "\n" ++ comptime onEachLine("  ", BASH_LS ++ CLOSE_BASH),
        "1. First paragraph\nlazy continuation line\n\n" ++ comptime onEachLine("   ", BASH_LS ++ CLOSE_BASH),
        "- one\n- two\n\nNow the call.\n\n" ++ comptime onEachLine(" ", BASH_LS ++ CLOSE_BASH),
        "- Example:\n```sh\nls\n```\n" ++ BASH_LS ++ CLOSE_BASH,
        "> Example:\n```sh\nls\n```\n" ++ BASH_LS ++ CLOSE_BASH,
        "- one\n\nIt opens like this:\n\n  <｜DSML｜ calls>",
    }) |answer| try expectFinding(inspectAnswer, .none, answer);
    const ls = [_]Call{.{ .name = "Bash", .input = "{\"command\":\"ls\"}" }};
    try expectRecovered(inspectAnswer, "- one\n- two\n\n" ++ BASH_LS ++ CLOSE_BASH, "- one\n- two", &ls);
    try expectRecovered(inspectAnswer, "> quoted\n\nNow the call.\n\n  " ++ BASH_LS, "> quoted\n\nNow the call.", &ls);
}
