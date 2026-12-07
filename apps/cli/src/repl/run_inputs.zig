const std = @import("std");
const MsgQueue = @import("msg_queue.zig").MsgQueue;
const intent = @import("../session_intent.zig");

pub const Sink = struct {
    ctx: *anyopaque,
    submit: *const fn (*anyopaque, u64, []const u8) anyerror!u32,
};

pub const Observer = struct {
    ctx: *anyopaque,
    show: *const fn (*anyopaque, u64, []const u8) void,
};

pub const Pending = struct {
    const Entry = struct {
        id: u64,
        text: []u8,
        sequence: u32 = 0,
        adopted: bool = false,
    };

    allocator: std.mem.Allocator,
    queue: *MsgQueue,
    entries: std.ArrayList(Entry) = .empty,
    next_id: u64 = 1,
    submitting: bool = false,
    refused: bool = false,
    observer: ?Observer = null,

    pub fn init(allocator: std.mem.Allocator, queue: *MsgQueue, first_id: u64) Pending {
        std.debug.assert(first_id > 0);
        return .{ .allocator = allocator, .queue = queue, .next_id = first_id };
    }

    pub fn deinit(self: *Pending) void {
        for (self.entries.items) |entry| self.queue.allocator.free(entry.text);
        self.entries.deinit(self.allocator);
    }

    pub fn submitQueued(self: *Pending, sink: Sink) !void {
        if (self.submitting or self.refused) return;
        self.submitting = true;
        defer self.submitting = false;
        while (true) {
            if (self.queue.len() == 0) return;
            if (self.next_id == std.math.maxInt(u64)) return error.InputIdExhausted;
            try self.entries.ensureUnusedCapacity(self.allocator, 1);
            const text = self.queue.popFrontIf(isPrompt) orelse return;
            if (std.mem.trim(u8, text, " \t\r\n").len == 0) {
                self.queue.allocator.free(text);
                continue;
            }
            const id = self.next_id;
            self.next_id += 1;
            const index = self.entries.items.len;
            self.entries.appendAssumeCapacity(.{ .id = id, .text = text });
            const sequence = sink.submit(sink.ctx, id, text) catch |err| {
                self.refused = true;
                return err;
            };
            self.entries.items[index].sequence = sequence;
        }
    }

    pub fn adopted(self: *Pending, id: u64) void {
        for (self.entries.items) |*entry| {
            if (entry.id == id and !entry.adopted) {
                entry.adopted = true;
                if (self.observer) |observer| observer.show(observer.ctx, entry.id, entry.text);
                return;
            }
        }
    }

    pub fn finish(self: *Pending, adopted_count: u32) !void {
        std.debug.assert(!self.submitting);
        for (self.entries.items) |entry| {
            if (entry.sequence > 0 and entry.sequence <= adopted_count) self.adopted(entry.id);
        }
        while (self.entries.items.len > 0) {
            const entry = self.entries.items[self.entries.items.len - 1];
            if (entry.adopted or (entry.sequence > 0 and entry.sequence <= adopted_count)) {
                self.queue.allocator.free(entry.text);
            } else if (!self.queue.pushFront(entry.text)) {
                return error.OutOfMemory;
            }
            _ = self.entries.pop();
        }
        self.refused = false;
    }

    fn isPrompt(text: []const u8) bool {
        return switch (intent.parse(text)) {
            .prompt, .empty => true,
            else => false,
        };
    }
};
