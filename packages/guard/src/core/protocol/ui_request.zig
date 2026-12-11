//! 统一的"后端调用 UI"请求/响应抽象。
//!
//! 背景:cc-zig 曾有多套各自为政的同步阻塞 UI 回调——AskUserQuestion(ask_question_fn)、
//! 权限确认(permission/prompt.zig 的 g_dialog_runner)等。它们本质相同:**agent_loop/工具(主线程)同步阻塞地问 UI 一个问题 → UI 返回一个选择**,
//! 终端接管骨架逐字节相同。本模块把它们统一成一组 UiRequest/UiResponse + 单一回调。
//!
//! 分离架构:UiRequest/UiResponse 是**纯数据 union**(slice/enum,无函数指针),符合
//! CoreEvent 同款约束——agent_loop 经 ctx 回调发请求,backend 是唯一表达层(渲染对话框)。
//! 进程外 backend(未来 WsBackend)可序列化传输。

const std = @import("std");
const util_json = @import("metacodes-base").util.json;

const wire_v1 = @import("metacodes-base").wire_v1;

pub const AskQuestion = wire_v1.AskQuestion;
pub const AskOption = wire_v1.AskOption;
pub const PermissionChoice = wire_v1.PermissionChoice;
pub const UiRequest = wire_v1.UiRequest;
pub const UiResponse = wire_v1.UiResponse;

/// 统一回调签名(挂 ToolContext)。state 指向 *TuiBackend(经 trampoline)。
/// out 由调用方栈上提供,回调写入;ask_question 的 answers slice owned by allocator。
///
/// **多 Session 路由**:session 标识该请求归属哪个会话——GUI backend 据它把对话框渲染到
/// 对应 session 的视图(TUI N=1 忽略)。与 emit/poll 同款 envelope-on-signature(M4 D1)。
/// **保持同步**:工具调它本就须阻塞自己 session 的线程等用户答(它要答案才能继续);
/// 并发隔离归 M6 per-session 线程,不在协议层做异步 request_id(避死循环/响应丢失)。
pub const SessionId = @import("metacodes-kernel").session_id.SessionId;

/// UI 请求结果(可挂起路径预留):
/// - answered:同步前端(TUI/GUI)已写 out,工具读 out 继续。
/// - pending:异步前端(Slack/邮件/工作流)未阻塞——已 stash 请求 out-of-band 投递,
///   工具据此返 error.UiPending,agent_loop 挂起(stop_reason=.suspended),响应到达后
///   经 resumeWithResponse 注入 tool_result 续跑。**out 未写,工具不得读。**
/// - unavailable:无 requester(headless/单测/子 agent)→ 工具按语义兜底(ask→NotATty 等)。
/// - unrenderable:有前端连着,但它的能力帧声明了渲染不了这个请求(frontend_capabilities.zig,
///   doc/WIRE_PROTOCOL.md §2.2)——请求从未展示给用户。工具照 unavailable 兜底(权限照样
///   fail closed),但给模型的文字必须如实:是前端渲染不了,不是用户的回答或拒绝。**out 未写。**
pub const RequestOutcome = enum { answered, pending, unavailable, unrenderable };

/// A requester's error for a request that was announced and then ended with
/// nobody's answer (doc/WIRE_PROTOCOL.md §1.4). Each one fails closed, as any
/// requester error does; the permission gate also tells the model which it
/// was instead of reporting the user's refusal. `out` is not written.
pub const Unanswered = error{
    /// Nobody answered before the Host's deadline.
    UiRequestTimedOut,
    /// An interrupt or a close cancelled the request before anyone answered.
    UiRequestCancelled,
    /// An answer arrived but could not be read.
    UiAnswerUnreadable,
};

/// Whether `err` is one of `Unanswered`: an outcome of the request, not a
/// broken Host transport.
pub fn isUnanswered(err: anyerror) bool {
    return switch (err) {
        error.UiRequestTimedOut, error.UiRequestCancelled, error.UiAnswerUnreadable => true,
        else => false,
    };
}

pub const UiRequestFn = *const fn (
    state: *anyopaque,
    session: SessionId,
    allocator: std.mem.Allocator,
    req: *const UiRequest,
    out: *UiResponse,
) anyerror!RequestOutcome;

/// UI 请求接口:把裸 ui_request_state+fn 对收成类型安全的接口值(仿 UsageSink)。
/// 被 ToolContext / agent_loop.Options / PermissionContext 共用。
pub const UiRequester = struct {
    ctx: *anyopaque,
    requestFn: UiRequestFn,
    pub fn request(self: UiRequester, session: SessionId, allocator: std.mem.Allocator, req: *const UiRequest, out: *UiResponse) anyerror!RequestOutcome {
        return self.requestFn(self.ctx, session, allocator, req, out);
    }
};

/// 把 UiRequest 序列化成 JSON(给异步前端渲染/投递用)。caller free。
/// 纯数据 union → 可序列化(无指针/闭包)。
pub fn serializeUiRequest(allocator: std.mem.Allocator, req: *const UiRequest) ![]u8 {
    const raw = std.json.Stringify.valueAlloc(allocator, req.*, .{}) catch
        return error.OutOfMemory;
    defer allocator.free(raw);
    return util_json.repairJsonUtf8(allocator, raw) catch
        return error.OutOfMemory;
}

// ============================================================================
// Tests:纯数据守卫(对齐 ui_event.zig CoreEvent 测试)
// ============================================================================

const testing = std.testing;

