const std = @import("std");
const builtin = @import("builtin");
const pnet = @import("net.zig");
const thread = @import("thread.zig");

const Io = std.Io;
const HostName = Io.net.HostName;
const IpAddress = Io.net.IpAddress;

pub const Answers = Io.Queue(HostName.LookupResult);
pub const Lookup = *const fn (HostName, Io, *Answers, HostName.LookupOptions) HostName.LookupError!void;

pub const max_in_flight: u32 = 8;
pub const max_addresses: usize = 32;

const system_lookup_ignores_cancel = builtin.os.tag != .linux;
const process_allocator = std.heap.page_allocator;

const threaded_vtable: *const Io.VTable = Io.Threaded.global_single_threaded.io().vtable;
const cancelable_vtable: Io.VTable = table: {
    var table = threaded_vtable.*;
    table.netLookup = lookup;
    if (builtin.os.tag != .windows) {
        table.netConnectIp = connectIpPosix;
    }
    break :table table;
};

var g_in_flight: std.atomic.Value(u32) = .init(0);
var g_stand_in: std.atomic.Value(?Lookup) = .init(null);

pub fn cancelable(io: Io) Io {
    if (io.vtable != threaded_vtable) return io;
    return .{ .userdata = io.userdata, .vtable = &cancelable_vtable };
}

pub fn isCancelable(io: Io) bool {
    return io.vtable == &cancelable_vtable;
}

pub fn inFlight() u32 {
    return g_in_flight.load(.acquire);
}

pub fn replaceSystemLookupForTest(stand_in: ?Lookup) void {
    g_stand_in.store(stand_in, .release);
}

fn connectIpPosix(
    userdata: ?*anyopaque,
    address: *const IpAddress,
    options: IpAddress.ConnectOptions,
) IpAddress.ConnectError!Io.net.Socket {
    if (options.mode != .stream) {
        return threaded_vtable.netConnectIp(userdata, address, options);
    }
    const io: Io = .{ .userdata = userdata, .vtable = &cancelable_vtable };
    return pnet.connectStreamIpPosix(io, address, options);
}

fn lookup(
    userdata: ?*anyopaque,
    host_name: HostName,
    resolved: *Answers,
    options: HostName.LookupOptions,
) HostName.LookupError!void {
    const stand_in = g_stand_in.load(.acquire);
    if (isAddress(host_name) or (stand_in == null and !system_lookup_ignores_cancel))
        return threaded_vtable.netLookup(userdata, host_name, resolved, options);

    const io: Io = .{ .userdata = userdata, .vtable = &cancelable_vtable };
    defer resolved.close(io);
    const query = try Query.start(io, stand_in orelse HostName.lookup, host_name, options);
    defer query.release(io);
    while (query.settled.load(.acquire) == 0) try io.futexWait(u32, &query.settled.raw, 0);
    if (query.failure) |failure| return failure;
    for (query.addresses[0..query.address_count]) |address| try put(resolved, io, .{ .address = address });
    const canonical_name = query.canonicalName() orelse return;
    const buffer = options.canonical_name_buffer orelse return;
    @memcpy(buffer[0..canonical_name.len], canonical_name);
    try put(resolved, io, .{ .canonical_name = .{ .bytes = buffer[0..canonical_name.len] } });
}

fn isAddress(host_name: HostName) bool {
    _ = IpAddress.parse(host_name.bytes, 0) catch return false;
    return true;
}

fn put(resolved: *Answers, io: Io, answer: HostName.LookupResult) Io.Cancelable!void {
    resolved.putOne(io, answer) catch |err| switch (err) {
        error.Canceled => |canceled| return canceled,
        error.Closed => {},
    };
}

