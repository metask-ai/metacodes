const std = @import("std");
const host = @import("metacodes-base").app.session_host;
const root = @import("../app.zig");
const App = root.App;
const Id = @import("metacodes-base").util.session_id.SessionId;

pub fn bind(app: *App) host.Session {
    return .{
        .ctx = app,
        .id = &app.session_id,
        .restore = app.config.resume_session != null,
        .abort = &app.abort,
        .usage = &app.usage,
        .format_error = app.transcript_format_unsupported,
        .launch = launch,
        .release_writer = releaseWriter,
        .remember = root.PermissionPolicy.remember,
        .driver = driver,
        .subscribe = subscribe,
        .stop = stop,
        .release = release,
    };
}

fn session(ctx: *anyopaque) *App {
    return @ptrCast(@alignCast(ctx));
}

fn launch(ctx: *anyopaque) @import("metacodes-base").app.session_inputs.Launch {
    return session(ctx).sessionLaunch();
}

fn releaseWriter(ctx: *anyopaque) void {
    session(ctx).releaseTranscriptWriterForAbi();
}

fn driver(ctx: *anyopaque, gpa: std.mem.Allocator) !host.Driver {
    const app = session(ctx);
    return .{
        .commands = app.sessionCommands(),
        .updates = app.sessionUpdates(),
        .route = app.sessionRoute(),
        .abort = &app.abort,
        .plugin_inventory_json = try app.describePlugins(gpa),
    };
}

fn subscribe(ctx: *anyopaque, sink: ?@import("metacodes-base").wire_v1.ConfigEventSink) void {
    session(ctx).subscribeConfigEvents(sink);
}

fn stop(ctx: *anyopaque) void {
    session(ctx).stopBackgroundWork();
}

fn release(ctx: *anyopaque) void {
    session(ctx).deinit();
}

const Pool = struct {
    gpa: std.mem.Allocator,
    factory: root.SessionFactory,

    fn of(ctx: *anyopaque) *Pool {
        return @ptrCast(@alignCast(ctx));
    }

    fn takeFirst(ctx: *anyopaque) ?host.Session {
        return bind(of(ctx).factory.takeFirst() orelse return null);
    }

    fn preflight(ctx: *anyopaque, gpa: std.mem.Allocator, id: Id, restore: bool, diagnostic: *?[]u8) host.PreflightError!?host.History {
        const files = try of(ctx).factory.preflight(gpa, id, restore, diagnostic) orelse return null;
        gpa.free(files.cwd);
        return .{ .dir = files.dir, .diagnostic = root.SessionFiles.diagnosticAt };
    }

    fn open(ctx: *anyopaque, io: std.Io, id: *const Id, restore: bool) !host.Session {
        const self = of(ctx);
        return bind(try self.factory.open(self.gpa, io, id, restore));
    }

    fn deinit(ctx: *anyopaque) void {
        const self = of(ctx);
        self.factory.deinit(self.gpa);
        self.gpa.destroy(self);
    }
};

pub fn takePool(gpa: std.mem.Allocator, factory: root.SessionFactory) !host.Pool {
    errdefer factory.deinit(gpa);
    const pool = try gpa.create(Pool);
    pool.* = .{ .gpa = gpa, .factory = factory };
    return .{ .ctx = pool, .take_first = Pool.takeFirst, .preflight = Pool.preflight, .open = Pool.open, .release = Pool.deinit };
}
