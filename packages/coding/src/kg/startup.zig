const std = @import("std");
const kg_client = @import("client.zig");
const inject = @import("inject.zig");
const AbortSignal = @import("metacodes-base").util.abort.AbortSignal;

const KgClient = kg_client.KgClient;
const FrontierRow = kg_client.FrontierRow;

pub const INBOX_MIRROR_LIMIT: usize = 50;

pub const OpenOptions = struct {
    state_root: []const u8,
    anchor: []const u8,
    io: std.Io,
    autostart: ?KgClient.Autostart = null,
};

pub const Opened = struct {
    client: KgClient,
    projects_dir: []u8,
    domain: []u8,

    pub fn deinit(self: *Opened, gpa: std.mem.Allocator) void {
        self.client.deinit();
        gpa.free(self.projects_dir);
        gpa.free(self.domain);
        self.* = undefined;
    }
};

pub fn open(gpa: std.mem.Allocator, options: OpenOptions) !Opened {
    if (options.state_root.len == 0 or options.anchor.len == 0) return error.KgUnconfigured;
    const domain_override_owned = try @import("platform").paths.envUtf8(gpa, "METACODES_KG_DOMAIN");
    defer if (domain_override_owned) |value| gpa.free(value);
    const domain_override: ?[]const u8 = domain_override_owned;
    const domain = try @import("project.zig").domain(gpa, options.anchor, domain_override);
    errdefer gpa.free(domain);
    const projects_dir = try @import("project.zig").projectsDir(gpa, options.state_root, options.anchor);
    errdefer gpa.free(projects_dir);
    makeProjectsDir(gpa, options.state_root, projects_dir);
    const client = try KgClient.init(gpa, .{
        .state_root = options.state_root,
        .domain = domain,
        .io = options.io,
        .autostart = options.autostart,
    });
    return .{ .client = client, .projects_dir = projects_dir, .domain = domain };
}

fn makeProjectsDir(gpa: std.mem.Allocator, state_root: []const u8, projects_dir: []const u8) void {
    const pfs = @import("platform").fs;
    @import("metacodes-base").util.fs.mkdirParents(state_root) catch return;
    const parent = std.fs.path.dirname(projects_dir) orelse return;
    for ([_][]const u8{ parent, projects_dir }) |dir| {
        const dz = gpa.dupeZ(u8, dir) catch return;
        defer gpa.free(dz);
        _ = pfs.mkdir(dz, 0o700);
    }
}

pub const Outcome = struct {
    summary: []u8 = &.{},
    inbox_rows: []FrontierRow = &.{},

    pub fn deinit(self: *Outcome, gpa: std.mem.Allocator, kg: *KgClient) void {
        if (self.summary.len > 0) gpa.free(self.summary);
        freeRows(kg, self.inbox_rows);
        self.* = .{};
    }
};

pub fn freeRows(kg: *KgClient, rows: []FrontierRow) void {
    if (rows.len == 0) return;
    for (rows) |*row| row.deinit(kg.allocator);
    kg.allocator.free(rows);
}

pub fn prepare(gpa: std.mem.Allocator, client: *KgClient, projects_dir: []const u8, identity: []const u8) Outcome {
    client.ensureReady();
    if (!client.ready) return .{};
    return .{
        .summary = inject.buildSummaryForAgent(gpa, client, projects_dir, identity) orelse &.{},
        .inbox_rows = readInboxFrontier(gpa, client, projects_dir),
    };
}

pub fn readInboxFrontier(gpa: std.mem.Allocator, kg: *KgClient, projects_dir: []const u8) []FrontierRow {
    const inbox = inject.readIdPointer(gpa, projects_dir, "kg_inbox") orelse return &.{};
    return kg.frontier(inbox, INBOX_MIRROR_LIMIT) catch &.{};
}

pub const Startup = struct {
    gpa: std.mem.Allocator,
    client: KgClient,
    projects_dir: []u8,
    identity: []u8,
    cancel: AbortSignal = AbortSignal.init(),
    outcome: Outcome = .{},
    done: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,

    pub const Result = struct { client: KgClient, outcome: Outcome };

    pub fn begin(gpa: std.mem.Allocator, client: KgClient, projects_dir: []const u8, identity: []const u8) !*Startup {
        const self = try gpa.create(Startup);
        errdefer gpa.destroy(self);
        const dir = try gpa.dupe(u8, projects_dir);
        errdefer gpa.free(dir);
        const id = try gpa.dupe(u8, identity);
        errdefer gpa.free(id);
        self.* = .{ .gpa = gpa, .client = client, .projects_dir = dir, .identity = id };
        self.thread = try @import("platform").thread.spawn(.full, run, .{self});
        return self;
    }

    fn run(self: *Startup) void {
        self.client.setAbort(&self.cancel);
        self.outcome = prepare(self.gpa, &self.client, self.projects_dir, self.identity);
        self.client.setAbort(null);
        self.done.store(true, .release);
    }

    pub fn settled(self: *const Startup) bool {
        return self.done.load(.acquire);
    }

    pub fn finish(self: *Startup) Result {
        self.join();
        const result: Result = .{ .client = self.client, .outcome = self.outcome };
        self.release();
        return result;
    }

    pub fn cancelAndDestroy(self: *Startup) void {
        self.cancel.abort(.user_interrupt);
        self.join();
        self.outcome.deinit(self.gpa, &self.client);
        self.client.deinit();
        self.release();
    }

    fn join(self: *Startup) void {
        if (self.thread) |thread| thread.join();
        self.thread = null;
    }

    fn release(self: *Startup) void {
        const gpa = self.gpa;
        gpa.free(self.projects_dir);
        gpa.free(self.identity);
        gpa.destroy(self);
    }
};
