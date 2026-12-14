const std = @import("std");
const sdk = @import("agentcore-sdk");
const pfs = @import("platform").fs;
const source_policy = @import("metacodes-base").app.skill_sources;
const wire = sdk.types;

pub const Reason = struct {
    buffer: [256]u8 = undefined,
    len: usize = 0,

    pub fn text(self: *const Reason) []const u8 {
        return self.buffer[0..self.len];
    }
};

pub const Inputs = struct {
    workspace_root: []const u8,
    workspace_home: []const u8,
    cwd: []const u8,
    repo_root: []const u8,
    state_root: []const u8,
    codex_home: []const u8 = "",
    additional_dirs: []const []const u8 = &.{},
    plugin_sources: []const source_policy.Source = &.{},
};

pub const Skill = struct {
    skill_id: []const u8,
    invocation_name: []const u8,
    user_invocable: bool,
};

pub const Catalog = struct {
    api: sdk.Api,
    arena: std.heap.ArenaAllocator,
    handle: ?*wire.SkillCatalogHandle,
    revision: []const u8,
    skills: []const Skill,
    grants: []wire.BytesViewV1,
    states: []u32,
    policy: wire.SkillPolicyV1,
    version: u64 = 1,

    pub fn resolve(gpa: std.mem.Allocator, api: sdk.Api, runtime: *wire.RuntimeHandle, inputs: Inputs, overrides: anytype) error{OutOfMemory}!*Catalog {
        const self = try gpa.create(Catalog);
        errdefer gpa.destroy(self);
        self.* = .{
            .api = api,
            .arena = .init(gpa),
            .handle = null,
            .revision = "",
            .skills = &.{},
            .grants = &.{},
            .states = &.{},
            .policy = std.mem.zeroes(wire.SkillPolicyV1),
        };
        errdefer self.arena.deinit();
        self.policy.struct_size = @sizeOf(wire.SkillPolicyV1);
        const a = self.arena.allocator();

        var query = std.mem.zeroes(wire.SkillCatalogQueryV1);
        query.struct_size = @sizeOf(wire.SkillCatalogQueryV1);
        query.workspace_root = sdk.bytesView(inputs.workspace_root);
        query.workspace_home = sdk.bytesView(inputs.workspace_home);
        const sources = try additionalSources(a, inputs, &query);
        if (sources.len > 0) {
            query.additional_sources = sources.ptr;
            query.additional_source_count = sources.len;
        }

        var bytes = std.mem.zeroes(wire.OwnedBytesV1);
        defer api.bufferRelease()(&bytes);
        var diagnostic = std.mem.zeroes(wire.OwnedBytesV1);
        defer api.bufferRelease()(&diagnostic);
        var handle: ?*wire.SkillCatalogHandle = null;
        const status = api.skill().resolveCatalog()(runtime, &query, &handle, &bytes, &diagnostic);
        if (status != wire.STATUS_OK or handle == null) {
            if (handle) |owned| self.release(owned);
            return self;
        }
        self.handle = handle;
        errdefer self.release(handle.?);
        const encoded = if (bytes.ptr) |ptr| ptr[0..@intCast(bytes.len)] else return self;
        var parsed = sdk.decodeSkillCatalog(gpa, encoded) catch return self;
        defer parsed.deinit();
        self.revision = try a.dupe(u8, parsed.value.catalog_revision);
        const skills = try a.alloc(Skill, parsed.value.skills.len);
        for (parsed.value.skills, skills) |descriptor, *skill| {
            skill.* = .{
                .skill_id = try a.dupe(u8, descriptor.skill_id),
                .invocation_name = try a.dupe(u8, descriptor.invocation_name),
                .user_invocable = descriptor.user_invocable,
            };
        }
        self.skills = skills;
        self.grants = try a.alloc(wire.BytesViewV1, skills.len);
        for (skills, self.grants) |skill, *grant| grant.* = sdk.bytesView(skill.skill_id);
        self.states = try a.alloc(u32, skills.len);
        self.setStates(overrides);
        if (self.grants.len > 0) {
            self.policy.granted_skill_ids = self.grants.ptr;
            self.policy.granted_skill_states = self.states.ptr;
            self.policy.granted_skill_id_count = self.grants.len;
        }
        return self;
    }

    pub fn regrant(self: *Catalog, overrides: anytype) void {
        self.setStates(overrides);
        self.version += 1;
    }

    fn setStates(self: *Catalog, overrides: anytype) void {
        for (self.skills, self.states) |skill, *state| state.* = switch (overrides.overrideState(skill.invocation_name)) {
            .on => wire.SKILL_STATE_ON,
            .name_only => wire.SKILL_STATE_NAME_ONLY,
            .user_invocable_only => wire.SKILL_STATE_USER_INVOCABLE_ONLY,
            .off => wire.SKILL_STATE_OFF,
        };
    }

    pub fn bindPolicy(self: *const Catalog, session: ?*wire.SessionHandle, reason: *Reason) bool {
        reason.len = 0;
        if (self.handle == null) return true;
        var diagnostic = std.mem.zeroes(wire.OwnedBytesV1);
        defer self.api.bufferRelease()(&diagnostic);
        if (self.api.skill().bindPolicy()(session, self.handle, &self.policy, &diagnostic) == wire.STATUS_OK) return true;
        const text = if (diagnostic.ptr) |ptr| ptr[0..@intCast(diagnostic.len)] else "";
        reason.len = @min(text.len, reason.buffer.len);
        @memcpy(reason.buffer[0..reason.len], text[0..reason.len]);
        return false;
    }

    pub fn replace(gpa: std.mem.Allocator, current: **Catalog, next: *Catalog) bool {
        if (next.handle == null) {
            next.destroy(gpa);
            return false;
        }
        next.version = current.*.version + 1;
        current.*.destroy(gpa);
        current.* = next;
        return true;
    }

    pub fn find(self: *const Catalog, name: []const u8) ?Skill {
        for (self.skills) |skill| if (std.mem.eql(u8, skill.invocation_name, name)) return skill;
        return null;
    }

    pub fn invocation(self: *const Catalog, arena: std.mem.Allocator, skill: Skill, arguments: ?[]const u8) error{OutOfMemory}!wire.RunInputV1 {
        var input = std.mem.zeroes(wire.RunInputV1);
        input.struct_size = @sizeOf(wire.RunInputV1);
        input.kind_code = wire.RUN_INPUT_SKILL;
        input.skill_id = sdk.bytesView(try arena.dupe(u8, skill.skill_id));
        input.catalog_revision = sdk.bytesView(try arena.dupe(u8, self.revision));
        if (arguments) |encoded| input.arguments_json = sdk.bytesView(encoded);
        return input;
    }

    pub fn destroy(self: *Catalog, gpa: std.mem.Allocator) void {
        if (self.handle) |handle| self.release(handle);
        self.arena.deinit();
        gpa.destroy(self);
    }

    fn release(self: *Catalog, handle: *wire.SkillCatalogHandle) void {
        var diagnostic = std.mem.zeroes(wire.OwnedBytesV1);
        defer self.api.bufferRelease()(&diagnostic);
        _ = self.api.skill().releaseCatalog()(handle, &diagnostic);
    }
};

