//! L2 evidence: OpenRouter's sign-in (`ProviderProfile.key_grant`) — a PKCE
//! grant that ends in an API key of the user's own account.
//!
//! - The browser way: the page address carries the challenge (S256), a
//!   loopback callback and a state; the callback is taken only with that
//!   state; the code and the verifier are traded as JSON; the key is stored in
//!   `keys/openrouter.json` with what `/api/v1/key` said about it.
//! - A refusal ends the wait at once, with or without a state (OpenRouter
//!   sends none with one); an expired or refused code says which. Nothing is
//!   stored in any of these.
//! - The other-device way: the page carries no callback and no state; the
//!   code pasted back is traded with the verifier this machine kept.
//! - `METACODES_OPENROUTER_URL` moves every address, the requests included,
//!   and is taken only for https or a loopback host. Every case here points it
//!   at a local mock and checks the page address is on the mock before a code
//!   is delivered: no made-up code ever reaches openrouter.ai.
//! - Logging out removes the key and names the page where its owner deletes
//!   it (only a management key could delete it from here); a new sign-in can
//!   name the key the previous one left.
//! - The stored key answers for OpenRouter only.

const std = @import("std");
const harness = @import("harness");
const core = @import("test_core");

const testing = std.testing;
const LISTING =
    \\{"data": [
    \\  {"id": "deepseek/deepseek-v4.1-flash", "name": "DeepSeek: DeepSeek V4.1 Flash", "context_length": 1048576,
    \\   "top_provider": {"max_completion_tokens": 65536},
    \\   "pricing": {"prompt": "0.0000001", "completion": "0.0000004"},
    \\   "supported_parameters": ["tools", "reasoning"], "endpoints": ["/api/v1/chat/completions"]},
    \\  {"id": "moonshotai/kimi-k3", "name": "MoonshotAI: Kimi K3",
    \\   "pricing": {"prompt": "0.0000006", "completion": "0.0000025"},
    \\   "supported_parameters": ["tools"], "endpoints": ["/api/v1/chat/completions"]},
    \\  {"id": "openai/gpt-6.2-sol:batch", "supported_parameters": ["tools"], "endpoints": ["/api/v1/batches"]},
    \\  {"id": "some/no-tools", "supported_parameters": ["temperature"], "endpoints": ["/api/v1/chat/completions"]}
    \\]}
;

test "L2 catalog fetch: an answer cut off partway is Interrupted, not a parse error, and the bytes that came are counted (#572)" {
    const a = testing.allocator;
    var io_runtime = @import("platform").signal.threadedIo(a, .{});
    defer io_runtime.deinit();
    for ([_]harness.LossyProxy.Framing{ .content_length, .chunked }) |framing| {
        var proxy = try harness.LossyProxy.start(LISTING, .{ .content_type = "application/json", .framing = framing, .cut_at = 100, .cut_always = true });
        defer proxy.stop();
        const url = try proxy.urlOwned(a);
        defer a.free(url);
        var received: std.atomic.Value(u64) = .init(0);
        try testing.expectError(error.Interrupted, core.api_catalog_fetch.fetch(a, io_runtime.io(), .{ .url = url, .progress = &received }));
        try testing.expectEqual(@as(u64, 100), received.load(.monotonic));
    }
    var whole = try harness.LossyProxy.start(LISTING, .{ .content_type = "application/json", .framing = .content_length });
    defer whole.stop();
    const url = try whole.urlOwned(a);
    defer a.free(url);
    var received: std.atomic.Value(u64) = .init(0);
    const answer = try core.api_catalog_fetch.fetch(a, io_runtime.io(), .{ .url = url, .progress = &received });
    defer a.free(answer.body);
    try testing.expectEqualStrings(LISTING, answer.body);
    try testing.expectEqual(@as(u64, LISTING.len), received.load(.monotonic));
}
