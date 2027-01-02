const std = @import("std");
const kg_startup = @import("metacodes-coding").kg.startup;
const KgClient = @import("metacodes-coding").kg.client.KgClient;
const Autostart = @import("metacodes-coding").kg.autostart.Autostart;
const memdir = @import("metacodes-guard").core.memory.memdir;
const jev_runtime = @import("metacodes-jev").runtime;
const Advisor = @import("metacodes-jev").advisor.Advisor;
const find_repo_root = @import("metacodes-base").util.path.findRepoRoot;
const AbortSignal = @import("metacodes-base").util.abort.AbortSignal;
const sync = @import("platform").sync;

pub const Options = struct {
    state_root: []const u8,
    workspace_root: []const u8,
    home: []const u8,
    identity: []const u8,
    service_executable: []const u8 = "",
};

pub const Attachment = struct {
    gpa: std.mem.Allocator,
    io_runtime: *std.Io.Threaded,
    state_root: []u8,
    projects_dir: []u8,
    startup: ?*kg_startup.Startup,
    client: ?KgClient = null,
    worker_mutex: sync.Mutex = .{},
    workers_requested: bool = false,
    worker_source: ?KgClient = null,
    summary: []u8 = &.{},
    ready: bool = false,
    memdir_abs: []u8 = &.{},
    jev: ?*jev_runtime.Runtime,
    autostart: ?*Autostart,

    pub fn attach(gpa: std.mem.Allocator, options: Options) !*Attachment {
        const self = try gpa.create(Attachment);
        errdefer gpa.destroy(self);
        const io_runtime = try gpa.create(std.Io.Threaded);
        errdefer gpa.destroy(io_runtime);
        io_runtime.* = @import("platform").signal.threadedIo(gpa, .{});
        errdefer io_runtime.deinit();
        const io = io_runtime.io();
        const state_root = try gpa.dupe(u8, options.state_root);
        errdefer gpa.free(state_root);
        const anchor = find_repo_root(gpa, options.workspace_root) catch try gpa.dupe(u8, options.workspace_root);
        defer gpa.free(anchor);
        const autostart = if (options.service_executable.len > 0) Autostart.createWithExecutable(gpa, state_root, options.service_executable) else null;
        errdefer if (autostart) |starter| starter.destroy();
        var opened = try kg_startup.open(gpa, .{
            .state_root = state_root,
            .anchor = anchor,
            .io = io,
            .autostart = if (autostart) |starter| starter.hook() else null,
        });
        gpa.free(opened.domain);
        errdefer {
            opened.client.deinit();
            gpa.free(opened.projects_dir);
        }
        const startup = try kg_startup.Startup.begin(gpa, opened.client, opened.projects_dir, options.identity);
        self.* = .{
            .gpa = gpa,
            .io_runtime = io_runtime,
            .state_root = state_root,
            .projects_dir = opened.projects_dir,
            .startup = startup,
            .jev = jev_runtime.load(gpa, io, options.home, state_root, false),
            .autostart = autostart,
        };
        self.memdir_abs = memoryDir(gpa, state_root, options.workspace_root);
        return self;
    }

    pub fn destroy(self: *Attachment) void {
        const gpa = self.gpa;
        if (self.startup) |startup| startup.cancelAndDestroy();
        if (self.worker_source) |*client| client.deinit();
        if (self.client) |*client| client.deinit();
        if (self.summary.len > 0) gpa.free(self.summary);
        if (self.memdir_abs.len > 0) gpa.free(self.memdir_abs);
        if (self.jev) |runtime| runtime.destroy(gpa);
        if (self.autostart) |starter| starter.destroy();
        gpa.free(self.projects_dir);
        gpa.free(self.state_root);
        self.io_runtime.deinit();
        gpa.destroy(self.io_runtime);
        gpa.destroy(self);
    }

    /// Whether the startup probe has not finished yet, so `settle` would block.
    pub fn starting(self: *const Attachment) bool {
        const startup = self.startup orelse return false;
        return !startup.settled();
    }

    pub fn settle(self: *Attachment) void {
        const startup = self.startup orelse return;
        self.worker_mutex.lock();
        defer self.worker_mutex.unlock();
        self.startup = null;
        const result = startup.finish();
        self.client = result.client;
        self.ready = self.client.?.ready;
        if (self.workers_requested) self.refreshWorkerSource();
        var outcome = result.outcome;
        self.summary = outcome.summary;
        outcome.summary = &.{};
        outcome.deinit(self.gpa, &self.client.?);
    }

    pub fn prepareWorkerClients(self: *Attachment) void {
        self.worker_mutex.lock();
        defer self.worker_mutex.unlock();
        self.workers_requested = true;
        if (self.startup == null) self.refreshWorkerSource();
    }

    fn refreshWorkerSource(self: *Attachment) void {
        if (self.worker_source) |*source| source.deinit();
        self.worker_source = null;
        const client = self.readyClient() orelse return;
        self.worker_source = client.cloneForThread(std.heap.c_allocator, self.state_root) catch null;
    }

    pub fn cloneForWorker(self: *Attachment, abort: *const AbortSignal) ?KgClient {
        while (!abort.isAborted()) : (sync.sleepMs(10)) {
            if (!self.worker_mutex.tryLock()) continue;
            defer self.worker_mutex.unlock();
            const source = if (self.startup) |startup| source: {
                if (!startup.settled()) continue;
                if (!startup.client.ready) return null;
                break :source &startup.client;
            } else if (self.worker_source) |*source| source else return null;
            return source.cloneForThread(std.heap.c_allocator, self.state_root) catch null;
        }
        return null;
    }

    pub fn memoryIndex(self: *Attachment, workspace_root: []const u8) []u8 {
        if (self.memdir_abs.len == 0) return &.{};
        return (memdir.readIndexTruncated(self.gpa, self.state_root, workspace_root) catch null) orelse &.{};
    }

    pub fn readyClient(self: *Attachment) ?*KgClient {
        const client = if (self.client) |*client| client else return null;
        return if (client.ready) client else null;
    }

    pub fn advisor(self: *Attachment) ?*Advisor {
        const runtime = self.jev orelse return null;
        return &runtime.advisor;
    }
};

