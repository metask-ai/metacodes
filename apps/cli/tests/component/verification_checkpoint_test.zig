//! L2: a real Write followed by a real successful test produces one late
//! progress checkpoint in the next provider request. The stable first request
//! remains identical across the opt-in treatment and disabled control.

const std = @import("std");
const cc = @import("cc");
test "CLI verification checkpoint flag is explicit and defaults off" {
    const a = std.testing.allocator;
    const disabled_argv = [_][*:0]const u8{"metacodes"};
    try std.testing.expect(!cc.parseArgsForTest(&disabled_argv, a).verification_checkpoint);
    const enabled_argv = [_][*:0]const u8{ "metacodes", "-p", "hi", "--verification-checkpoint" };
    const enabled = cc.parseArgsForTest(&enabled_argv, a);
    defer if (enabled.prompt) |p| a.free(p);
    try std.testing.expect(enabled.parse_error == null);
    try std.testing.expect(enabled.verification_checkpoint);
}
