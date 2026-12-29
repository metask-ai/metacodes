const std = @import("std");
const PermissionMode = @import("../util/permission_mode.zig").PermissionMode;
const ReasoningEffort = @import("../util/reasoning_effort.zig").ReasoningEffort;

pub const ModelSource = enum { command, resolved_command, message };
pub const ModelError = error{ OutOfMemory, ModelUnavailable };
pub const ModelResult = union(enum) { selected: []const u8, failed: []const u8 };
pub const ModeResult = union(enum) { applied: PermissionMode, refused: []const u8 };
pub const CompactResult = struct {
    dropped: usize,
    before: usize,
    after: usize,
    context_tokens: usize,
    threshold: usize,
    save_warning: ?[]const u8 = null,
};

pub const Commands = struct {
    ctx: *anyopaque,
    select_model: *const fn (*anyopaque, std.mem.Allocator, []const u8, ModelSource) ModelError!ModelResult,
    current_mode: *const fn (*anyopaque) PermissionMode,
    mode_refusal: *const fn (*anyopaque, PermissionMode) ?[]const u8,
    set_mode: *const fn (*anyopaque, PermissionMode) ModeResult,
    compact: *const fn (*anyopaque) CompactResult,
    add_directory: *const fn (*anyopaque, []const u8) anyerror!void,
    set_effort: *const fn (*anyopaque, ?ReasoningEffort) anyerror!void,
};
