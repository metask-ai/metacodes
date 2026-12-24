const std = @import("std");

pub const silent_port: u16 = 9;

pub const SilentFirstLookup = struct {
    const platform = @import("platform");
    const HostName = std.Io.net.HostName;

    var live_port: std.atomic.Value(u16) = .init(0);

    pub fn install(live: u16) void {
        live_port.store(live, .release);
        platform.name_lookup.replaceSystemLookupForTest(resolve);
    }

    pub fn remove() void {
        platform.name_lookup.replaceSystemLookupForTest(null);
    }

    fn resolve(_: HostName, io: std.Io, answers: *platform.name_lookup.Answers, _: HostName.LookupOptions) HostName.LookupError!void {
        defer answers.close(io);
        answers.putOne(io, .{ .address = loopbackAt(silent_port) }) catch return;
        const live = live_port.load(.acquire);
        if (live != 0) answers.putOne(io, .{ .address = loopbackAt(live) }) catch return;
    }

    fn loopbackAt(port: u16) std.Io.net.IpAddress {
        return .{ .ip4 = .{ .bytes = .{ 127, 0, 0, 1 }, .port = port } };
    }
};

pub const SilentConnect = struct {
    const give_up_ms = 30_000;

    var base_vtable: *const std.Io.VTable = undefined;
    var table: std.Io.VTable = undefined;

    pub fn wrap(base: std.Io) std.Io {
        base_vtable = base.vtable;
        table = base.vtable.*;
        table.netConnectIp = connect;
        return .{ .userdata = base.userdata, .vtable = &table };
    }

    fn connect(
        userdata: ?*anyopaque,
        address: *const std.Io.net.IpAddress,
        options: std.Io.net.IpAddress.ConnectOptions,
    ) std.Io.net.IpAddress.ConnectError!std.Io.net.Socket {
        if (address.getPort() != silent_port) return base_vtable.netConnectIp(userdata, address, options);
        const base: std.Io = .{ .userdata = userdata, .vtable = base_vtable };
        try base.sleep(.fromMilliseconds(give_up_ms), .awake);
        return error.Timeout;
    }
};

pub const SilentFirstRequest = struct {
    const platform = @import("platform");
    const http_connection = @import("http_connection.zig");
    const AbortSignal = @import("metacodes-base").util.abort.AbortSignal;
    const util_time = @import("metacodes-base").util.time;

    io: std.Io,
    port: u16,
    abort: AbortSignal = AbortSignal.init(),
    elapsed_ms: i64 = -1,
    failure: ?anyerror = null,

    pub fn run(self: *SilentFirstRequest) void {
        self.elapsed_ms = self.open() catch |err| {
            self.failure = err;
            return;
        };
    }

    fn open(self: *SilentFirstRequest) !i64 {
        var client: std.http.Client = .{ .allocator = std.testing.allocator, .io = self.io };
        defer client.deinit();
        var url_buffer: [64]u8 = undefined;
        const uri = try std.Uri.parse(try std.fmt.bufPrint(&url_buffer, "http://silent-first.localhost:{d}/v1/messages", .{self.port}));
        const started = util_time.nowMs();
        var request = try http_connection.openRequest(&client, .GET, uri, .{}, &self.abort);
        const elapsed = util_time.nowMs() - started;
        request.deinit();
        return elapsed;
    }

    pub fn failureName(self: *const SilentFirstRequest) []const u8 {
        return if (self.failure) |failure| @errorName(failure) else "none";
    }

    pub fn awaitLookupsSettled(io: std.Io) !void {
        var waited_ms: u32 = 0;
        while (platform.name_lookup.inFlight() != 0) : (waited_ms += 5) {
            if (waited_ms >= 10_000) return error.TestUnexpectedResult;
            try io.sleep(.fromMilliseconds(5), .awake);
        }
    }
};