fn additionalSources(a: std.mem.Allocator, inputs: Inputs, query: *wire.SkillCatalogQueryV1) error{OutOfMemory}![]wire.SkillSourceV1 {
    const defaults = try source_policy.defaultSources(a, .{
        .cwd = inputs.cwd,
        .workspace_root = inputs.repo_root,
        .home = inputs.workspace_home,
        .state_root = inputs.state_root,
        .codex_home = inputs.codex_home,
        .additional_dirs = inputs.additional_dirs,
    });
    const workspace_default = try std.fs.path.join(a, &.{ inputs.workspace_root, ".agents", "skills" });
    const user_default = try std.fs.path.join(a, &.{ inputs.workspace_home, ".agents", "skills" });
    var sources: std.ArrayList(wire.SkillSourceV1) = .empty;
    for ([_][]const source_policy.Source{ defaults, inputs.plugin_sources }) |group| for (group) |source| {
        const priority: i32 = @intCast(@min(source.priority, std.math.maxInt(i32)));
        if (std.mem.eql(u8, source.root, workspace_default)) {
            query.default_workspace_source_priority = priority;
            continue;
        }
        if (std.mem.eql(u8, source.root, user_default)) {
            query.default_user_source_priority = priority;
            continue;
        }
        if (!isDirectory(a, source.root)) continue;
        if (sources.items.len >= wire.MAX_SKILL_SOURCES_V1) return sources.toOwnedSlice(a);
        var entry = std.mem.zeroes(wire.SkillSourceV1);
        entry.struct_size = @sizeOf(wire.SkillSourceV1);
        entry.scope_code = wire.SKILL_SOURCE_WORKSPACE;
        entry.root = sdk.bytesView(source.root);
        entry.source_instance_id = sdk.bytesView(try std.fmt.allocPrint(a, "cli.{d}", .{sources.items.len}));
        entry.priority = priority;
        entry.skill_namespace = sdk.bytesView(source.namespace);
        try sources.append(a, entry);
    };
    return sources.toOwnedSlice(a);
}

fn isDirectory(a: std.mem.Allocator, path: []const u8) bool {
    const z = a.dupeZ(u8, path) catch return false;
    return pfs.exists(z.ptr);
}
