const std = @import("std");
const offers = @import("model_offers.zig");
const Effort = @import("../util/reasoning_effort.zig").ReasoningEffort;

pub const Session = struct {
    ctx: *anyopaque,
    list: *const fn (*anyopaque, std.mem.Allocator) anyerror!offers.Snapshot,
    guide: *const fn (*anyopaque, std.mem.Allocator) Guide,
    current: *const fn (*anyopaque) Current,
    resolve: *const fn (*anyopaque, []const u8) Target,
    finish_selection: *const fn (*anyopaque, PickerEffort) anyerror!Selected,
    reasoning: *const fn (*anyopaque) Reasoning,
    adopt: *const fn (*anyopaque) void,
    poll: *const fn (*anyopaque, i64) Changes,
    progress: *const fn (*anyopaque, i64, Sample) ?offers.ListNote,
    retry: *const fn (*anyopaque, offers.Slug) anyerror!bool,
    commit: *const fn (*anyopaque, offers.Commit) anyerror!Outcome,
    select: *const fn (*anyopaque, []const u8, []@FieldType(offers.OfferId, "bytes")) anyerror!Selection,
    alias: *const fn (*anyopaque, []const u8) @import("model_aliases.zig").Result,

    pub fn runAlias(self: Session, rest: []const u8) @import("model_aliases.zig").Result {
        return self.alias(self.ctx, rest);
    }

    pub fn isBound(self: Session) bool {
        return self.current(self.ctx).model != null;
    }

    pub fn snapshot(self: Session, allocator: std.mem.Allocator) !offers.Snapshot {
        return self.list(self.ctx, allocator);
    }

    pub fn listNote(self: Session, now: i64, sample: Sample) ?offers.ListNote {
        return self.progress(self.ctx, now, sample);
    }
};

pub const Target = struct { model: []const u8, provider: []const u8 };
pub const PickerEffort = union(enum) { none, clear, set: Effort };
pub const Selected = struct { model: []const u8, effort_label: ?[]const u8, max_output: u32 };
pub const Reasoning = struct { current: ?Effort, levels: ?std.EnumSet(Effort) };

pub const Sample = enum { current, update };
pub const Changes = struct { account: bool, offers: bool };
pub const Guide = struct { path: []const u8, url: []const u8 };
pub const Current = struct { model: ?[]const u8, effort: ?Effort };
pub const SaveFailure = struct {
    target: enum { session, default, resume_override },
    reason: anyerror,
};
pub const Refusal = enum { route_gone, no_match, policy, controls };

pub const Outcome = union(enum) {
    committed: struct {
        model: []const u8,
        scope: offers.Scope,
        billing: ?offers.Text(160),
        save_failure: ?SaveFailure,
    },
    missing: offers.Setup,
    rejected: Refusal,
    conflict,
};

pub const Selection = union(enum) {
    not_in_catalog,
    ambiguous: usize,
    switched: ?SaveFailure,
    rejected: Refusal,
    conflict,
};
