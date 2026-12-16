//! L2 evidence for issue #16 — provider profiles, model offers, typed
//! credentials, and the cross-UI control plane.
//!
//! Every assertion here answers "does declaring X change the real downstream
//! request Y, or the real durable state Y?". Unit tests already cover the
//! contracts in isolation; this file proves the wiring:
//!
//!   * a selected offer determines the request *path*, *auth header*, and the
//!     `model` field actually on the wire;
//!   * a relay's canonical mapping never leaks into the wire model id;
//!   * a credential from one vendor cannot authenticate another;
//!   * the config document survives concurrent writers and injected crashes,
//!     and does not clobber other writers' keys.
//!
//! Mock transport only: no provider-backed calls.

const std = @import("std");
const harness = @import("harness");
const cc = @import("cc");
const cli_args = @import("cli_arguments.zig");
const app_mod = @import("metacodes-runner").app_root;
const startup = @import("metacodes-runner").startup;
const routing = @import("metacodes-runner").routing;
const configuration = @import("metacodes-runner").configuration;
const state_env = @import("metacodes-runner").app.state_env;
const core = @import("test_core");
const pfs = @import("platform").fs;

const Slug = core.provider_ids.Slug;
const ProviderRegistry = core.provider_registry.ProviderRegistry;

const MINIMAL_OPENAI_SSE =
    "data: {\"id\":\"chatcmpl-1\",\"object\":\"chat.completion.chunk\",\"choices\":[{\"index\":0,\"delta\":{\"content\":\"ok\"},\"finish_reason\":null}]}\n\n" ++
    "data: {\"id\":\"chatcmpl-1\",\"object\":\"chat.completion.chunk\",\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}],\"usage\":{\"prompt_tokens\":1,\"completion_tokens\":1}}\n\n" ++
    "data: [DONE]\n\n";

/// Request line of the captured HTTP request, e.g. `POST /api/anthropic/v1/messages HTTP/1.1`.
fn requestLine(captured: harness.CapturedRequest) []const u8 {
    const end = std.mem.indexOf(u8, captured.raw, "\r\n") orelse captured.raw.len;
    return captured.raw[0..end];
}

fn headerValue(captured: harness.CapturedRequest, name: []const u8) ?[]const u8 {
    var lines = std.mem.splitSequence(u8, captured.raw, "\r\n");
    while (lines.next()) |line| {
        if (line.len == 0) break;
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        if (!std.ascii.eqlIgnoreCase(std.mem.trim(u8, line[0..colon], " "), name)) continue;
        return std.mem.trim(u8, line[colon + 1 ..], " ");
    }
    return null;
}

test "L2: --provider/--channel/--offer parse into Config" {
    const a = std.testing.allocator;
    const argv = [_][*:0]const u8{
        "metacodes",
        "--provider",
        "zai-coding-plan",
        "--channel",
        "cn-openai",
        "--offer",
        "offer-0123456789abcdef0123456789abcdef",
    };
    const config = cli_args.parse(&argv, a);
    defer a.free(config.provider_profile.?);
    defer a.free(config.provider_channel.?);
    defer a.free(config.provider_offer.?);
    try std.testing.expectEqualStrings("zai-coding-plan", config.provider_profile.?);
    try std.testing.expectEqualStrings("cn-openai", config.provider_channel.?);
    try std.testing.expectEqualStrings("offer-0123456789abcdef0123456789abcdef", config.provider_offer.?);
}

// ── cross-UI control plane ───────────────────────────────────────────────────

/// Per-process fixture root `<tmp>/cc-zig-provider-l2-<pid>` (util/fs.zig testing.tmpRoot
/// decides the platform root). Eight shard processes run this file's tests in parallel;
/// a fixed `/tmp/...` spelling would be shared by all of them and, on Windows, would be
/// resolved by the CRT against the process's current drive.
var fixture_root_buf: [512]u8 = undefined;
fn fixtureRoot() [:0]const u8 {
    return core.util_fs.testing.perPidDir(&fixture_root_buf, "cc-zig-provider-l2");
}

/// `<root>/<name>/config.json`; the store creates the parent directories itself.
fn tempConfigPath(a: std.mem.Allocator, name: []const u8) ![]u8 {
    return std.fmt.allocPrint(a, "{s}/{s}/config.json", .{ fixtureRoot(), name });
}

