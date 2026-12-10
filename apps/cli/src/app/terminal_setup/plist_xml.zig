const std = @import("std");

pub const Value = union(enum) {
    dict: []const Entry,
    string: []const u8,
    other,

    pub const Entry = struct { key: []const u8, value: Value };

    pub fn get(self: Value, key: []const u8) ?Value {
        if (self != .dict) return null;
        for (self.dict) |entry| if (std.mem.eql(u8, entry.key, key)) return entry.value;
        return null;
    }

    pub fn stringAt(self: Value, path: []const []const u8) ?[]const u8 {
        var at = self;
        for (path) |key| at = at.get(key) orelse return null;
        return if (at == .string) at.string else null;
    }
};

pub const ParseError = error{ OutOfMemory, NotAPlist };

pub fn parse(arena: std.mem.Allocator, xml: []const u8) ParseError!Value {
    var parser: Parser = .{ .arena = arena, .text = xml };
    const root = try parser.next();
    if (root.kind != .open or !std.mem.eql(u8, root.name, "plist")) return error.NotAPlist;
    const value = try parser.value(try parser.next(), 0);
    const end = try parser.next();
    if (end.kind != .close or !std.mem.eql(u8, end.name, "plist")) return error.NotAPlist;
    return value;
}

const max_depth = 64;

const Tag = struct {
    name: []const u8,
    kind: enum { open, close, empty },
};

const Parser = struct {
    arena: std.mem.Allocator,
    text: []const u8,
    at: usize = 0,

    fn next(self: *Parser) ParseError!Tag {
        while (true) {
            while (self.at < self.text.len and std.ascii.isWhitespace(self.text[self.at])) self.at += 1;
            const rest = self.text[self.at..];
            if (rest.len < 2 or rest[0] != '<') return error.NotAPlist;
            const end = std.mem.indexOfScalar(u8, rest, '>') orelse return error.NotAPlist;
            self.at += end + 1;
            if (rest[1] == '?' or rest[1] == '!') continue;
            const inner = rest[1..end];
            if (inner.len == 0) return error.NotAPlist;
            if (inner[0] == '/') return .{ .name = inner[1..], .kind = .close };
            if (inner[inner.len - 1] == '/') return .{ .name = std.mem.trimEnd(u8, inner[0 .. inner.len - 1], " "), .kind = .empty };
            return .{ .name = inner[0 .. std.mem.indexOfScalar(u8, inner, ' ') orelse inner.len], .kind = .open };
        }
    }

    fn leaf(self: *Parser, open: Tag) ParseError![]const u8 {
        if (open.kind == .empty) return "";
        const rest = self.text[self.at..];
        const end = std.mem.indexOfScalar(u8, rest, '<') orelse return error.NotAPlist;
        self.at += end;
        const close = try self.next();
        if (close.kind != .close or !std.mem.eql(u8, close.name, open.name)) return error.NotAPlist;
        return rest[0..end];
    }

    fn value(self: *Parser, open: Tag, depth: usize) ParseError!Value {
        if (open.kind == .close or depth > max_depth) return error.NotAPlist;
        const Kind = enum { dict, array, string, data, date, integer, real, true, false };
        switch (std.meta.stringToEnum(Kind, open.name) orelse return error.NotAPlist) {
            .dict => {
                var entries: std.ArrayList(Value.Entry) = .empty;
                while (open.kind == .open) {
                    const tag = try self.next();
                    if (tag.kind == .close) {
                        if (!std.mem.eql(u8, tag.name, "dict")) return error.NotAPlist;
                        break;
                    }
                    if (!std.mem.eql(u8, tag.name, "key")) return error.NotAPlist;
                    const key = try decoded(self.arena, try self.leaf(tag));
                    try entries.append(self.arena, .{ .key = key, .value = try self.value(try self.next(), depth + 1) });
                }
                return .{ .dict = entries.items };
            },
            .array => {
                while (open.kind == .open) {
                    const tag = try self.next();
                    if (tag.kind == .close) {
                        if (!std.mem.eql(u8, tag.name, "array")) return error.NotAPlist;
                        break;
                    }
                    _ = try self.value(tag, depth + 1);
                }
                return .other;
            },
            .string => return .{ .string = try decoded(self.arena, try self.leaf(open)) },
            .data, .date, .integer, .real, .true, .false => {
                _ = try self.leaf(open);
                return .other;
            },
        }
    }
};

fn decoded(arena: std.mem.Allocator, raw: []const u8) ParseError![]const u8 {
    if (std.mem.indexOfScalar(u8, raw, '&') == null) return raw;
    var out: std.ArrayList(u8) = .empty;
    var rest = raw;
    while (std.mem.indexOfScalar(u8, rest, '&')) |amp| {
        try out.appendSlice(arena, rest[0..amp]);
        const semi = std.mem.indexOfScalarPos(u8, rest, amp, ';') orelse return error.NotAPlist;
        const name = rest[amp + 1 .. semi];
        rest = rest[semi + 1 ..];
        const named = [_]struct { []const u8, u8 }{ .{ "amp", '&' }, .{ "lt", '<' }, .{ "gt", '>' }, .{ "quot", '"' }, .{ "apos", '\'' } };
        for (named) |entry| {
            if (!std.mem.eql(u8, name, entry[0])) continue;
            try out.append(arena, entry[1]);
            break;
        } else {
            if (name.len < 2 or name[0] != '#') return error.NotAPlist;
            const code = (if (name[1] == 'x') std.fmt.parseInt(u21, name[2..], 16) else std.fmt.parseInt(u21, name[1..], 10)) catch return error.NotAPlist;
            var buf: [4]u8 = undefined;
            const len = std.unicode.utf8Encode(code, &buf) catch return error.NotAPlist;
            try out.appendSlice(arena, buf[0..len]);
        }
    }
    try out.appendSlice(arena, rest);
    return out.items;
}

