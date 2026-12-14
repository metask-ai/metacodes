const std = @import("std");
const sync = @import("platform").sync;
const startup = @import("startup.zig");
const DynRegistry = @import("../tools/dynamic.zig").DynRegistry;
const RESIDENT_MCP_SCHEMA_TOKEN_BUDGET = @import("../tools/dynamic.zig").RESIDENT_MCP_SCHEMA_TOKEN_BUDGET;
const McpClient = @import("client.zig").McpClient;
const mcp_config = @import("config.zig");
const mcp_session = @import("../core/mcp_session.zig");
const watch = @import("watch.zig");
const follow = @import("follow.zig");
const McpSession = @import("registry_bridge.zig").McpSession;
const AbortSignal = @import("metacodes-base").util.abort.AbortSignal;

const SharedClient = struct {
    gpa: std.mem.Allocator,
    refs: std.atomic.Value(usize) = .init(1),
    client: McpClient,

    fn create(gpa: std.mem.Allocator, client: McpClient) !*SharedClient {
        const self = try gpa.create(SharedClient);
        self.* = .{ .gpa = gpa, .client = client };
        return self;
    }

    fn retain(self: *SharedClient) void {
        _ = self.refs.fetchAdd(1, .monotonic);
    }

    fn release(self: *SharedClient, close_client: bool) void {
        if (self.refs.fetchSub(1, .acq_rel) != 1) return;
        if (close_client) self.client.close();
        self.gpa.destroy(self);
    }
};

const Connection = struct {
    gpa: std.mem.Allocator,
    refs: std.atomic.Value(usize) = .init(1),
    registry: DynRegistry,
    sessions: std.ArrayList(mcp_session.McpSessionEntry) = .empty,
    configuration_fingerprint: [32]u8,
    reuse_fingerprint: [32]u8,
    shared: *SharedClient,

    fn create(
        gpa: std.mem.Allocator,
        shared: *SharedClient,
        server: mcp_config.Server,
        tools_json: []const u8,
        configuration_fingerprint: [32]u8,
        reuse_fingerprint: [32]u8,
    ) !*Connection {
        const connection = try gpa.create(Connection);
        shared.retain();
        connection.* = .{
            .gpa = gpa,
            .registry = DynRegistry.init(gpa),
            .configuration_fingerprint = configuration_fingerprint,
            .reuse_fingerprint = reuse_fingerprint,
            .shared = shared,
        };
        errdefer connection.destroy(false);
        try connection.sessions.ensureUnusedCapacity(gpa, 1);
        const name = try gpa.dupe(u8, server.name);
        errdefer gpa.free(name);
        var session = McpSession.init(gpa, &shared.client);
        errdefer session.deinit();
        try session.registerToolsFromJsonFiltered(&connection.registry, name, tools_json, .{
            .enabled = server.enabled_tools,
            .disabled = server.disabled_tools,
            .http_param_headers = server.transport == .http,
        });
        connection.sessions.appendAssumeCapacity(.{ .name = name, .client = &shared.client, .session = session });
        return connection;
    }

    fn successor(predecessor: *Connection, server: mcp_config.Server, tools_json: []const u8) !*Connection {
        return create(predecessor.gpa, predecessor.shared, server, tools_json, predecessor.configuration_fingerprint, predecessor.reuse_fingerprint);
    }

    fn retain(self: *Connection) void {
        _ = self.refs.fetchAdd(1, .monotonic);
    }

    fn release(self: *Connection) void {
        if (self.refs.fetchSub(1, .acq_rel) == 1) self.destroy(true);
    }

    fn destroy(self: *Connection, close_client: bool) void {
        for (self.sessions.items) |*entry| {
            entry.session.deinit();
            self.gpa.free(entry.name);
        }
        self.sessions.deinit(self.gpa);
        self.registry.deinit();
        const shared = self.shared;
        self.gpa.destroy(self);
        shared.release(close_client);
    }
};

