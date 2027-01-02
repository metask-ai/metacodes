const std = @import("std");
const builtin = @import("builtin");
const platform = @import("platform");
const process = platform.process;

pub const Transport = enum { plain, tls };

pub const Ending = enum { close_notify, cut_record };

pub const Options = struct {
    ending: Ending = .close_notify,
    openssl: []const u8 = "openssl",
};

pub const SCRIPT = "tests/_harness/tls_front.py";
pub const REQUIRE_ENV = "METACODES_TEST_REQUIRE_TLS";
pub const WINDOWS_SKIP_REASON = "TLS variants run on Linux and macOS only: the front is a python3 script started by path, " ++
    "python3 on a Windows runner can be the Store alias that never starts, and openssl is not on its PATH; " ++
    "the TLS client under test is std.crypto.tls, the same Zig code on every platform";

const READY_WAIT_MS: i64 = 30_000;
const EXIT_WAIT_MS: i64 = 2_000;

pub const TlsFront = struct {
    child: process.PipeChild,
    port: u16,
    certificate: []u8,
    der: []u8,

    pub fn start(backend_port: u16, options: Options) !*TlsFront {
        if (builtin.os.tag == .windows) return unavailable(WINDOWS_SKIP_REASON);
        var python_buf: [std.fs.max_path_bytes]u8 = undefined;
        const found = platform.exe_lookup.lookup("python3", &python_buf) orelse
            return unavailable("python3 is not on PATH");
        var python_z: [std.fs.max_path_bytes + 1]u8 = undefined;
        const python = try std.fmt.bufPrintZ(&python_z, "{s}", .{found});
        var port_z: [8]u8 = undefined;
        const port_arg = try std.fmt.bufPrintZ(&port_z, "{d}", .{backend_port});
        var openssl_z: [std.fs.max_path_bytes + 1]u8 = undefined;
        const openssl = try std.fmt.bufPrintZ(&openssl_z, "{s}", .{options.openssl});
        const argv = [_]?[*:0]const u8{ python.ptr, SCRIPT, port_arg.ptr, @tagName(options.ending), openssl.ptr, null };
        var child = process.spawnPipesWith(&argv, .{ .inherit_env = true, .stderr_fd = 2 }) catch |err| {
            std.debug.print("TLS front: {s} {s} did not start: {t}\n", .{ python, SCRIPT, err });
            return error.TlsFrontFailed;
        };

        var line_buf: [4096]u8 = undefined;
        const line = readLine(&child, &line_buf) orelse {
            std.debug.print("TLS front: no READY line within {d} ms\n", .{READY_WAIT_MS});
            reap(&child);
            return error.TlsFrontFailed;
        };
        var fields = std.mem.tokenizeScalar(u8, line, ' ');
        const verdict = fields.next() orelse "";
        if (std.mem.eql(u8, verdict, "SKIP")) {
            reap(&child);
            return unavailable(fields.rest());
        }
        errdefer {
            std.debug.print("TLS front: {s}\n", .{line});
            reap(&child);
        }
        if (!std.mem.eql(u8, verdict, "READY")) return error.TlsFrontFailed;
        const port = std.fmt.parseInt(u16, fields.next() orelse "", 10) catch return error.TlsFrontFailed;
        const encoded = fields.next() orelse return error.TlsFrontFailed;
        const gpa = std.heap.page_allocator;
        const decoder = std.base64.url_safe_no_pad.Decoder;
        const der = try gpa.alloc(u8, decoder.calcSizeForSlice(encoded) catch return error.TlsFrontFailed);
        errdefer gpa.free(der);
        decoder.decode(der, encoded) catch return error.TlsFrontFailed;
        const certificate = try gpa.dupe(u8, encoded);
        errdefer gpa.free(certificate);
        const self = try gpa.create(TlsFront);
        self.* = .{ .child = child, .port = port, .certificate = certificate, .der = der };
        return self;
    }

    pub fn stop(self: *TlsFront) void {
        reap(&self.child);
        const gpa = std.heap.page_allocator;
        gpa.free(self.certificate);
        gpa.free(self.der);
        gpa.destroy(self);
    }

    pub fn urlOwned(self: *const TlsFront, allocator: std.mem.Allocator) ![]u8 {
        return std.fmt.allocPrint(allocator, "https://127.0.0.1:{d}/v1/messages", .{self.port});
    }

    pub fn trust(self: *const TlsFront, client: *std.http.Client) !void {
        const now = std.Io.Clock.real.now(client.io);
        const begin: u32 = @intCast(client.ca_bundle.bytes.items.len);
        try client.ca_bundle.bytes.appendSlice(client.allocator, self.der);
        try client.ca_bundle.parseCert(client.allocator, begin, now.toSeconds());
        client.now = now;
    }

    pub fn pinnedToken(self: *const TlsFront, allocator: std.mem.Allocator, secret_hex: []const u8) ![]u8 {
        if (secret_hex.len != 64) return error.InvalidPinnedSecret;
        return std.fmt.allocPrint(allocator, "mcpeer-{s}.{s}", .{ secret_hex, self.certificate });
    }
};

