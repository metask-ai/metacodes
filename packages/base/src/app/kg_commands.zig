const std = @import("std");

pub const Session = struct {
    ctx: *anyopaque,
    run: *const fn (*anyopaque, std.mem.Allocator, []const u8) Result,
};

pub const Result = union(enum) {
    starting,
    unconfigured: []const u8,
    unavailable: struct { kind: []const u8, message: []const u8, hint: []const u8 },
    usage: enum { general, merge, forget, refs, confirm, correct },
    failed: Failure,
    status: Status,
    memories: []const Memory,
    plan: ?struct { cwd: []const u8, root: u64 },
    sync: struct { synced: u32, failed: u32, skipped: u32 },
    projects: []const u8,
    gc: struct { applied: bool, count: usize },
    merged: struct { from: u64, summary: []const u8 },
    forget: struct { id: u64, outcome: Forget },
    pending: []const u64,
    refs: struct { task: u64, items: []const Classification },
    confirmed: Reference,
    corrected: struct { previous: Reference, name: []const u8 },
};

pub const Failure = struct {
    pub const Operation = enum { memories, projects, gc, merge, forget, refs, confirm, correct };

    operation: Operation,
    cause: anyerror,
    detail: []const u8,
};

pub const Status = struct {
    store: []const u8,
    domain: []const u8,
    autosync_ok: u32,
    autosync_fail: u32,
    autosync_last_err: ?[]const u8,
    has_memory_dir: bool,
    pending: []const u64,
    duplicates: ?[]const u8,
    roots: Roots,

    pub const Roots = union(enum) {
        none,
        tasks: Frontier,
        legacy: struct { plan: ?Frontier, inbox: ?Frontier },
    };
};

pub const Frontier = struct { root: u64, tasks: []const Task };
pub const Task = struct {
    id: u64,
    state: enum { failed, branch, ready, blocked, missing_dependencies },
    branch: bool,
    depth: usize,
    claimed_by: ?[]const u8,
    text: []const u8,
};

pub const Memory = struct { node_id: u64, kind: []const u8, label: ?[]const u8, text: []const u8 };
pub const Forget = union(enum) { deleted, source: []const u8, derived };
pub const Relation = enum { acts_on, uses, produces, about };
pub const Reference = struct { task: u64, relation: Relation, concept: u64 };
pub const Classification = struct { relation: Relation, concept: u64, state: []const u8, text: []const u8 };
