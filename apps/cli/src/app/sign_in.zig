const std = @import("std");
const kernel_auth = @import("../kernel_auth.zig");
const sdk = @import("agentcore-sdk");
const reasoning = @import("metacodes-base").util.reasoning_effort;
pub const Effort = reasoning.ReasoningEffort;
pub const Vocabulary = reasoning.EffortVocabulary;
pub const effortLabel = reasoning.effortLabel;
pub const openKeyPage = @import("platform").browser.open;

pub const Metask = struct {
    session: ?struct { path: []const u8, gateway: ?[]const u8, expires_at: i64 } = null,
    auth_file: ?struct {
        path: []const u8,
        state: enum { absent, unreadable, stored },
        @"error": ?[]const u8 = null,
        model: ?[]const u8 = null,
        effort: ?[]const u8 = null,
        api_key: bool = false,
        browser_sign_in: bool = false,
    } = null,
    api_key_env: bool = false,
};

pub const Status = struct {
    metask: Metask = .{},
    providers: []const Provider = &.{},

    pub fn find(self: Status, name: []const u8) ?Provider {
        for (self.providers) |provider| if (provider.named(name)) return provider;
        return null;
    }
};

pub const Provider = struct {
    id: []const u8,
    label: []const u8,
    aliases: []const []const u8 = &.{},
    key: ?StoredKey = null,
    oauth: bool = false,
    oauth_support: []const u8 = "documented",
    key_grant: ?KeyGrant = null,
    key_setup: ?KeySetup = null,
    methods: []const []const u8 = &.{},

    pub fn named(self: Provider, name: []const u8) bool {
        if (std.mem.eql(u8, self.id, name)) return true;
        for (self.aliases) |alias| if (std.mem.eql(u8, alias, name)) return true;
        return false;
    }

    pub fn offers(self: Provider, method: []const u8) bool {
        for (self.methods) |offered| if (std.mem.eql(u8, offered, method)) return true;
        return false;
    }

    pub fn isMetask(self: Provider) bool {
        return std.mem.eql(u8, self.id, "metask");
    }

    pub fn unofficial(self: Provider) bool {
        return std.mem.eql(u8, self.oauth_support, "unofficial");
    }

    pub fn keyPages(self: Provider) []const KeyPage {
        const setup = self.key_setup orelse return &.{};
        return setup.pages;
    }
};

pub const KeyGrant = struct { origin: []const u8 };

pub const KeySetup = struct {
    note: ?[]const u8 = null,
    default_page: ?[]const u8 = null,
    pages: []const KeyPage = &.{},

    pub fn page(self: KeySetup, id: []const u8) ?KeyPage {
        for (self.pages) |candidate| if (std.mem.eql(u8, candidate.id, id)) return candidate;
        return null;
    }
};

pub const KeyPage = struct { id: []const u8, label: []const u8, url: ?[]const u8 = null };

pub const StoredKey = struct {
    @"error": ?[]const u8 = null,
    stored_at: ?i64 = null,
    path: []const u8 = "",
    obtained: ?[]const u8 = null,
    label: ?[]const u8 = null,
    expires_at: ?[]const u8 = null,
    described: bool = false,
    limit_usd: ?f64 = null,
    free_tier: ?bool = null,
    manage_url: ?[]const u8 = null,

    pub fn pasted(self: StoredKey) bool {
        const obtained = self.obtained orelse return false;
        return std.mem.eql(u8, obtained, "pasted");
    }
};

pub const Read = struct {
    answer: kernel_auth.Answer,
    status: Status,
    notices: sdk.AuthHostNotices,

    pub fn find(self: *const Read, name: []const u8) ?Provider {
        return self.status.find(name);
    }

    pub fn deinit(self: *Read) void {
        self.answer.deinit();
    }
};

pub fn read(gpa: std.mem.Allocator) ?Read {
    var answer = kernel_auth.status(gpa) catch return null;
    if (!answer.ok()) {
        answer.deinit();
        return null;
    }
    const status = answer.decode(Status) catch {
        answer.deinit();
        return null;
    };
    const notices = answer.decode(sdk.AuthHostNotices) catch {
        answer.deinit();
        return null;
    };
    return .{ .answer = answer, .status = status, .notices = notices };
}

