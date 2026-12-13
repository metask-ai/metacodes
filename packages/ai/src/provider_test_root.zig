//! Isolation root for the `packages/ai/src/provider/` subsystem.
//!
//! Rooting a test compilation at `src/` proves the subsystem *builds*
//! standalone — it needs no named module beyond `platform`.
//!
//! It does **not** enforce the import boundary, and used to claim it did:
//! because the module root is `src/`, adding `packages/ai/src/client.zig` here compiles
//! cleanly. The rule that the provider kernel may reach only `types.zig`, the
//! approved leaf utilities, and `platform` is checked at the source level by
//! `zig build subsystem:boundary`, which is verified to catch exactly that
//! reach.

const std = @import("std");

pub const ids = @import("provider/ids.zig");
pub const offer = @import("provider/offer.zig");
pub const credential = @import("provider/credential.zig");
pub const controls = @import("provider/controls.zig");
pub const profile = @import("provider/profile.zig");
pub const registry = @import("provider/registry.zig");
pub const selection = @import("provider/selection.zig");
pub const config_doc = @import("provider/config_doc.zig");
pub const control_plane = @import("provider/control_plane.zig");
pub const runtime_binding = @import("provider/runtime_binding.zig");
pub const startup = @import("provider/startup.zig");
pub const config_store = @import("provider/config_store.zig");
pub const host = @import("provider/host.zig");
pub const custom_provider = @import("provider/custom_provider.zig");
pub const model_listing = @import("provider/model_listing.zig");
pub const openrouter = @import("provider/openrouter.zig");
pub const bedrock_catalog = @import("provider/bedrock_catalog.zig");
pub const vendor = @import("provider/vendor.zig");
pub const oauth = @import("provider/oauth.zig");
pub const api_key_store = @import("provider/api_key_store.zig");
pub const metask_catalog = @import("provider/metask_catalog.zig");
pub const metask_ledger = @import("provider/metask_ledger.zig");
pub const metask_reasoning = @import("provider/metask_reasoning.zig");
pub const alias = @import("provider/alias.zig");
pub const request_profile = @import("provider/request_profile.zig");
pub const chatgpt_claims = @import("provider/chatgpt_claims.zig");
pub const capability_matrix = @import("provider/capability_matrix_test.zig");

test {
    // This std build has no refAllDeclsRecursive; the explicit re-exports above
    // already cover every module in the subsystem.
    std.testing.refAllDecls(@This());
    std.testing.refAllDecls(registry.metask);
    std.testing.refAllDecls(registry.openai);
    std.testing.refAllDecls(registry.gemini);
    std.testing.refAllDecls(registry.zai_coding_plan);
    std.testing.refAllDecls(registry.deepseek);
    std.testing.refAllDecls(registry.kimi);
    std.testing.refAllDecls(registry.kimi_code);
    std.testing.refAllDecls(registry.qwen);
    std.testing.refAllDecls(registry.minimax);
    std.testing.refAllDecls(registry.bedrock);
    std.testing.refAllDecls(registry.chatgpt_codex);
}
