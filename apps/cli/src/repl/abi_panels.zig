const std = @import("std");
const sdk = @import("agentcore-sdk");
const foreground = @import("foreground.zig");
const agent_panel = @import("agent_panel.zig");
const task_panel = @import("task_panel.zig");
const sync = @import("platform").sync;
const transcript = @import("../transcript.zig");
const mcp_status = @import("../mcp_status.zig");
const transcript_viewer = @import("transcript_viewer.zig");
const Theme = @import("tui/theme.zig").Theme;

pub const Job = sdk.protocol.AgentJob;
pub const Task = task_panel.Task;

pub const Source = struct {
    ctx: *anyopaque,
    agents: *const fn (ctx: *anyopaque, gpa: std.mem.Allocator) ?agent_panel.Snapshot,
    tasks: *const fn (ctx: *anyopaque, gpa: std.mem.Allocator) ?task_panel.Snapshot,
    agent_output: *const fn (ctx: *anyopaque, gpa: std.mem.Allocator, id: []const u8) ?[]u8,
    cancel_running_agents: *const fn (ctx: *anyopaque) void,
    stop_agent: *const fn (ctx: *anyopaque, gpa: std.mem.Allocator, index: usize) ?[]u8,
    kill_background: *const fn (ctx: *anyopaque) usize,
    transcript_lines: *const fn (ctx: *anyopaque, gpa: std.mem.Allocator, theme: Theme) ?[][]u8,
    mcp_progress: *const fn (ctx: *anyopaque) ?McpProgress,
};

pub const McpProgress = struct {
    total: u32,
    settled: u32,
    failed: u32,
    needs_auth: u32,
    ready: bool,
};

pub const max_output_bytes: u32 = 16384;

const main_prefix = "main-session-";

