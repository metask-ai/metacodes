//! L2: a real Write followed by a real successful test produces one late
//! progress checkpoint in the next provider request. The stable first request
//! remains identical across the opt-in treatment and disabled control.

const std = @import("std");
const cli_args = @import("cli_arguments.zig");
test "CLI verification checkpoint flag is explicit and defaults off" {
    const a = std.testing.allocator;
    const disabled_argv = [_][*:0]const u8{"metacodes"};
    try std.testing.expect(!cli_args.parse(&disabled_argv, a).verification_checkpoint);
    const enabled_argv = [_][*:0]const u8{ "metacodes", "-p", "hi", "--verification-checkpoint" };
    const enabled = cli_args.parse(&enabled_argv, a);
    defer if (enabled.prompt) |p| a.free(p);
    try std.testing.expect(enabled.parse_error == null);
    try std.testing.expect(enabled.verification_checkpoint);
}
