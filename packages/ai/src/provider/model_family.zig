const std = @import("std");

pub const Candidate = struct {
    id: []const u8,
    supports_chat: bool = true,
};

pub const FullDate = struct {
    year: u16,
    month: u8,
    day: u8,

    pub fn eql(self: FullDate, other: FullDate) bool {
        return self.year == other.year and self.month == other.month and self.day == other.day;
    }

    pub fn isAfter(self: FullDate, other: FullDate) bool {
        if (self.year != other.year) return self.year > other.year;
        if (self.month != other.month) return self.month > other.month;
        return self.day > other.day;
    }
};

pub const MonthDay = struct {
    month: u8,
    day: u8,

    pub fn order(self: MonthDay, other: MonthDay) std.math.Order {
        if (self.month != other.month) return std.math.order(self.month, other.month);
        return std.math.order(self.day, other.day);
    }

    pub fn isNewerWithinEightMonths(self: MonthDay, retired: MonthDay) bool {
        const end_total_month: u8 = retired.month + 8;
        if (end_total_month <= 12) {
            const end: MonthDay = .{
                .month = end_total_month,
                .day = @min(retired.day, daysInMonthMax(end_total_month)),
            };
            return self.order(retired) == .gt and self.order(end) != .gt;
        }
        const end_month: u8 = end_total_month - 12;
        const end: MonthDay = .{
            .month = end_month,
            .day = @min(retired.day, daysInMonthMax(end_month)),
        };
        return self.order(retired) == .gt or self.order(end) != .gt;
    }
};

pub const SuffixKind = union(enum) {
    full_date: FullDate,
    month_day: MonthDay,
    undated,
};

pub const Split = struct {
    stem: []const u8,
    kind: SuffixKind,
};

fn parseDigits(slice: []const u8) ?u16 {
    var acc: u16 = 0;
    for (slice) |byte| {
        if (byte < '0' or byte > '9') return null;
        acc = acc * 10 + (byte - '0');
    }
    return acc;
}

fn isValidStem(stem: []const u8) bool {
    if (stem.len == 0) return false;
    return std.ascii.isAlphanumeric(stem[stem.len - 1]);
}

fn daysInMonth(year: u16, month: u8) u8 {
    return switch (month) {
        1, 3, 5, 7, 8, 10, 12 => 31,
        4, 6, 9, 11 => 30,
        2 => if (year % 4 == 0 and (year % 100 != 0 or year % 400 == 0)) 29 else 28,
        else => 0,
    };
}

fn daysInMonthMax(month: u8) u8 {
    return switch (month) {
        1, 3, 5, 7, 8, 10, 12 => 31,
        4, 6, 9, 11 => 30,
        2 => 29,
        else => 0,
    };
}

pub fn splitFamily(id: []const u8) Split {
    if (id.len > 11 and id[id.len - 11] == '-' and id[id.len - 6] == '-' and id[id.len - 3] == '-') {
        const stem = id[0 .. id.len - 11];
        if (isValidStem(stem)) {
            if (parseDigits(id[id.len - 10 .. id.len - 6])) |year| {
                if (parseDigits(id[id.len - 5 .. id.len - 3])) |month_u16| {
                    if (parseDigits(id[id.len - 2 ..])) |day_u16| {
                        if (year >= 2020 and year <= 2099 and month_u16 >= 1 and month_u16 <= 12) {
                            const month: u8 = @intCast(month_u16);
                            const max_day = daysInMonth(year, month);
                            if (day_u16 >= 1 and day_u16 <= max_day) {
                                return .{
                                    .stem = stem,
                                    .kind = .{ .full_date = .{ .year = year, .month = month, .day = @intCast(day_u16) } },
                                };
                            }
                        }
                    }
                }
            }
        }
    }
    if (id.len > 9 and id[id.len - 9] == '-') {
        const stem = id[0 .. id.len - 9];
        if (isValidStem(stem)) {
            if (parseDigits(id[id.len - 8 .. id.len - 4])) |year| {
                if (parseDigits(id[id.len - 4 .. id.len - 2])) |month_u16| {
                    if (parseDigits(id[id.len - 2 ..])) |day_u16| {
                        if (year >= 2020 and year <= 2099 and month_u16 >= 1 and month_u16 <= 12) {
                            const month: u8 = @intCast(month_u16);
                            const max_day = daysInMonth(year, month);
                            if (day_u16 >= 1 and day_u16 <= max_day) {
                                return .{
                                    .stem = stem,
                                    .kind = .{ .full_date = .{ .year = year, .month = month, .day = @intCast(day_u16) } },
                                };
                            }
                        }
                    }
                }
            }
        }
    }
    if (id.len > 5 and id[id.len - 5] == '-') {
        const stem = id[0 .. id.len - 5];
        if (isValidStem(stem)) {
            if (parseDigits(id[id.len - 4 .. id.len - 2])) |month_u16| {
                if (parseDigits(id[id.len - 2 ..])) |day_u16| {
                    if (month_u16 >= 1 and month_u16 <= 12 and !(month_u16 == 10 and day_u16 == 24)) {
                        const month: u8 = @intCast(month_u16);
                        const max_day = daysInMonthMax(month);
                        if (day_u16 >= 1 and day_u16 <= max_day) {
                            return .{
                                .stem = stem,
                                .kind = .{ .month_day = .{ .month = month, .day = @intCast(day_u16) } },
                            };
                        }
                    }
                }
            }
        }
    }
    return .{ .stem = id, .kind = .undated };
}

pub fn isListed(model_id: []const u8, candidates: []const Candidate) bool {
    if (model_id.len == 0) return false;
    for (candidates) |candidate| {
        if (!candidate.supports_chat or candidate.id.len == 0) continue;
        if (std.ascii.eqlIgnoreCase(candidate.id, model_id)) return true;
    }
    return false;
}