/// A connected server's tools listed again after it announced
/// `tools/list_changed`, on its own thread, over the same client.
const Relist = struct {
    gpa: std.mem.Allocator,
    predecessor: *Connection,
    server: mcp_config.Server,
    thread: ?std.Thread = null,
    outcome: Outcome = .pending,
    done: std.atomic.Value(bool) = .init(false),
    cancel: AbortSignal = AbortSignal.init(),

    const Outcome = union(enum) {
        pending,
        listed: []u8,
        failed: anyerror,
    };

    fn start(gpa: std.mem.Allocator, predecessor: *Connection, server: mcp_config.Server) !*Relist {
        const self = try gpa.create(Relist);
        self.* = .{ .gpa = gpa, .predecessor = predecessor, .server = server };
        predecessor.retain();
        self.client().tools_changed.store(false, .release);
        self.thread = @import("platform").thread.spawn(.full, run, .{self}) catch blk: {
            self.run();
            break :blk null;
        };
        return self;
    }

    fn client(self: *const Relist) *McpClient {
        return self.predecessor.sessions.items[0].client;
    }

    fn run(self: *Relist) void {
        self.outcome = if (self.client().listToolsWithin(&self.cancel, self.server.startup_timeout_ms)) |tools_json|
            .{ .listed = tools_json }
        else |err|
            .{ .failed = err };
        self.done.store(true, .release);
    }

    fn join(self: *Relist) void {
        if (self.thread) |thread| thread.join();
        self.thread = null;
    }

    fn destroy(self: *Relist) void {
        self.cancel.abort(.user_interrupt);
        self.join();
        switch (self.outcome) {
            .listed => |tools_json| self.client().allocator.free(tools_json),
            .pending, .failed => {},
        }
        self.predecessor.release();
        self.gpa.destroy(self);
    }
};

pub const Manager = struct {
    mutex: sync.Mutex = .{},
    current: ?*Servers = null,
    pending: ?*Servers = null,
    generation: u64 = 0,
    catalog: ?*const @import("../core/tool_catalog.zig").Catalog = null,

    pub fn deinit(self: *Manager) void {
        if (self.pending) |servers| servers.release();
        if (self.current) |servers| servers.release();
        self.* = .{};
    }

    pub fn connect(self: *Manager, gpa: std.mem.Allocator, inputs: startup.Startup.Inputs, command_name: []const u8, target: ?[]const u8) !*Servers {
        self.mutex.lock();
        defer self.mutex.unlock();
        try self.admit(gpa, inputs);
        return self.beginLocked(gpa, inputs, command_name, target, null);
    }

    /// The per-Run follow-up (`connect_configured` mode `auto`): what
    /// changed in the configuration or the stored logins since the last
    /// generation is applied as the CLI applies it between turns. A server
    /// added or changed inside `auto.working_roots` is not connected (an
    /// added one is `not_loaded`, a changed one keeps its connection); one
    /// outside them, one whose missing login is now stored, and one that
    /// announced `tools/list_changed` are (re)connected; a removed one is
    /// closed. Null when nothing changed: no generation, no work to wait for.
    pub fn connectAuto(self: *Manager, gpa: std.mem.Allocator, inputs: startup.Startup.Inputs, command_name: []const u8, auto: Auto) !?*Servers {
        self.mutex.lock();
        defer self.mutex.unlock();
        try self.admit(gpa, inputs);
        const previous = self.current orelse return try self.beginLocked(gpa, inputs, command_name, null, null);
        var scratch = std.heap.ArenaAllocator.init(gpa);
        defer scratch.deinit();
        const sa = scratch.allocator();
        const environment = try mcp_config.Environment.fromProcess(sa);
        const resolved = try mcp_config.load(sa, startup.Startup.loadInputs(inputs, environment));
        const plan = try decide(sa, previous, resolved.servers, auto, inputs.state_root);
        if (plan.empty()) return null;
        var connecting: std.ArrayList([]const u8) = .empty;
        var decisions = plan.decisions.iterator();
        while (decisions.next()) |entry| if (entry.value_ptr.* == .connect) try connecting.append(sa, entry.key_ptr.*);
        var selected = inputs;
        selected.select = .{ .only = connecting.items };
        const servers = try self.beginLocked(gpa, selected, command_name, null, &plan);
        self.publishReady();
        return servers;
    }

    fn admit(self: *Manager, gpa: std.mem.Allocator, inputs: startup.Startup.Inputs) !void {
        self.publishReady();
        if (self.pending != null) return error.Busy;
        if (self.current) |servers| {
            const root = try resolveRoot(gpa, inputs.workspace_root);
            defer gpa.free(root);
            if (!std.mem.eql(u8, root, servers.workspace_root)) return error.InvalidWorkspaceRoot;
        }
        if (self.generation == std.math.maxInt(u64)) return error.ResourceLimit;
    }

    fn beginLocked(self: *Manager, gpa: std.mem.Allocator, inputs: startup.Startup.Inputs, command_name: []const u8, target: ?[]const u8, plan: ?*const Plan) !*Servers {
        const servers = try Servers.beginFrom(gpa, inputs, command_name, self.current, target, plan);
        servers.catalog = self.catalog;
        self.generation += 1;
        servers.generation = self.generation;
        self.pending = servers;
        servers.retain();
        return servers;
    }

    pub fn latest(self: *Manager) ?*Servers {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.publishReady();
        const servers = self.pending orelse self.current orelse return null;
        servers.retain();
        return servers;
    }

    fn publishReady(self: *Manager) void {
        const servers = self.pending orelse return;
        if (!servers.settled()) return;
        servers.publish();
        if (self.current) |previous| previous.release();
        self.current = servers;
        self.pending = null;
    }
};

