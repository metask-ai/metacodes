const std = @import("std");

pub const model_picker = @import("repl/picker_catalog.zig").model;
pub const model_picker_view = @import("repl/model_picker_view.zig");

test {
    std.testing.refAllDecls(@This());
    std.testing.refAllDecls(model_picker);
}