const Query = struct {
    holders: std.atomic.Value(u32),
    settled: std.atomic.Value(u32),
    ask: Lookup,
    name_buffer: [HostName.max_len]u8,
    name_len: usize,
    port: u16,
    family: ?IpAddress.Family,
    wants_canonical_name: bool,
    addresses: [max_addresses]IpAddress,
    address_count: usize,
    canonical_name_buffer: [HostName.max_len]u8,
    canonical_name_len: ?usize,
    failure: ?HostName.LookupError,

    fn start(io: Io, ask: Lookup, host_name: HostName, options: HostName.LookupOptions) HostName.LookupError!*Query {
        try takeSlot(io);
        const query = process_allocator.create(Query) catch {
            returnSlot(io);
            return error.SystemResources;
        };
        query.* = .{
            .holders = .init(2),
            .settled = .init(0),
            .ask = ask,
            .name_buffer = undefined,
            .name_len = host_name.bytes.len,
            .port = options.port,
            .family = options.family,
            .wants_canonical_name = options.canonical_name_buffer != null,
            .addresses = undefined,
            .address_count = 0,
            .canonical_name_buffer = undefined,
            .canonical_name_len = null,
            .failure = null,
        };
        @memcpy(query.name_buffer[0..query.name_len], host_name.bytes);
        const collector = thread.spawn(.waiter, collect, .{query}) catch {
            process_allocator.destroy(query);
            returnSlot(io);
            return error.SystemResources;
        };
        collector.detach();
        return query;
    }

    fn release(query: *Query, io: Io) void {
        if (query.holders.fetchSub(1, .acq_rel) != 1) return;
        process_allocator.destroy(query);
        returnSlot(io);
    }

    fn hostName(query: *const Query) HostName {
        return .{ .bytes = query.name_buffer[0..query.name_len] };
    }

    fn canonicalName(query: *const Query) ?[]const u8 {
        const len = query.canonical_name_len orelse return null;
        return query.canonical_name_buffer[0..len];
    }

    fn keep(query: *Query, answer: HostName.LookupResult) void {
        switch (answer) {
            .address => |address| {
                if (query.address_count == query.addresses.len) return;
                query.addresses[query.address_count] = address;
                query.address_count += 1;
            },
            .canonical_name => |name| {
                if (name.bytes.ptr != &query.canonical_name_buffer)
                    @memmove(query.canonical_name_buffer[0..name.bytes.len], name.bytes);
                query.canonical_name_len = name.bytes.len;
            },
        }
    }

    fn settle(query: *Query, io: Io, outcome: HostName.LookupError!void) void {
        outcome catch |err| {
            query.failure = switch (err) {
                error.Canceled => error.NameServerFailure,
                else => err,
            };
        };
        query.settled.store(1, .release);
        io.futexWake(u32, &query.settled.raw, 1);
    }
};

fn takeSlot(io: Io) Io.Cancelable!void {
    while (true) {
        const taken = g_in_flight.load(.acquire);
        if (taken >= max_in_flight) {
            try io.futexWait(u32, &g_in_flight.raw, taken);
            continue;
        }
        if (g_in_flight.cmpxchgWeak(taken, taken + 1, .acq_rel, .acquire) == null) return;
    }
}

fn returnSlot(io: Io) void {
    _ = g_in_flight.fetchSub(1, .acq_rel);
    io.futexWake(u32, &g_in_flight.raw, 1);
}

fn collect(query: *Query) void {
    const io = Io.Threaded.global_single_threaded.io();
    defer query.release(io);
    var storage: [16]HostName.LookupResult = undefined;
    var answers: Answers = .init(&storage);
    var outcome: HostName.LookupError!void = {};
    const asker = thread.spawn(.io_worker, askSystem, .{ query, io, &answers, &outcome }) catch {
        query.settle(io, error.SystemResources);
        return;
    };
    while (answers.getOneUncancelable(io)) |answer| query.keep(answer) else |_| {}
    asker.join();
    query.settle(io, outcome);
}

fn askSystem(query: *Query, io: Io, answers: *Answers, outcome: *HostName.LookupError!void) void {
    defer answers.close(io);
    outcome.* = query.ask(query.hostName(), io, answers, .{
        .port = query.port,
        .canonical_name_buffer = if (query.wants_canonical_name) &query.canonical_name_buffer else null,
        .family = query.family,
    });
}

const testing = std.testing;
const StalledNameLookup = @import("test_support.zig").StalledNameLookup;