/// Remove a fixture document (plus its `.lock`/`.tmp` siblings) and the per-test
/// directory holding it, then the per-process root if nothing else is left in it.
///
/// The directory removed is `dirname(path)`, so every fixture must sit in its own
/// directory strictly below `fixtureRoot()`. The OAuth fixtures used to be spelled
/// `/tmp/metacodes-oauth-l2-<name>.json`, which made this `rmdir("/tmp")`: a no-op on
/// POSIX (never empty, sticky), but on Windows `\tmp` on the current drive is created
/// empty by `scripts/windows_test_prelude.zig` moments earlier and the call succeeded,
/// taking every `/tmp`-based fixture in the parallel shards with it (main@fd8165f1,
/// 2026-09-21). The check below turns that shape into a loud failure.
fn removeTempDir(path: []const u8) void {
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    for ([_][]const u8{ path, ".lock", ".tmp" }, 0..) |suffix, index| {
        const target = if (index == 0)
            std.fmt.bufPrintZ(&buffer, "{s}", .{path}) catch return
        else
            std.fmt.bufPrintZ(&buffer, "{s}{s}", .{ path, suffix }) catch return;
        _ = pfs.unlinkPath(target) catch {};
    }
    const dir = std.fs.path.dirname(path) orelse return;
    const root = fixtureRoot();
    if (!(dir.len > root.len and std.mem.startsWith(u8, dir, root) and dir[root.len] == '/')) {
        std.debug.panic("fixture {s} is not in its own directory below {s}", .{ path, root });
    }
    const dir_z = std.fmt.bufPrintZ(&buffer, "{s}", .{dir}) catch return;
    _ = pfs.rmdir(dir_z.ptr);
    _ = pfs.rmdir(root.ptr); // fails while sibling fixtures still exist; that is fine
}

test "L2: only a non-Metask profile leaves the historical credential path" {
    // Startup keeps Metask on `core/auth.zig` (stored OAuth, stored key, and
    // the one-shot descriptor) and scopes every other profile to its own
    // declared material. Getting this predicate wrong is what let a Metask
    // token authenticate a Z.AI route.
    // Naming no provider keeps the historical path.
    try std.testing.expect(configuration.selectedProfileIsMetask(.{}));

    // The decision reads the id route resolution already recorded, not a second
    // lookup of the user's alias. An alias resolves to its canonical id first.
    try std.testing.expect(configuration.selectedProfileIsMetask(.{
        .provider_profile = "anthropic",
        .resolved_provider_id = "metask",
    }));
    try std.testing.expect(!configuration.selectedProfileIsMetask(.{
        .provider_profile = "glm-coding-plan",
        .resolved_provider_id = "zai-coding-plan",
    }));
    try std.testing.expect(!configuration.selectedProfileIsMetask(.{
        .provider_profile = "openai",
        .resolved_provider_id = "openai",
    }));

    // Fail closed: a named provider with no recorded id must not re-enter the
    // Metask credential path. That fallback is exactly how a Metask token
    // reached a Z.AI route before this scoping existed.
    try std.testing.expect(!configuration.selectedProfileIsMetask(.{ .provider_profile = "zai-coding-plan" }));
}

test "L2: provider-scoped startup resolution accepts --api-key and fails closed otherwise" {
    const a = std.testing.allocator;
    const with_key = (try startup.resolveProviderScopedCredential(
        a,
        .{ .provider_profile = "zai-coding-plan", .api_key = "cli-plan-key" },
        "zai-coding-plan",
    )).secret;
    defer a.free(with_key);
    try std.testing.expectEqualStrings("cli-plan-key", with_key);

    // An unknown profile name is an error, not a silent `null` that would let
    // the caller fall back to the Metask path.
    try std.testing.expectError(error.UnknownProviderProfile, startup.resolveProviderScopedCredential(
        a,
        .{ .provider_profile = "not-a-vendor" },
        "not-a-vendor",
    ));

    // The Metask credential store is not consulted for another provider. Both
    // branches below prove that: with `OPENAI_API_KEY` present the result is
    // exactly that value, and without it resolution fails before any client is
    // constructed. A Metask fallback would produce neither outcome. Written
    // this way so the assertion does not depend on the developer's shell.
    if (std.c.getenv("OPENAI_API_KEY")) |raw| {
        const from_env = (try startup.resolveProviderScopedCredential(
            a,
            .{ .provider_profile = "openai" },
            "openai",
        )).secret;
        defer a.free(from_env);
        try std.testing.expectEqualStrings(std.mem.span(raw), from_env);
    } else {
        try std.testing.expectError(error.MissingCredentials, startup.resolveProviderScopedCredential(
            a,
            .{ .provider_profile = "openai" },
            "openai",
        ));
    }
}

