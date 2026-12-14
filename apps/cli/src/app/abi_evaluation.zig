const std = @import("std");
const sdk = @import("agentcore-sdk");
const sync = @import("platform").sync;
const policy = @import("run_policy.zig");
const evaluation = @import("metacodes-base").evaluation;
const pricing = @import("metacodes-base").util.pricing;

pub const Evaluation = struct {
    allocator: std.mem.Allocator,
    refs: std.atomic.Value(usize) = .init(1),
    mutex: sync.Mutex = .{},
    runtime: evaluation.RuntimeConfig,
    records: std.ArrayList(*Record) = .empty,
    request_refused: std.atomic.Value(bool) = .init(false),

    pub fn fromEnvironment(gpa: std.mem.Allocator) !?*Evaluation {
        var runtime = try evaluation.fromEnvironment(evaluation.RuntimeConfig, gpa) orelse return null;
        errdefer runtime.deinit();
        return try create(gpa, runtime);
    }

    pub fn allowedTools(self: *const Evaluation) ?[]const []const u8 {
        return self.runtime.parsed.value.allowed_tools;
    }

    pub fn create(gpa: std.mem.Allocator, runtime: evaluation.RuntimeConfig) !*Evaluation {
        const self = try gpa.create(Evaluation);
        self.* = .{ .allocator = gpa, .runtime = runtime };
        self.runtime.budget.abort = null;
        return self;
    }

    pub fn retain(self: *Evaluation) void {
        _ = self.refs.fetchAdd(1, .monotonic);
    }

    pub fn release(self: *Evaluation) void {
        if (self.refs.fetchSub(1, .acq_rel) != 1) return;
        std.debug.assert(self.records.items.len == 0);
        self.records.deinit(self.allocator);
        self.runtime.deinit();
        self.allocator.destroy(self);
    }

    pub fn gate(self: *Evaluation, model: policy.ModelContext) !*sdk.RequestGateLease {
        const record = try self.allocator.create(Record);
        errdefer self.allocator.destroy(record);
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        errdefer arena.deinit();
        const provider = try arena.allocator().dupe(u8, model.provider);
        const model_id = try arena.allocator().dupe(u8, model.model);
        const permission = try arena.allocator().dupe(u8, model.permission_mode);
        self.mutex.lock();
        defer self.mutex.unlock();
        try self.records.ensureUnusedCapacity(self.allocator, 1);
        record.* = .{
            .owner = self,
            .arena = arena,
            .rates = pricing.effectiveRates(model_id),
            .backend = try evaluation.Recorder.init(&self.runtime, provider, model_id, permission),
        };
        errdefer record.backend.deinit();
        const lease = try sdk.RequestGateLease.create(self.allocator, record, Record.allows, Record.destroy);
        self.retain();
        self.records.appendAssumeCapacity(record);
        return lease;
    }

    pub fn budgetExhausted(self: *const Evaluation) bool {
        return self.request_refused.load(.acquire);
    }

    pub fn bind(lease: *sdk.RequestGateLease, session: []const u8, run_id: u64) !void {
        const record: *Record = @ptrCast(@alignCast(lease.ctx));
        record.owner.mutex.lock();
        defer record.owner.mutex.unlock();
        try record.bind(session, run_id);
    }

    pub fn observe(self: *Evaluation, session: []const u8, run_id: u64, event: *const sdk.CoreEvent) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        for (self.records.items) |record| {
            for (record.identities.items) |id| {
                if (id.run_id == run_id and std.mem.eql(u8, &id.session, session)) {
                    record.backend.record(.{ .bytes = id.session }, event.*);
                    return;
                }
            }
        }
    }
};

const Record = struct {
    owner: *Evaluation,
    arena: std.heap.ArenaAllocator,
    backend: evaluation.Recorder,
    rates: pricing.Rates,
    identities: std.ArrayList(struct { session: [24]u8, run_id: u64 }) = .empty,

    fn bind(self: *Record, session: []const u8, run_id: u64) !void {
        if (session.len != 24 or run_id == 0) return error.InvalidRunIdentity;
        for (self.identities.items) |id| {
            if (id.run_id == run_id and std.mem.eql(u8, &id.session, session)) return;
        }
        var id: [24]u8 = undefined;
        @memcpy(&id, session);
        try self.identities.append(self.owner.allocator, .{ .session = id, .run_id = run_id });
    }

    fn allows(raw: *anyopaque, request: sdk.RequestGateRequest) !bool {
        const self: *Record = @ptrCast(@alignCast(raw));
        self.owner.mutex.lock();
        defer self.owner.mutex.unlock();
        try self.bind(request.session_id, request.run_id);
        var budget = self.owner.runtime.budget;
        budget.rates = self.rates;
        const allowed = budget.allowsRequest(.{ .max_input_tokens = request.max_input_tokens, .max_output_tokens = request.max_output_tokens });
        if (!allowed) self.owner.request_refused.store(true, .release);
        return allowed;
    }

    fn destroy(raw: *anyopaque) void {
        const self: *Record = @ptrCast(@alignCast(raw));
        const owner = self.owner;
        owner.mutex.lock();
        for (owner.records.items, 0..) |record, i| {
            if (record == self) {
                _ = owner.records.swapRemove(i);
                break;
            }
        }
        self.backend.flush() catch |err| {
            @import("metacodes-base").util.log.warn("eval", "evaluation artifact write failed: {s}", .{@errorName(err)});
        };
        self.backend.deinit();
        self.identities.deinit(owner.allocator);
        self.arena.deinit();
        owner.mutex.unlock();
        owner.allocator.destroy(self);
        owner.release();
    }
};