pub const Panels = struct {
    gpa: std.mem.Allocator,
    frontend: *foreground.Frontend,
    mutex: sync.Mutex = .{},
    fixture: std.heap.ArenaAllocator,
    fixture_jobs: std.ArrayList(Job) = .empty,
    fixture_tasks: std.ArrayList(Task) = .empty,
    fixture_output: ?[]const u8 = null,
    fixture_messages: std.ArrayList(transcript.Message) = .empty,
    mcp: ?mcp_status.Client = null,

    pub fn init(gpa: std.mem.Allocator, frontend: *foreground.Frontend) Panels {
        return .{ .gpa = gpa, .frontend = frontend, .fixture = .init(gpa) };
    }

    pub fn deinit(self: *Panels) void {
        self.fixture.deinit();
        self.* = undefined;
    }

    pub fn source(self: *Panels) Source {
        return .{
            .ctx = self,
            .agents = agents,
            .tasks = tasks,
            .agent_output = agentOutput,
            .cancel_running_agents = cancelRunningAgents,
            .stop_agent = stop,
            .kill_background = killBackground,
            .transcript_lines = transcriptLines,
            .mcp_progress = mcpProgress,
        };
    }

    pub fn addFixtureJob(self: *Panels, job: Job) error{OutOfMemory}!void {
        self.lock();
        defer self.unlock();
        const a = self.fixture.allocator();
        var owned = job;
        var id_buf: [32]u8 = undefined;
        const id = std.fmt.bufPrint(&id_buf, "fixture-{d}", .{self.fixture_jobs.items.len}) catch unreachable;
        owned.id = try a.dupe(u8, id);
        owned.description = try a.dupe(u8, job.description);
        owned.agent_type = try a.dupe(u8, job.agent_type);
        owned.current_tool = if (job.current_tool) |t| try a.dupe(u8, t) else null;
        owned.current_tool_input = if (job.current_tool_input) |t| try a.dupe(u8, t) else null;
        try self.fixture_jobs.append(a, owned);
    }

    pub fn setFixtureOutput(self: *Panels, output: []const u8) error{OutOfMemory}!void {
        self.lock();
        defer self.unlock();
        self.fixture_output = try self.fixture.allocator().dupe(u8, output);
    }

    pub fn addFixtureTask(self: *Panels, subject: []const u8, status: @FieldType(Task, "status"), now_ms: i64) error{OutOfMemory}!void {
        self.lock();
        defer self.unlock();
        const a = self.fixture.allocator();
        const id = try std.fmt.allocPrint(a, "fixture-{d}", .{self.fixture_tasks.items.len});
        const text = try a.dupe(u8, subject);
        try self.fixture_tasks.append(a, .{
            .id = id,
            .subject = text,
            .active_form = text,
            .status = status,
            .completed_ms = if (status == .completed) now_ms else 0,
            .claim_seq = self.fixture_tasks.items.len,
        });
    }

    pub fn addFixtureMessage(self: *Panels, role: @FieldType(transcript.Message, "role"), text: []const u8) error{OutOfMemory}!void {
        self.lock();
        defer self.unlock();
        const a = self.fixture.allocator();
        const blocks = try a.alloc(transcript.Block, 1);
        blocks[0] = .{ .text = .{ .text = try a.dupe(u8, text), .host_injected = false } };
        try self.fixture_messages.append(a, .{ .index = self.fixture_messages.items.len, .role = role, .origin = .participant, .blocks = blocks });
    }

    pub fn clearFixtureJobs(self: *Panels) void {
        self.lock();
        defer self.unlock();
        self.fixture_jobs = .empty;
        self.fixture_output = null;
    }

    fn stop(ctx: *anyopaque, gpa: std.mem.Allocator, index: usize) ?[]u8 {
        const self: *Panels = @ptrCast(@alignCast(ctx));
        var snapshot = agents(self, gpa) orelse return null;
        defer snapshot.deinit();
        if (index >= snapshot.jobs.len) return null;
        const job = snapshot.jobs[index];
        if (std.mem.startsWith(u8, job.id, main_prefix)) return null;
        if (!self.isFixture(job.id)) self.frontend.session().cancelJob(gpa, "agent", job.id) catch return null;
        return gpa.dupe(u8, job.description) catch null;
    }

    fn isFixture(self: *Panels, id: []const u8) bool {
        self.lock();
        defer self.unlock();
        for (self.fixture_jobs.items) |job| if (std.mem.eql(u8, job.id, id)) return true;
        return false;
    }

    fn agents(ctx: *anyopaque, gpa: std.mem.Allocator) ?agent_panel.Snapshot {
        const self: *Panels = @ptrCast(@alignCast(ctx));
        var snapshot = self.frontend.agentSnapshot(gpa) catch return null;
        self.lock();
        defer self.unlock();
        const mains = self.frontend.backgroundCount();
        if (self.fixture_jobs.items.len == 0 and mains == 0) return snapshot;
        const a = snapshot.arena.allocator();
        const merged = a.alloc(Job, mains + snapshot.jobs.len + self.fixture_jobs.items.len) catch {
            snapshot.deinit();
            return null;
        };
        for (merged[0..mains], 0..) |*slot, index| slot.* = mainJob(a, self.frontend.backgroundMain(index), index) catch {
            snapshot.deinit();
            return null;
        };
        @memcpy(merged[mains..][0..snapshot.jobs.len], snapshot.jobs);
        for (self.fixture_jobs.items, merged[mains + snapshot.jobs.len ..]) |job, *slot| slot.* = copyJob(a, job) catch {
            snapshot.deinit();
            return null;
        };
        snapshot.jobs = merged;
        return snapshot;
    }

    fn tasks(ctx: *anyopaque, gpa: std.mem.Allocator) ?task_panel.Snapshot {
        const self: *Panels = @ptrCast(@alignCast(ctx));
        var snapshot = task_panel.Snapshot.read(gpa, self.frontend.session()) catch return null;
        self.lock();
        defer self.unlock();
        if (self.fixture_tasks.items.len == 0) return snapshot;
        const a = snapshot.arena.allocator();
        const merged = a.alloc(Task, snapshot.tasks.len + self.fixture_tasks.items.len) catch {
            snapshot.deinit();
            return null;
        };
        @memcpy(merged[0..snapshot.tasks.len], snapshot.tasks);
        for (self.fixture_tasks.items, merged[snapshot.tasks.len..]) |task, *slot| slot.* = .{
            .id = a.dupe(u8, task.id) catch return fail(&snapshot),
            .subject = a.dupe(u8, task.subject) catch return fail(&snapshot),
            .active_form = if (task.active_form) |t| a.dupe(u8, t) catch return fail(&snapshot) else null,
            .status = task.status,
            .completed_ms = task.completed_ms,
            .claim_seq = task.claim_seq,
        };
        snapshot.tasks = merged;
        return snapshot;
    }

    fn fail(snapshot: *task_panel.Snapshot) ?task_panel.Snapshot {
        snapshot.deinit();
        return null;
    }

    fn agentOutput(ctx: *anyopaque, gpa: std.mem.Allocator, id: []const u8) ?[]u8 {
        const self: *Panels = @ptrCast(@alignCast(ctx));
        if (std.mem.startsWith(u8, id, main_prefix)) return null;
        if (self.isFixture(id)) {
            self.lock();
            defer self.unlock();
            const first = self.fixture_jobs.items.len > 0 and std.mem.eql(u8, self.fixture_jobs.items[0].id, id);
            const output = if (first) self.fixture_output orelse return null else return null;
            return gpa.dupe(u8, output) catch null;
        }
        const bytes = self.frontend.session().describeJob(gpa, "agent", id, max_output_bytes) catch return null;
        defer gpa.free(bytes);
        const parsed = std.json.parseFromSlice(struct { output: struct { tail: []const u8 } }, gpa, bytes, .{
            .ignore_unknown_fields = true,
        }) catch return null;
        defer parsed.deinit();
        if (parsed.value.output.tail.len == 0) return null;
        return gpa.dupe(u8, parsed.value.output.tail) catch null;
    }

    fn cancelRunningAgents(ctx: *anyopaque) void {
        const self: *Panels = @ptrCast(@alignCast(ctx));
        var snapshot = self.frontend.agentSnapshot(self.gpa) catch return;
        defer snapshot.deinit();
        for (snapshot.jobs) |job| {
            if (job.status != .running or job.foreground) continue;
            self.frontend.session().cancelJob(self.gpa, "agent", job.id) catch {};
        }
    }

    fn mcpProgress(ctx: *anyopaque) ?McpProgress {
        const self: *Panels = @ptrCast(@alignCast(ctx));
        self.lock();
        defer self.unlock();
        const client = if (self.mcp) |*client| client else return null;
        var status = client.read(self.gpa) catch return null;
        defer status.deinit();
        const configured = status.configured;
        return .{
            .total = @intCast(@min(configured.total, std.math.maxInt(u32))),
            .settled = @intCast(@min(configured.settled, std.math.maxInt(u32))),
            .failed = @intCast(@min(configured.failed, std.math.maxInt(u32))),
            .needs_auth = @intCast(@min(configured.needs_auth, std.math.maxInt(u32))),
            .ready = status.ready(),
        };
    }

    fn transcriptLines(ctx: *anyopaque, gpa: std.mem.Allocator, theme: Theme) ?[][]u8 {
        const self: *Panels = @ptrCast(@alignCast(ctx));
        const session = self.frontend.session();
        var stored = transcript.Snapshot.read(gpa, session.api, session.runtime, session.workspace_root, session.session_id, 1000) catch null;
        defer if (stored) |*snapshot| snapshot.deinit();
        const saved: []const transcript.Message = if (stored) |snapshot| snapshot.messages else &.{};
        self.lock();
        defer self.unlock();
        const messages = std.mem.concat(gpa, transcript.Message, &.{ saved, self.fixture_messages.items }) catch return null;
        defer gpa.free(messages);
        return transcript_viewer.renderMessagesToLines(gpa, messages, theme) catch null;
    }

    fn killBackground(ctx: *anyopaque) usize {
        const self: *Panels = @ptrCast(@alignCast(ctx));
        const session = self.frontend.session();
        const bytes = session.readJobs(self.gpa) catch return 0;
        defer self.gpa.free(bytes);
        const parsed = std.json.parseFromSlice(struct { shell: []const struct { id: []const u8, status: []const u8 } = &.{} }, self.gpa, bytes, .{
            .ignore_unknown_fields = true,
        }) catch return 0;
        defer parsed.deinit();
        var killed: usize = 0;
        for (parsed.value.shell) |job| {
            if (!std.mem.eql(u8, job.status, "running")) continue;
            session.cancelJob(self.gpa, "shell", job.id) catch continue;
            killed += 1;
        }
        return killed;
    }

    fn mainJob(a: std.mem.Allocator, main: foreground.Main, index: usize) error{OutOfMemory}!Job {
        return .{
            .kind = "agent",
            .id = try std.fmt.allocPrint(a, "{s}{d}", .{ main_prefix, index }),
            .status = switch (main.state) {
                .running => .running,
                .completed => .done,
                .failed => .failed,
            },
            .description = try a.dupe(u8, if (main.label.len > 0) main.label else "main session"),
            .agent_type = "main",
            .foreground = false,
            .turns = 0,
            .tool_calls = 0,
            .tokens = 0,
            .started_ms = main.started_ms,
        };
    }

    fn copyJob(a: std.mem.Allocator, job: Job) error{OutOfMemory}!Job {
        var copy = job;
        copy.id = try a.dupe(u8, job.id);
        copy.description = try a.dupe(u8, job.description);
        copy.agent_type = try a.dupe(u8, job.agent_type);
        copy.current_tool = if (job.current_tool) |t| try a.dupe(u8, t) else null;
        copy.current_tool_input = if (job.current_tool_input) |t| try a.dupe(u8, t) else null;
        return copy;
    }

    fn lock(self: *Panels) void {
        _ = self.mutex.lock();
    }

    fn unlock(self: *Panels) void {
        _ = self.mutex.unlock();
    }
};