pub const Model = struct {
    id: []const u8,
    max_input_tokens: ?u64 = null,
    max_output_tokens: ?u64 = null,
    efforts: []const Effort = &.{},
    effort_vocabulary: Vocabulary = .neutral,
};

pub const Poll = struct {
    state: []const u8,
    transcript: []const u8 = "",
    accepts_pasted_address: bool = false,
    paste_refusal: ?[]const u8 = null,
    failure: ?[]const u8 = null,
    failure_cause: ?[]const u8 = null,
    failure_step: ?[]const u8 = null,
    account: ?[]const u8 = null,
    gateway: ?[]const u8 = null,
    models_json: ?[]const u8 = null,
    verification_uri: ?[]const u8 = null,
    user_code: ?[]const u8 = null,
    models: ?[]const Model = null,

    pub fn is(self: Poll, state: []const u8) bool {
        return std.mem.eql(u8, self.state, state);
    }
};

pub const Polled = struct {
    answer: kernel_auth.Answer,
    poll: Poll,

    pub fn deinit(self: *Polled) void {
        self.answer.deinit();
    }
};

pub fn poll(gpa: std.mem.Allocator, login: kernel_auth.Login) !Polled {
    var answer = try login.poll(gpa);
    errdefer answer.deinit();
    if (!answer.ok()) return error.PollRefused;
    return .{ .answer = answer, .poll = try answer.decode(Poll) };
}

pub fn settled(login: kernel_auth.Login) bool {
    var polled = poll(std.heap.c_allocator, login) catch return true;
    defer polled.deinit();
    return !polled.poll.is("running");
}

pub const EffortChoice = struct {
    label: []const u8,
    effort: ?Effort,
};

pub const EffortChoices = struct {
    buffer: [8]EffortChoice = undefined,
    len: usize = 0,

    pub fn slice(self: *const EffortChoices) []const EffortChoice {
        return self.buffer[0..self.len];
    }
};

pub fn allowsDefaultEffort(model: Model) bool {
    return model.effort_vocabulary == .on_off and model.efforts.len == 1 and model.efforts[0] == .none;
}

pub fn effortChoices(model: Model) EffortChoices {
    var out = EffortChoices{};
    if (allowsDefaultEffort(model)) {
        out.buffer[0] = .{ .label = "default", .effort = null };
        out.buffer[1] = .{ .label = effortLabel(model.effort_vocabulary, .none), .effort = .none };
        out.len = 2;
        return out;
    }
    for (model.efforts) |effort| {
        if (out.len >= out.buffer.len) break;
        out.buffer[out.len] = .{
            .label = effortLabel(model.effort_vocabulary, effort),
            .effort = effort,
        };
        out.len += 1;
    }
    return out;
}

pub fn defaultChoiceIndex(choices: []const EffortChoice) usize {
    var active: [8]usize = undefined;
    var count: usize = 0;
    for (choices, 0..) |choice, index| {
        const effort = choice.effort orelse continue;
        if (!effort.active()) continue;
        if (count == active.len) break;
        active[count] = index;
        count += 1;
    }
    if (count == 0) return 0;
    return active[(count - 1) / 2];
}

pub fn middleLevel(efforts: []const Effort) ?usize {
    var active: [8]usize = undefined;
    var count: usize = 0;
    for (efforts, 0..) |effort, index| {
        if (!effort.active()) continue;
        if (count == active.len) break;
        active[count] = index;
        count += 1;
    }
    if (count == 0) return null;
    return active[(count - 1) / 2];
}

pub fn keyGrantFailureLine(buffer: []u8, failure: []const u8, provider_label: []const u8, retry: []const u8) []const u8 {
    const line = if (std.mem.startsWith(u8, failure, "KeyGrantDeclined"))
        std.fmt.bufPrint(buffer, "{s} did not create a key: the request was declined. Nothing was stored.", .{provider_label})
    else if (std.mem.startsWith(u8, failure, "KeyGrantCodeExpired"))
        std.fmt.bufPrint(buffer, "That code expired (codes last 10 minutes). Run {s} again.", .{retry})
    else if (std.mem.startsWith(u8, failure, "KeyGrantCodeRefused"))
        std.fmt.bufPrint(buffer, "{s} refused the code. Copy it whole from the page that showed it, or start over with {s}.", .{ provider_label, retry })
    else if (std.mem.startsWith(u8, failure, "KeyGrantExchangeFailed"))
        std.fmt.bufPrint(buffer, "{s} answered without a key. Nothing was stored; run {s} again.", .{ provider_label, retry })
    else
        std.fmt.bufPrint(buffer, "Could not reach {s} ({s}). Nothing was stored.", .{ provider_label, failure });
    return line catch "The sign-in failed. Nothing was stored.";
}

