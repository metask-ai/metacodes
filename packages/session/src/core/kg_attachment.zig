const std = @import("std");
const kg_startup = @import("metacodes-coding").kg.startup;
const KgClient = @import("metacodes-coding").kg.client.KgClient;
const memdir = @import("metacodes-guard").core.memory.memdir;
const jev_runtime = @import("metacodes-jev").runtime;
const Advisor = @import("metacodes-jev").advisor.Advisor;
const find_repo_root = @import("metacodes-base").util.path.findRepoRoot;

pub const Options = struct {
    state_root: []const u8,
    workspace_root: []const u8,
    home: []const u8,
    identity: []const u8,
};

pub const Attachment = struct {
    gpa: std.mem.Allocator,
    io_runtime: *std.Io.Threaded,
    state_root: []u8,
    projects_dir: []u8,
    startup: ?*kg_startup.Startup,
    client: ?KgClient = null,
    summary: []u8 = &.{},
    ready: bool = false,
    user_context: ?[]u8 = null,
    user_context_built: bool = false,
    memdir_abs: []u8 = &.{},
    jev: ?*jev_runtime.Runtime,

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
        var opened = try kg_startup.open(gpa, .{
            .state_root = state_root,
            .anchor = anchor,
            .io = io,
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
        };
        self.memdir_abs = memoryDir(gpa, state_root, options.workspace_root);
        return self;
    }

    pub fn destroy(self: *Attachment) void {
        const gpa = self.gpa;
        if (self.startup) |startup| startup.cancelAndDestroy();
        if (self.client) |*client| client.deinit();
        if (self.summary.len > 0) gpa.free(self.summary);
        if (self.user_context) |text| gpa.free(text);
        if (self.memdir_abs.len > 0) gpa.free(self.memdir_abs);
        if (self.jev) |runtime| runtime.destroy(gpa);
        gpa.free(self.projects_dir);
        gpa.free(self.state_root);
        self.io_runtime.deinit();
        gpa.destroy(self.io_runtime);
        gpa.destroy(self);
    }

    pub fn settle(self: *Attachment) void {
        const startup = self.startup orelse return;
        self.startup = null;
        const result = startup.finish();
        self.client = result.client;
        self.ready = self.client.?.ready;
        var outcome = result.outcome;
        self.summary = outcome.summary;
        outcome.summary = &.{};
        outcome.deinit(self.gpa, &self.client.?);
    }

    pub fn firstUserContext(self: *Attachment, workspace_root: []const u8) ?[]const u8 {
        if (self.user_context_built) return self.user_context;
        self.user_context_built = true;
        const memory_index: []u8 = if (self.memdir_abs.len == 0) &.{} else (memdir.readIndexTruncated(self.gpa, self.state_root, workspace_root) catch null) orelse &.{};
        defer if (memory_index.len > 0) self.gpa.free(memory_index);
        if (self.summary.len == 0 and memory_index.len == 0) return null;
        self.user_context = @import("metacodes-coding").core.memory.user_context.build(self.gpa, .{
            .auto_mem = memory_index,
            .kg_summary = self.summary,
        }) catch null;
        return self.user_context;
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