fn memoryDir(gpa: std.mem.Allocator, state_root: []const u8, workspace_root: []const u8) []u8 {
    if (!memdir.isEnabled()) return &.{};
    return memdir.ensure(gpa, state_root, workspace_root) orelse &.{};
}

test "Attachment.attach: non-repo subdirectory keeps its own project anchor while repo subdirectory shares repo root" {
    const a = std.testing.allocator;
    const fs_mod = @import("metacodes-base").util.fs;
    var root_buf: [512]u8 = undefined;
    const root = fs_mod.testing.uniqueDir(&root_buf, "cc-zig-kg-attach-reporoot");
    defer fs_mod.testing.rmrfBestEffort(root);

    const state = try std.fmt.allocPrint(a, "{s}/state", .{root});
    defer a.free(state);
    const home = try std.fmt.allocPrint(a, "{s}/home", .{root});
    defer a.free(home);
    const plain = try std.fmt.allocPrint(a, "{s}/plain", .{root});
    defer a.free(plain);
    const plain_sub = try std.fmt.allocPrint(a, "{s}/plain/sub", .{root});
    defer a.free(plain_sub);
    const child_c_git = try std.fmt.allocPrint(a, "{s}/plain/sub/C/.git", .{root});
    defer a.free(child_c_git);
    const repo = try std.fmt.allocPrint(a, "{s}/repo", .{root});
    defer a.free(repo);
    const repo_git = try std.fmt.allocPrint(a, "{s}/repo/.git", .{root});
    defer a.free(repo_git);
    const repo_sub = try std.fmt.allocPrint(a, "{s}/repo/sub", .{root});
    defer a.free(repo_sub);
    for ([_][]const u8{ state, home, plain_sub, child_c_git, repo_git, repo_sub }) |dir| {
        try fs_mod.mkdirParents(dir);
    }

    const att_plain = try Attachment.attach(a, .{
        .state_root = state,
        .workspace_root = plain,
        .home = home,
        .identity = "0123456789abcdef01234567",
    });
    defer att_plain.destroy();

    const att_plain_sub = try Attachment.attach(a, .{
        .state_root = state,
        .workspace_root = plain_sub,
        .home = home,
        .identity = "0123456789abcdef01234568",
    });
    defer att_plain_sub.destroy();
    try std.testing.expect(!std.mem.eql(u8, att_plain.projects_dir, att_plain_sub.projects_dir));

    const att_repo = try Attachment.attach(a, .{
        .state_root = state,
        .workspace_root = repo,
        .home = home,
        .identity = "0123456789abcdef01234569",
    });
    defer att_repo.destroy();

    const att_repo_sub = try Attachment.attach(a, .{
        .state_root = state,
        .workspace_root = repo_sub,
        .home = home,
        .identity = "0123456789abcdef0123456a",
    });
    defer att_repo_sub.destroy();
    try std.testing.expectEqualStrings(att_repo.projects_dir, att_repo_sub.projects_dir);
}