pub fn writeKeyDescription(w: *std.Io.Writer, meta: StoredKey) std.Io.Writer.Error!void {
    if (!meta.described) return;
    if (meta.label) |label| {
        try w.print(" · key {s} on your account", .{label});
    } else {
        try w.writeAll(" · a new key on your account");
    }
    try writeKeyTerms(w, meta);
}

pub fn writeKeyTerms(w: *std.Io.Writer, meta: StoredKey) std.Io.Writer.Error!void {
    if (meta.limit_usd) |limit| {
        try w.print(" · spending limit ${d:.2}", .{limit});
    } else {
        try w.writeAll(" · no spending limit");
    }
    if (meta.expires_at) |when| {
        try w.print(" · expires {s}", .{when[0..@min(when.len, 10)]});
    } else {
        try w.writeAll(" · never expires");
    }
}

pub fn writeAfterSignIn(w: *std.Io.Writer, provider_label: []const u8, origin: []const u8, meta: StoredKey, previous: ?[]const u8, current: ?[]const u8) std.Io.Writer.Error!void {
    if (meta.free_tier orelse false) {
        try w.print("Your {s} account has no credits yet: only free models (:free) answer until you add some at {s}/credits\n", .{ provider_label, origin });
    }
    const old = previous orelse return;
    if (current) |now| if (std.mem.eql(u8, old, now)) return;
    try w.print("The key from your previous sign-in may still work on {s}; delete it there if you no longer need it: {s}\n", .{ provider_label, old });
}

pub fn refusalText(failure: []const u8, device_code: bool) ?[]const u8 {
    if (std.meta.stringToEnum(sdk.AuthImportErrorKind, failure)) |kind| switch (kind) {
        .ProviderHasNoTokenEndpoint => return "that provider declares no OAuth token endpoint",
        .ProviderAcceptsNoOAuthKind => return "that provider accepts no OAuth credential kind; a stored login would never be consulted",
        else => {},
    };
    if (std.mem.eql(u8, failure, "FlowUnavailable")) return if (device_code)
        "that provider declares no device authorization endpoint"
    else
        "that provider declares no OAuth authorization endpoint";
    if (std.mem.eql(u8, failure, "ClientIdMissing")) return "that provider declares no OAuth client id; pass --client-id or set providers.<id>.oauth_client_id in <state root>/config.json";
    if (std.mem.eql(u8, failure, "ClientIdFixed")) return "that provider signs in with its own client; drop --client-id";
    return null;
}

pub fn nothingStoredText(key: bool, sign_in: bool) []const u8 {
    if (sign_in and !key) return "No sign-in";
    if (sign_in and key) return "No key or sign-in";
    return "No key";
}

test "a model's middle level is the one the menu starts on" {
    try std.testing.expectEqual(@as(?usize, 1), middleLevel(&.{ .none, .high }));
    try std.testing.expectEqual(@as(?usize, 2), middleLevel(&.{ .none, .low, .medium, .high }));
    try std.testing.expectEqual(@as(?usize, null), middleLevel(&.{.none}));
    try std.testing.expectEqualStrings("on", effortLabel(.on_off, .high));
    try std.testing.expectEqualStrings("max", effortLabel(.max, .xhigh));
}

test "key grant failure details keep the same explanation in both login entry points" {
    var buffer: [512]u8 = undefined;
    for ([_][]const u8{ "metacodes login --provider openrouter", "/login openrouter" }) |retry| {
        try std.testing.expectEqualStrings(
            "OpenRouter did not create a key: the request was declined. Nothing was stored.",
            keyGrantFailureLine(&buffer, "KeyGrantDeclined:detail", "OpenRouter", retry),
        );
    }
}

