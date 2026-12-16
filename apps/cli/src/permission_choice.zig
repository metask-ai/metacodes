const std = @import("std");
const protocol = @import("agentcore-sdk").protocol;

pub const PermissionChoice = @import("metacodes-base").wire_v1.PermissionChoice;

pub const Memory = struct {
    ctx: *anyopaque,
    remember: *const fn (*anyopaque, []const u8, PermissionChoice) void,
};

fn offered(request: protocol.PermissionRequest, choice: protocol.PermissionChoice) bool {
    return std.mem.indexOfScalar(protocol.PermissionChoice, request.responses, choice) != null;
}

pub fn response(request: protocol.PermissionRequest, choice: PermissionChoice) protocol.PermissionResponse {
    const selected: protocol.PermissionChoice = switch (choice) {
        .allow_once => .allow_once,
        .deny_once => .deny_once,
        .allow_always => if (offered(request, .allow_tool)) .allow_tool else .allow_once,
        .deny_tool_session => if (offered(request, .deny_tool)) .deny_tool else .deny_once,
    };
    return .{ .permission = selected, .request_id = request.request_id, .policy_generation = request.policy_generation };
}
