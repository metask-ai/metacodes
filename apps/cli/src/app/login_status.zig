const std = @import("std");
const view = @import("metacodes-base").app.startup_view;
const sign_in = @import("../repl/sign_in.zig");

pub fn print(arena: std.mem.Allocator, status: sign_in.Status, preview: *const view.Preview, command: []const u8) !void {
    const metask = status.metask;
    const facts = preview.facts;
    const decision = preview.decision;
    const pin_outlook = preview.pin_outlook;
    const session_text = if (metask.session) |session| try std.fmt.allocPrint(arena, "the session ({s}; gateway {s}; access token expires_at={d})", .{
        session.path, session.gateway orelse "not named", session.expires_at,
    }) else "no session";
    const file = metask.auth_file;
    const auth_path = if (file) |value| value.path else "auth.json";
    const chosen_model = if (file) |value| value.model else null;
    const chosen_effort = if (file) |value| value.effort else null;
    const metask_model = if (chosen_model) |model|
        (if (chosen_effort) |effort| std.fmt.allocPrint(arena, " · {s} · reasoning {s}", .{ model, effort }) catch "" else std.fmt.allocPrint(arena, " · {s}", .{model}) catch "")
    else
        "";
    const env_model = preview.model;

    // The headline: who, then the level that decided.
    const env_path = preview.env_path;
    switch (decision) {
        .named => std.debug.print("This start uses the provider the shell names: METACODES_PROVIDER={s}{s}{s}.\n", .{
            preview.provider_profile orelse "",
            if (env_model != null) " · " else "",
            env_model orelse "",
        }),
        .preset => if (preview.preset) |found|
            std.debug.print("This start uses the preset {s} ({s} in the shell){s}.\n", .{ found.name, view.preset_variable, presetRoute(arena, found) }),
        .directory_preset => if (preview.preset) |found|
            std.debug.print("This start uses the preset {s}, remembered for {s}{s}.\n", .{ found.name, preview.directory, presetRoute(arena, found) }),
        .local_preset => if (preview.preset) |found|
            std.debug.print("This start uses the preset {s} from {s}{s}.\n", .{ found.name, env_path, presetRoute(arena, found) }),
        .stored_default => switch (facts.stored_default) {
            .usable => |usable| if (usable.label) |name|
                std.debug.print("This start uses the default stored with /model: {s}.\n", .{name})
            else
                std.debug.print("This start uses the default stored with /model.\n", .{}),
            .unresolved => |pin| if (pin_outlook) |outlook| switch (outlook) {
                .kept => |label| std.debug.print("This start uses the default stored with /model: {s}, from the copy of Metask's model list kept on this machine; a start checks the current list first.\n", .{label}),
                .looks_up => |where| std.debug.print("This start looks for the default stored with /model ({s}) in {s}; if it is not there, the TUI passes it over and says why in red, and -p and the rest stop.\n", .{ pin, lookUpWords(where) }),
                .unavailable => {},
            },
            else => {},
        },
        .metask_key => std.debug.print("This start uses Metask with {s}{s}.\n", .{ metaskKeyWords(preview.metask_key.?), metask_model }),
        .metask_session => std.debug.print("This start uses Metask, signed in{s}.\n", .{metask_model}),
        .local_provider => switch (facts.local) {
            .provider => |chosen| std.debug.print("This start uses {s} from {s}{s}{s}.\n", .{
                if (status.find(chosen.name)) |provider| provider.label else chosen.name,
                env_path,
                if (env_model != null) " · " else "",
                env_model orelse "",
            }),
            else => {},
        },
        .local_unchosen => switch (facts.local) {
            // The terminal UI opens without a model and says to choose in
            // /model (`route_state.writeUnchosenLocalNotice`); -p stops.
            .several => |ids| std.debug.print("This start uses no provider: {s} holds keys of several ({s}) and names none. Choose one with /model; press Tab there for \"from now on\" to keep it. Or add {s}=<one of them> to it.\n", .{
                env_path, std.mem.join(arena, ", ", ids) catch "", view.provider_variable,
            }),
            else => {},
        },
        .nothing => std.debug.print("This start uses no provider: nothing is set up. Sign in with `{s} login`, or put a provider's key in {s}.\n", .{ command, env_path }),
        .directory_unchosen => std.debug.print("This start uses no provider: {s} remembers no preset, and global_default is false.\n", .{
            if (preview.directory.len > 0) preview.directory else "the working directory",
        }),
    }
    if (facts.stored_default == .unavailable) std.debug.print("The default stored with /model ({s}) is in no model list on this machine: the TUI passes it over and says why in red; -p and the rest stop.\n", .{facts.stored_default.unavailable.pin});
    const no_global_default = !facts.global_default;
    if (no_global_default) std.debug.print("global_default is false in {s}: levels 4 to 6 choose for no directory.\n", .{
        if (preview.config_path.len > 0) preview.config_path else "config.json",
    });
    std.debug.print("Level {d} of {d} decided; the first that applies wins:\n", .{ decision.level(), view.levels });

    const mark = struct {
        fn at(level: u8, decided: view.Decision) []const u8 {
            return if (decided.level() == level) "> " else "  ";
        }
    };
    // 1. Flags and the shell. `login status` takes no flag: the shell's.
    if (facts.named) {
        std.debug.print("{s}1 named at start: METACODES_PROVIDER={s} in the shell\n", .{ mark.at(1, decision), preview.provider_profile orelse "" });
    } else {
        std.debug.print("{s}1 named at start: nothing (METACODES_PROVIDER is not set)\n", .{mark.at(1, decision)});
    }
    // 2. A preset named at start: the shell's.
    std.debug.print("{s}2 preset named at start: ", .{mark.at(2, decision)});
    switch (facts.preset) {
        .none => std.debug.print("nothing ({s} is not set)\n", .{view.preset_variable}),
        .found => |found| std.debug.print("{s}={s} in the shell{s}{s}\n", .{ view.preset_variable, found.name, presetRoute(arena, found), if (facts.named) " (not consulted, level 1 names a provider)" else "" }),
        .unknown => |name| std.debug.print("{s}={s} in the shell, {s}\n", .{ view.preset_variable, name, presetMissing(arena, preview) }),
    }
    // 3. The preset this directory remembers.
    std.debug.print("{s}3 this directory ({s}): ", .{ mark.at(3, decision), if (preview.directory.len > 0) preview.directory else "the working directory cannot be read" });
    switch (facts.directory_preset) {
        .none => std.debug.print("remembers no preset\n", .{}),
        .found => |found| std.debug.print("remembers {s}{s}{s}\n", .{ found.name, presetRoute(arena, found), if (decision.level() < 3) " (not consulted, a level above decides)" else "" }),
        .unknown => |name| std.debug.print("remembers {s}, {s}\n", .{ name, presetMissing(arena, preview) }),
    }
    // 4. The default stored with /model.
    switch (facts.stored_default) {
        .none => std.debug.print("{s}4 stored default: {s}\n", .{ mark.at(4, decision), if (no_global_default) "not consulted, global_default is false" else if (facts.named) "not consulted, level 1 names a provider" else if (facts.decidedAboveDefault()) "not consulted, a preset above decides" else "none" }),
        .unreadable => std.debug.print("{s}4 stored default: config.json cannot be read\n", .{mark.at(4, decision)}),
        .usable => |usable| std.debug.print("{s}4 stored default: {s}\n", .{ mark.at(4, decision), usable.label orelse "set" }),
        .lacks_credential => |label| std.debug.print("{s}4 stored default: {s}, which has no key or sign-in: passed over\n", .{ mark.at(4, decision), label }),
        .unresolved => |pin| if (pin_outlook) |outlook| switch (outlook) {
            .kept => |label| std.debug.print("{s}4 stored default: {s}, in the copy of Metask's model list kept on this machine; a start checks the current list first\n", .{ mark.at(4, decision), label }),
            .looks_up => |where| std.debug.print("{s}4 stored default: {s}, which no model list on this machine has: a start looks for it in {s}; the TUI passes it over if it is not there, -p and the rest stop\n", .{ mark.at(4, decision), pin, lookUpWords(where) }),
            .unavailable => {},
        },
        .unavailable => |unavailable| std.debug.print("{s}4 stored default: {s}: {s}; the TUI passes it over and says why in red, -p and the rest stop\n", .{ mark.at(4, decision), unavailable.pin, unavailable.why }),
    }
    // 5. A Metask sign-in: the historical path's key, else the session.
    std.debug.print("{s}5 Metask sign-in: {s}\n", .{ mark.at(5, decision), session_text });
    if (file != null and file.?.state == .unreadable) {
        std.debug.print("      {s}: cannot be read ({s})\n", .{ auth_path, file.?.@"error" orelse "unreadable" });
    } else if (file != null and file.?.state == .stored) {
        const value = file.?;
        std.debug.print("      {s}: model {s}, reasoning {s}{s}{s}\n", .{
            auth_path,
            value.model orelse "not chosen",
            chosen_effort orelse "not chosen",
            if (value.api_key) "; a key" else "",
            if (value.browser_sign_in) "; an older browser sign-in" else "",
        });
    } else {
        std.debug.print("      {s}: not stored\n", .{auth_path});
    }
    if (preview.oauth_first) {
        std.debug.print("      METACODES_AUTH_PRECEDENCE=oauth-first: a sign-in comes before a key\n", .{});
    }
    if (metask.api_key_env) {
        std.debug.print("      METASK_API_KEY: set in the shell\n", .{});
    } else if (preview.local_metask_key) {
        std.debug.print("      METASK_API_KEY: set in {s}\n", .{env_path});
    } else if (preview.file_has_metask_key) {
        const waits_for: []const u8 = switch (facts.local_preset) {
            .found => |found| std.fmt.allocPrint(arena, "the file's preset {s} is not on Metask", .{found.name}) catch "the file chooses another provider",
            .unknown => |name| if (preview.file_names_provider)
                "the file names another provider"
            else
                std.fmt.allocPrint(arena, "the file names the preset {s}", .{name}) catch "the file names a preset",
            .none => "the file names another provider",
        };
        std.debug.print("      METASK_API_KEY: set in {s}, for when Metask is chosen ({s})\n", .{ env_path, waits_for });
    } else {
        std.debug.print("      METASK_API_KEY: not set\n", .{});
    }
    if (no_global_default and decision.level() != 5) std.debug.print("      not consulted: global_default is false\n", .{});
    // 6. The install's .env: names only. Its preset comes before its provider.
    std.debug.print("{s}6 {s}: {s}", .{ mark.at(6, decision), env_path, localStateWords(preview.env_state) });
    for (preview.accepted, 0..) |entry, i| std.debug.print("{s}{s}", .{ if (i == 0) "; " else ", ", entry });
    for (preview.ignored, 0..) |entry, i| std.debug.print("{s}{s}", .{ if (i == 0) "; ignored: " else ", ", entry });
    switch (facts.local_preset) {
        .none => {},
        .found => |found| {
            std.debug.print("; selects the preset {s}{s}\n", .{ found.name, presetRoute(arena, found) });
        },
        .unknown => |name| std.debug.print("; {s}={s}, {s}", .{ view.preset_variable, name, presetMissing(arena, preview) }),
    }
    if (facts.local_preset != .found) switch (facts.local) {
        .none => std.debug.print("; configures no provider\n", .{}),
        .provider => |chosen| std.debug.print("; configures {s}{s}\n", .{ if (status.find(chosen.name)) |provider| provider.label else chosen.name, if (chosen.named) "" else " (the one provider whose key it holds)" }),
        .several => |ids| std.debug.print("; keys of several providers ({s}) and no {s}\n", .{ std.mem.join(arena, ", ", ids) catch "", view.provider_variable }),
    };
    if (no_global_default) std.debug.print("      not consulted: global_default is false\n", .{});
    // 7. Nothing.
    std.debug.print("{s}7 nothing: the TUI opens without a model; -p and the rest stop\n", .{mark.at(7, decision)});
}

