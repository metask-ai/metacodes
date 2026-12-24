const std = @import("std");
const inputs = @import("metacodes-base").app.session_inputs;
const session_open = @import("session_open.zig");
const sdk = @import("agentcore-sdk");
const process = @import("platform").process;
const thread = @import("platform").thread;
const sync = @import("platform").sync;
const abi_session = @import("abi_session.zig");
const transcript = @import("transcript.zig");
const model_switch = @import("model_switch.zig");

pub const Error = abi_session.Error || model_switch.Error || std.Thread.SpawnError || error{ NoRandomBytes, WorktreeAddFailed };

pub const Failure = struct { name: []u8, reason: []u8 };

pub const ForegroundTeam = union(enum) { unknown, none, named: []const u8 };

pub const Placement = union(enum) {
    shared,
    worktree: struct { state_root: []const u8, repo_root: []const u8, run_policy_json: []const u8 },

    pub fn prepare(gpa: std.mem.Allocator, roots: ?inputs.Worktree, policy: inputs.Policy) error{OutOfMemory}!Placement {
        const dirs = roots orelse return .shared;
        return .{ .worktree = .{
            .state_root = dirs.state_root,
            .repo_root = dirs.repo_root,
            .run_policy_json = try session_open.runPolicyJson(policy, gpa, .{ .configured_mcp = false }),
        } };
    }

    pub fn deinit(self: Placement, gpa: std.mem.Allocator) void {
        if (self == .worktree) gpa.free(self.worktree.run_policy_json);
    }
};

pub const Launch = struct {
    lead: *abi_session.Session,
    config: abi_session.Config,
    placement: Placement,
    max_turns: u32,
};

pub const Team = struct {
    gpa: std.mem.Allocator,
    api: sdk.Api,
    runtime: *sdk.types.RuntimeHandle,
    members: std.ArrayList(*Member) = .empty,
    failures: std.ArrayList(Failure) = .empty,

    pub fn fulfil(self: *Team, launch: Launch) error{OutOfMemory}!void {
        const team_name = (launch.lead.teamName(self.gpa) catch return) orelse return;
        defer self.gpa.free(team_name);
        while (true) {
            var taken = launch.lead.takeSpawn(self.gpa) catch return;
            defer taken.deinit();
            const spawn = taken.value.spawn orelse return;
            var reason: abi_session.Refusal = .{};
            self.start(launch, team_name, spawn, &reason) catch |err| {
                try self.fail(spawn.name, if (reason.len > 0) reason.text() else @errorName(err));
            };
        }
    }

    fn start(self: *Team, launch: Launch, team_name: []const u8, spawn: abi_session.Session.Spawn, reason: *abi_session.Refusal) Error!void {
        if (self.find(launch.lead.session_id, team_name, spawn.name)) |member| return member.submit(spawn.prompt);
        const member = try Member.open(self, launch, team_name, spawn, reason);
        errdefer member.close();
        try self.members.append(self.gpa, member);
        errdefer _ = self.members.pop();
        try member.submit(spawn.prompt);
        try member.begin();
    }

    fn fail(self: *Team, name: []const u8, reason: []const u8) error{OutOfMemory}!void {
        const owned_name = try self.gpa.dupe(u8, name);
        errdefer self.gpa.free(owned_name);
        const owned_reason = try self.gpa.dupe(u8, reason);
        errdefer self.gpa.free(owned_reason);
        try self.failures.append(self.gpa, .{ .name = owned_name, .reason = owned_reason });
    }

    pub fn takeFailures(self: *Team) error{OutOfMemory}![]Failure {
        return self.failures.toOwnedSlice(self.gpa);
    }

    pub fn freeFailures(self: *Team, failures: []Failure) void {
        for (failures) |failure| {
            self.gpa.free(failure.name);
            self.gpa.free(failure.reason);
        }
        self.gpa.free(failures);
    }

    pub fn retain(self: *Team, leads: anytype, foreground_team: ForegroundTeam) void {
        const lead = leads.currentSessionId();
        var index: usize = 0;
        while (index < self.members.items.len) {
            const member = self.members.items[index];
            const kept = leads.hostsSession(member.lead_session_id) and
                (!std.mem.eql(u8, member.lead_session_id, lead) or switch (foreground_team) {
                    .unknown => true,
                    .none => false,
                    .named => |name| std.mem.eql(u8, member.team_name, name),
                });
            if (kept) {
                index += 1;
                continue;
            }
            _ = self.members.orderedRemove(index);
            member.close();
        }
    }

    pub fn updateCredential(self: *Team, route: abi_session.Route, credential: []const u8) abi_session.Error!void {
        var first: ?abi_session.Error = null;
        for (self.members.items) |member| member.updateCredential(route, credential) catch |err| {
            first = first orelse err;
        };
        if (first) |err| return err;
    }

    pub fn stop(self: *Team) void {
        for (self.members.items) |member| member.close();
        self.members.clearRetainingCapacity();
    }

    pub fn close(self: *Team) void {
        self.stop();
        self.members.deinit(self.gpa);
        const failures = self.failures.toOwnedSlice(self.gpa) catch return;
        self.freeFailures(failures);
    }

    fn find(self: *Team, lead_session_id: []const u8, team_name: []const u8, name: []const u8) ?*Member {
        for (self.members.items) |member| {
            if (member.belongsTo(lead_session_id, team_name) and std.mem.eql(u8, member.name, name)) return member;
        }
        return null;
    }
};