pub const Auto = struct {
    /// Absolute directories whose configuration files a model can write: the
    /// Session's workspace root, cwd and additional directories.
    working_roots: []const []const u8,
    /// How the user loads a server by hand (`/mcp reconnect`); the notice
    /// names it when given.
    reconnect_command: []const u8 = "",
};

const Plan = follow.Plan;

fn decide(arena: std.mem.Allocator, previous: *const Servers, servers: []const mcp_config.Server, auto: Auto, state_root: []const u8) !Plan {
    var known: std.ArrayList(follow.Known) = .empty;
    var names = previous.known.iterator();
    while (names.next()) |entry| {
        const name = entry.key_ptr.*;
        const connection = previous.findConnection(name);
        try known.append(arena, .{
            .name = name,
            .key = entry.value_ptr.*,
            .connected = connection != null,
            .status = previousStatus(previous, name),
            .login = previous.logins.get(name),
            .tools_changed = if (connection) |kept| kept.sessions.items[0].client.tools_changed.load(.acquire) else false,
        });
    }
    return follow.decide(arena, .{
        .known = known.items,
        .servers = servers,
        .working_roots = auto.working_roots,
        .reconnect_command = auto.reconnect_command,
        .state_root = state_root,
    });
}

fn previousStatus(previous: *const Servers, name: []const u8) ?startup.ServerStatus {
    for (previous.report.servers) |status| {
        if (std.mem.eql(u8, status.name, name)) return status;
    }
    return null;
}

fn notConnected(server: mcp_config.Server) startup.ServerStatus {
    return .{ .name = server.name, .origin = server.origin, .origin_path = server.origin_path, .state = .not_loaded, .detail = "not connected; reconnect this server explicitly" };
}