const testing = std.testing;

const terminal_prefs =
    "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n" ++
    "<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"PropertyList-1.0.dtd\">\n" ++
    "<plist version=\"1.0\">\n<dict>\n" ++
    "\t<key>Arr</key>\n\t<array>\n\t\t<string>a</string>\n\t\t<dict>\n\t\t\t<key>k</key>\n\t\t\t<string>v</string>\n\t\t</dict>\n\t\t<array/>\n\t</array>\n" ++
    "\t<key>Default Window Settings</key>\n\t<string>\xe5\x90\x8d &amp; &lt;a&gt;.b</string>\n" ++
    "\t<key>Flag</key>\n\t<true/>\n" ++
    "\t<key>NSWindow Data</key>\n\t<data>\n\tAAEC\n\t</data>\n" ++
    "\t<key>Num</key>\n\t<integer>3</integer>\n" ++
    "\t<key>Empty</key>\n\t<string></string>\n\t<key>None</key>\n\t<dict/>\n" ++
    "\t<key>Window Settings</key>\n\t<dict>\n" ++
    "\t\t<key>Basic</key>\n\t\t<dict>\n\t\t\t<key>keyMapBoundKeys</key>\n\t\t\t<dict>\n\t\t\t\t<key>$000D</key>\n\t\t\t\t<string>\x1b\r</string>\n\t\t\t</dict>\n\t\t</dict>\n" ++
    "\t\t<key>\xe5\x90\x8d &amp; &lt;a&gt;.b</key>\n\t\t<dict>\n\t\t\t<key>name</key>\n\t\t\t<string>&#27;&#x0D;&quot;&apos;</string>\n\t\t</dict>\n" ++
    "\t</dict>\n</dict>\n</plist>\n";

test "parse: a preferences file as plutil writes it, with raw control characters and escaped names" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const root = try parse(arena_state.allocator(), terminal_prefs);
    try testing.expectEqualStrings("\xe5\x90\x8d & <a>.b", root.stringAt(&.{"Default Window Settings"}).?);
    try testing.expectEqualStrings("\x1b\r", root.stringAt(&.{ "Window Settings", "Basic", "keyMapBoundKeys", "$000D" }).?);
    try testing.expectEqualStrings("\x1b\r\"'", root.stringAt(&.{ "Window Settings", "\xe5\x90\x8d & <a>.b", "name" }).?);
    try testing.expectEqualStrings("", root.stringAt(&.{"Empty"}).?);
    try testing.expect(root.get("Arr").? == .other);
    try testing.expect(root.get("Flag").? == .other);
    try testing.expect(root.get("Num").? == .other);
    try testing.expect(root.get("NSWindow Data").? == .other);
    try testing.expectEqual(@as(usize, 0), root.get("None").?.dict.len);
    try testing.expect(root.stringAt(&.{ "Window Settings", "Basic" }) == null);
    try testing.expect(root.stringAt(&.{ "Window Settings", "Pro", "keyMapBoundKeys", "$000D" }) == null);
    try testing.expect(root.stringAt(&.{ "Num", "x" }) == null);
}

test "parse: anything that is not such a file is refused, never guessed at" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const broken = [_][]const u8{
        "",
        "bplist00\xd1\x01\x02",
        "{\"a\": 1}",
        "<plist version=\"1.0\"><dict><key>a</key></dict></plist>",
        "<plist version=\"1.0\"><dict><string>a</string></dict></plist>",
        "<plist version=\"1.0\"><dict><key>a</key><string>b</string></plist>",
        "<plist version=\"1.0\"><dict><key>a</key><string>b</dict></plist>",
        "<plist version=\"1.0\"><dict><key>a</key><widget>b</widget></dict></plist>",
        "<plist version=\"1.0\"><string>a &bogus; b</string></plist>",
        "<plist version=\"1.0\"><string>a &amp b</string></plist>",
        "<plist version=\"1.0\"><string>a</string>",
        "<dict></dict>",
        "<>",
        "<plist version=\"1.0\"><></plist>",
        "<plist version=\"1.0\"></dict></plist>",
        "<plist version=\"1.0\">" ++ "<array>" ** 80 ++ "</array>" ** 80 ++ "</plist>",
    };
    for (broken) |text| try testing.expectError(error.NotAPlist, parse(arena, text));
    try testing.expect(try parse(arena, "<plist version=\"1.0\">" ++ "<array>" ** 60 ++ "</array>" ** 60 ++ "</plist>") == .other);
    try testing.expectEqualStrings("a", (try parse(arena, "<plist version=\"1.0\"><string>a</string></plist>")).string);
}