const Fixed = struct {
    fn twoAddresses(_: HostName, io: Io, answers: *Answers, options: HostName.LookupOptions) HostName.LookupError!void {
        defer answers.close(io);
        const name = "canonical.test";
        answers.putOne(io, .{ .address = .{ .ip4 = .{ .bytes = .{ 192, 0, 2, 7 }, .port = options.port } } }) catch return;
        answers.putOne(io, .{ .address = .{ .ip4 = .{ .bytes = .{ 192, 0, 2, 8 }, .port = options.port } } }) catch return;
        const buffer = options.canonical_name_buffer orelse return;
        @memcpy(buffer[0..name.len], name);
        answers.putOne(io, .{ .canonical_name = .{ .bytes = buffer[0..name.len] } }) catch return;
    }

    fn manyAddresses(_: HostName, io: Io, answers: *Answers, options: HostName.LookupOptions) HostName.LookupError!void {
        defer answers.close(io);
        for (0..4 * max_addresses) |index| {
            answers.putOne(io, .{ .address = .{ .ip4 = .{
                .bytes = .{ 198, 51, 100, @intCast(index % 250) },
                .port = options.port,
            } } }) catch return;
        }
    }

    fn refused(_: HostName, io: Io, answers: *Answers, _: HostName.LookupOptions) HostName.LookupError!void {
        defer answers.close(io);
        return error.UnknownHostName;
    }
};

const Collected = struct {
    addresses: [2 * max_addresses]IpAddress = undefined,
    address_count: usize = 0,
    canonical_name: [HostName.max_len]u8 = undefined,
    canonical_name_len: ?usize = null,

    fn ask(collected: *Collected, io: Io, name: []const u8, port: u16) HostName.LookupError!void {
        var storage: [2 * max_addresses + 1]HostName.LookupResult = undefined;
        var answers: Answers = .init(&storage);
        var canonical_name_buffer: [HostName.max_len]u8 = undefined;
        try HostName.lookup(.{ .bytes = name }, io, &answers, .{
            .port = port,
            .canonical_name_buffer = &canonical_name_buffer,
        });
        while (answers.getOneUncancelable(io)) |answer| switch (answer) {
            .address => |address| {
                collected.addresses[collected.address_count] = address;
                collected.address_count += 1;
            },
            .canonical_name => |canonical_name| {
                @memcpy(collected.canonical_name[0..canonical_name.bytes.len], canonical_name.bytes);
                collected.canonical_name_len = canonical_name.bytes.len;
            },
        } else |_| {}
    }
};

fn settleInFlight(io: Io, expected: u32) !void {
    var waited_ms: u32 = 0;
    while (inFlight() != expected) : (waited_ms += 5) {
        if (waited_ms >= 10_000) return error.TestUnexpectedResult;
        try io.sleep(.fromMilliseconds(5), .awake);
    }
}

fn askAndDiscard(io: Io, name: []const u8) HostName.LookupError!void {
    var collected: Collected = .{};
    return collected.ask(io, name, 443);
}

test "name lookup: only a std.Io.Threaded io is wrapped, and only once" {
    const io = cancelable(testing.io);
    try testing.expect(isCancelable(io));
    try testing.expect(!isCancelable(testing.io));
    try testing.expectEqual(testing.io.userdata, io.userdata);
    try testing.expectEqual(io.vtable, cancelable(io).vtable);
}

test "name lookup: the answer of the resolver arrives in order with the asked port" {
    replaceSystemLookupForTest(Fixed.twoAddresses);
    defer replaceSystemLookupForTest(null);
    const io = cancelable(testing.io);

    var collected: Collected = .{};
    try collected.ask(io, "service.test", 8443);
    try testing.expectEqual(@as(usize, 2), collected.address_count);
    try testing.expectEqual([4]u8{ 192, 0, 2, 7 }, collected.addresses[0].ip4.bytes);
    try testing.expectEqual([4]u8{ 192, 0, 2, 8 }, collected.addresses[1].ip4.bytes);
    try testing.expectEqual(@as(u16, 8443), collected.addresses[0].ip4.port);
    try testing.expectEqualStrings("canonical.test", collected.canonical_name[0..collected.canonical_name_len.?]);
    try settleInFlight(testing.io, 0);
}