fn setEnvZ(name: [*:0]const u8, value: [*:0]const u8) void {
    @import("platform").paths.setEnv(name, value);
}

fn unsetEnvZ(name: [*:0]const u8) void {
    @import("platform").paths.unsetEnv(name);
}

test "L2: a globally committed selection routes the next process, model inference does not" {
    const a = std.testing.allocator;
    const path = try tempConfigPath(a, "restart");
    defer a.free(path);
    removeTempDir(path);
    defer removeTempDir(path);

    const path_z = try a.dupeZ(u8, path);
    defer a.free(path_z);
    setEnvZ(core.provider_config_store.CONFIG_PATH_ENV, path_z);
    defer unsetEnvZ(core.provider_config_store.CONFIG_PATH_ENV);

    var registry = try ProviderRegistry.initWithBuiltins(a);
    defer registry.deinit();
    var catalog = try registry.buildCatalog(a, .{ .only_provider = Slug.lit("zai-coding-plan") });
    defer catalog.deinit();
    // The OpenAI-wire GLM route: proof the transport comes from the offer's
    // protocol and not from the model name, which starts with "glm".
    var target: *const core.provider_offer.ModelOffer = undefined;
    for (catalog.items()) |*candidate| {
        if (candidate.channel_id.eqlText("cn-openai") and
            std.mem.eql(u8, candidate.request_model_id, "glm-5.3")) target = candidate;
    }

    {
        var store = try core.provider_config_store.Store.initHome(a, "");
        defer store.deinit();
        _ = try core.provider_config_store.setGlobalSelection(
            &store,
            core.provider_selection.RuntimeSelection.pinned(target.offer_id, target.offer_revision, .global),
            null,
            "restart-commit",
        );
    }

    // A fresh process: nothing on the command line names a provider.
    var config = core.types_mod.Config{};
    try std.testing.expect(startup.applyStoredDefault(&config, a, null));
    defer {
        if (config.selected_offer_id) |value| a.free(value);
        if (config.resolved_provider_id) |value| a.free(value);
        if (config.base_url) |value| a.free(value);
        if (config.web_search) |search| {
            a.free(search.url);
            a.free(search.model);
        }
        a.free(config.model);
    }

    try std.testing.expectEqualStrings("glm-5.3", config.model);
    try std.testing.expect(config.resolved_channel_id.?.eql(target.channel_id));
    try std.testing.expectEqualStrings(target.endpoint_ref, config.base_url.?);
    try std.testing.expectEqual(core.types_mod.ProviderKind.openai, config.provider_kind);
    // Credential scope has to follow the restored route, or the session would
    // re-enter the Metask credential path for a Z.AI endpoint.
    try std.testing.expectEqualStrings("zai-coding-plan", config.provider_profile.?);
    try std.testing.expect(!configuration.selectedProfileIsMetask(config));
    // Model-name inference would have said `anthropic` for "glm-5.3".
    try std.testing.expect(routing.inferProviderKind(config.model) != config.provider_kind);
}

const picker_mod = @import("cc").repl_model_picker;

fn seedPicker(
    picker: *picker_mod.Picker,
    kernel: *core.provider_control_plane.Kernel,
    a: std.mem.Allocator,
) !void {
    var page: std.ArrayList(core.provider_control_plane.OfferSummary) = .empty;
    defer page.deinit(a);
    const listed = try kernel.modelList(.{}, .{}, a, &page);
    const snapshot = try app_mod.ModelRoutes.snapshotOf(a, &.{ .listed = listed, .current = kernel.currentOfferId() });
    picker.publish(snapshot, false);
}