pub fn printKeys(arena: std.mem.Allocator, chosen: ?sign_in.Provider, sources: ?[]const view.KeySources, shadow: ?view.KeySource, env_path: []const u8, command: []const u8) void {
    if (chosen) |provider| if (provider.key_grant != null) printKeyGrantKeyStatus(provider, shadow, env_path, command);
    if (sources == null) std.debug.print("Provider key sources could not be read.\n", .{});
    const shell_keys = shellOnlyKeys(arena, sources orelse &.{}, chosen);
    if (shell_keys.len > 0) std.debug.print("Keys in the shell choose no provider: {s}. To use one: --provider <id>, or put it in {s}.\n", .{ shell_keys, env_path });
    std.debug.print("No secret was printed.\n", .{});
}

fn lookUpWords(where: view.PinOutlook.LookUp) []const u8 {
    if (where.metask and where.openrouter) return "Metask's model list, then in OpenRouter's, which it downloads (up to 30 s)";
    if (where.openrouter) return "OpenRouter's model list, which it downloads (up to 30 s)";
    return "Metask's model list";
}

/// `: House relay · relay-model`, a found preset's route for `login status`;
/// what a start does instead when it does not resolve.
fn presetRoute(arena: std.mem.Allocator, found: view.Preset.Found) []const u8 {
    const label = found.label orelse return ", whose route is not among the built-in models: a start looks for it in the model lists it can fetch; the TUI opens without a model if it is not there, -p and the rest stop";
    return std.fmt.allocPrint(arena, ": {s}", .{label}) catch "";
}