test "name lookup: a resolver with more addresses than a query keeps still finishes" {
    replaceSystemLookupForTest(Fixed.manyAddresses);
    defer replaceSystemLookupForTest(null);

    var collected: Collected = .{};
    try collected.ask(cancelable(testing.io), "crowded.test", 443);
    try testing.expectEqual(max_addresses, collected.address_count);
    try settleInFlight(testing.io, 0);
}

test "name lookup: the resolver's refusal is the lookup's error" {
    replaceSystemLookupForTest(Fixed.refused);
    defer replaceSystemLookupForTest(null);

    try testing.expectError(error.UnknownHostName, askAndDiscard(cancelable(testing.io), "absent.test"));
    try settleInFlight(testing.io, 0);
}

test "name lookup: an address literal never reaches the resolver" {
    var stalled = StalledNameLookup.install();
    defer stalled.remove();

    var collected: Collected = .{};
    try collected.ask(cancelable(testing.io), "127.0.0.1", 80);
    try testing.expectEqual(@as(usize, 1), collected.address_count);
    try testing.expectEqual(@as(u32, 0), stalled.asked());
    try testing.expectEqual(@as(u32, 0), inFlight());
}

test "name lookup: the system resolver answers through the abandonable path" {
    replaceSystemLookupForTest(HostName.lookup);
    defer replaceSystemLookupForTest(null);

    var collected: Collected = .{};
    try collected.ask(cancelable(testing.io), "localhost", 80);
    try testing.expect(collected.address_count >= 1);
    for (collected.addresses[0..collected.address_count]) |address| switch (address) {
        .ip4 => |ip4| try testing.expectEqual(@as(u8, 127), ip4.bytes[0]),
        .ip6 => |ip6| try testing.expectEqual(@as(u8, 1), ip6.bytes[15]),
    };
    try settleInFlight(testing.io, 0);
}

test "name lookup: canceling a lookup the resolver never answers returns at once and frees it later" {
    var stalled = StalledNameLookup.install();
    defer stalled.remove();
    const io = cancelable(testing.io);

    var pending = try io.concurrent(askAndDiscard, .{ io, "stalled.test" });
    try stalled.awaitAsked(testing.io, 1);
    const started = Io.Clock.awake.now(testing.io);
    try testing.expectError(error.Canceled, pending.cancel(io));
    const waited = started.untilNow(testing.io, .awake);
    try testing.expect(waited.toMilliseconds() < 2_000);
    try testing.expectEqual(@as(u32, 1), inFlight());

    stalled.release();
    try settleInFlight(testing.io, 0);
}

test "name lookup: lookups past the limit wait for a slot, start no resolver and stay cancelable" {
    var stalled = StalledNameLookup.install();
    defer stalled.remove();
    const io = cancelable(testing.io);

    var abandoned: u32 = 0;
    while (abandoned < max_in_flight) : (abandoned += 1) {
        var pending = try io.concurrent(askAndDiscard, .{ io, "stalled.test" });
        try stalled.awaitAsked(testing.io, abandoned + 1);
        try testing.expectError(error.Canceled, pending.cancel(io));
    }
    try testing.expectEqual(max_in_flight, inFlight());

    var queued = try io.concurrent(askAndDiscard, .{ io, "stalled.test" });
    try testing.io.sleep(.fromMilliseconds(100), .awake);
    try testing.expectEqual(max_in_flight, stalled.asked());
    try testing.expectError(error.Canceled, queued.cancel(io));
    try testing.expectEqual(max_in_flight, inFlight());

    stalled.release();
    try settleInFlight(testing.io, 0);
}

var lookup_test_signal_hits: std.atomic.Value(u32) = .init(0);

fn countLookupTestSignal(_: std.posix.SIG) callconv(.c) void {
    _ = lookup_test_signal_hits.fetchAdd(1, .acq_rel);
}