pub fn matchSameFamily(retired_id: []const u8, candidates: []const Candidate) ?[]const u8 {
    if (retired_id.len == 0) return null;
    if (isListed(retired_id, candidates)) return null;
    const retired = splitFamily(retired_id);
    if (retired.kind == .undated) return null;
    var match_count: usize = 0;
    var sole_id: ?[]const u8 = null;
    var all_full_date = true;
    var best_date: FullDate = .{ .year = 0, .month = 0, .day = 0 };
    var best_id: ?[]const u8 = null;
    var best_tied = false;

    for (candidates, 0..) |candidate, i| {
        if (!candidate.supports_chat or candidate.id.len == 0) continue;
        var seen = false;
        for (candidates[0..i]) |earlier| {
            if (earlier.supports_chat and std.ascii.eqlIgnoreCase(earlier.id, candidate.id)) {
                seen = true;
                break;
            }
        }
        if (seen) continue;
        const split = splitFamily(candidate.id);
        if (!std.ascii.eqlIgnoreCase(split.stem, retired.stem)) continue;
        switch (retired.kind) {
            .undated => unreachable,
            .full_date => |retired_date| switch (split.kind) {
                .full_date => |date| if (!date.isAfter(retired_date)) continue,
                .undated => {},
                .month_day => return null,
            },
            .month_day => |retired_md| switch (split.kind) {
                .month_day => |md| if (!md.isNewerWithinEightMonths(retired_md)) continue,
                .undated => {},
                .full_date => return null,
            },
        }
        match_count += 1;
        if (match_count == 1) sole_id = candidate.id;
        switch (split.kind) {
            .full_date => |date| {
                if (best_id == null or date.isAfter(best_date)) {
                    best_date = date;
                    best_id = candidate.id;
                    best_tied = false;
                } else if (date.eql(best_date)) {
                    best_tied = true;
                }
            },
            .month_day, .undated => {
                all_full_date = false;
            },
        }
    }
    if (match_count == 0) return null;
    if (match_count == 1) return sole_id;
    if (all_full_date and !best_tied) return best_id;
    return null;
}

pub fn resolveEffort(
    previous: ?[]const u8,
    allowed: []const []const u8,
    default_effort: ?[]const u8,
) ?[]const u8 {
    const prev = previous orelse return null;
    if (prev.len == 0) return null;
    for (allowed) |value| {
        if (std.ascii.eqlIgnoreCase(value, prev)) return value;
    }
    const def = default_effort orelse return null;
    if (def.len == 0) return null;
    for (allowed) |value| {
        if (std.ascii.eqlIgnoreCase(value, def)) return value;
    }
    return null;
}

test "model_family shared fixture matrix" {
    const testing = std.testing;
    const a = testing.allocator;
    const bytes = try std.Io.Dir.cwd().readFileAlloc(testing.io, "tests/fixtures/model_family_fallback.json", a, .limited(256 * 1024));
    defer a.free(bytes);

    var parsed = try std.json.parseFromSlice(std.json.Value, a, bytes, .{});
    defer parsed.deinit();
    const root = parsed.value.object;

    const match_cases = root.get("match_cases") orelse return error.MissingMatchCases;
    try testing.expect(match_cases.array.items.len >= 20);
    for (match_cases.array.items) |item| {
        const obj = item.object;
        const retired = (obj.get("retired") orelse return error.InvalidFixture).string;
        const cand_arr = (obj.get("candidates") orelse return error.InvalidFixture).array.items;
        var candidates = try a.alloc(Candidate, cand_arr.len);
        defer a.free(candidates);
        for (cand_arr, 0..) |cval, idx| {
            const cobj = cval.object;
            const cid = (cobj.get("id") orelse return error.InvalidFixture).string;
            const supports = if (cobj.get("supports_chat")) |s| s.bool else true;
            candidates[idx] = .{ .id = cid, .supports_chat = supports };
        }
        const got = matchSameFamily(retired, candidates);
        const expected = obj.get("expected") orelse return error.InvalidFixture;
        switch (expected) {
            .null => try testing.expectEqual(@as(?[]const u8, null), got),
            .string => |want| try testing.expectEqualStrings(want, got orelse return error.TestUnexpectedResult),
            else => return error.InvalidFixture,
        }
    }

    const effort_cases = root.get("effort_cases") orelse return error.MissingEffortCases;
    try testing.expect(effort_cases.array.items.len >= 5);
    for (effort_cases.array.items) |item| {
        const obj = item.object;
        const previous: ?[]const u8 = switch (obj.get("previous") orelse return error.InvalidFixture) {
            .null => null,
            .string => |s| s,
            else => return error.InvalidFixture,
        };
        const allowed_arr = (obj.get("allowed") orelse return error.InvalidFixture).array.items;
        var allowed = try a.alloc([]const u8, allowed_arr.len);
        defer a.free(allowed);
        for (allowed_arr, 0..) |aval, idx| allowed[idx] = aval.string;
        const default_effort: ?[]const u8 = switch (obj.get("default_effort") orelse return error.InvalidFixture) {
            .null => null,
            .string => |s| s,
            else => return error.InvalidFixture,
        };
        const got = resolveEffort(previous, allowed, default_effort);
        const expected = obj.get("expected") orelse return error.InvalidFixture;
        switch (expected) {
            .null => try testing.expectEqual(@as(?[]const u8, null), got),
            .string => |want| try testing.expectEqualStrings(want, got orelse return error.TestUnexpectedResult),
            else => return error.InvalidFixture,
        }
    }
}