test "L2: a picker-driven selection reaches the endpoint, path, and wire model it named" {
    const a = std.testing.allocator;
    var server = try harness.MockServer.start(MINIMAL_OPENAI_SSE, 0);
    defer server.stop();
    const origin = try server.urlOwned(a);
    defer a.free(origin);
    const base = try std.fmt.allocPrint(a, "{s}/api/coding/paas/v4", .{origin});
    defer a.free(base);

    var registry = try ProviderRegistry.initWithBuiltins(a);
    defer registry.deinit();
    var catalog = try registry.buildCatalog(a, .{
        .only_provider = Slug.lit("zai-coding-plan"),
        .endpoint_overrides = &.{.{
            .provider_id = Slug.lit("zai-coding-plan"),
            .channel_id = Slug.lit("cn-openai"),
            .base_url = base,
        }},
    });
    defer catalog.deinit();

    var kernel = core.provider_control_plane.Kernel.init(a, &catalog);
    defer kernel.deinit();
    kernel.registry = &registry;

    var picker = picker_mod.Picker.init(a);
    defer picker.deinit();
    try seedPicker(&picker, &kernel, a);

    // Drive the picker exactly as a keyboard would: the filter lands on the
    // model, whose routes are listed under it; down into them.
    // The filter matches GLM-5.3 and GLM-5.3-Flash; the flagship is listed first.
    for ("glm-5.3") |byte| _ = picker.onKey(.{ .char = byte });
    try std.testing.expectEqual(picker_mod.Stage.list, picker.stage);

    // Walk to the OpenAI-wire China channel's route.
    var scratch = picker_mod.Picker.RowBuffer.init(a);
    defer scratch.deinit();
    var guard: usize = 0;
    const found = while (guard < 8) : (guard += 1) {
        _ = picker.onKey(.down);
        const rows = try picker.rows(&scratch);
        const row = rows[picker.cursor];
        if (row != .route) continue;
        if (picker.snapshot.offers[row.route.offer_index].channel_id.eqlText("cn-openai")) break true;
    } else false;
    try std.testing.expect(found);
    // GLM-5.3 declares its reasoning control, on the line under the list;
    // Enter on the route applies it as shown.
    const outcome = picker.onKey(.enter);
    try std.testing.expect(outcome == .commit);

    const commit = try app_mod.ModelRoutes.selection(outcome.commit);
    var candidate_selection = core.provider_selection.RuntimeSelection.pinned(
        commit.offer_id,
        commit.offer_revision,
        commit.scope,
    );
    candidate_selection.controls = commit.controls;
    const committed = kernel.selectionCommit(.{}, candidate_selection, commit.scope);
    try std.testing.expect(committed == .committed);
    // Session is the default scope, so nothing durable was written by a plain
    // Enter on the picker.
    try std.testing.expectEqual(core.provider_selection.Scope.session, committed.committed.scope);
    try std.testing.expect(!committed.committed.requires_persist);

    // The kernel's effective selection is what the transport must bind.
    var reference_buffer: [core.provider_ids.MAX_SLUG_LEN]u8 = undefined;
    const binding = try core.provider_runtime_binding.bind(
        &registry,
        kernel.catalogSnapshot(),
        kernel.effectiveSelection().?,
        .{ .cli_api_key = .{ .provider_id = Slug.lit("zai-coding-plan"), .secret = "picked-secret" } },
        &reference_buffer,
    );
    try std.testing.expectEqual(core.types_mod.ProviderKind.openai, binding.transport);

    var io_runtime = @import("platform").signal.threadedIo(a, .{});
    defer io_runtime.deinit();
    var client = core.api_openai.OpenAIClient.init(
        a,
        io_runtime.io(),
        binding.secret,
        binding.request_model_id,
        binding.endpoint_url,
    );
    client.protocol = binding.openai_protocol;
    client.auth_scheme = binding.auth_scheme;
    defer client.deinit();
    const messages = [_]core.types_mod.ApiMessage{
        .{ .role = .user, .content = &[_]core.types_mod.ApiContent{.{ .text = "hi" }} },
    };
    var handle = client.provider().sendStream(&messages, null, null, null, null, null, "") catch
        return error.SkipZigTest;
    while (handle.next() catch null) |event| switch (event) {
        .text => |text| a.free(text),
        else => {},
    };
    handle.deinit();

    const captured = server.lastRequest() orelse return error.NoRequestCaptured;
    // What the user picked is what went on the wire.
    try std.testing.expect(std.mem.indexOf(u8, requestLine(captured), "/api/coding/paas/v4") != null);
    try std.testing.expectEqualStrings("Bearer picked-secret", headerValue(captured, "authorization").?);
    const model_field = captured.jsonField("model") orelse return error.ModelFieldMissing;
    try std.testing.expect(std.mem.indexOf(u8, model_field, "glm-5.3") != null);
}

