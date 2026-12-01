const std = @import("std");

pub const SpanFile = struct {
    arena: std.heap.ArenaAllocator,
    spans: []const Span,

    pub fn parse(gpa: std.mem.Allocator, jsonl: []const u8) !SpanFile {
        var arena = std.heap.ArenaAllocator.init(gpa);
        errdefer arena.deinit();
        const a = arena.allocator();
        var spans: std.ArrayList(Span) = .empty;
        var lines = std.mem.splitScalar(u8, jsonl, '\n');
        while (lines.next()) |line| {
            if (line.len == 0) continue;
            try spans.append(a, .{ .value = try std.json.parseFromSliceLeaky(std.json.Value, a, line, .{}) });
        }
        return .{ .arena = arena, .spans = spans.items };
    }

    pub fn deinit(self: *SpanFile) void {
        self.arena.deinit();
    }

    pub fn named(self: *const SpanFile, prefix: []const u8, out: []Span) []Span {
        var n: usize = 0;
        for (self.spans) |span| {
            if (!std.mem.startsWith(u8, span.name(), prefix)) continue;
            if (n == out.len) break;
            out[n] = span;
            n += 1;
        }
        return out[0..n];
    }
};

pub const Span = struct {
    value: std.json.Value,

    pub fn name(self: Span) []const u8 {
        return self.value.object.get("name").?.string;
    }

    pub fn int(self: Span, key: []const u8) ?i64 {
        return intAttribute(self.value, key);
    }

    pub fn string(self: Span, key: []const u8) ?[]const u8 {
        return stringAttribute(self.value, key);
    }

    pub fn requireInt(self: Span, key: []const u8) !i64 {
        return self.int(key) orelse missing(key);
    }

    pub fn requireString(self: Span, key: []const u8) ![]const u8 {
        return self.string(key) orelse missing(key);
    }

    pub fn events(self: Span, event_name: []const u8, out: []Event) []Event {
        const list = self.value.object.get("events") orelse return out[0..0];
        var n: usize = 0;
        for (list.array.items) |event| {
            if (!std.mem.eql(u8, event.object.get("name").?.string, event_name)) continue;
            if (n == out.len) break;
            out[n] = .{ .value = event };
            n += 1;
        }
        return out[0..n];
    }
};

pub const Event = struct {
    value: std.json.Value,

    pub fn int(self: Event, key: []const u8) ?i64 {
        return intAttribute(self.value, key);
    }

    pub fn string(self: Event, key: []const u8) ?[]const u8 {
        return stringAttribute(self.value, key);
    }

    pub fn requireInt(self: Event, key: []const u8) !i64 {
        return self.int(key) orelse missing(key);
    }

    pub fn requireString(self: Event, key: []const u8) ![]const u8 {
        return self.string(key) orelse missing(key);
    }
};

fn missing(key: []const u8) error{MissingSpanAttribute} {
    std.debug.print("span attribute {s} is missing\n", .{key});
    return error.MissingSpanAttribute;
}

fn attributeValue(owner: std.json.Value, key: []const u8) ?std.json.Value {
    const attributes = owner.object.get("attributes") orelse return null;
    for (attributes.array.items) |pair| {
        if (std.mem.eql(u8, pair.object.get("key").?.string, key)) return pair.object.get("value");
    }
    return null;
}

fn intAttribute(owner: std.json.Value, key: []const u8) ?i64 {
    const value = attributeValue(owner, key) orelse return null;
    const text = value.object.get("intValue") orelse return null;
    return std.fmt.parseInt(i64, text.string, 10) catch null;
}

fn stringAttribute(owner: std.json.Value, key: []const u8) ?[]const u8 {
    const value = attributeValue(owner, key) orelse return null;
    const text = value.object.get("stringValue") orelse return null;
    return text.string;
}