pub const Servers = struct {
    gpa: std.mem.Allocator,
    refs: std.atomic.Value(usize) = .init(1),
    generation: u64 = 0,
    arena: std.heap.ArenaAllocator,
    command_name: []const u8,
    workspace_root: []const u8 = "",
    cwd: []const u8 = "",
    status: startup.Status = .{},
    startup: *startup.Startup = undefined,
    publish_mutex: sync.Mutex = .{},
    registry: DynRegistry,
    catalog: ?*const @import("../core/tool_catalog.zig").Catalog = null,
    connections: std.ArrayList(*Connection) = .empty,
    sessions: std.ArrayList(mcp_session.McpSessionEntry) = .empty,
    sessions_view: []mcp_session.McpSessionEntry = &.{},
    report: startup.Report = .{},
    unavailable: []const mcp_session.McpUnavailable = &.{},
    events: std.ArrayList([]const u8) = .empty,
    reconnect: bool = false,
    /// Each configured server's configuration as this generation read it,
    /// and each HTTP server's stored login as last seen: what the next
    /// `connectAuto` compares against.
    known: std.StringHashMapUnmanaged(follow.Key) = .empty,
    logins: std.StringHashMapUnmanaged(watch.Observation) = .empty,
    held: std.StringHashMapUnmanaged(startup.ServerStatus) = .empty,
    relists: std.ArrayList(*Relist) = .empty,

    pub fn begin(gpa: std.mem.Allocator, inputs: startup.Startup.Inputs, command_name: []const u8) !*Servers {
        return beginFrom(gpa, inputs, command_name, null, null, null);
    }

    fn beginFrom(gpa: std.mem.Allocator, inputs: startup.Startup.Inputs, command_name: []const u8, previous: ?*const Servers, target: ?[]const u8, plan: ?*const Plan) !*Servers {
        const self = try gpa.create(Servers);
        errdefer gpa.destroy(self);
        self.* = .{
            .gpa = gpa,
            .arena = .init(gpa),
            .command_name = command_name,
            .registry = DynRegistry.init(gpa),
        };
        errdefer {
            for (self.connections.items) |connection| connection.release();
            self.connections.deinit(gpa);
            self.registry.deinit();
            self.arena.deinit();
        }
        self.command_name = try self.arena.allocator().dupe(u8, command_name);
        self.workspace_root = try resolveRoot(self.arena.allocator(), inputs.workspace_root);
        self.cwd = try resolveRoot(self.arena.allocator(), inputs.cwd);
        self.reconnect = previous != null;
        if (previous) |old| {
            const names = &self.registry.resident_mcp.names;
            try names.ensureTotalCapacity(gpa, old.registry.resident_mcp.names.count());
            var keys = old.registry.resident_mcp.names.keyIterator();
            while (keys.next()) |name| names.putAssumeCapacity(try gpa.dupe(u8, name.*), {});
        }
        const arena = self.arena.allocator();
        var stable_inputs = inputs;
        stable_inputs.workspace_root = self.workspace_root;
        stable_inputs.cwd = self.cwd;
        stable_inputs.state_root = try arena.dupe(u8, inputs.state_root);
        stable_inputs.home = try arena.dupe(u8, inputs.home);
        stable_inputs.codex_home = try arena.dupe(u8, inputs.codex_home);
        self.startup = try startup.Startup.prepare(arena, &self.status, stable_inputs);
        errdefer self.startup.cancelAndJoin();
        if (target) |name| {
            if (name.len == 0) return error.InvalidServer;
            const found = for (self.startup.jobs) |job| {
                if (std.mem.eql(u8, name, job.server.name)) break true;
            } else false;
            if (!found) return error.InvalidServer;
        }
        try self.connections.ensureTotalCapacity(gpa, self.startup.jobs.len);
        if (previous) |old| for (old.connections.items) |connection| {
            const name = connection.sessions.items[0].name;
            const remains = for (self.startup.jobs) |job| {
                if (std.mem.eql(u8, name, job.server.name)) break true;
            } else false;
            if (!remains) try self.events.append(self.arena.allocator(), try startup.removedEvent(self.arena.allocator(), name));
        };
        for (self.startup.jobs) |*job| {
            try self.known.put(arena, job.server.name, try follow.configKey(arena, job.server));
            if (follow.loginObservation(arena, job.server, stable_inputs.state_root)) |seen| try self.logins.put(arena, job.server.name, seen);
        }
        if (plan) |chosen| {
            for (chosen.events.items) |event| try self.events.append(arena, try arena.dupe(u8, event));
            for (self.startup.jobs) |*job| {
                switch (chosen.decisions.get(job.server.name) orelse follow.Decision{ .connect = .added }) {
                    .connect => continue,
                    .relist => {
                        try self.relists.ensureUnusedCapacity(gpa, 1);
                        self.relists.appendAssumeCapacity(try Relist.start(gpa, previous.?.findConnection(job.server.name).?, job.server));
                    },
                    .keep => if (previous.?.findConnection(job.server.name)) |connection| {
                        connection.retain();
                        self.connections.appendAssumeCapacity(connection);
                    } else {
                        const status = previousStatus(previous.?, job.server.name) orelse notConnected(job.server);
                        try self.hold(job.server, status.state, status.detail);
                    },
                    .not_loaded => |detail| try self.hold(job.server, .not_loaded, detail),
                }
                if (job.result != .kept) self.startup.connecting -= 1;
                job.result = .kept;
                job.state.store(.settled, .release);
            }
            self.startup.start();
            return self;
        }
        for (self.startup.jobs) |*job| {
            if (job.result == .kept) continue;
            if (previous) |old| {
                if (target == null or !std.mem.eql(u8, target.?, job.server.name)) {
                    const key = try reuseFingerprint(self.arena.allocator(), job, self.cwd);
                    for (old.connections.items) |connection| {
                        if (std.mem.eql(u8, job.server.name, connection.sessions.items[0].name) and std.mem.eql(u8, &key, &connection.reuse_fingerprint)) {
                            connection.retain();
                            self.connections.appendAssumeCapacity(connection);
                            job.result = .kept;
                            job.state.store(.settled, .release);
                            self.startup.connecting -= 1;
                            break;
                        }
                    }
                }
            }
            if (target) |name| {
                if (job.result != .kept and !std.mem.eql(u8, name, job.server.name)) {
                    job.result = .kept;
                    job.state.store(.settled, .release);
                    self.startup.connecting -= 1;
                }
            }
        }
        self.startup.start();
        return self;
    }

    pub fn deinit(self: *Servers) void {
        self.release();
    }

    pub fn retain(self: *Servers) void {
        _ = self.refs.fetchAdd(1, .monotonic);
    }

    pub fn release(self: *Servers) void {
        if (self.refs.fetchSub(1, .acq_rel) != 1) return;
        if (!self.isPublished()) self.startup.cancelAndJoin();
        for (self.relists.items) |relist| relist.destroy();
        self.relists.deinit(self.gpa);
        self.sessions.deinit(self.gpa);
        self.registry.deinit();
        for (self.connections.items) |connection| connection.release();
        self.connections.deinit(self.gpa);
        self.arena.deinit();
        const gpa = self.gpa;
        gpa.destroy(self);
    }

    pub fn isPublished(self: *const Servers) bool {
        return self.status.published.load(.acquire);
    }

    pub fn settled(self: *const Servers) bool {
        for (self.relists.items) |relist| if (!relist.done.load(.acquire)) return false;
        return self.startup.settled();
    }

    pub fn awaitReady(self: *Servers, abort: *const @import("metacodes-base").util.abort.AbortSignal) !void {
        while (!self.settled()) {
            try abort.throwIfAborted();
            sync.sleepMs(5);
        }
        try abort.throwIfAborted();
        self.publish();
        try abort.throwIfAborted();
    }

    pub fn connectionFingerprint(self: *const Servers, name: []const u8) ?[32]u8 {
        for (self.startup.jobs) |job| {
            if (std.mem.eql(u8, name, job.server.name))
                return configurationFingerprint(job.server.transport, if (job.launch) |launch| launch.cwd else self.cwd);
        }
        return null;
    }
    pub fn publish(self: *Servers) void {
        self.publish_mutex.lock();
        defer self.publish_mutex.unlock();
        if (self.isPublished()) return;
        self.startup.join();
        const a = self.arena.allocator();
        for (self.relists.items) |relist| {
            relist.join();
            const replaced: anyerror!*Connection = switch (relist.outcome) {
                .pending => unreachable,
                .listed => |tools_json| Connection.successor(relist.predecessor, relist.server, tools_json),
                .failed => |err| err,
            };
            if (replaced) |connection| {
                self.connections.appendAssumeCapacity(connection);
                if (std.fmt.allocPrint(a, "'{s}' changed its tools.", .{relist.server.name}) catch null) |event| self.events.append(a, event) catch {};
            } else |err| if (relist.client().isUsable()) {
                relist.predecessor.retain();
                self.connections.appendAssumeCapacity(relist.predecessor);
                if (std.fmt.allocPrint(a, "'{s}' announced changed tools but did not list them ({s}); its previous tools stay.", .{ relist.server.name, @errorName(err) }) catch null) |event| self.events.append(a, event) catch {};
            } else {
                const detail = std.fmt.allocPrint(a, "its connection broke while its changed tools were listed ({s}); reconnect this server explicitly", .{@errorName(err)}) catch "its connection broke while its changed tools were listed; reconnect this server explicitly";
                self.hold(relist.server, .failed, detail) catch {};
                if (std.fmt.allocPrint(a, "'{s}' announced changed tools but did not list them ({s}), and its connection could not be kept; its tools are gone.", .{ relist.server.name, @errorName(err) }) catch null) |event| self.events.append(a, event) catch {};
            }
        }
        var statuses = std.ArrayList(startup.ServerStatus).initCapacity(a, self.startup.jobs.len) catch null;
        const registrar = startup.Registrar{ .ctx = self, .register_fn = register };
        for (self.startup.jobs) |*job| {
            const connected = job.result == .connected;
            const status = switch (job.result) {
                .pending => unreachable,
                .kept => blk: {
                    const connection = self.findConnection(job.server.name) orelse break :blk self.held.get(job.server.name) orelse startup.ServerStatus{
                        .name = job.server.name,
                        .origin = job.server.origin,
                        .origin_path = job.server.origin_path,
                        .state = .not_loaded,
                        .detail = "not connected; reconnect this server explicitly",
                    };
                    const count = self.appendConnection(connection) catch |err| break :blk startup.ServerStatus{
                        .name = job.server.name,
                        .origin = job.server.origin,
                        .origin_path = job.server.origin_path,
                        .state = .failed,
                        .detail = @errorName(err),
                    };
                    break :blk startup.ServerStatus{ .name = job.server.name, .origin = job.server.origin, .origin_path = job.server.origin_path, .state = .connected, .tool_count = count, .protocol = connection.sessions.items[0].client.protocol_version };
                },
                .failed, .connected => startup.settleJob(a, job, self.command_name, registrar),
            };
            if (connected and status.state != .connected) _ = self.status.failed.fetchAdd(1, .release);
            if (statuses) |*list| list.appendAssumeCapacity(status);
            if (self.reconnect and job.result != .kept) {
                if (startup.serverEvent(a, status, self.command_name) catch null) |event| self.events.append(a, event) catch {};
            }
        }
        self.report = .{
            .servers = if (statuses) |list| list.items else &.{},
            .pending = self.startup.pending,
            .disabled = self.startup.disabled,
            .problems = self.startup.problems,
        };
        self.unavailable = startup.unavailableServers(a, self.report.servers);
        if (!self.reconnect) self.registry.makeMcpResident(RESIDENT_MCP_SCHEMA_TOKEN_BUDGET) catch |err| {
            @import("metacodes-base").util.log.warn("mcp", "configured MCP tools stay deferred: {s}", .{@errorName(err)});
        };
        self.sessions_view = self.sessions.items;
        self.status.published.store(true, .release);
    }

    fn register(raw: *anyopaque, server: mcp_config.Server, client: *McpClient, tools_json: []const u8) anyerror!usize {
        const self: *Servers = @ptrCast(@alignCast(raw));
        const job = for (self.startup.jobs) |*candidate| {
            if (std.mem.eql(u8, candidate.server.name, server.name)) break candidate;
        } else unreachable;
        const reuse_fingerprint = try reuseFingerprint(self.arena.allocator(), job, self.cwd);
        const shared = try SharedClient.create(self.gpa, client.*);
        defer shared.release(false);
        const connection = try Connection.create(
            self.gpa,
            shared,
            server,
            tools_json,
            configurationFingerprint(server.transport, if (job.launch) |launch| launch.cwd else self.cwd),
            reuse_fingerprint,
        );
        errdefer connection.destroy(false);
        const count = try self.appendConnection(connection);
        self.connections.appendAssumeCapacity(connection);
        return count;
    }

    fn hold(self: *Servers, server: mcp_config.Server, state: @FieldType(startup.ServerStatus, "state"), detail: []const u8) !void {
        const arena = self.arena.allocator();
        try self.held.put(arena, server.name, .{
            .name = server.name,
            .origin = server.origin,
            .origin_path = server.origin_path,
            .state = state,
            .detail = try arena.dupe(u8, detail),
        });
    }

    fn findConnection(self: *const Servers, name: []const u8) ?*Connection {
        for (self.connections.items) |connection|
            if (std.mem.eql(u8, name, connection.sessions.items[0].name)) return connection;
        return null;
    }

    fn appendConnection(self: *Servers, connection: *Connection) !usize {
        try self.sessions.ensureUnusedCapacity(self.gpa, 1);
        const entry = connection.sessions.items[0];
        errdefer _ = self.registry.retireMcpServer(entry.name);
        var index: usize = 0;
        while (connection.registry.entryAt(index)) |tool| : (index += 1) {
            if (self.catalog) |catalog| if (catalog.find(tool.name) != null) return error.ConfiguredToolNameConflict;
            try self.registry.registerMcpDefinitionBody(tool.definition(), tool.executor.result_body, tool.ctx_ptr, entry.name);
        }
        self.sessions.appendAssumeCapacity(entry);
        return entry.session.bindings.items.len;
    }
    pub fn writeDescription(self: *const Servers, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const mutable: *Servers = @constCast(self);
        mutable.publish_mutex.lock();
        defer mutable.publish_mutex.unlock();
        const snapshot = self.status.snapshot();
        try w.print("{{\"state\":\"{s}\",\"total\":{d},\"settled\":{d},\"failed\":{d},\"needs_auth\":{d},\"servers\":[", .{
            if (snapshot.published) "ready" else "connecting",
            snapshot.total,
            snapshot.settled,
            snapshot.failed,
            snapshot.needs_auth,
        });
        if (snapshot.published) {
            for (self.report.servers, 0..) |server, index| {
                if (index != 0) try w.writeByte(',');
                try writeServer(w, server.name, @tagName(server.origin), @tagName(server.state), server.detail, server.tool_count);
            }
        } else {
            var first = true;
            for (self.startup.jobs) |*job| {
                const done = job.isSettled();
                if (!first) try w.writeByte(',');
                first = false;
                if (!done) {
                    try writeServer(w, job.server.name, @tagName(job.server.origin), "connecting", "", 0);
                    continue;
                }
                switch (job.result) {
                    .kept => {
                        const connection = self.findConnection(job.server.name);
                        try writeServer(w, job.server.name, @tagName(job.server.origin), if (connection != null) "connected" else "not_loaded", "", if (connection) |kept| kept.sessions.items[0].session.bindings.items.len else 0);
                    },
                    .failed => |err| try writeServer(w, job.server.name, @tagName(job.server.origin), if (err == error.McpAuthRequired) "needs_auth" else "failed", startup.failureDetail(err, job), 0),
                    else => try writeServer(w, job.server.name, @tagName(job.server.origin), "connecting", "", 0),
                }
            }
        }
        try w.writeAll("],\"pending\":[");
        for (self.startup.pending, 0..) |pending, index| {
            if (index != 0) try w.writeByte(',');
            try w.writeAll("{\"name\":");
            try std.json.Stringify.value(pending.name, .{}, w);
            try w.print(",\"reason\":\"{s}\"}}", .{@tagName(pending.reason)});
        }
        try w.writeAll("],\"disabled\":");
        try std.json.Stringify.value(self.startup.disabled, .{}, w);
        try w.writeAll(",\"problems\":[");
        for (self.startup.problems, 0..) |problem, index| {
            if (index != 0) try w.writeByte(',');
            try w.writeAll("{\"server\":");
            try std.json.Stringify.value(problem.server, .{}, w);
            try w.writeAll(",\"message\":");
            try std.json.Stringify.value(problem.message, .{}, w);
            try w.writeByte('}');
        }
        try w.writeAll("]}");
    }

    fn writeServer(w: *std.Io.Writer, name: []const u8, origin: []const u8, state: []const u8, detail: []const u8, tool_count: usize) std.Io.Writer.Error!void {
        try w.writeAll("{\"name\":");
        try std.json.Stringify.value(name, .{}, w);
        try w.print(",\"origin\":\"{s}\",\"state\":\"{s}\",\"detail\":", .{ origin, state });
        try std.json.Stringify.value(detail, .{}, w);
        try w.print(",\"tool_count\":{d}}}", .{tool_count});
    }
};

