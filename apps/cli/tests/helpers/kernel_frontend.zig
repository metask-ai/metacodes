const std = @import("std");
const cc = @import("cc");
const App = @import("metacodes-runner").app_root.App;
const psync = @import("platform").sync;

pub const Frontend = struct {
    gpa: std.mem.Allocator,
    app: *App,
    resources: *cc.web_abi_host.OwnedBackend,
    abi: cc.web_session.WebAbi,
    open: bool,

    pub fn start(self: *Frontend, gpa: std.mem.Allocator, app: *App) !void {
        const kernel = cc.kernel_runtime.started() orelse return error.RuntimeNotStarted;
        const resources = try cc.web_abi_host.OwnedBackend.create(gpa);
        resources.backend.abort = &app.abort;
        const product = app.sessionHost();
        const session = try cc.web_session.openAbiSession(product, gpa, kernel, resources);
        errdefer session.close() catch {};
        self.* = .{
            .gpa = gpa,
            .app = app,
            .resources = resources,
            .abi = try cc.web_session.WebAbi.init(gpa, session, try product.driver(product.ctx, gpa)),
            .open = true,
        };
    }

    pub fn startUnjoined(self: *Frontend, gpa: std.mem.Allocator, app: *App) !void {
        const kernel = cc.kernel_runtime.started() orelse return error.RuntimeNotStarted;
        const product = app.sessionHost();
        const launch = product.launch(product.ctx);
        var mcp: cc.mcp_status.Client = .{ .api = kernel.api, .runtime = kernel.runtime, .workspace_root = launch.workspace.root };
        try mcp.connect(gpa, null);

        const resources = try cc.web_abi_host.OwnedBackend.create(gpa);
        resources.backend.abort = &app.abort;
        resources.permission_memory = .{ .ctx = product.ctx, .remember = product.remember };
        var refusal: cc.abi_session.Refusal = .{};
        var host = resources.callbacks();
        host.open_refusal = &refusal;
        var transferred = false;
        errdefer if (!transferred) host.release(host.callbacks.ctx);
        const stall = cc.app_run_policy.interactiveStall(launch.stall_gate);
        const policy_json = try cc.session_open.runPolicyJson(launch.policy, gpa, .{
            .configured_mcp = true,
            .stall_gate = if (stall) |mode| @tagName(mode) else null,
        });
        defer gpa.free(policy_json);
        const rules = try cc.session_open.permissionRules(gpa, launch.permissions);
        defer rules.destroy(gpa);
        const route = try cc.session_open.route(launch.route);
        const skills = try cc.session_open.resolveSkills(launch.skills, gpa, kernel, launch.workspace.root, launch.workspace.home);
        defer skills.destroy(gpa);
        const team = cc.session_open.leadTeam();
        const config = cc.session_open.config(launch.workspace, .{
            .route = route,
            .session_id = .{ .new = product.id.asSlice() },
            .permission_mode_code = cc.session_open.permissionCode(launch.mode),
            .rules = &rules.set,
            .skills = skills,
            .team = &team,
            .policy_json = policy_json,
        });
        product.release_writer(product.ctx);
        transferred = true;
        const session = try cc.abi_session.Session.open(gpa, kernel.api, kernel.runtime, config, host);
        errdefer session.close() catch {};
        self.* = .{
            .gpa = gpa,
            .app = app,
            .resources = resources,
            .abi = try cc.web_session.WebAbi.init(gpa, session, try product.driver(product.ctx, gpa)),
            .open = true,
        };
    }

    pub fn send(self: *Frontend, text: []const u8) !void {
        var lines = std.mem.tokenizeScalar(u8, text, '\n');
        while (lines.next()) |line| {
            if (reconnectTarget(line)) |target| {
                try self.reconnect(target.server);
            } else try self.turn(line);
        }
    }

    pub fn finish(self: *Frontend) !void {
        if (!self.open) return;
        self.open = false;
        defer self.abi.deinit();
        try self.abi.session.close();
    }

    pub fn client(self: *Frontend) cc.mcp_status.Client {
        const kernel = cc.kernel_runtime.started().?;
        const project = self.app.project_dir_or_empty();
        return .{ .api = kernel.api, .runtime = kernel.runtime, .workspace_root = if (project.len > 0) project else self.app.cwdAbs() };
    }

    fn turn(self: *Frontend, text: []const u8) !void {
        const wb = &self.resources.backend;
        if (!cc.web_session.startAbiSubmission(&self.abi, wb, self.gpa, &.{ .text = @constCast(text) })) return error.SubmissionRefused;
        _ = cc.web_session.runAbi(self.abi.session, &self.app.abort, wb.runId(), text) catch |err| {
            cc.web_session.announceRunFailed(wb, @errorName(err));
            return err;
        };
        wb.endRun(.{ .stop_reason = "end_turn" });
    }

    fn reconnect(self: *Frontend, server: ?[]const u8) !void {
        var mcp = self.client();
        try mcp.connect(self.gpa, server);
        var waited: usize = 0;
        while (!mcp.settled(self.gpa)) : (waited += 1) {
            if (waited >= 1500) return error.ReconnectNeverSettled;
            psync.sleepMs(10);
        }
    }
};

const Reconnect = struct { server: ?[]const u8 };

fn reconnectTarget(line: []const u8) ?Reconnect {
    var words = std.mem.tokenizeAny(u8, line, " \t");
    if (!std.mem.eql(u8, words.next() orelse return null, "/mcp")) return null;
    if (!std.mem.eql(u8, words.next() orelse return null, "reconnect")) return null;
    const server = words.next();
    if (words.next() != null) return null;
    return .{ .server = server };
}