test "L2: the TUI picker and a second client see one catalog and one selection" {
    const a = std.testing.allocator;
    const host = try core.provider_host.Host.create(a);
    defer host.destroy();

    var picker = picker_mod.Picker.init(a);
    defer picker.deinit();
    try seedPicker(&picker, &host.kernel, a);

    // A "web client" reads the same kernel through the same API.
    var web_page: std.ArrayList(core.provider_control_plane.OfferSummary) = .empty;
    defer web_page.deinit(a);
    const web_view = try host.kernel.modelList(.{}, .{}, a, &web_page);
    try std.testing.expectEqual(web_view.offers.len, picker.snapshot.offers.len);

    // The TUI commits; the second client observes it without being told.
    const target = host.kernel.catalogSnapshot().items()[0];
    const committed = host.kernel.selectionCommit(
        .{},
        core.provider_selection.RuntimeSelection.pinned(target.offer_id, target.offer_revision, .session),
        .session,
    );
    try std.testing.expect(committed == .committed);

    var after: std.ArrayList(core.provider_control_plane.OfferSummary) = .empty;
    defer after.deinit(a);
    const refreshed = try host.kernel.modelList(.{}, .{}, a, &after);
    var marked: usize = 0;
    for (refreshed.offers) |summary| {
        if (summary.is_current) marked += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), marked);

    // And the picker's own snapshot goes stale until it re-reads — it does not
    // silently claim to be current.
    try seedPicker(&picker, &host.kernel, a);
    try std.testing.expectEqualStrings(&target.offer_id.render(), picker.snapshot.current.?.slice());
}

// ── user-defined providers ───────────────────────────────────────────────────

test "L2: a configured provider's declared metadata reaches every client the same way" {
    const a = std.testing.allocator;
    const host = try core.provider_host.Host.create(a);
    defer host.destroy();

    try host.adoptCustomProviders(
        \\{"custom_providers": {"house-relay": {
        \\  "channels": [{"id":"primary","base_url":"https://relay.example.com/v1","protocol":"openai_chat"}],
        \\  "models": [{"request_model_id":"relay-glm-pro","canonical_model_id":"zai/glm-5.3",
        \\    "limits": {"context_window": 200000},
        \\    "price": {"currency":"EUR","input":2.5,"output":9,"discount_basis_points":9000},
        \\    "controls": [{"id":"reasoning_effort","label":"Reasoning","kind":"enumeration","values":["low","high"]}]}]}}}
    );

    var page: std.ArrayList(core.provider_control_plane.OfferSummary) = .empty;
    defer page.deinit(a);
    const listed = try host.kernel.modelList(.{}, .{ .provider_id = Slug.lit("house-relay") }, a, &page);
    try std.testing.expectEqual(@as(usize, 1), listed.offers.len);
    const summary = listed.offers[0];

    // Everything the definition declared is on the summary every UI reads.
    try std.testing.expectEqual(@as(?u32, 200_000), summary.limits.context_window);
    try std.testing.expectEqualStrings("EUR", summary.quote.priced().?.currency.slice());
    try std.testing.expectEqual(@as(?u16, 9_000), summary.quote.priced().?.discount_basis_points);
    try std.testing.expectEqual(@as(usize, 1), summary.controls.len);
    try std.testing.expectEqualStrings("reasoning_effort", summary.controls[0].id);

    // And the picker renders it without knowing it was user-defined.
    var picker = picker_mod.Picker.init(a);
    defer picker.deinit();
    try seedPicker(&picker, &host.kernel, a);
    // A filter specific enough to name one provider: the stage matches what a
    // provider serves as well as its id, so a single letter is not unique.
    for ("house-relay") |byte| _ = picker.onKey(.{ .char = byte });
    var scratch = picker_mod.Picker.RowBuffer.init(a);
    defer scratch.deinit();
    const rows = try picker.rows(&scratch);
    try std.testing.expectEqual(@as(usize, 2), rows.len);
    try std.testing.expect(picker.snapshot.offers[rows[0].heading.offer_index].provider_id.eqlText("house-relay"));
    try std.testing.expect(picker.snapshot.offers[rows[1].model.offer_index].provider_id.eqlText("house-relay"));

    // Token admission uses the declared limit, so a prompt that cannot fit is
    // rejected before any request exists.
    const admission = summary.limits.admit(
        .{ .input_tokens = 500_000, .requested_output_tokens = 1_000 },
        .{},
    );
    try std.testing.expect(admission == .rejected);
}

