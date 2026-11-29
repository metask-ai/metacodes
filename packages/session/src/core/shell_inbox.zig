//! Input owned by a host that drives an external conversation engine.
//! The transport parses its wire format before enqueuing a borrowed Request.
const std = @import("std");
const host_queue = @import("host_queue.zig");
const sync = @import("platform").sync;
const types = @import("metacodes-ai").types;

/// One queued message. Slices are owned by the queue's allocator once popped.
pub const Submission = struct {
    /// Prompt text, trimmed and never empty.
    text: []u8,
    /// Model for this and later turns, as the client named it (a tier name
    /// resolves on the driver). null = keep the active model.
    model: ?[]u8 = null,
    /// Permission mode for this and later turns. null = keep the active mode.
    permission_mode: ?types.PermissionMode = null,

    pub fn deinit(self: *Submission, allocator: std.mem.Allocator) void {
        allocator.free(self.text);
        if (self.model) |m| allocator.free(m);
        self.* = undefined;
    }
};

/// A parsed message whose slices borrow the request bytes or the parse arena.
pub const Request = struct {
    text: []const u8,
    model: ?[]const u8 = null,
    permission_mode: ?types.PermissionMode = null,
};

pub const default_max_queued: usize = 64;

pub const PushError = error{ QueueFull, OutOfMemory };

/// FIFO from the transport threads (push) to the session driver (popFront).
pub const SubmissionQueue = struct {
    const Item = union(enum) {
        message: Submission,
        command: []u8,

        fn isCommand(item: Item) bool {
            return item == .command;
        }

        fn isMessage(item: Item) bool {
            return item == .message;
        }
    };
    /// Thread-safe: transport threads allocate concurrently.
    allocator: std.mem.Allocator,
    queue: std.ArrayList(Item) = .empty,
    max_queued: usize = default_max_queued,
    mutex: sync.Mutex = .{},

    pub fn init(allocator: std.mem.Allocator) SubmissionQueue {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *SubmissionQueue) void {
        for (self.queue.items) |*item| switch (item.*) {
            .message => |*message| message.deinit(self.allocator),
            .command => |line| self.allocator.free(line),
        };
        self.queue.deinit(self.allocator);
    }

    pub fn push(self: *SubmissionQueue, request: Request) PushError!void {
        var owned: Submission = .{
            .text = try self.allocator.dupe(u8, request.text),
            .permission_mode = request.permission_mode,
        };
        errdefer owned.deinit(self.allocator);
        if (request.model) |m| owned.model = try self.allocator.dupe(u8, m);
        _ = self.mutex.lock();
        defer _ = self.mutex.unlock();
        try host_queue.push(Item, &self.queue, self.allocator, .{ .message = owned }, self.max_queued, 0);
    }

    pub fn pushCommand(self: *SubmissionQueue, line: []const u8) PushError!void {
        const owned = try self.allocator.dupe(u8, line);
        errdefer self.allocator.free(owned);
        _ = self.mutex.lock();
        defer _ = self.mutex.unlock();
        try host_queue.push(Item, &self.queue, self.allocator, .{ .command = owned }, self.max_queued, 0);
    }

    /// The oldest submission; the caller owns it (`deinit` with this queue's
    /// allocator). null when empty.
    pub fn popFront(self: *SubmissionQueue) ?Submission {
        _ = self.mutex.lock();
        defer _ = self.mutex.unlock();
        const item = host_queue.popMatching(Item, &self.queue, Item.isMessage) orelse return null;
        return item.message;
    }

    pub fn popCommand(self: *SubmissionQueue) ?[]u8 {
        _ = self.mutex.lock();
        defer _ = self.mutex.unlock();
        const item = host_queue.popMatching(Item, &self.queue, Item.isCommand) orelse return null;
        return item.command;
    }

    pub fn len(self: *SubmissionQueue) usize {
        _ = self.mutex.lock();
        defer _ = self.mutex.unlock();
        return self.queue.items.len;
    }
};