fn reuseFingerprint(arena: std.mem.Allocator, job: *const startup.Job, cwd: []const u8) ![32]u8 {
    const encoded = try std.json.Stringify.valueAlloc(arena, .{ .server = job.server, .environment = if (job.launch) |launch| launch.env else &.{}, .headers = job.http_headers, .cwd = cwd }, .{});
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(encoded, &digest, .{});
    return digest;
}

pub fn resolveRoot(gpa: std.mem.Allocator, root: []const u8) ![]u8 {
    const input = try gpa.dupeZ(u8, root);
    defer gpa.free(input);
    var buffer: [std.fs.max_path_bytes + 1]u8 = undefined;
    const resolved = @import("platform").fs.realpath(input.ptr, &buffer) orelse return error.InvalidWorkspaceRoot;
    return gpa.dupe(u8, std.mem.span(resolved));
}

pub fn configurationFingerprint(transport: mcp_config.Transport, cwd: []const u8) [32]u8 {
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    hash.update("metacodes-configured-mcp-connection-v1\x00");
    hashPart(&hash, @tagName(transport));
    switch (transport) {
        .stdio => |stdio| {
            hashPart(&hash, stdio.command);
            for (stdio.args) |arg| hashPart(&hash, arg);
            hashPart(&hash, cwd);
        },
        .http => |http| hashPart(&hash, http.url),
    }
    var digest: [32]u8 = undefined;
    hash.final(&digest);
    return digest;
}

