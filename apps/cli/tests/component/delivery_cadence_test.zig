//! L2: the delivery-cadence obligation. A run that keeps making exploration
//! calls (read-only tools, read-only Bash) without creating or changing any
//! file receives a bounded nudge at the turn boundary once per threshold; a
//! run that mutates early is never nudged; observe mode records the same
//! crossings without touching the conversation; a disabled gate leaves no
//! record. Task-agnostic process rule — these tests carry no benchmark
//! content. Formal model: control-plane/lean/MetaCodesControl/DeliveryCadence.lean.

const std = @import("std");
const cli_args = @import("cli_arguments.zig");
const core = @import("test_core");

const cadence = core.delivery_cadence;

test "L2 delivery cadence: --delivery-cadence-thresholds parses into Config and rejects bad shapes" {
    const a = std.testing.allocator;
    {
        const argv = [_][*:0]const u8{ "metacodes", "--dump-prompt", "--delivery-cadence", "--delivery-cadence-thresholds", "10,20" };
        const config = cli_args.parse(&argv, a);
        defer if (config.parse_error) |e| a.free(e);
        try std.testing.expect(config.parse_error == null);
        try std.testing.expect(config.delivery_cadence);
        try std.testing.expectEqual(@as(?u32, 10), config.delivery_cadence_first);
        try std.testing.expectEqual(@as(?u32, 20), config.delivery_cadence_second);
    }
    for ([_][*:0]const u8{ "20,10", "0,5", "abc", "7" }) |bad| {
        const argv = [_][*:0]const u8{ "metacodes", "--delivery-cadence-thresholds", bad };
        const config = cli_args.parse(&argv, a);
        defer if (config.parse_error) |e| a.free(e);
        try std.testing.expect(config.parse_error != null);
        try std.testing.expect(config.delivery_cadence_first == null);
    }
}
