//! L2 组件测试:KgClient 端到端打真 tinykg 二进制 + 临时 store(设计 v3-final §8 P1)。
//!
//! DoD(声明=接线=测试):每条断言把"KgClient 方法 X → tinykg store 状态 Y"焊死。
//! 用真 tinykg(非 mock)——只接受 build.zig 验真后注入或维护者显式注入的二进制。
//! 找不到二进制(CI 无 tinykg)→ SkipZigTest(不是失败:KG 是增强非依赖)。

const std = @import("std");
const cc = @import("test_runner");
const core = @import("test_core");
const tinykg_binary = @import("tinykg_binary.zig");

const KgClient = core.kg_client.KgClient;

fn findBin(allocator: std.mem.Allocator) ?[]u8 {
    return tinykg_binary.find(allocator);
}

/// 建一个用临时 store + 指定 bin 的 KgClient(绕过 env,直接注入路径)。
fn makeClient(a: std.mem.Allocator, bin: []const u8, store: []const u8, domain: []const u8) !KgClient {
    return KgClient.init(a, .{
        .state_root = "/tmp",
        .domain = domain,
        .config_bin = bin,
        .config_store = store,
        .env_bin = "", // 屏蔽真实 env
        .env_store = "",
    });
}

const harness = @import("harness");

test "L2 KG: 启动重建镜像记下真实租约持有者,别人的认领不算本 agent 的进行中任务" {
    const a = std.testing.allocator;
    const bin = findBin(a) orelse return error.SkipZigTest;
    defer a.free(bin);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pbuf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(std.testing.io, &pbuf);
    _ = harness.normalizeSlashes(pbuf[0..dir_len]); // Windows: JSON 字面量里的反斜杠会被当转义
    const proj_dir = pbuf[0..dir_len];
    const store = try std.fmt.allocPrint(a, "{s}/kg-rebuild-holder.kg", .{proj_dir});
    defer a.free(store);

    var kg = try makeClient(a, bin, store, "proj-rebuild-holder");
    defer kg.deinit();
    kg.ensureReady();
    if (!kg.ready) return error.SkipZigTest;

    const inbox = try kg.createTask("inbox", "todo_root");
    try core.kg_inject.writeIdPointer(a, proj_dir, "kg_inbox", inbox);
    const mine = try kg.createChildTask(inbox, "本 agent 的任务", "todo");
    const theirs = try kg.createChildTask(inbox, "队友的任务", "todo");
    const open = try kg.createChildTask(inbox, "没人认领", "todo");
    try kg.claimTask(mine, "worker@team");
    try kg.claimTask(theirs, "lead-session");

    var tasks = core.core_task_store.TaskStore.init(a);
    defer tasks.deinit();
    cc.app_module.App.mirrorInboxFrontier(a, &kg, proj_dir, &tasks);

    var idbuf: [3][24]u8 = undefined;
    const mine_id = try std.fmt.bufPrint(&idbuf[0], "kg-{d}", .{mine});
    const theirs_id = try std.fmt.bufPrint(&idbuf[1], "kg-{d}", .{theirs});
    const open_id = try std.fmt.bufPrint(&idbuf[2], "kg-{d}", .{open});
    try std.testing.expectEqualStrings("worker@team", tasks.get(mine_id).?.claimed_by.?);
    try std.testing.expectEqualStrings("lead-session", tasks.get(theirs_id).?.claimed_by.?);
    try std.testing.expect(tasks.get(theirs_id).?.status == .in_progress);
    try std.testing.expect(tasks.get(open_id).?.status == .pending);
    try std.testing.expect(tasks.get(open_id).?.claimed_by == null);

    // 以 teammate 身份运行:只有自己的租约算进行中任务(锚/关闭提示/溯源)。
    try tasks.setClaimer("worker@team");
    const own = try tasks.snapshotOwnInProgress(a);
    defer core.core_task_store.TaskStore.freeTaskViews(a, own);
    try std.testing.expectEqual(@as(usize, 1), own.len);
    try std.testing.expectEqualStrings(mine_id, own[0].id);
    try std.testing.expectEqual(@as(?u64, mine), tasks.latestInProgressKgTaskId());
}