test "key grant failures explain expiry refusal and unreachable providers" {
    var buffer: [512]u8 = undefined;
    try std.testing.expectEqualStrings(
        "That code expired (codes last 10 minutes). Run /login openrouter again.",
        keyGrantFailureLine(&buffer, "KeyGrantCodeExpired", "OpenRouter", "/login openrouter"),
    );
    try std.testing.expectEqualStrings(
        "OpenRouter refused the code. Copy it whole from the page that showed it, or start over with metacodes login --provider openrouter.",
        keyGrantFailureLine(&buffer, "KeyGrantCodeRefused", "OpenRouter", "metacodes login --provider openrouter"),
    );
    try std.testing.expectEqualStrings(
        "Could not reach OpenRouter (ConnectionRefused). Nothing was stored.",
        keyGrantFailureLine(&buffer, "ConnectionRefused", "OpenRouter", "/login openrouter"),
    );
}

test "login progress decodes reasoning levels into the shared label types" {
    const parsed = try std.json.parseFromSlice(Poll, std.testing.allocator,
        \\{"state":"succeeded","models":[{"id":"model","efforts":["none","minimal","xhigh"],"effort_vocabulary":"max"}]}
    , .{});
    defer parsed.deinit();
    const model = parsed.value.models.?[0];
    try std.testing.expectEqualStrings("max", effortLabel(model.effort_vocabulary, model.efforts[2]));
    try std.testing.expectEqualStrings("off", effortLabel(.on_off, model.efforts[0]));
    try std.testing.expectEqualStrings("on", effortLabel(.on_off, model.efforts[1]));
}

test "effortChoices separates default-or-off, on-off, single-choice, and leveled models" {
    const missing_efforts = Model{ .id = "kimi-k3.1-pro", .efforts = &.{.none}, .effort_vocabulary = .on_off };
    try std.testing.expect(allowsDefaultEffort(missing_efforts));
    const missing_choices = effortChoices(missing_efforts);
    try std.testing.expectEqual(@as(usize, 2), missing_choices.slice().len);
    try std.testing.expectEqualStrings("default", missing_choices.slice()[0].label);
    try std.testing.expect(missing_choices.slice()[0].effort == null);
    try std.testing.expectEqualStrings("off", missing_choices.slice()[1].label);
    try std.testing.expectEqual(@as(?Effort, .none), missing_choices.slice()[1].effort);
    try std.testing.expectEqual(@as(usize, 0), defaultChoiceIndex(missing_choices.slice()));

    const empty_efforts = Model{ .id = "mimo-v2.6-pro", .efforts = &.{ .none, .medium }, .effort_vocabulary = .on_off };
    try std.testing.expect(!allowsDefaultEffort(empty_efforts));
    const empty_choices = effortChoices(empty_efforts);
    try std.testing.expectEqual(@as(usize, 2), empty_choices.slice().len);
    try std.testing.expectEqualStrings("off", empty_choices.slice()[0].label);
    try std.testing.expectEqual(@as(?Effort, .none), empty_choices.slice()[0].effort);
    try std.testing.expectEqualStrings("on", empty_choices.slice()[1].label);
    try std.testing.expectEqual(@as(?Effort, .medium), empty_choices.slice()[1].effort);
    try std.testing.expectEqual(@as(usize, 1), defaultChoiceIndex(empty_choices.slice()));

    const no_reasoning = Model{ .id = "glm-5-air", .efforts = &.{.none}, .effort_vocabulary = .neutral };
    try std.testing.expect(!allowsDefaultEffort(no_reasoning));
    const single_choices = effortChoices(no_reasoning);
    try std.testing.expectEqual(@as(usize, 1), single_choices.slice().len);
    try std.testing.expectEqualStrings("none", single_choices.slice()[0].label);
    try std.testing.expectEqual(@as(?Effort, .none), single_choices.slice()[0].effort);

    const leveled = Model{ .id = "hy4-flash", .efforts = &.{ .none, .low, .high }, .effort_vocabulary = .neutral };
    try std.testing.expect(!allowsDefaultEffort(leveled));
    const leveled_choices = effortChoices(leveled);
    try std.testing.expectEqual(@as(usize, 3), leveled_choices.slice().len);
    try std.testing.expectEqual(@as(usize, 1), defaultChoiceIndex(leveled_choices.slice()));

    const zero_choices_model = Model{ .id = "mimo-v2.6-flash", .efforts = &.{}, .effort_vocabulary = .neutral };
    try std.testing.expect(!allowsDefaultEffort(zero_choices_model));
    try std.testing.expectEqual(@as(usize, 0), effortChoices(zero_choices_model).slice().len);
}