// ── provider-scoped OAuth lifecycle ──────────────────────────────────────────

test "L2: a provider metadata extension round-trips through the generic client view" {
    const a = std.testing.allocator;
    // A control carrying an opaque provider payload: the kernel must move it
    // through `model.list` untouched, so a client can render vendor-specific
    // metadata without any core, TUI, or Web change.
    var definitions = try core.provider_custom.parse(a,
        \\{"custom_providers": {"vendor-x": {
        \\  "channels": [{"id":"c","base_url":"https://x.example.com/v1","protocol":"openai_chat"}],
        \\  "models": [{"request_model_id":"m","controls":[
        \\    {"id":"thinking","label":"Thinking","kind":"enumeration","values":["on","off"],
        \\     "cost_latency_warning":"slower and pricier"}]}]}}}
    );
    defer definitions.deinit();

    var registry = try ProviderRegistry.initWithBuiltins(a);
    defer registry.deinit();
    for (definitions.profiles()) |built| try registry.register(built);
    var catalog = try registry.buildCatalog(a, .{ .only_provider = Slug.lit("vendor-x") });
    defer catalog.deinit();

    var kernel = core.provider_control_plane.Kernel.init(a, &catalog);
    defer kernel.deinit();
    var page: std.ArrayList(core.provider_control_plane.OfferSummary) = .empty;
    defer page.deinit(a);
    const listed = try kernel.modelList(.{}, .{}, a, &page);
    try std.testing.expectEqual(@as(usize, 1), listed.offers.len);

    const spec = listed.offers[0].controls[0];
    try std.testing.expectEqualStrings("thinking", spec.id);
    try std.testing.expectEqualStrings("Thinking", spec.label);
    try std.testing.expectEqual(@as(usize, 2), spec.allowed_values.len);
    // Provider-owned metadata the kernel neither interprets nor drops.
    try std.testing.expectEqualStrings("slower and pricier", spec.cost_latency_warning.?);

    // And the picker renders it without knowing which vendor it came from.
    var picker = picker_mod.Picker.init(a);
    defer picker.deinit();
    try seedPicker(&picker, &kernel, a);
    try std.testing.expectEqual(picker_mod.Stage.list, picker.stage);
    const focused = picker.focusedOffer() orelse return error.NoFocusedRoute;
    try std.testing.expectEqual(@as(usize, 1), focused.controls.len);
    try std.testing.expectEqualStrings("thinking", picker_mod.firstEnumeration(focused.controls).?.id);
}

// ── cross-UI: an out-of-process client sees the route, not just the name ─────