test "name lookup: cancelable connect finishes on the same socket when interrupted by a signal" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const psync = @import("sync.zig");
    lookup_test_signal_hits.store(0, .release);

    const action: std.posix.Sigaction = .{
        .handler = .{ .handler = countLookupTestSignal },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    var previous: std.posix.Sigaction = undefined;
    std.posix.sigaction(std.posix.SIG.USR1, &action, &previous);
    defer std.posix.sigaction(std.posix.SIG.USR1, &previous, null);

    const listener = try pnet.listenLoopback(0, 1);
    defer pnet.closeSocket(listener.sock);

    var fillers: [32]pnet.Socket = undefined;
    var filler_count: usize = 0;
    defer {
        for (fillers[0..filler_count]) |sock| pnet.closeSocket(sock);
    }

    var in_addr: std.c.sockaddr.in = .{
        .family = std.c.AF.INET,
        .port = std.mem.nativeToBig(u16, listener.port),
        .addr = @bitCast([4]u8{ 127, 0, 0, 1 }),
        .zero = [_]u8{0} ** 8,
    };
    var queue_saturated = false;
    while (filler_count < fillers.len) {
        const sock = std.c.socket(std.c.AF.INET, std.c.SOCK.STREAM, 0);
        if (sock < 0) break;
        if (!pnet.setNonblocking(sock, true)) {
            pnet.closeSocket(sock);
            break;
        }
        const rc = std.c.connect(sock, @ptrCast(&in_addr), @sizeOf(std.c.sockaddr.in));
        if (rc < 0 and !pnet.pollWritable(sock, 15)) {
            pnet.closeSocket(sock);
            queue_saturated = true;
            break;
        }
        fillers[filler_count] = sock;
        filler_count += 1;
    }
    if (!queue_saturated) return error.SkipZigTest;

    const Worker = struct {
        io: Io,
        port: u16,
        tid_bits: std.atomic.Value(usize) = .init(0),
        ready: std.atomic.Value(bool) = .init(false),
        done: std.atomic.Value(bool) = .init(false),
        outcome: IpAddress.ConnectError!Io.net.Stream = error.ConnectionRefused,

        fn run(self: *@This()) void {
            self.tid_bits.store(@intFromPtr(std.c.pthread_self()), .release);
            self.ready.store(true, .release);
            const target = pnet.loopback(self.port);
            self.outcome = IpAddress.connect(&target, self.io, .{ .mode = .stream });
            self.done.store(true, .release);
        }
    };

    const io = cancelable(testing.io);
    var worker = Worker{ .io = io, .port = listener.port };
    const worker_thread = try std.Thread.spawn(.{}, Worker.run, .{&worker});
    while (!worker.ready.load(.acquire)) psync.sleepMs(1);
    psync.sleepMs(25);
    const tid: std.c.pthread_t = @ptrFromInt(worker.tid_bits.load(.acquire));
    _ = std.c.pthread_kill(tid, std.posix.SIG.USR1);
    psync.sleepMs(15);

    var accepted: [fillers.len + 1]pnet.Socket = undefined;
    var accepted_count: usize = 0;
    defer for (accepted[0..accepted_count]) |sock| pnet.closeSocket(sock);
    var answered = false;
    var rounds: usize = 0;
    while (!answered and rounds < 150) : (rounds += 1) {
        if (accepted_count < accepted.len and pnet.pollReadable(listener.sock, 100)) {
            if (pnet.acceptConn(listener.sock)) |conn| {
                accepted[accepted_count] = conn;
                accepted_count += 1;
                _ = pnet.send(conn, "ok");
            }
        }
        if (!worker.done.load(.acquire)) continue;
        const connected = worker.outcome catch break;
        answered = pnet.pollReadable(connected.socket.handle, 10);
    }

    worker_thread.join();
    try testing.expect(lookup_test_signal_hits.load(.acquire) >= 1);
    var stream = try worker.outcome;
    defer stream.close(io);
    try testing.expect(answered);
    var rbuf: [16]u8 = undefined;
    var reader = stream.reader(io, &rbuf);
    var got: [2]u8 = undefined;
    try reader.interface.readSliceAll(&got);
    try testing.expectEqualStrings("ok", &got);
}