test "UiRequest/UiResponse 是纯数据(可 @sizeOf,无 comptime-only)" {
    try testing.expect(@sizeOf(UiRequest) > 0);
    try testing.expect(@sizeOf(UiResponse) > 0);
}

test "UiRequest tag 与 UiResponse 对应" {
    const req = UiRequest{ .permission = .{ .tool = "Bash", .args = "{}" } };
    try testing.expect(req == .permission);
    const resp = UiResponse{ .permission = .deny_once };
    try testing.expect(resp == .permission);
}

test "UiRequest.permission 携带工具名+参数" {
    const req = UiRequest{ .permission = .{ .tool = "Bash", .args = "{\"command\":\"ls\"}" } };
    try testing.expectEqualStrings("Bash", req.permission.tool);
}

test "serializeUiRequest repairs malformed UTF-8 in dynamic UI fields" {
    const request = UiRequest{ .custom = .{
        .kind = "timeline",
        .payload_json = "{\"title\":\"bad\xff\"}",
    } };
    const encoded = try serializeUiRequest(std.testing.allocator, &request);
    defer std.testing.allocator.free(encoded);
    // Zig's generic serializer represents a byte slice as a JSON array, so a
    // malformed payload byte is carried as the numeric value 255 rather than
    // entering the JSON string grammar. The complete envelope must still be
    // valid UTF-8/JSON at the host boundary.
    try std.testing.expect(std.unicode.utf8ValidateSlice(encoded));
    try std.testing.expect(std.mem.indexOf(u8, encoded, "255") != null);
    var parsed = try std.json.parseFromSlice(
        std.json.Value,
        std.testing.allocator,
        encoded,
        .{},
    );
    defer parsed.deinit();
}

test "UiRequester.request 经接口触达回调" {
    const S = struct {
        var hits: u32 = 0;
        fn cb(_: *anyopaque, _: SessionId, _: std.mem.Allocator, _: *const UiRequest, out: *UiResponse) anyerror!RequestOutcome {
            hits += 1;
            out.* = .{ .permission = .deny_once };
            return .answered;
        }
    };
    S.hits = 0;
    var dummy: u8 = 0;
    const r = UiRequester{ .ctx = @ptrCast(&dummy), .requestFn = &S.cb };
    const req = UiRequest{ .permission = .{ .tool = "Bash", .args = "{}" } };
    var resp: UiResponse = undefined;
    const outcome = try r.request(SessionId.single, testing.allocator, &req, &resp);
    try testing.expectEqual(@as(u32, 1), S.hits);
    try testing.expectEqual(RequestOutcome.answered, outcome);
}

test "L2(仅协议层): custom 信封经 UiRequester 双向往返(无生产渲染路径,真实端到端见 L3)" {
    // 诚实范围:本测试用 mock backend 证明协议层往返正确(kind 进、result JSON 出)。
    // 生产渲染路径当前不存在(TuiBackend.custom 返 CustomUiUnsupported);首个真实负载待 L3。
    const S = struct {
        var got_kind: []const u8 = "";
        // 模拟一个能渲染 custom UI 的 backend:据 kind 回一个结构化结果 JSON。
        fn cb(_: *anyopaque, _: SessionId, _: std.mem.Allocator, req: *const UiRequest, out: *UiResponse) anyerror!RequestOutcome {
            switch (req.*) {
                .custom => |c| {
                    got_kind = c.kind;
                    out.* = .{ .custom = "{\"in\":3,\"out\":42}" }; // 用户编辑后的剪辑参数
                    return .answered;
                },
                else => return .unavailable,
            }
        }
    };
    S.got_kind = "";
    var dummy: u8 = 0;
    const r = UiRequester{ .ctx = @ptrCast(&dummy), .requestFn = &S.cb };
    const req = UiRequest{ .custom = .{ .kind = "video_timeline", .payload_json = "{\"clips\":[]}" } };
    var resp: UiResponse = undefined;
    const outcome = try r.request(SessionId.single, testing.allocator, &req, &resp);
    try testing.expectEqual(RequestOutcome.answered, outcome);
    try testing.expectEqualStrings("video_timeline", S.got_kind); // backend 收到 kind
    try testing.expect(resp == .custom);
    try testing.expectEqualStrings("{\"in\":3,\"out\":42}", resp.custom); // 工具拿到结构化结果
}

test "RequestOutcome 三态可表达 + serializeUiRequest 往返" {
    // pending 是控制信号(异步前端用),与 answered/unavailable 区分。
    try testing.expect(RequestOutcome.pending != RequestOutcome.answered);
    // UiRequest 纯数据可序列化(给异步前端投递)。
    const req = UiRequest{ .permission = .{ .tool = "Bash", .args = "{\"command\":\"ls\"}" } };
    const json = try serializeUiRequest(testing.allocator, &req);
    defer testing.allocator.free(json);
    try testing.expect(std.mem.indexOf(u8, json, "Bash") != null);
}

test "L2: custom 信封可序列化 + 响应 tag 对应" {
    // 动态 UI:任意 kind + payload,core 不解析,序列化转发给异步前端。
    const req = UiRequest{ .custom = .{ .kind = "video_timeline", .payload_json = "{\"clips\":[]}" } };
    try testing.expect(req == .custom);
    const json = try serializeUiRequest(testing.allocator, &req);
    defer testing.allocator.free(json);
    try testing.expect(std.mem.indexOf(u8, json, "video_timeline") != null);
    try testing.expect(std.mem.indexOf(u8, json, "clips") != null);
    // 响应 custom = 结构化结果 JSON。
    const resp = UiResponse{ .custom = "{\"in\":3,\"out\":42}" };
    try testing.expect(resp == .custom);
}