/// What `login status` says of a preset config.json does not define: why,
/// and that the start passes it over (stopping, outside the TUI).
fn presetMissing(arena: std.mem.Allocator, facts: *const view.Preview) []const u8 {
    const path = if (facts.config_path.len > 0) facts.config_path else "config.json";
    const why = if (facts.unreadable) |err|
        std.fmt.allocPrint(arena, "which cannot be looked up: {s} cannot be read ({s})", .{ path, err }) catch ""
    else if (facts.defined.len == 0)
        std.fmt.allocPrint(arena, "which {s} does not define (it defines no presets)", .{path}) catch ""
    else
        std.fmt.allocPrint(arena, "which {s} does not define (presets: {s})", .{ path, std.mem.join(arena, ", ", facts.defined) catch "" }) catch "";
    return std.fmt.allocPrint(arena, "{s}: passed over by the TUI, -p and the rest stop", .{why}) catch why;
}

fn printKeyGrantKeyStatus(provider: sign_in.Provider, shadow: ?view.KeySource, env_path: []const u8, command: []const u8) void {
    const key = provider.key orelse {
        std.debug.print("{s}: no key is stored (`{s} login --provider {s}`)\n", .{ provider.label, command, provider.id });
        return;
    };
    if (key.@"error") |why| {
        std.debug.print("{s}: its stored key cannot be read ({s})\n", .{ provider.label, why });
        return;
    }
    var line_buf: [std.fs.max_path_bytes + 256]u8 = undefined;
    var line: std.Io.Writer = .fixed(&line_buf);
    writeStoredKey(&line, key) catch {};
    std.debug.print("{s}: {s}\n", .{ provider.label, line.buffered() });
    if (key.manage_url) |url| std.debug.print("      manage it on {s}: {s}\n", .{ provider.label, url });
    const source = shadow orelse return;
    if (source.local) {
        std.debug.print("      {s} in {s} is used before it\n", .{ source.name, env_path });
    } else {
        std.debug.print("      {s} in the shell is used before it\n", .{source.name});
    }
}

