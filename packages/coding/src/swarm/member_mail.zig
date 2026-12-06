const std = @import("std");
const mailbox = @import("mailbox.zig");
const team_mod = @import("team.zig");
const util_fs = @import("metacodes-base").util.fs;
const SessionId = @import("metacodes-kernel").session_id.SessionId;

pub const Recipient = struct {
    team_session: SessionId,
    self_name: []const u8,
    config_path: []const u8,
};

pub fn takePlainMail(
    a: std.mem.Allocator,
    inbox: []const u8,
    unread: *const mailbox.MessageList,
    recipient: Recipient,
) !?[]u8 {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    var consumed: std.ArrayList(mailbox.Message) = .empty;
    defer consumed.deinit(a);
    for ([_]bool{ true, false }) |from_lead| {
        for (unread.items.items) |*m| {
            if (std.mem.eql(u8, m.from, team_mod.TEAM_LEAD_NAME) != from_lead) continue;
            if (mailbox.classify(a, m.text) != .plain) continue;
            try consumed.append(a, m.*);
            if (!plainSenderMatches(a, recipient, m)) continue;
            const wire = try mailbox.formatForModel(a, m);
            defer a.free(wire);
            if (out.items.len > 0) try out.appendSlice(a, "\n\n");
            try out.appendSlice(a, wire);
        }
    }
    if (consumed.items.len == 0) return null;
    try mailbox.markReadAt(a, inbox, consumed.items);
    if (out.items.len == 0) return null;
    return try out.toOwnedSlice(a);
}

pub fn plainSenderMatches(a: std.mem.Allocator, recipient: Recipient, m: *const mailbox.Message) bool {
    const raw_session = m.session_id orelse return false;
    const raw_lease = m.lease_id orelse return false;
    const session = SessionId.fromSlice(raw_session) orelse return false;
    const lease = SessionId.fromSlice(raw_lease) orelse return false;
    if (!std.mem.eql(u8, session.asSlice(), recipient.team_session.asSlice())) return false;

    var name_buf: [64]u8 = undefined;
    const sender = team_mod.sanitizeAgentName(m.from, &name_buf);
    var tf = team_mod.load(a, recipient.config_path) orelse return false;
    defer tf.deinit();
    if (std.mem.eql(u8, sender, team_mod.TEAM_LEAD_NAME)) {
        const lead_session = tf.lead_session_id orelse return false;
        return std.mem.eql(u8, lead_session, session.asSlice()) and
            std.mem.eql(u8, lease.asSlice(), session.asSlice());
    }
    if (std.mem.eql(u8, sender, recipient.self_name)) return false;
    const member = tf.findMember(sender) orelse return false;
    const member_session = member.session_id orelse return false;
    const member_lease = member.lease_id orelse return false;
    return std.mem.eql(u8, member_session, session.asSlice()) and
        std.mem.eql(u8, member_lease, lease.asSlice());
}

pub fn leadMessageMatchesSession(m: *const mailbox.Message, team_session: SessionId) bool {
    const raw_session = m.session_id orelse return false;
    const raw_lease = m.lease_id orelse return false;
    const session = SessionId.fromSlice(raw_session) orelse return false;
    const lease = SessionId.fromSlice(raw_lease) orelse return false;
    return std.mem.eql(u8, session.asSlice(), team_session.asSlice()) and
        std.mem.eql(u8, lease.asSlice(), team_session.asSlice());
}

const testing = std.testing;

const test_lead = "aaaaaaaaaaaaaaaaaaaaaaaa";
const test_other_session = "bbbbbbbbbbbbbbbbbbbbbbbb";
const test_bob_lease = "cccccccccccccccccccccccc";
const test_carol_lease = "dddddddddddddddddddddddd";
const test_stale_lease = "eeeeeeeeeeeeeeeeeeeeeeee";

const TestTeam = struct {
    root_buf: [256]u8 = undefined,
    config_buf: [std.fs.max_path_bytes]u8 = undefined,
    inbox_buf: [std.fs.max_path_bytes]u8 = undefined,
    root: []const u8 = "",
    config_path: []const u8 = "",
    inbox: []const u8 = "",

    fn init(self: *TestTeam, lead_session: ?[]const u8) !void {
        const a = testing.allocator;
        self.root = util_fs.testing.uniqueDir(&self.root_buf, "cc-zig-member-mail-test");
        self.config_path = try std.fmt.bufPrint(&self.config_buf, "{s}/config.json", .{self.root});
        self.inbox = try std.fmt.bufPrint(&self.inbox_buf, "{s}/inboxes/bob.json", .{self.root});
        try mailbox.ensureInbox(self.inbox);
        var tf = team_mod.TeamFile{
            .allocator = a,
            .name = try a.dupe(u8, "proj"),
            .lead_agent_id = try a.dupe(u8, "team-lead@proj"),
            .lead_session_id = if (lead_session) |s| try a.dupe(u8, s) else null,
        };
        defer tf.deinit();
        try tf.addMember(.{ .agent_id = "bob@proj", .name = "bob", .session_id = test_lead, .lease_id = test_bob_lease });
        try tf.addMember(.{ .agent_id = "carol@proj", .name = "carol", .session_id = test_lead, .lease_id = test_carol_lease });
        try team_mod.save(a, &tf, self.config_path);
    }

    fn deinit(self: *TestTeam) void {
        util_fs.testing.rmrfBestEffort(self.root);
    }

    fn recipient(self: *const TestTeam, self_name: []const u8) Recipient {
        return .{
            .team_session = SessionId.fromSlice(test_lead).?,
            .self_name = self_name,
            .config_path = self.config_path,
        };
    }
};

