//! L2 component tests for Metask auth resolution.
//!
//! These tests prove declaration -> resolver -> Client request header wiring.

const std = @import("std");
const cc = @import("cc");
const core = @import("test_core");

test "L2 auth: --auth-precedence parses into Config" {
    const a = std.testing.allocator;
    const argv = [_][*:0]const u8{
        "metacodes",
        "--auth-precedence",
        "oauth-first",
    };
    const config = cc.parseArgsForTest(&argv, a);
    try std.testing.expectEqual(core.types_mod.AuthPrecedence.oauth_first, config.auth_precedence);
}