fn hashPart(hash: *std.crypto.hash.sha2.Sha256, value: []const u8) void {
    var size: [8]u8 = undefined;
    std.mem.writeInt(u64, &size, value.len, .little);
    hash.update(&size);
    hash.update(value);
}

test "configured MCP connection fingerprint binds the endpoint without headers" {
    var transport: mcp_config.Transport = .{ .http = .{ .url = "https://mcp.example/one", .headers = &.{}, .bearer_token_env_var = null, .env_headers = &.{}, .wire = .streamable } };
    const first = configurationFingerprint(transport, "/workspace");
    transport.http.headers = &.{.{ .name = "Authorization", .value = "replacement" }};
    try std.testing.expectEqualSlices(u8, &first, &configurationFingerprint(transport, "/other"));
    transport.http.url = "https://mcp.example/two";
    try std.testing.expect(!std.mem.eql(u8, &first, &configurationFingerprint(transport, "/workspace")));
}

const RelistCycle = struct {
    manager: Manager = .{},
    inputs: startup.Startup.Inputs,
    abort: AbortSignal = AbortSignal.init(),

    fn begin(self: *RelistCycle, gpa: std.mem.Allocator) !*Servers {
        return (try self.manager.connectAuto(gpa, self.inputs, "metacodes", .{ .working_roots = &.{} })) orelse error.NothingToConnect;
    }

    fn settle(self: *RelistCycle, servers: *Servers) !void {
        defer servers.release();
        try servers.awaitReady(&self.abort);
        self.manager.latest().?.release();
    }
};

