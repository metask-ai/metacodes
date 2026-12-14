const std = @import("std");
const runner = @import("metacodes-runner");
const startup = runner.startup;
const configuration = startup.configuration;
const state_env_mod = runner.app.state_env;
const startup_order = runner.app.startup_order;
const presets_mod = runner.app.presets;
const sign_in = @import("../repl/sign_in.zig");
const providers = @import("providers_cli.zig");
const invokedCommand = startup.invokedCommand;

pub fn printHostNotices(notices: @import("agentcore-sdk").AuthHostNotices) void {
    if (notices.config_warning) |why| if (!configuration.startup_warning_reported) {
        configuration.startup_warning_reported = true;
        std.debug.print(
            "warning: part of <state root>/config.json did not apply ({s}); " ++
                "run `metacodes --check-providers` for details\n",
            .{why},
        );
    };
    if (notices.shadowed_notice) |notice| if (!configuration.shadowed_notice_reported) {
        configuration.shadowed_notice_reported = true;
        std.debug.print("warning: {s}\n", .{notice});
    };
}

pub fn print(allocator: std.mem.Allocator, state_dir: []const u8, signed: *const sign_in.Read) !void {
    const status = signed.status;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var local_config = configuration.loadLocalConfig(allocator, arena, state_dir);
    defer local_config.deinit();
    // A start with no flag: level 1 is the environment's alone.
    var config: startup.arguments.Config = .{};
    config.state_root = state_dir;
    config.credential_env_fallback = local_config.lookup();
    startup.applyAuthPrecedenceEnv(&config);
    if (std.c.getenv("METACODES_PROVIDER")) |raw| config.provider_profile = std.mem.span(raw);
    const preset_facts = startup.presetFacts(arena, config, &local_config, true);
    const local_metask_key = startup.routing.localSignInKey(arena, &local_config, &preset_facts);
    const metask = status.metask;
    const key_source = metaskKeySource(config.auth_precedence == .oauth_first, local_metask_key != null, metask);
    var facts = startup.routing.startupFactsWithSignIn(arena, config, &local_config, local_metask_key, &preset_facts, invokedCommand, .{
        .key = key_source != null,
        .session = metask.session != null,
    });
    const fetches_metask_list = facts.metask_session and !facts.metask_key_requested;
    const pin_outlook: ?startup.PinOutlook = switch (facts.stored_default) {
        .unresolved => |pin| outlook: {
            const outlook = startup.storedPinOutlook(arena, config, fetches_metask_list);
            if (outlook == .unavailable) facts.stored_default = .{ .unavailable = .{ .pin = pin, .why = "no model list on this machine has it" } };
            break :outlook outlook;
        },
        else => null,
    };
    const decision = startup_order.decide(facts);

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
    const env_model = startup.nonEmptyEnv(state_env_mod.model_variable);

    // The headline: who, then the level that decided.
    const env_path = if (local_config.path.len > 0) local_config.path else ".env";
    switch (decision) {
        .named => std.debug.print("This start uses the provider the shell names: METACODES_PROVIDER={s}{s}{s}.\n", .{
            config.provider_profile orelse "",
            if (env_model != null) " · " else "",
            env_model orelse "",
        }),
        .preset => if (preset_facts.decided(decision)) |found|
            std.debug.print("This start uses the preset {s} ({s} in the shell){s}.\n", .{ found.name, presets_mod.variable, presetRoute(arena, found) }),
        .directory_preset => if (preset_facts.decided(decision)) |found|
            std.debug.print("This start uses the preset {s}, remembered for {s}{s}.\n", .{ found.name, preset_facts.directory, presetRoute(arena, found) }),
        .local_preset => if (preset_facts.decided(decision)) |found|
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
        .metask_key => std.debug.print("This start uses Metask with {s}{s}.\n", .{ key_source.?, metask_model }),
        .metask_session => std.debug.print("This start uses Metask, signed in{s}.\n", .{metask_model}),
        .local_provider => switch (facts.local) {
            .provider => |chosen| std.debug.print("This start uses {s} from {s}{s}{s}.\n", .{
                if (status.find(chosen.name)) |provider| provider.label else chosen.name,
                env_path,
                if (local_config.get(state_env_mod.model_variable) != null or env_model != null) " · " else "",
                env_model orelse local_config.get(state_env_mod.model_variable) orelse "",
            }),
            else => {},
        },
        .local_unchosen => switch (facts.local) {
            // The terminal UI opens without a model and says to choose in
            // /model (`route_state.writeUnchosenLocalNotice`); -p stops.
            .several => |ids| std.debug.print("This start uses no provider: {s} holds keys of several ({s}) and names none. Choose one with /model; press Tab there for \"from now on\" to keep it. Or add {s}=<one of them> to it.\n", .{
                env_path, std.mem.join(arena, ", ", ids) catch "", state_env_mod.provider_variable,
            }),
            else => {},
        },
        .nothing => std.debug.print("This start uses no provider: nothing is set up. Sign in with `{s} login`, or put a provider's key in {s}.\n", .{ invokedCommand(arena), env_path }),
        .directory_unchosen => std.debug.print("This start uses no provider: {s} remembers no preset, and global_default is false.\n", .{
            if (preset_facts.directory.len > 0) preset_facts.directory else "the working directory",
        }),
    }
    if (facts.stored_default == .unavailable) std.debug.print("The default stored with /model ({s}) is in no model list on this machine: the TUI passes it over and says why in red; -p and the rest stop.\n", .{facts.stored_default.unavailable.pin});
    const no_global_default = !facts.global_default;
    if (no_global_default) std.debug.print("global_default is false in {s}: levels 4 to 6 choose for no directory.\n", .{
        if (preset_facts.config_path.len > 0) preset_facts.config_path else "config.json",
    });
    std.debug.print("Level {d} of {d} decided; the first that applies wins:\n", .{ decision.level(), startup_order.levels });

    const mark = struct {
        fn at(level: u8, decided: startup_order.Decision) []const u8 {
            return if (decided.level() == level) "> " else "  ";
        }
    };
    // 1. Flags and the shell. `login status` takes no flag: the shell's.
    if (facts.named) {
        std.debug.print("{s}1 named at start: METACODES_PROVIDER={s} in the shell\n", .{ mark.at(1, decision), config.provider_profile orelse "" });
    } else {
        std.debug.print("{s}1 named at start: nothing (METACODES_PROVIDER is not set)\n", .{mark.at(1, decision)});
    }
    // 2. A preset named at start: the shell's.
    std.debug.print("{s}2 preset named at start: ", .{mark.at(2, decision)});
    switch (facts.preset) {
        .none => std.debug.print("nothing ({s} is not set)\n", .{presets_mod.variable}),
        .found => |found| std.debug.print("{s}={s} in the shell{s}{s}\n", .{ presets_mod.variable, found.name, presetRoute(arena, found), if (facts.named) " (not consulted, level 1 names a provider)" else "" }),
        .unknown => |name| std.debug.print("{s}={s} in the shell, {s}\n", .{ presets_mod.variable, name, presetMissing(arena, &preset_facts) }),
    }
    // 3. The preset this directory remembers.
    std.debug.print("{s}3 this directory ({s}): ", .{ mark.at(3, decision), if (preset_facts.directory.len > 0) preset_facts.directory else "the working directory cannot be read" });
    switch (facts.directory_preset) {
        .none => std.debug.print("remembers no preset\n", .{}),
        .found => |found| std.debug.print("remembers {s}{s}{s}\n", .{ found.name, presetRoute(arena, found), if (decision.level() < 3) " (not consulted, a level above decides)" else "" }),
        .unknown => |name| std.debug.print("remembers {s}, {s}\n", .{ name, presetMissing(arena, &preset_facts) }),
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
    if (config.auth_precedence == .oauth_first) {
        std.debug.print("      METACODES_AUTH_PRECEDENCE=oauth-first: a sign-in comes before a key\n", .{});
    }
    if (metask.api_key_env) {
        std.debug.print("      METASK_API_KEY: set in the shell\n", .{});
    } else if (local_metask_key != null) {
        std.debug.print("      METASK_API_KEY: set in {s}\n", .{env_path});
    } else if (local_config.get("METASK_API_KEY") != null) {
        const waits_for: []const u8 = switch (preset_facts.local_preset) {
            .found => |found| std.fmt.allocPrint(arena, "the file's preset {s} is not on Metask", .{found.name}) catch "the file chooses another provider",
            .unknown => |name| if (local_config.get(state_env_mod.provider_variable) != null)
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
    std.debug.print("{s}6 {s}: {s}", .{ mark.at(6, decision), env_path, localStateWords(@tagName(local_config.status)) });
    for (local_config.accepted, 0..) |entry, i| std.debug.print("{s}{s}", .{ if (i == 0) "; " else ", ", entry.name });
    for (local_config.ignored, 0..) |entry, i| std.debug.print("{s}{s}", .{ if (i == 0) "; ignored: " else ", ", entry.name });
    switch (facts.local_preset) {
        .none => {},
        .found => |found| {
            std.debug.print("; selects the preset {s}{s}\n", .{ found.name, presetRoute(arena, found) });
        },
        .unknown => |name| std.debug.print("; {s}={s}, {s}", .{ presets_mod.variable, name, presetMissing(arena, &preset_facts) }),
    }
    if (facts.local_preset != .found) switch (facts.local) {
        .none => std.debug.print("; configures no provider\n", .{}),
        .provider => |chosen| std.debug.print("; configures {s}{s}\n", .{ if (status.find(chosen.name)) |provider| provider.label else chosen.name, if (chosen.named) "" else " (the one provider whose key it holds)" }),
        .several => |ids| std.debug.print("; keys of several providers ({s}) and no {s}\n", .{ std.mem.join(arena, ", ", ids) catch "", state_env_mod.provider_variable }),
    };
    if (no_global_default) std.debug.print("      not consulted: global_default is false\n", .{});
    // 7. Nothing.
    std.debug.print("{s}7 nothing: the TUI opens without a model; -p and the rest stop\n", .{mark.at(7, decision)});

    // Keys only in the shell are not metacodes' to pick up (第四节).
    const chosen_provider: ?[]const u8 = switch (decision) {
        .named => config.provider_profile,
        .preset, .directory_preset, .local_preset => if (preset_facts.decided(decision)) |found| found.provider else null,
        .stored_default => switch (facts.stored_default) {
            .usable => |usable| usable.provider,
            else => null,
        },
        .local_provider => switch (facts.local) {
            .provider => |chosen| chosen.name,
            else => null,
        },
        else => null,
    };
    printHostNotices(signed.notices);
    const chosen = if (chosen_provider) |name| status.find(name) else null;
    const sources = providers.keySources(arena);
    if (chosen) |provider| if (provider.key_grant != null) printKeyGrantKeyStatus(arena, provider, sources orelse &.{}, &local_config);
    if (sources == null) std.debug.print("Provider key sources could not be read.\n", .{});
    const shell_keys = shellOnlyKeys(arena, sources orelse &.{}, chosen);
    if (shell_keys.len > 0) std.debug.print("Keys in the shell choose no provider: {s}. To use one: --provider <id>, or put it in {s}.\n", .{ shell_keys, env_path });
    std.debug.print("No secret was printed.\n", .{});
}

fn lookUpWords(where: startup.PinOutlook.LookUp) []const u8 {
    if (where.metask and where.openrouter) return "Metask's model list, then in OpenRouter's, which it downloads (up to 30 s)";
    if (where.openrouter) return "OpenRouter's model list, which it downloads (up to 30 s)";
    return "Metask's model list";
}

/// `: House relay · relay-model`, a found preset's route for `login status`;
/// what a start does instead when it does not resolve.
fn presetRoute(arena: std.mem.Allocator, found: startup_order.Preset.Found) []const u8 {
    const label = found.label orelse return ", whose route is not among the built-in models: a start looks for it in the model lists it can fetch; the TUI opens without a model if it is not there, -p and the rest stop";
    return std.fmt.allocPrint(arena, ": {s}", .{label}) catch "";
}

/// What `login status` says of a preset config.json does not define: why,
/// and that the start passes it over (stopping, outside the TUI).
fn presetMissing(arena: std.mem.Allocator, facts: *const presets_mod.Facts) []const u8 {
    const path = if (facts.config_path.len > 0) facts.config_path else "config.json";
    const why = if (facts.unreadable) |err|
        std.fmt.allocPrint(arena, "which cannot be looked up: {s} cannot be read ({s})", .{ path, err }) catch ""
    else if (facts.defined.len == 0)
        std.fmt.allocPrint(arena, "which {s} does not define (it defines no presets)", .{path}) catch ""
    else
        std.fmt.allocPrint(arena, "which {s} does not define (presets: {s})", .{ path, std.mem.join(arena, ", ", facts.defined) catch "" }) catch "";
    return std.fmt.allocPrint(arena, "{s}: passed over by the TUI, -p and the rest stop", .{why}) catch why;
}

fn printKeyGrantKeyStatus(arena: std.mem.Allocator, provider: sign_in.Provider, sources: []const providers.KeySources, local: *const state_env_mod.Loaded) void {
    const key = provider.key orelse {
        std.debug.print("{s}: no key is stored (`{s} login --provider {s}`)\n", .{ provider.label, invokedCommand(arena), provider.id });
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
    for (sources) |source| {
        if (!std.mem.eql(u8, source.id, provider.id)) continue;
        const shadow = providers.keyShadow(source.key.env, @as(?*const state_env_mod.Loaded, local)) orelse return;
        if (shadow.local) {
            std.debug.print("      {s} in {s} is used before it\n", .{ shadow.name, local.path });
        } else {
            std.debug.print("      {s} in the shell is used before it\n", .{shadow.name});
        }
        return;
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

fn metaskKeySource(oauth_first: bool, local_key: bool, metask: sign_in.Metask) ?[]const u8 {
    if (std.c.getenv("METACODES_API_KEY_FD") != null) return "the key passed on a file descriptor";
    const file = metask.auth_file;
    if (file != null and file.?.state == .unreadable) return "auth.json, which cannot be read";
    const stored_sign_in = file != null and file.?.browser_sign_in;
    if (oauth_first and stored_sign_in) return "the older browser sign-in in auth.json";
    if (metask.api_key_env) return "METASK_API_KEY from the shell";
    if (local_key) return "METASK_API_KEY from .env";
    if (file != null and file.?.api_key) return "the key in auth.json";
    if (stored_sign_in) return "the older browser sign-in in auth.json";
    return null;
}

/// `<state root>/.env`'s state (`state_env.Status`) in words.
fn localStateWords(state: []const u8) []const u8 {
    if (std.mem.eql(u8, state, "read")) return "read";
    if (std.mem.eql(u8, state, "absent")) return "no such file";
    if (std.mem.eql(u8, state, "unreadable")) return "cannot be read";
    if (std.mem.eql(u8, state, "not_a_file")) return "not a file, never read";
    if (std.mem.eql(u8, state, "too_large")) return "too large, never read";
    return "no state root";
}

fn shellOnlyKeys(arena: std.mem.Allocator, sources: []const providers.KeySources, chosen: ?sign_in.Provider) []const u8 {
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