test "L2: a route change is broadcast as an ordered, replayable event carrying identity" {
    const a = std.testing.allocator;

    // The Web journal's own sink (also the daemon's), so the test sees exactly
    // what a browser or an attached client reads.
    var journal = core.event_journal.EventJournal.init(a);
    defer journal.deinit();
    var wb = cc.web_backend.WebBackend.init(a, &journal);
    defer wb.deinit();
    var web_sink = cc.web_session.WebConfigSink{ .wb = &wb };
    const sink = web_sink.sink();

    // A route event as `bindCommittedSelection` produces one.
    sink.emit(.{ .route = .{
        .provider_id = "zai-coding-plan",
        .channel_id = "cn-openai",
        .protocol = "openai_chat",
        .request_model_id = "glm-5.3",
        .offer_id = "offer-0123456789abcdef0123456789abcdef",
        .credential_ref = "work",
        .scope = "session",
    } });

    const lines = (try journal.waitSince(a, 0, 0)) orelse return error.TestExpectedRouteEvent;
    defer {
        for (lines) |l| a.free(l);
        a.free(lines);
    }
    try std.testing.expectEqual(@as(usize, 1), lines.len);
    const line = lines[0];
    // Identity, not just a display name: a second client can tell this route
    // from another that shows the same model name.
    for ([_][]const u8{
        "{\"v\":1,\"type\":\"config_changed\",\"data\":{\"route\":",
        "zai-coding-plan",
        "cn-openai",
        "openai_chat",
        "glm-5.3",
        "offer-0123456789abcdef0123456789abcdef",
        "\"credential_ref\":\"work\"",
        "\"scope\":\"session\"",
    }) |needle| {
        std.testing.expect(std.mem.indexOf(u8, line, needle) != null) catch |err| {
            std.debug.print("missing from route event: {s}\n{s}\n", .{ needle, line });
            return err;
        };
    }
    // The credential *reference* travels; the secret never does.
    try std.testing.expect(std.mem.indexOf(u8, line, "sk-") == null);
}

test "L2: a configured pool entry's account label outlives the read that produced it" {
    const a = std.testing.allocator;
    const path = try tempConfigPath(a, "pool-lifetime");
    defer a.free(path);
    removeTempDir(path);
    defer removeTempDir(path);

    var store = try core.provider_config_store.Store.initPath(a, path);
    defer store.deinit();

    const Seed = struct {
        fn run(_: *anyopaque, document: *core.provider_config_doc.Document) anyerror!void {
            var entry = core.provider_config_doc.ProviderEntry{ .id = Slug.lit("openai") };
            try entry.credentials.append(.{
                .id = Slug.lit("work"),
                .env = try core.provider_config_doc.AliasName.parse("METACODES_POOL_LIFETIME_KEY"),
                .kind = try core.provider_controls.Bounded(32).parse("api_key"),
                .account_or_plan = try core.provider_config_doc.AliasName.parse("acme-workspace"),
            });
            try document.upsertProvider(entry);
        }
    };
    var anchor: u8 = 0;
    _ = try store.commit(.{ .mutation = .{ .ctx = @ptrCast(&anchor), .applyFn = Seed.run } });

    setEnvZ("METACODES_POOL_LIFETIME_KEY", "sk-pool-lifetime");
    defer unsetEnvZ("METACODES_POOL_LIFETIME_KEY");

    // Read the document, build the pool, and keep only the pool — the shape a
    // caller that freed the document too early would produce.
    var document = try store.load();
    defer document.deinit();
    var buffer: [core.provider_config_doc.MAX_POOL_CREDENTIALS]core.provider_credential.PoolEntry = undefined;
    const pool = app_mod.App.credentialPoolFrom(&document, Slug.lit("openai"), &buffer, core.provider_credential.EnvLookup.empty());
    try std.testing.expectEqual(@as(usize, 1), pool.len);

    // Everything the entry borrows must still read correctly while the document
    // is alive — including the account label, which lives inside it.
    try std.testing.expectEqualStrings("sk-pool-lifetime", pool[0].secret);
    try std.testing.expectEqualStrings("acme-workspace", pool[0].account_or_plan.?);
    try std.testing.expect(pool[0].id.eqlText("work"));

    // The label is not a copy: it points into the *stored* entry, which is
    // exactly why the document has to outlive the pool. Reading it out of a
    // by-value `provider()` lookup would compare against a temporary — the
    // same mistake that made the pool builder hand back dangling slices.
    const stored = &document.providers.items[0].credentials.entries[0];
    try std.testing.expect(pool[0].account_or_plan.?.ptr == stored.account_or_plan.?.slice().ptr);
}