const Member = struct {
    team: *Team,
    arena: std.heap.ArenaAllocator,
    name: []const u8,
    lead_session_id: []const u8,
    team_name: []const u8,
    session: *abi_session.Session,
    worktree: ?Worktree,
    route: model_switch.Synced,
    max_turns: u32,
    mutex: sync.Mutex = .{},
    prompts: std.ArrayList([]const u8) = .empty,
    worker: ?std.Thread = null,
    running_run: std.atomic.Value(u64) = .init(0),
    stopping: std.atomic.Value(bool) = .init(false),
    finished: std.atomic.Value(bool) = .init(false),

    const mail_poll_ms = 500;
    const wait_step_ms = 50;

    const Worktree = struct { path: []const u8, branch: []const u8, repo_root: []const u8 };

    fn open(team: *Team, launch: Launch, team_name: []const u8, spawn: abi_session.Session.Spawn, reason: *abi_session.Refusal) Error!*Member {
        const gpa = team.gpa;
        const self = try gpa.create(Member);
        errdefer gpa.destroy(self);
        self.* = .{ .team = team, .arena = .init(gpa), .name = undefined, .lead_session_id = undefined, .team_name = undefined, .session = undefined, .worktree = null, .route = .{ .gpa = gpa }, .max_turns = launch.max_turns };
        errdefer self.route.deinit();
        errdefer self.arena.deinit();
        const a = self.arena.allocator();
        self.name = try a.dupe(u8, spawn.name);
        self.lead_session_id = try a.dupe(u8, launch.lead.session_id);
        self.team_name = try a.dupe(u8, team_name);

        var lease_bytes: [12]u8 = undefined;
        if (!@import("platform").rng.randomBytes(&lease_bytes)) return error.NoRandomBytes;
        const lease = std.fmt.bytesToHex(lease_bytes, .lower);

        var config = launch.config;
        switch (launch.placement) {
            .shared => {},
            .worktree => |where| {
                const worktree: Worktree = .{
                    .path = try std.fmt.allocPrint(a, "{s}/worktrees/{s}-{s}-{s}", .{ where.state_root, team_name, spawn.name, lease[0..8] }),
                    .branch = try std.fmt.allocPrint(a, "teammate-{s}-{s}", .{ spawn.name, lease[0..8] }),
                    .repo_root = try a.dupe(u8, where.repo_root),
                };
                try git(a, where.repo_root, &.{ "worktree", "add", "-b", worktree.branch, worktree.path, "HEAD" }, reason);
                self.worktree = worktree;
                config.workspace_root = worktree.path;
                config.run_policy_json = where.run_policy_json;
            },
        }
        errdefer if (self.worktree) |worktree| removeWorktree(a, worktree);

        var membership = std.mem.zeroes(sdk.types.TeamConfigV1);
        membership.struct_size = @sizeOf(sdk.types.TeamConfigV1);
        membership.role_code = sdk.types.TEAM_ROLE_MEMBER;
        membership.team_name = sdk.bytesView(team_name);
        membership.member_name = sdk.bytesView(self.name);
        membership.lead_session_id = sdk.bytesView(launch.lead.session_id);
        membership.member_lease = sdk.bytesView(&lease);
        config.team = &membership;
        config.saved_session_id = "";
        config.new_session_id = "";
        if (spawn.model) |model| {
            config.model = try a.dupe(u8, model);
            if (config.dialect) |*dialect| dialect.model = null;
        }
        config.reasoning_effort = if (spawn.effort) |effort| try a.dupe(u8, effort) else if (spawn.model != null) null else config.reasoning_effort;

        self.session = try abi_session.Session.open(gpa, team.api, team.runtime, config, .{
            .callbacks = .{ .ctx = self, .on_event = ignoreEvent, .on_ui_request = noUi },
            .release = keep,
            .open_refusal = reason,
        });
        errdefer self.session.close() catch self.session.deferClose();
        const target: model_switch.Target = .{
            .route = .{
                .provider_kind_code = config.provider_kind_code,
                .protocol_kind_code = config.protocol_kind_code,
                .base_url = config.base_url,
                .api_key = config.api_key,
                .model = config.model,
                .auth_scheme = config.auth_scheme,
                .dialect = config.dialect,
            },
            .effort = config.reasoning_effort,
        };
        self.session.forgetRefusal();
        model_switch.apply(self.session, target) catch |err| {
            reason.set(self.session.lastRefusal());
            return err;
        };
        try self.route.store(target);
        return self;
    }

    fn begin(self: *Member) Error!void {
        self.worker = try thread.spawn(.full, work, .{self});
    }

    fn belongsTo(self: *const Member, lead_session_id: []const u8, team_name: []const u8) bool {
        return std.mem.eql(u8, self.lead_session_id, lead_session_id) and std.mem.eql(u8, self.team_name, team_name);
    }

    fn submit(self: *Member, prompt: []const u8) Error!void {
        _ = self.mutex.lock();
        defer _ = self.mutex.unlock();
        try self.prompts.append(self.arena.allocator(), try self.arena.allocator().dupe(u8, prompt));
    }

    fn nextPrompt(self: *Member) ?[]const u8 {
        _ = self.mutex.lock();
        defer _ = self.mutex.unlock();
        if (self.prompts.items.len == 0) return null;
        return self.prompts.orderedRemove(0);
    }

    fn work(self: *Member) void {
        defer self.finished.store(true, .release);
        const gpa = self.team.gpa;
        while (!self.stopping.load(.acquire)) {
            if (self.nextPrompt()) |prompt| {
                self.runPrompt(prompt);
                continue;
            }
            if (self.session.pollTeamInput(gpa) catch null) |mail| {
                defer gpa.free(mail);
                self.runPrompt(mail);
                continue;
            }
            var waited: u32 = 0;
            while (waited < mail_poll_ms and !self.stopping.load(.acquire) and !self.hasPrompt()) : (waited += wait_step_ms) {
                @import("metacodes-base").util.time.sleepMs(wait_step_ms);
            }
        }
    }

    fn hasPrompt(self: *Member) bool {
        _ = self.mutex.lock();
        defer _ = self.mutex.unlock();
        return self.prompts.items.len > 0;
    }

    fn runPrompt(self: *Member, prompt: []const u8) void {
        const gpa = self.team.gpa;
        const run_id = self.session.last_run_id +| 1;
        const messages_before = self.session.message_count;
        var options = std.mem.zeroes(sdk.types.RunOptionsV1);
        options.struct_size = @sizeOf(sdk.types.RunOptionsV1);
        options.max_turns = self.max_turns;
        self.running_run.store(run_id, .release);
        self.session.forgetRefusal();
        const outcome = self.session.runText(run_id, prompt, options);
        self.running_run.store(0, .release);
        if (self.stopping.load(.acquire)) return;
        var summary_buffer: [96]u8 = undefined;
        _ = outcome catch |err| {
            const why = self.session.lastRefusal();
            const text = std.fmt.allocPrint(gpa, "teammate {s} stopped: {s}", .{ self.name, if (why.len > 0) why else @errorName(err) }) catch return;
            defer gpa.free(text);
            self.report(text, std.fmt.bufPrint(&summary_buffer, "{s} stopped", .{self.name}) catch "stopped");
            return;
        };
        const reply = self.lastReply(messages_before) orelse return;
        defer gpa.free(reply);
        self.report(reply, std.fmt.bufPrint(&summary_buffer, "{s} finished", .{self.name}) catch "finished");
    }

    fn lastReply(self: *Member, messages_before: u64) ?[]u8 {
        const gpa = self.team.gpa;
        var stored = transcript.Snapshot.read(gpa, self.session.api, self.session.runtime, self.session.workspace_root, self.session.session_id, 1000) catch return null;
        defer stored.deinit();
        var reply: std.ArrayList(u8) = .empty;
        defer reply.deinit(gpa);
        for (stored.messages) |message| {
            if (message.index < messages_before or message.role != .assistant) continue;
            for (message.blocks) |block| switch (block) {
                .text => |text| {
                    if (reply.items.len > 0) reply.appendSlice(gpa, "\n") catch return null;
                    reply.appendSlice(gpa, text.text) catch return null;
                },
                else => {},
            };
        }
        if (reply.items.len == 0) return null;
        return reply.toOwnedSlice(gpa) catch null;
    }

    fn updateCredential(self: *Member, route: abi_session.Route, credential: []const u8) abi_session.Error!void {
        if (!self.route.sameEndpoint(route)) return;
        try self.session.updateCredential(credential);
        self.route.storeCredential(credential) catch self.route.forget();
    }

    fn report(self: *Member, text: []const u8, summary: []const u8) void {
        self.session.deliverMessage(self.team.gpa, "team-lead", text, summary) catch {};
    }

    fn close(self: *Member) void {
        self.stopping.store(true, .release);
        const run_id = self.running_run.load(.acquire);
        if (run_id != 0) self.session.abort(run_id);
        while (self.worker != null and !self.finished.load(.acquire)) {
            const running = self.running_run.load(.acquire);
            if (running != 0) self.session.abort(running);
            @import("metacodes-base").util.time.sleepMs(10);
        }
        if (self.worker) |worker| worker.join();
        self.session.close() catch self.session.deferClose();
        if (self.worktree) |worktree| removeWorktree(self.arena.allocator(), worktree);
        self.route.deinit();
        const gpa = self.team.gpa;
        self.arena.deinit();
        gpa.destroy(self);
    }

    fn ignoreEvent(_: *anyopaque, _: u64, _: *const sdk.CoreEvent, _: []const u8) void {}

    fn noUi(_: *anyopaque, _: u64, _: *const sdk.UiRequest, _: std.mem.Allocator) abi_session.UiResult {
        return .unavailable;
    }

    fn keep(_: *anyopaque) void {}
};

fn git(a: std.mem.Allocator, repo_root: []const u8, args: []const []const u8, reason: *abi_session.Refusal) error{ OutOfMemory, WorktreeAddFailed }!void {
    const argv = @import("metacodes-base").util.controller_git.argvWith(a, .session_path, repo_root, args, .configured, .stay_out, null) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Aborted, error.GitFailed => return error.WorktreeAddFailed,
    };
    const out = process.capture(argv, a, .{ .timeout_ms = 30_000, .max_bytes = 64 * 1024, .inherit_env = true }) catch |err| {
        reason.set(@errorName(err));
        return error.WorktreeAddFailed;
    };
    if (out.exit_code == 0) return;
    reason.set(std.mem.trim(u8, out.stderr, " \t\r\n"));
    return error.WorktreeAddFailed;
}

fn removeWorktree(a: std.mem.Allocator, worktree: Member.Worktree) void {
    var ignored: abi_session.Refusal = .{};
    git(a, worktree.repo_root, &.{ "worktree", "remove", "--force", worktree.path }, &ignored) catch {};
    git(a, worktree.repo_root, &.{ "branch", "-d", worktree.branch }, &ignored) catch {};
}
