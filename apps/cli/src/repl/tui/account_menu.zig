const std = @import("std");
const complete = @import("../complete.zig");
const Capability = @import("../model_command.zig").Capability;

pub const Source = struct {
    ctx: *const anyopaque,
    keys: *const fn (*const anyopaque, usize) Page(Key),
    models: *const fn (*const anyopaque, usize) Page(Model),
    reasoning: *const fn (*const anyopaque, usize) Reasoning,
};

pub const Key = struct {
    label: []const u8,
    group: []const u8,
    suffix: []const u8,
};

pub const Model = struct {
    model_id: []const u8,
    current: bool,
    max_input_tokens: ?u32,
    max_tokens: ?u32,
    capabilities: std.EnumSet(Capability) = .empty,
};

pub fn Page(comptime Row: type) type {
    return struct {
        total: usize,
        loading: bool,
        selected: usize,
        window: complete.MenuWindow,
        rows: [complete.MODEL_MENU_MAX_ROWS]Row = undefined,

        pub fn init(total: usize, loading: bool, selected: usize) @This() {
            const index = @min(selected, total -| 1);
            return .{
                .total = total,
                .loading = loading,
                .selected = index,
                .window = complete.menuWindow(total, index, complete.MODEL_MENU_MAX_ROWS),
            };
        }
    };
}

pub const Reasoning = struct {
    model_id: ?[]const u8 = null,
    labels: [8][]const u8 = undefined,
    len: usize = 0,
};
