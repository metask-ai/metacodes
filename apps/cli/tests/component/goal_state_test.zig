//! L2 component tests for goal state (issue #277).
//!
//! Covers the durable state behind /goal and AgentCore's goal table: one
//! session goal, accounting by the agent loop as provider responses arrive,
//! the budget transition, and goal.json persistence.

const std = @import("std");
const cc = @import("cc");
test "L2 loop: continuation gate rejects non-idle and non-active goal states" {
    const base = cc.repl_loop.LoopGateInput{
        .loop_enabled = true,
        .loop_remaining = 2,
        .queued_count = 0,
        .goal_status = .active,
        .aborted = false,
    };
    try std.testing.expect(cc.repl_loop.shouldRunLoopContinuationInput(base));

    var queued = base;
    queued.queued_count = 1;
    try std.testing.expect(!cc.repl_loop.shouldRunLoopContinuationInput(queued));

    var paused = base;
    paused.goal_status = .paused;
    try std.testing.expect(!cc.repl_loop.shouldRunLoopContinuationInput(paused));

    var complete = base;
    complete.goal_status = .complete;
    try std.testing.expect(!cc.repl_loop.shouldRunLoopContinuationInput(complete));

    var exhausted = base;
    exhausted.loop_remaining = 0;
    try std.testing.expect(!cc.repl_loop.shouldRunLoopContinuationInput(exhausted));

    var wakeup = base;
    wakeup.wakeup_pending = true;
    try std.testing.expect(!cc.repl_loop.shouldRunLoopContinuationInput(wakeup));
}