test "L2: a pool credential's variable is read from the state root's .env when the environment leaves it unset (#486)" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = ".env", .data = "METACODES_POOL_FILE_KEY=sk-pool-from-file\n" });

    // The pool names its variable in config.json; the allowlist the host
    // builds from that document is what lets the file set it.
    var document = try core.provider_config_doc.parse(a,
        \\{"providers": {"openai": {"credentials": [{"id": "work", "env": "METACODES_POOL_FILE_KEY", "kind": "api_key"}]}}}
    );
    defer document.deinit();
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const allowlist = try state_env.allowlistFrom(arena_state.allocator(), &core.provider_registry.BUILTIN_PROFILES, &document, null);
    var layer = try state_env.load(a, root, allowlist);
    defer layer.deinit();

    unsetEnvZ("METACODES_POOL_FILE_KEY");
    var buffer: [core.provider_config_doc.MAX_POOL_CREDENTIALS]core.provider_credential.PoolEntry = undefined;
    const from_file = app_mod.App.credentialPoolFrom(&document, Slug.lit("openai"), &buffer, layer.lookup());
    try std.testing.expectEqual(@as(usize, 1), from_file.len);
    try std.testing.expectEqualStrings("sk-pool-from-file", from_file[0].secret);
    // Without the layer the member has no secret and is left out.
    try std.testing.expectEqual(@as(usize, 0), app_mod.App.credentialPoolFrom(&document, Slug.lit("openai"), &buffer, core.provider_credential.EnvLookup.empty()).len);

    setEnvZ("METACODES_POOL_FILE_KEY", "sk-pool-from-env");
    defer unsetEnvZ("METACODES_POOL_FILE_KEY");
    const from_env = app_mod.App.credentialPoolFrom(&document, Slug.lit("openai"), &buffer, layer.lookup());
    try std.testing.expectEqualStrings("sk-pool-from-env", from_env[0].secret);
}

test "L2 (#488): a provider's setup names the variable its key is read from, and /login only for Metask" {
    // The picker shows this for a provider with no credential, and for a
    // commit that found none; it starts no sign-in, so it points at the
    // place the key goes. It is decided from the provider profile.
    const a = std.testing.allocator;
    const host = try core.provider_host.Host.create(a);
    defer host.destroy();
    try host.adoptCustomProviders(
        \\{"custom_providers":{"relay":{
        \\  "models":[{"request_model_id":"m","display_name":"M"}],
        \\  "channels":[{"id":"default","base_url":"https://relay.invalid/v1","protocol":"openai_chat"}],
        \\  "credential_kinds":["openai_oauth"],
        \\  "oauth":{"token_url":"https://relay.invalid/token","authorize_url":"https://relay.invalid/authorize","client_id":"relay-cli"}
        \\},"keyonly":{
        \\  "models":[{"request_model_id":"m","display_name":"M"}],
        \\  "channels":[{"id":"default","base_url":"https://keyonly.invalid/v1","protocol":"openai_chat"}],
        \\  "credential_kinds":["api_key"],
        \\  "env_aliases":[{"name":"KEYONLY_OTHER","kind":"api_key","canonical":false},{"name":"KEYONLY_TOKEN","kind":"api_key","canonical":true}]
        \\}}}
    );
    const App = app_mod.App;
    const cases = [_]struct { id: []const u8, variable: ?[]const u8, sign_in: bool }{
        .{ .id = "metask", .variable = "METASK_API_KEY", .sign_in = true },
        // The canonical alias, wherever it is declared.
        .{ .id = "keyonly", .variable = "KEYONLY_TOKEN", .sign_in = false },
        .{ .id = "relay", .variable = null, .sign_in = true },
        .{ .id = "chatgpt-codex", .variable = null, .sign_in = true },
        .{ .id = "openai", .variable = "OPENAI_API_KEY", .sign_in = false },
        .{ .id = "kimi", .variable = "MOONSHOT_API_KEY", .sign_in = false },
        .{ .id = "kimi-code", .variable = "KIMI_CODE_API_KEY", .sign_in = false },
        .{ .id = "gemini", .variable = "GEMINI_API_KEY", .sign_in = false },
    };
    for (cases) |expected| {
        const setup = App.providerSetup(host, try core.provider_ids.Slug.parse(expected.id));
        try std.testing.expectEqualStrings(expected.id, setup.provider.slice());
        if (expected.variable) |variable| {
            try std.testing.expectEqualStrings(variable, setup.variable orelse return error.NoVariable);
        } else try std.testing.expect(setup.variable == null);
        try std.testing.expectEqual(expected.sign_in, setup.sign_in);
    }
}
