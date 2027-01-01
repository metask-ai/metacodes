const Conversation = @import("metacodes-kernel").conversation.Conversation;

pub const Point = enum { before_request, request_accepted, before_tools };

pub const Hook = struct {
    ctx: *anyopaque,
    saveFn: *const fn (ctx: *anyopaque, conversation: *const Conversation, point: Point) void,

    pub fn save(self: Hook, conversation: *const Conversation, point: Point) void {
        self.saveFn(self.ctx, conversation, point);
    }
};