pub const Endpoint = union(Transport) {
    plain: u16,
    tls: *TlsFront,

    pub fn open(transport: Transport, backend_port: u16) !Endpoint {
        return openWith(transport, backend_port, .{});
    }

    pub fn openWith(transport: Transport, backend_port: u16, options: Options) !Endpoint {
        return switch (transport) {
            .plain => .{ .plain = backend_port },
            .tls => .{ .tls = try TlsFront.start(backend_port, options) },
        };
    }

    pub fn close(self: Endpoint) void {
        switch (self) {
            .plain => {},
            .tls => |front| front.stop(),
        }
    }

    pub fn urlOwned(self: Endpoint, allocator: std.mem.Allocator) ![]u8 {
        return switch (self) {
            .plain => |port| std.fmt.allocPrint(allocator, "http://127.0.0.1:{d}/v1/messages", .{port}),
            .tls => |front| front.urlOwned(allocator),
        };
    }

    pub fn trust(self: Endpoint, client: *std.http.Client) !void {
        switch (self) {
            .plain => {},
            .tls => |front| try front.trust(client),
        }
    }
};

var windows_reported = std.atomic.Value(bool).init(false);

fn unavailable(reason: []const u8) error{ SkipZigTest, TlsFrontUnavailable } {
    if (builtin.os.tag == .windows) {
        if (!windows_reported.swap(true, .acq_rel)) std.debug.print("TLS front unavailable, skipping: {s}\n", .{reason});
        return error.SkipZigTest;
    }
    if (required()) {
        std.debug.print("TLS front unavailable while {s}=1: {s}\n", .{ REQUIRE_ENV, reason });
        return error.TlsFrontUnavailable;
    }
    std.debug.print("TLS front unavailable, skipping: {s}\n", .{reason});
    return error.SkipZigTest;
}

fn required() bool {
    const value = std.c.getenv(REQUIRE_ENV) orelse return false;
    return std.mem.eql(u8, std.mem.span(value), "1");
}

fn nowMs() i64 {
    const io = std.Io.Threaded.global_single_threaded.io();
    return std.Io.Clock.awake.now(io).toMilliseconds();
}

fn readLine(child: *const process.PipeChild, buf: []u8) ?[]const u8 {
    const deadline = nowMs() + READY_WAIT_MS;
    var length: usize = 0;
    while (length < buf.len) {
        const left = deadline - nowMs();
        if (left <= 0) return null;
        if (!child.pollReadable(@intCast(left))) continue;
        var byte: [1]u8 = undefined;
        if (child.read(&byte) != 1) return null;
        if (byte[0] == '\n') return buf[0..length];
        buf[length] = byte[0];
        length += 1;
    }
    return null;
}

fn reap(child: *process.PipeChild) void {
    defer child.terminate();
    child.closeStdin();
    child.closeStdout();
    const deadline = nowMs() + EXIT_WAIT_MS;
    while (nowMs() < deadline) {
        switch (child.tryWait()) {
            .exited => return,
            .running => platform.sync.sleepMs(5),
        }
    }
    child.killGroup();
    while (true) {
        switch (child.tryWait()) {
            .exited => return,
            .running => platform.sync.sleepMs(5),
        }
    }
}
