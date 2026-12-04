const std = @import("std");

var g_requested = std.atomic.Value(bool).init(false);

pub fn request() void {
    g_requested.store(true, .seq_cst);
}

pub fn requested() bool {
    return g_requested.load(.seq_cst);
}

pub fn resetForTesting() void {
    g_requested.store(false, .seq_cst);
}

test "the host's shutdown flag: request, requested, reset" {
    resetForTesting();
    try std.testing.expect(!requested());
    request();
    try std.testing.expect(requested());
    resetForTesting();
    try std.testing.expect(!requested());
}