fn answers(servers: *const Servers, tool: []const u8, arguments: []const u8, expected: []const u8) !bool {
    const client = servers.sessions_view[0].client;
    const reply = try client.callTool(tool, arguments);
    defer client.allocator.free(reply);
    return std.mem.indexOf(u8, reply, expected) != null;
}

test "configured MCP re-lists free each replaced tool registry with its generation" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const grow = "tests/_harness/mock_mcp_grow_server.py";
    if (std.c.access(grow, 1) != 0) return error.SkipZigTest;
    var debug: std.heap.DebugAllocator(.{ .enable_memory_limit = true }) = .init;
    defer std.testing.expect(debug.deinit() == .ok) catch @panic("leak");
    const gpa = debug.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    var cwd_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const cwd = @import("platform").fs.getCwd(&cwd_buffer) orelse return error.NoCwd;
    const config = try std.fmt.allocPrint(std.testing.allocator, "{{\"mcpServers\":{{\"g\":{{\"command\":\"{s}/{s}\"}}}}}}", .{ cwd, grow });
    defer std.testing.allocator.free(config);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "config.json", .data = config });

    var cycle = RelistCycle{ .inputs = .{
        .io = std.testing.io,
        .state_root = root,
        .home = root,
        .cwd = root,
        .workspace_root = root,
        .codex_home = root,
        .server_logs = false,
    } };
    defer cycle.manager.deinit();
    try cycle.settle(try cycle.begin(gpa));

    var live: [8]usize = undefined;
    for (&live) |*bytes| {
        bytes.* = debug.total_requested_bytes;
        const replaced = cycle.manager.latest().?;
        defer replaced.release();
        try std.testing.expect(try answers(replaced, "grow", "{}", "grown"));
        const pending = try cycle.begin(gpa);
        try std.testing.expect(replaced.connections.items[0].registry.find("mcp__g__echo") != null);
        try std.testing.expect(try answers(replaced, "echo", "{\"message\":\"before the new list\"}", "before the new list"));
        try cycle.settle(pending);
        const current = cycle.manager.latest().?;
        defer current.release();
        try std.testing.expect(current != replaced);
        try std.testing.expect(current.connections.items[0].registry.find("mcp__g__grown") != null);
    }
    const growth = live[live.len - 1] -| live[1];
    if (growth > 2048) {
        std.debug.print("live bytes after each re-list: {any}\n", .{live});
        return error.TestUnexpectedResult;
    }
}