fn testMessage(from: []const u8, session: ?[]const u8, lease: ?[]const u8) mailbox.Message {
    return .{ .from = from, .text = "hi", .timestamp = "", .session_id = session, .lease_id = lease };
}

test "plainSenderMatches: lead and current members pass, every identity mismatch is rejected" {
    const a = testing.allocator;
    var team: TestTeam = .{};
    try team.init(test_lead);
    defer team.deinit();
    const bob = team.recipient("bob");
    const lead = team.recipient(team_mod.TEAM_LEAD_NAME);

    try testing.expect(plainSenderMatches(a, bob, &testMessage("team-lead", test_lead, test_lead)));
    try testing.expect(plainSenderMatches(a, bob, &testMessage("carol", test_lead, test_carol_lease)));
    try testing.expect(plainSenderMatches(a, lead, &testMessage("team-lead", test_lead, test_lead)));
    try testing.expect(plainSenderMatches(a, lead, &testMessage("bob", test_lead, test_bob_lease)));

    try testing.expect(!plainSenderMatches(a, bob, &testMessage("team-lead", test_lead, test_other_session)));
    try testing.expect(!plainSenderMatches(a, bob, &testMessage("carol", test_lead, test_stale_lease)));
    try testing.expect(!plainSenderMatches(a, bob, &testMessage("carol", test_other_session, test_carol_lease)));
    try testing.expect(!plainSenderMatches(a, bob, &testMessage("bob", test_lead, test_bob_lease)));
    try testing.expect(!plainSenderMatches(a, bob, &testMessage("dave", test_lead, test_carol_lease)));
    try testing.expect(!plainSenderMatches(a, bob, &testMessage("carol", null, null)));
}

test "plainSenderMatches: lead mail is rejected when the roster names another lead session" {
    const a = testing.allocator;
    var team: TestTeam = .{};
    try team.init(test_other_session);
    defer team.deinit();
    try testing.expect(!plainSenderMatches(a, team.recipient("bob"), &testMessage("team-lead", test_lead, test_lead)));
    try testing.expect(plainSenderMatches(a, team.recipient("bob"), &testMessage("carol", test_lead, test_carol_lease)));

    var legacy: TestTeam = .{};
    try legacy.init(null);
    defer legacy.deinit();
    try testing.expect(!plainSenderMatches(a, legacy.recipient("bob"), &testMessage("team-lead", test_lead, test_lead)));
}

test "takePlainMail: lead first, peers in order, rejected mail consumed, protocol mail left unread" {
    const a = testing.allocator;
    var team: TestTeam = .{};
    try team.init(test_lead);
    defer team.deinit();

    try mailbox.deliverWithIdentity(a, team.inbox, "carol", "peer one", null, null, test_lead, test_carol_lease);
    try mailbox.deliverWithIdentity(a, team.inbox, "carol", "stale", null, null, test_lead, test_stale_lease);
    try mailbox.deliverWithIdentity(a, team.inbox, "team-lead", "{\"type\":\"shutdown_request\"}", null, null, test_lead, test_lead);
    try mailbox.deliverWithIdentity(a, team.inbox, "team-lead", "lead work", null, null, test_lead, test_lead);
    try mailbox.deliverWithIdentity(a, team.inbox, "carol", "peer two", null, null, test_lead, test_carol_lease);

    var unread = try mailbox.readUnread(a, team.inbox);
    defer unread.deinit();
    const text = (try takePlainMail(a, team.inbox, &unread, team.recipient("bob"))) orelse return error.NoMail;
    defer a.free(text);

    const lead_at = std.mem.indexOf(u8, text, "lead work") orelse return error.MissingLead;
    const one_at = std.mem.indexOf(u8, text, "peer one") orelse return error.MissingPeer;
    const two_at = std.mem.indexOf(u8, text, "peer two") orelse return error.MissingPeer;
    try testing.expect(lead_at < one_at and one_at < two_at);
    try testing.expect(std.mem.indexOf(u8, text, "stale") == null);
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, text, "\n\n"));

    var left = try mailbox.readUnread(a, team.inbox);
    defer left.deinit();
    try testing.expectEqual(@as(usize, 1), left.items.items.len);
    try testing.expectEqual(mailbox.MsgKind.shutdown_request, mailbox.classify(a, left.items.items[0].text));
}

test "takePlainMail: only rejected mail is consumed and yields no prompt" {
    const a = testing.allocator;
    var team: TestTeam = .{};
    try team.init(test_lead);
    defer team.deinit();

    try mailbox.deliverWithIdentity(a, team.inbox, "bob", "from myself", null, null, test_lead, test_bob_lease);
    var unread = try mailbox.readUnread(a, team.inbox);
    defer unread.deinit();
    try testing.expect((try takePlainMail(a, team.inbox, &unread, team.recipient("bob"))) == null);

    var left = try mailbox.readUnread(a, team.inbox);
    defer left.deinit();
    try testing.expectEqual(@as(usize, 0), left.items.items.len);
}