fn writeStoredKey(w: *std.Io.Writer, key: sign_in.StoredKey) !void {
    const how = if (key.pasted()) "pasted" else if (key.obtained != null) "from a browser sign-in" else "stored";
    try w.print("key: {s}, {s} on ", .{ key.path, how });
    if (key.stored_at != null and key.stored_at.? >= 0) {
        const seconds: std.time.epoch.EpochSeconds = .{ .secs = @intCast(key.stored_at.?) };
        const year_day = seconds.getEpochDay().calculateYearDay();
        const month_day = year_day.calculateMonthDay();
        try w.print("{d:0>4}-{d:0>2}-{d:0>2}", .{ year_day.year, month_day.month.numeric(), month_day.day_index + 1 });
    } else try w.writeAll("an unknown date");
    if (key.described) try sign_in.writeKeyTerms(w, key);
}

fn metaskKeyWords(key: view.MetaskKey) []const u8 {
    return switch (key) {
        .descriptor => "the key passed on a file descriptor",
        .unreadable => "auth.json, which cannot be read",
        .browser => "the older browser sign-in in auth.json",
        .shell => "METASK_API_KEY from the shell",
        .local => "METASK_API_KEY from .env",
        .stored => "the key in auth.json",
    };
}

/// `<state root>/.env`'s state (`state_env.Status`) in words.
fn localStateWords(state: view.EnvState) []const u8 {
    return switch (state) {
        .read => "read",
        .absent => "no such file",
        .unreadable => "cannot be read",
        .not_a_file => "not a file, never read",
        .too_large => "too large, never read",
        .no_state_root => "no state root",
    };
}

fn shellOnlyKeys(arena: std.mem.Allocator, sources: []const view.KeySources, chosen: ?sign_in.Provider) []const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (sources) |source| {
        if (std.mem.eql(u8, source.id, "metask")) continue;
        if (chosen) |picked| if (std.mem.eql(u8, picked.id, source.id)) continue;
        for (source.key.env) |alias| {
            if (!alias.set or !std.mem.endsWith(u8, alias.kind, "api_key")) continue;
            out.print(arena, "{s}{s} ({s})", .{ if (out.items.len > 0) ", " else "", alias.name, source.display_name }) catch return "";
        }
    }
    return out.items;
}
