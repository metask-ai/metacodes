//! 可移植 TCP socket。auth OAuth 回调 + serve HTTP server + kgd 共用。
//!
//! 为什么单独一层:Windows 的 socket 是 `SOCKET`(内核对象句柄,非 int fd),不能用
//! `_close/_read/_write`(那是文件 fd 的 CRT 层),必须走 `closesocket/recv/send`;
//! 且任何 socket 调用前必须 `WSAStartup`。POSIX 下 socket 就是普通 fd,read/write/close
//! 通用。两者接口差异被这层吸收,上层(auth/web)只见中立 `Socket` + 语义函数。
//!
//! 只支持我们需要的形态:IPv4/IPv6 字面地址的 listen/accept + connect(`listenAddress`/
//! `connectAddress`;`listenLoopback`/`connectLoopback` 是 127.0.0.1 的包装),阻塞 IO +
//! 可选收/发超时,外加 POSIX UDS。不解析主机名,不做通用 sockets 库(YAGNI)。
//!
//! Only `--web-bind` (#253) asks for an address other than 127.0.0.1. An IPv6
//! socket sets `IPV6_V6ONLY` explicitly, because the platform defaults differ
//! (Linux and macOS 0, Windows 1): the unspecified address `::` is dual-stack
//! (it also accepts IPv4 clients, as "every interface" suggests), every other
//! IPv6 address is IPv6-only.
//!
//! Every socket handed out here is close-on-exec (POSIX) or non-inheritable
//! (Windows) from creation; see "No socket crosses into a child process".

const std = @import("std");
const builtin = @import("builtin");
const pfs = @import("fs.zig"); // 可移植 stat（isSocket 等）——避免 std.c.Stat（linux 下 void）
const pproc = @import("process.zig"); // fork 串行锁(Darwin 建 socket);currentPid(测试唯一 path)
const psync = @import("sync.zig");
const is_windows = builtin.os.tag == .windows;
/// Darwin has neither `SOCK_CLOEXEC` nor `accept4`. Its `std.c.SOCK.CLOEXEC`
/// is a shim for std's own wrappers, not a flag `socket(2)` accepts.
const is_darwin = builtin.os.tag.isDarwin();
const win = std.os.windows;
const ws2 = win.ws2_32; // 只用它的常量/struct(AF/SOCK/SOL/SO/IPPROTO/sockaddr);zig 0.16 未导出函数

// zig 0.16 std 的 ws2_32 只有常量与 struct,零函数 extern。socket 函数与句柄类型手 extern
// (与 process.zig 手 extern kernel32 同款)。SOCKET 是 UINT_PTR(内核对象句柄,非 fd)。
const SOCKET = usize;
const INVALID_SOCKET: SOCKET = ~@as(usize, 0);
const SOCKET_ERROR: i32 = -1;
// WSAStartup 只往里写、我们从不读,故用定长对齐字节块(避开 x86/x64 字段序差异)。x64 实际 ~408B。
const WSADATA = extern struct { data: [512]u8 align(8) = undefined };
const WSAPOLLFD = extern struct { fd: SOCKET, events: i16, revents: i16 };

// 嵌套 namespace:extern 符号名必须是真实 ws2_32 导出名(recv/send/...),但本文件已有同名
// 中立 wrapper(pub fn recv/send),故放进 `sys` 隔离,符号名不受 zig 侧标识符影响。
const sys = struct {
    extern "ws2_32" fn WSAStartup(wVersionRequested: u16, lpWSAData: *WSADATA) callconv(.winapi) i32;
    extern "ws2_32" fn WSASocketW(af: i32, socktype: i32, protocol: i32, lpProtocolInfo: ?*anyopaque, g: u32, dwFlags: u32) callconv(.winapi) SOCKET;
    extern "ws2_32" fn bind(s: SOCKET, addr: *const anyopaque, namelen: i32) callconv(.winapi) i32;
    extern "ws2_32" fn listen(s: SOCKET, backlog: i32) callconv(.winapi) i32;
    extern "ws2_32" fn accept(s: SOCKET, addr: ?*anyopaque, addrlen: ?*i32) callconv(.winapi) SOCKET;
    extern "ws2_32" fn connect(s: SOCKET, addr: *const anyopaque, namelen: i32) callconv(.winapi) i32;
    extern "ws2_32" fn recv(s: SOCKET, buf: [*]u8, len: i32, flags: i32) callconv(.winapi) i32;
    extern "ws2_32" fn send(s: SOCKET, buf: [*]const u8, len: i32, flags: i32) callconv(.winapi) i32;
    extern "ws2_32" fn shutdown(s: SOCKET, how: i32) callconv(.winapi) i32;
    extern "ws2_32" fn closesocket(s: SOCKET) callconv(.winapi) i32;
    extern "ws2_32" fn setsockopt(s: SOCKET, level: i32, optname: i32, optval: [*]const u8, optlen: i32) callconv(.winapi) i32;
    extern "ws2_32" fn getsockname(s: SOCKET, addr: *anyopaque, addrlen: *i32) callconv(.winapi) i32;
    extern "ws2_32" fn WSAPoll(fdArray: [*]WSAPOLLFD, fds: u32, timeout: i32) callconv(.winapi) i32;
    extern "ws2_32" fn ioctlsocket(s: SOCKET, cmd: c_long, argp: *c_ulong) callconv(.winapi) i32;
    extern "ws2_32" fn WSAGetLastError() callconv(.winapi) i32;
    extern "kernel32" fn SetHandleInformation(handle: *anyopaque, mask: u32, flags: u32) callconv(.winapi) c_int;
    extern "kernel32" fn GetHandleInformation(handle: *anyopaque, flags: *u32) callconv(.winapi) c_int;
};

const FIONBIO: c_long = @bitCast(@as(c_ulong, 0x8004667e));
const WSAEWOULDBLOCK: i32 = 10035;
const WSAETIMEDOUT: i32 = 10060;
/// `socket()`'s default: keep it, so only inheritance changes.
const WSA_FLAG_OVERLAPPED: u32 = 0x01;
const WSA_FLAG_NO_HANDLE_INHERIT: u32 = 0x80;
const HANDLE_FLAG_INHERIT: u32 = 0x1;

/// 中立 socket 句柄。POSIX=fd(c_int),Windows=SOCKET(UINT_PTR)。
pub const Socket = if (is_windows) SOCKET else c_int;

/// An IPv4 or IPv6 address with a port (std's value type; parsing and
/// formatting are pure, no `Io` needed). `format` prints `1.2.3.4:80` and
/// `[::1]:80`, the host:port part of a URL.
pub const IpAddress = std.Io.net.IpAddress;

pub const Error = error{
    SocketFailed,
    BindFailed,
    ListenFailed,
    ConnectFailed,
    GetSocknameFailed,
    WsaStartupFailed,
};

pub const Listener = struct {
    sock: Socket,
    /// 实际绑定端口(port=0 时内核分配,getsockname 读回)。
    port: u16,
};

/// Windows 首次 socket 调用前必须 WSAStartup。refcounted 且可重入,进程生命周期不 cleanup。
var wsa_started = std.atomic.Value(bool).init(false);

fn ensureStartup() Error!void {
    if (!is_windows) return;
    if (wsa_started.load(.acquire)) return; // 已 startup 完成
    // **不**预置标志:必须 WSAStartup 真正返回成功后才置真——否则并发线程见"预置真"会
    // 在 WSAStartup 未完成时就 socket() → WSANOTINITIALISED。并发首调重复 WSAStartup 无害
    // (refcounted),置真幂等。
    var data: WSADATA = undefined;
    if (sys.WSAStartup(0x0202, &data) != 0) return error.WsaStartupFailed; // MAKEWORD(2,2)=0x0202
    wsa_started.store(true, .release);
}

fn isValid(s: Socket) bool {
    if (is_windows) return s != INVALID_SOCKET;
    return s >= 0;
}

// ============================================================================
// IP literals
// ============================================================================

pub const AddressError = error{
    /// Not an IPv4 or IPv6 literal. Host names are never resolved here.
    InvalidAddress,
    /// An IPv6 literal with a zone (`fe80::1%en0`): naming the interface
    /// needs a lookup this layer does not do.
    ScopedAddress,
    /// `::ffff:a.b.c.d`: spell the IPv4 literal instead, so one address has
    /// one spelling and one socket family.
    Ipv4Mapped,
};

/// The longest textual IPv6 address (INET6_ADDRSTRLEN - 1). Also keeps std's
/// IPv6 parser, which indexes the text with a `u8`, inside its range.
const MAX_IP_TEXT: usize = 45;
const IPV4_MAPPED_PREFIX = [12]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff };

/// Parse an IPv4 literal (`127.0.0.1`, `0.0.0.0`) or an IPv6 literal (`::1`,
/// `::`, also bracketed as `[::1]`) into an address with `port`. Nothing is
/// resolved: a host name is `error.InvalidAddress`. A bracketed literal must
/// be IPv6, as in a URL.
pub fn parseIpLiteral(text: []const u8, port: u16) AddressError!IpAddress {
    var literal = text;
    const bracketed = literal.len >= 2 and literal[0] == '[' and literal[literal.len - 1] == ']';
    if (bracketed) literal = literal[1 .. literal.len - 1];
    if (literal.len == 0 or literal.len > MAX_IP_TEXT) return error.InvalidAddress;
    if (std.mem.indexOfScalar(u8, literal, '%') != null) return error.ScopedAddress;
    if (!bracketed) {
        if (std.Io.net.Ip4Address.parse(literal, port)) |ip4| return .{ .ip4 = ip4 } else |_| {}
    }
    const ip6 = std.Io.net.Ip6Address.parse(literal, port) catch return error.InvalidAddress;
    if (std.mem.eql(u8, ip6.bytes[0..12], &IPV4_MAPPED_PREFIX)) return error.Ipv4Mapped;
    return .{ .ip6 = ip6 };
}

/// 127.0.0.0/8 or ::1. The unspecified addresses (0.0.0.0, ::) are not
/// loopback: they bind every interface.
pub fn isLoopbackAddress(address: IpAddress) bool {
    return switch (address) {
        .ip4 => |ip4| ip4.bytes[0] == 127,
        .ip6 => |ip6| std.mem.eql(u8, &ip6.bytes, &std.Io.net.Ip6Address.loopback(0).bytes),
    };
}

/// 0.0.0.0 or ::, the "every interface" addresses.
pub fn isUnspecifiedAddress(address: IpAddress) bool {
    return switch (address) {
        .ip4 => |ip4| std.mem.allEqual(u8, &ip4.bytes, 0),
        .ip6 => |ip6| std.mem.allEqual(u8, &ip6.bytes, 0),
    };
}

/// 127.0.0.1:port.
pub fn loopback(port: u16) IpAddress {
    return .{ .ip4 = .loopback(port) };
}

// The two sockaddr shapes, laid out by the platform (Darwin's carry a length
// byte, which the defaults fill in). A union of both is large enough for
// whatever getsockname returns for a socket of either family.
const SockaddrIn = if (is_windows) ws2.sockaddr.in else std.c.sockaddr.in;
const SockaddrIn6 = if (is_windows) ws2.sockaddr.in6 else std.c.sockaddr.in6;
const SockaddrAny = extern union { in: SockaddrIn, in6: SockaddrIn6 };
const SockLen = if (is_windows) i32 else std.c.socklen_t;

/// `address` as the sockaddr the socket calls take, with its length.
fn sockaddrOf(address: IpAddress) struct { raw: SockaddrAny, len: SockLen } {
    return switch (address) {
        .ip4 => |ip4| .{
            .raw = .{
                .in = .{
                    .family = if (is_windows) ws2.AF.INET else std.c.AF.INET,
                    .port = std.mem.nativeToBig(u16, ip4.port),
                    .addr = @bitCast(ip4.bytes), // already network order
                    .zero = [_]u8{0} ** 8,
                },
            },
            .len = @sizeOf(SockaddrIn),
        },
        .ip6 => |ip6| .{ .raw = .{ .in6 = .{
            .family = if (is_windows) ws2.AF.INET6 else std.c.AF.INET6,
            .port = std.mem.nativeToBig(u16, ip6.port),
            .flowinfo = 0,
            .addr = ip6.bytes,
            .scope_id = 0,
        } }, .len = @sizeOf(SockaddrIn6) },
    };
}

// ============================================================================
// No socket crosses into a child process
// ============================================================================
//
// Every socket this module returns is close-on-exec (POSIX) or non-inheritable
// (Windows) from creation. Before that, each later fork+exec — a Bash job, a
// hook, an MCP server — took the listener and every open connection with it.
// A job that outlived metacodes kept the `--web` port bound, so the next
// `--web` on it failed to bind, and kept the browser's SSE connection open
// after metacodes closed it, so the page never saw its stream end.

/// POSIX `socket` whose descriptor is close-on-exec from the moment it exists.
/// Linux sets the flag in the same call. Darwin needs a second one, so both
/// run under the fork serial lock: no fork that takes it (every spawn in
/// `process.zig`, the teammate fork) lands between them.
fn socketCloexec(domain: c_uint, sock_type: c_uint) ?Socket {
    if (!is_darwin) {
        const s = std.c.socket(domain, sock_type | std.c.SOCK.CLOEXEC, 0);
        return if (s >= 0) s else null;
    }
    pproc.forkSerialLock();
    defer pproc.forkSerialUnlock();
    const s = std.c.socket(domain, sock_type, 0);
    if (s < 0) return null;
    if (!setCloseOnExec(s)) {
        _ = std.c.close(s);
        return null;
    }
    return s;
}

fn setCloseOnExec(fd: c_int) bool {
    const current = std.c.fcntl(fd, std.c.F.GETFD);
    return current >= 0 and std.c.fcntl(fd, std.c.F.SETFD, current | std.c.FD_CLOEXEC) >= 0;
}

fn newTcp(family: IpAddress.Family) Error!Socket {
    try ensureStartup();
    if (is_windows) {
        const af: i32 = switch (family) {
            .ip4 => ws2.AF.INET,
            .ip6 => ws2.AF.INET6,
        };
        const s = sys.WSASocketW(af, ws2.SOCK.STREAM, ws2.IPPROTO.TCP, null, 0, WSA_FLAG_OVERLAPPED | WSA_FLAG_NO_HANDLE_INHERIT);
        if (!isValid(s)) return error.SocketFailed;
        return s;
    }
    const domain: c_uint = switch (family) {
        .ip4 => std.c.AF.INET,
        .ip6 => std.c.AF.INET6,
    };
    return socketCloexec(domain, std.c.SOCK.STREAM) orelse error.SocketFailed;
}

// IPPROTO_IPV6 is 41 everywhere; IPV6_V6ONLY is 26 on Linux and 27 on Darwin,
// the BSDs and Windows (ws2ipdef.h). std exports neither for Darwin or ws2.
const IPPROTO_IPV6: i32 = 41;
const IPV6_V6ONLY: u32 = if (builtin.os.tag == .linux) 26 else 27;

/// Set IPV6_V6ONLY to `only` (must precede bind). False when the stack refuses.
fn setV6Only(s: Socket, only: bool) bool {
    const value: c_int = @intFromBool(only);
    if (is_windows) {
        return sys.setsockopt(s, IPPROTO_IPV6, @intCast(IPV6_V6ONLY), @ptrCast(&value), @sizeOf(c_int)) == 0;
    }
    return std.c.setsockopt(s, IPPROTO_IPV6, IPV6_V6ONLY, &value, @sizeOf(c_int)) == 0;
}

// Windows 的 SO_REUSEADDR 语义 ≠ POSIX:它允许**别的进程**重绑同一 loopback 端口(本机劫持
// 面——恶意进程抢 auth 回调/serve 端口)。Windows 正解是 SO_EXCLUSIVEADDRUSE(独占,防抢),
// 值 = ~SO_REUSEADDR = ~4 = -5。POSIX 仍用 SO_REUSEADDR(仅 TIME_WAIT 快速重绑,无劫持语义)。
const SO_EXCLUSIVEADDRUSE: i32 = ~@as(i32, 4);

fn setReuseAddr(s: Socket) void {
    const yes: c_int = 1;
    if (is_windows) {
        _ = sys.setsockopt(s, ws2.SOL.SOCKET, SO_EXCLUSIVEADDRUSE, @ptrCast(&yes), @sizeOf(c_int));
    } else {
        _ = std.c.setsockopt(s, std.c.SOL.SOCKET, std.c.SO.REUSEADDR, &yes, @sizeOf(c_int));
    }
}

/// 绑 127.0.0.1:port(0=内核分配)+ REUSEADDR + listen(backlog),读回真实端口。
pub fn listenLoopback(port: u16, backlog: u31) Error!Listener {
    return listenAddress(loopback(port), backlog);
}

/// Bind `address` (an IPv4 or IPv6 literal; port 0 = kernel-assigned) with
/// REUSEADDR (SO_EXCLUSIVEADDRUSE on Windows) and listen. The returned port is
/// read back with getsockname. An IPv6 socket gets an explicit IPV6_V6ONLY:
/// off for `::` (dual-stack), on for every other IPv6 address (see the header).
pub fn listenAddress(address: IpAddress, backlog: u31) Error!Listener {
    const family: IpAddress.Family = address;
    const s = try newTcp(family);
    errdefer closeSocket(s);
    setReuseAddr(s);
    if (family == .ip6 and !setV6Only(s, !isUnspecifiedAddress(address))) return error.SocketFailed;

    const addr = sockaddrOf(address);
    if (is_windows) {
        if (sys.bind(s, @ptrCast(&addr.raw), addr.len) != 0) return error.BindFailed;
        if (sys.listen(s, backlog) != 0) return error.ListenFailed;
    } else {
        if (std.c.bind(s, @ptrCast(&addr.raw), addr.len) < 0) return error.BindFailed;
        if (std.c.listen(s, backlog) < 0) return error.ListenFailed;
    }

    var bound: SockaddrAny = undefined;
    var bound_len: SockLen = @sizeOf(SockaddrAny);
    if (is_windows) {
        if (sys.getsockname(s, @ptrCast(&bound), &bound_len) != 0) return error.GetSocknameFailed;
    } else {
        if (std.c.getsockname(s, @ptrCast(&bound), &bound_len) < 0) return error.GetSocknameFailed;
    }
    const wire_port = switch (family) {
        .ip4 => bound.in.port,
        .ip6 => bound.in6.port,
    };
    return .{ .sock = s, .port = std.mem.bigToNative(u16, wire_port) };
}

/// 阻塞 accept 一个连接。出错返 null(调用方据自身 closing 标志决定退出 vs 重试)。
///
/// The connection is close-on-exec like every socket here; Linux gets that
/// from `accept4` in one call. Darwin marks it right after `accept` returns,
/// outside the fork serial lock: `accept` blocks until a client connects, and
/// holding the lock that long would stall every spawn. Nor can it become a
/// `poll` plus a non-blocking `accept` under the lock, because closing the
/// listener wakes a blocked `accept` but not a `poll` on it (measured on
/// macOS), so the web and UDS servers would never stop. A fork that lands
/// between the two calls can still take that one connection along, the trade
/// Zig's std and Go make on Darwin too.
pub fn acceptConn(listener: Socket) ?Socket {
    if (is_windows) {
        const c = sys.accept(listener, null, null);
        if (c == INVALID_SOCKET) return null;
        // Not left to whatever `accept` copies from the listener. Best effort:
        // a layered service provider that refuses leaves a handle only a
        // CreateProcess inheriting every handle could pass on, and metacodes
        // makes none.
        _ = sys.SetHandleInformation(@ptrFromInt(c), HANDLE_FLAG_INHERIT, 0);
        return c;
    } else {
        var caddr: std.c.sockaddr = undefined;
        var alen: std.c.socklen_t = @sizeOf(@TypeOf(caddr));
        if (!is_darwin) {
            const c = std.c.accept4(listener, &caddr, &alen, std.c.SOCK.CLOEXEC);
            return if (c >= 0) c else null;
        }
        const c = std.c.accept(listener, &caddr, &alen);
        if (c < 0) return null;
        if (!setCloseOnExec(c)) {
            _ = std.c.close(c);
            return null;
        }
        return c;
    }
}

/// True when `s` has a pending connection (listening socket), readable bytes,
/// or a peer that closed or failed within `timeout_ms`; false on timeout or
/// poll error. Lets a blocking accept loop check an AbortSignal between waits
/// without non-blocking sockets. A closed peer counts so that the caller's
/// `recv` returns 0 or fails at once: WSAPoll reports a graceful close as
/// POLLHUP alone, so checking only POLLRDNORM left a server polling a peer
/// that connected and closed without a byte until its deadline.
pub fn pollReadable(s: Socket, timeout_ms: u32) bool {
    if (is_windows) {
        const POLLRDNORM: i16 = 0x0100; // ws2_32 does not export constants in this std
        const POLLERR: i16 = 0x0001;
        const POLLHUP: i16 = 0x0002;
        var pfd = WSAPOLLFD{ .fd = s, .events = POLLRDNORM, .revents = 0 };
        const fds: [*]WSAPOLLFD = @ptrCast(&pfd);
        if (sys.WSAPoll(fds, 1, @intCast(timeout_ms)) <= 0) return false;
        return (pfd.revents & (POLLRDNORM | POLLERR | POLLHUP)) != 0;
    } else {
        var pfd = std.c.pollfd{ .fd = s, .events = std.c.POLL.IN, .revents = 0 };
        const fds: [*]std.c.pollfd = @ptrCast(&pfd);
        if (std.c.poll(fds, 1, @intCast(timeout_ms)) <= 0) return false;
        return (pfd.revents & (std.c.POLL.IN | std.c.POLL.ERR | std.c.POLL.HUP)) != 0;
    }
}

/// socket 是否在 timeout_ms 内可写,或已经出错/对端关闭。后两种也返回 true:
/// 调用方接着 send 会立刻失败,这正是我们要的——否则一个已经死掉的对端要一直
/// 等到 deadline 才被发现。
pub fn pollWritable(s: Socket, timeout_ms: u32) bool {
    if (is_windows) {
        const POLLWRNORM: i16 = 0x0010; // ws2_32 does not export constants in this std
        const POLLERR: i16 = 0x0001;
        const POLLHUP: i16 = 0x0002;
        var pfd = WSAPOLLFD{ .fd = s, .events = POLLWRNORM, .revents = 0 };
        const fds: [*]WSAPOLLFD = @ptrCast(&pfd);
        if (sys.WSAPoll(fds, 1, @intCast(timeout_ms)) <= 0) return false;
        return (pfd.revents & (POLLWRNORM | POLLERR | POLLHUP)) != 0;
    } else {
        var pfd = std.c.pollfd{ .fd = s, .events = std.c.POLL.OUT, .revents = 0 };
        const fds: [*]std.c.pollfd = @ptrCast(&pfd);
        if (std.c.poll(fds, 1, @intCast(timeout_ms)) <= 0) return false;
        return (pfd.revents & (std.c.POLL.OUT | std.c.POLL.ERR | std.c.POLL.HUP)) != 0;
    }
}

/// 把 socket 设成非阻塞。可写只保证"有一些空间",而 send 递交的是整段剩余数据:
/// 空间不够时阻塞式 send 仍会挂住,poll 挡不住。非阻塞 + EAGAIN 重试才让
/// deadline 真正可执行。
pub fn setNonblocking(s: Socket, enable: bool) bool {
    if (is_windows) {
        var mode: c_ulong = if (enable) 1 else 0;
        return sys.ioctlsocket(s, FIONBIO, &mode) == 0;
    }
    const flags = std.c.fcntl(s, std.c.F.GETFL, @as(c_int, 0));
    if (flags < 0) return false;
    const nonblock: c_int = @bitCast(@as(u32, @bitCast(std.c.O{ .NONBLOCK = true })));
    const updated = if (enable) flags | nonblock else flags & ~nonblock;
    return std.c.fcntl(s, std.c.F.SETFL, updated) >= 0;
}

/// send 的结果三分:写了多少、对端还没准备好(重试)、失败。
pub const SendResult = union(enum) { sent: usize, would_block, failed };

pub fn sendSome(s: Socket, buf: []const u8) SendResult {
    if (is_windows) {
        const n = sys.send(s, buf.ptr, @intCast(buf.len), 0);
        if (n == SOCKET_ERROR) {
            return if (sys.WSAGetLastError() == WSAEWOULDBLOCK) .would_block else .failed;
        }
        return .{ .sent = @intCast(n) };
    }
    const n = std.c.write(s, buf.ptr, buf.len);
    if (n > 0) return .{ .sent = @intCast(n) };
    if (n == 0) return .failed;
    const err = std.c._errno().*;
    if (err == @intFromEnum(std.c.E.AGAIN) or err == @intFromEnum(std.c.E.INTR)) return .would_block;
    return .failed;
}

/// 连 127.0.0.1:port。
pub fn connectLoopback(port: u16) Error!Socket {
    return connectAddress(loopback(port));
}

/// Connect to `address` (an IPv4 or IPv6 literal with its port).
pub fn connectAddress(address: IpAddress) Error!Socket {
    const s = try newTcp(address);
    errdefer closeSocket(s);
    const addr = sockaddrOf(address);
    if (is_windows) {
        if (sys.connect(s, @ptrCast(&addr.raw), addr.len) != 0) return error.ConnectFailed;
    } else {
        connectPosixWithOps(s, @ptrCast(&addr.raw), addr.len, null, .none, .{}) catch return error.ConnectFailed;
    }
    return s;
}

const ConnectCallResult = union(enum) {
    connected,
    already_connected,
    pending,
    failed: std.c.E,
    unnamed_failure,
};

const PollOutResult = enum {
    ready,
    timed_out,
    interrupted,
    resources,
    bug,
};

const SocketErrorResult = union(enum) {
    clear,
    err: std.c.E,
    unnamed_err,
    failed: IpAddress.ConnectError,
};

const PeerNameResult = enum {
    connected,
    not_connected,
    bug,
};

const PosixConnectOps = struct {
    set_nonblocking: *const fn (c_int, bool) bool = setNonblockingPosix,
    connect: *const fn (c_int, *const std.c.sockaddr, std.c.socklen_t) ConnectCallResult = rawConnectPosix,
    poll_out: *const fn (c_int, i32) PollOutResult = rawPollOutPosix,
    socket_error: *const fn (c_int) SocketErrorResult = rawSocketErrorPosix,
    peer_name: *const fn (c_int) PeerNameResult = rawPeerNamePosix,
};

fn setNonblockingPosix(fd: c_int, enable: bool) bool {
    if (is_windows) unreachable;
    return setNonblocking(fd, enable);
}

fn rawConnectPosix(fd: c_int, addr: *const std.c.sockaddr, len: std.c.socklen_t) ConnectCallResult {
    if (is_windows) unreachable;
    if (std.c.connect(fd, addr, len) == 0) return .connected;
    const tag = pfs.errnoTag(pfs.lastErrno()) orelse return .unnamed_failure;
    return switch (tag) {
        .ISCONN => .already_connected,
        .INTR, .INPROGRESS, .ALREADY => .pending,
        else => .{ .failed = tag },
    };
}

fn rawPollOutPosix(fd: c_int, timeout_ms: i32) PollOutResult {
    if (is_windows) unreachable;
    var pfd = std.c.pollfd{ .fd = fd, .events = std.c.POLL.OUT, .revents = 0 };
    const fds: [*]std.c.pollfd = @ptrCast(&pfd);
    const n = std.c.poll(fds, 1, timeout_ms);
    if (n == 0) return .timed_out;
    if (n < 0) {
        if (pfs.lastErrnoIs(.INTR) or pfs.lastErrnoIs(.AGAIN)) return .interrupted;
        if (pfs.lastErrnoIs(.NOMEM)) return .resources;
        return .bug;
    }
    if ((pfd.revents & std.c.POLL.NVAL) != 0) return .bug;
    if ((pfd.revents & (std.c.POLL.OUT | std.c.POLL.ERR | std.c.POLL.HUP)) != 0) return .ready;
    return .timed_out;
}

fn rawSocketErrorPosix(fd: c_int) SocketErrorResult {
    if (is_windows) unreachable;
    var raw_err: c_int = 0;
    var opt_len: std.c.socklen_t = @sizeOf(c_int);
    while (true) {
        if (std.c.getsockopt(fd, std.c.SOL.SOCKET, std.c.SO.ERROR, @ptrCast(&raw_err), &opt_len) == 0) break;
        if (pfs.lastErrnoIs(.INTR)) continue;
        const tag = pfs.errnoTag(pfs.lastErrno()) orelse return .{ .failed = error.ConnectionResetByPeer };
        return switch (tag) {
            .BADF, .NOTSOCK, .FAULT, .INVAL => .{ .failed = error.Unexpected },
            .NOBUFS, .NOMEM => .{ .failed = error.SystemResources },
            else => .{ .failed = error.ConnectionResetByPeer },
        };
    }
    if (raw_err == 0) return .clear;
    if (pfs.errnoTag(raw_err)) |tag| return .{ .err = tag };
    return .unnamed_err;
}

fn rawPeerNamePosix(fd: c_int) PeerNameResult {
    if (is_windows) unreachable;
    var peer: std.c.sockaddr.storage = undefined;
    var peer_len: std.c.socklen_t = @sizeOf(std.c.sockaddr.storage);
    while (true) {
        if (std.c.getpeername(fd, @ptrCast(&peer), &peer_len) == 0) return .connected;
        if (pfs.lastErrnoIs(.INTR)) continue;
        const tag = pfs.errnoTag(pfs.lastErrno()) orelse return .not_connected;
        return switch (tag) {
            .BADF, .NOTSOCK, .FAULT => .bug,
            else => .not_connected,
        };
    }
}

fn mapImmediateConnectErrnoPosix(tag: std.c.E) IpAddress.ConnectError {
    return switch (tag) {
        .ADDRNOTAVAIL, .ADDRINUSE, .AGAIN => error.AddressUnavailable,
        .AFNOSUPPORT => error.AddressFamilyUnsupported,
        .CONNREFUSED => error.ConnectionRefused,
        .CONNRESET, .CONNABORTED, .PIPE => error.ConnectionResetByPeer,
        .HOSTUNREACH => error.HostUnreachable,
        .NETUNREACH => error.NetworkUnreachable,
        .TIMEDOUT => error.Timeout,
        .ACCES, .PERM => error.AccessDenied,
        .NETDOWN => error.NetworkDown,
        .NOBUFS, .NOMEM => error.SystemResources,
        .PROTOTYPE => error.SocketModeUnsupported,
        else => error.Unexpected,
    };
}

fn mapPendingSocketErrorPosix(tag: std.c.E) IpAddress.ConnectError {
    return switch (tag) {
        .ADDRNOTAVAIL, .ADDRINUSE, .AGAIN => error.AddressUnavailable,
        .AFNOSUPPORT => error.AddressFamilyUnsupported,
        .CONNREFUSED => error.ConnectionRefused,
        .CONNRESET, .CONNABORTED, .PIPE => error.ConnectionResetByPeer,
        .HOSTUNREACH => error.HostUnreachable,
        .NETUNREACH => error.NetworkUnreachable,
        .TIMEDOUT => error.Timeout,
        .ACCES, .PERM => error.AccessDenied,
        .NETDOWN => error.NetworkDown,
        .NOBUFS, .NOMEM => error.SystemResources,
        else => error.ConnectionResetByPeer,
    };
}

const VerifyConnectedState = union(enum) {
    connected,
    still_connecting,
};

fn verifyConnectedPosix(fd: c_int, ops: PosixConnectOps, allow_pending: bool) IpAddress.ConnectError!VerifyConnectedState {
    switch (ops.socket_error(fd)) {
        .clear => {},
        .err => |tag| {
            if (allow_pending and (tag == .INPROGRESS or tag == .ALREADY)) return .still_connecting;
            return mapPendingSocketErrorPosix(tag);
        },
        .unnamed_err => return error.ConnectionResetByPeer,
        .failed => |err| return err,
    }
    switch (ops.peer_name(fd)) {
        .connected => return .connected,
        .bug => return error.Unexpected,
        .not_connected => {
            switch (ops.socket_error(fd)) {
                .err => |tag| {
                    if (tag != .INPROGRESS and tag != .ALREADY) return mapPendingSocketErrorPosix(tag);
                },
                .unnamed_err => return error.ConnectionResetByPeer,
                .failed => |err| return err,
                .clear => {},
            }
            return error.ConnectionResetByPeer;
        },
    }
}

fn connectPosixWithOps(
    fd: c_int,
    addr: *const std.c.sockaddr,
    addr_len: std.c.socklen_t,
    io: ?std.Io,
    timeout: std.Io.Timeout,
    ops: PosixConnectOps,
) IpAddress.ConnectError!void {
    if (is_windows) unreachable;
    if (io) |active_io| try active_io.checkCancel();
    const deadline = if (io) |active_io| timeout.toDeadline(active_io) else std.Io.Timeout.none;
    if (!ops.set_nonblocking(fd, true)) return error.Unexpected;

    switch (ops.connect(fd, addr, addr_len)) {
        .connected => {
            if (!ops.set_nonblocking(fd, false)) return error.Unexpected;
            return;
        },
        .already_connected => {
            _ = try verifyConnectedPosix(fd, ops, false);
            if (!ops.set_nonblocking(fd, false)) return error.Unexpected;
            return;
        },
        .pending => {},
        .failed => |tag| return mapImmediateConnectErrnoPosix(tag),
        .unnamed_failure => return error.Unexpected,
    }

    const default_slice_ms: i32 = if (io != null) 20 else 50;
    while (true) {
        if (io) |active_io| try active_io.checkCancel();
        var wait_ms: i32 = default_slice_ms;
        if (io) |active_io| {
            if (deadline.toDurationFromNow(active_io)) |remaining| {
                if (remaining.raw.nanoseconds <= 0) return error.Timeout;
                const ceil_ms = @divTrunc(remaining.raw.nanoseconds + std.time.ns_per_ms - 1, std.time.ns_per_ms);
                if (ceil_ms < wait_ms) wait_ms = @intCast(@max(ceil_ms, 1));
            }
        }
        switch (ops.poll_out(fd, wait_ms)) {
            .interrupted, .timed_out => continue,
            .resources => return error.SystemResources,
            .bug => return error.Unexpected,
            .ready => switch (try verifyConnectedPosix(fd, ops, true)) {
                .still_connecting => continue,
                .connected => {
                    if (!ops.set_nonblocking(fd, false)) return error.Unexpected;
                    return;
                },
            },
        }
    }
}

fn mapOpenSocketErrnoPosix(raw_errno: c_int) IpAddress.ConnectError {
    const tag = pfs.errnoTag(raw_errno) orelse return error.Unexpected;
    return switch (tag) {
        .AFNOSUPPORT => error.AddressFamilyUnsupported,
        .INVAL => error.ProtocolUnsupportedBySystem,
        .MFILE => error.ProcessFdQuotaExceeded,
        .NFILE => error.SystemFdQuotaExceeded,
        .NOBUFS, .NOMEM => error.SystemResources,
        .PROTONOSUPPORT => error.ProtocolUnsupportedByAddressFamily,
        .PROTOTYPE => error.SocketModeUnsupported,
        .ACCES, .PERM => error.AccessDenied,
        else => error.Unexpected,
    };
}

fn openStreamSocketPosix(
    io: std.Io,
    address: *const IpAddress,
    protocol: ?std.Io.net.Protocol,
) IpAddress.ConnectError!c_int {
    if (is_windows) unreachable;
    const domain: c_uint = switch (address.*) {
        .ip4 => std.c.AF.INET,
        .ip6 => std.c.AF.INET6,
    };
    const proto: c_uint = if (protocol) |p| @intCast(@intFromEnum(p)) else 0;
    while (true) {
        try io.checkCancel();
        if (!is_darwin) {
            const fd = std.c.socket(domain, std.c.SOCK.STREAM | std.c.SOCK.CLOEXEC, proto);
            if (fd >= 0) return fd;
            if (pfs.lastErrnoIs(.INTR)) continue;
            return mapOpenSocketErrnoPosix(pfs.lastErrno());
        }
        pproc.forkSerialLock();
        const fd = std.c.socket(domain, std.c.SOCK.STREAM, proto);
        const saved_errno = if (fd < 0) pfs.lastErrno() else 0;
        const cloexec_ok = if (fd >= 0) setCloseOnExec(fd) else false;
        if (fd >= 0 and !cloexec_ok) _ = std.c.close(fd);
        pproc.forkSerialUnlock();
        if (fd >= 0) {
            if (!cloexec_ok) return error.Unexpected;
            return fd;
        }
        if (saved_errno == @intFromEnum(std.c.E.INTR)) continue;
        return mapOpenSocketErrnoPosix(saved_errno);
    }
}

fn posixSockaddrOf(address: *const IpAddress) struct { raw: SockaddrAny, len: std.c.socklen_t } {
    if (is_windows) unreachable;
    return switch (address.*) {
        .ip4 => |ip4| .{
            .raw = .{
                .in = .{
                    .family = std.c.AF.INET,
                    .port = std.mem.nativeToBig(u16, ip4.port),
                    .addr = @bitCast(ip4.bytes),
                    .zero = [_]u8{0} ** 8,
                },
            },
            .len = @sizeOf(SockaddrIn),
        },
        .ip6 => |ip6| .{
            .raw = .{
                .in6 = .{
                    .family = std.c.AF.INET6,
                    .port = std.mem.nativeToBig(u16, ip6.port),
                    .flowinfo = ip6.flow,
                    .addr = ip6.bytes,
                    .scope_id = ip6.interface.index,
                },
            },
            .len = @sizeOf(SockaddrIn6),
        },
    };
}

fn readLocalAddressPosix(fd: c_int, fallback_family: IpAddress.Family) IpAddress.ConnectError!IpAddress {
    if (is_windows) unreachable;
    var bound: SockaddrAny = undefined;
    var bound_len: std.c.socklen_t = @sizeOf(SockaddrAny);
    while (true) {
        if (std.c.getsockname(fd, @ptrCast(&bound), &bound_len) == 0) break;
        if (pfs.lastErrnoIs(.INTR)) continue;
        return error.Unexpected;
    }
    return switch (fallback_family) {
        .ip4 => .{
            .ip4 = .{
                .bytes = @bitCast(bound.in.addr),
                .port = std.mem.bigToNative(u16, bound.in.port),
            },
        },
        .ip6 => .{
            .ip6 = .{
                .bytes = bound.in6.addr,
                .port = std.mem.bigToNative(u16, bound.in6.port),
                .flow = bound.in6.flowinfo,
                .interface = .{ .index = bound.in6.scope_id },
            },
        },
    };
}

pub fn connectStreamIpPosix(
    io: std.Io,
    address: *const IpAddress,
    options: IpAddress.ConnectOptions,
) IpAddress.ConnectError!std.Io.net.Socket {
    if (is_windows) unreachable;
    const fd = try openStreamSocketPosix(io, address, options.protocol);
    errdefer closeSocket(fd);
    const addr = posixSockaddrOf(address);
    try connectPosixWithOps(fd, @ptrCast(&addr.raw), addr.len, io, options.timeout, .{});
    const local_address = try readLocalAddressPosix(fd, address.*);
    return .{ .handle = fd, .address = local_address };
}

// ============================================================================
// Listener lookup: is anything listening on 127.0.0.1:port, without connecting.
// ============================================================================

pub const ListenState = enum {
    /// A TCP socket listens on 127.0.0.1:port or on the IPv4 wildcard.
    listening,
    /// Nothing listens there: a connect would be refused.
    not_listening,
    /// This platform cannot tell without connecting, or the lookup failed.
    unknown,
};

/// Whether TCP 127.0.0.1:`port` has a listener, answered without connecting.
///
/// Windows answers from the kernel's IPv4 listener table. There, a connect to
/// a loopback port nobody listens on is not refused at once: the stack resends
/// the SYN after each RST and gives up after about 2 s. Probing by connecting
/// also hands a single-threaded server an empty connection it has to retire.
/// POSIX refuses such a connect immediately and has no portable listener
/// table, so it answers `.unknown` and callers connect as before.
pub fn loopbackListenState(port: u16) ListenState {
    if (!is_windows) return .unknown;
    const get_table = tcp_table.resolve() orelse return .unknown;
    var stack_buffer: [16 * 1024]u8 align(@alignOf(MibTcpRow)) = undefined;
    var heap_buffer: ?[]align(@alignOf(MibTcpRow)) u8 = null;
    defer if (heap_buffer) |buffer| std.heap.page_allocator.free(buffer);
    var buffer: []align(@alignOf(MibTcpRow)) u8 = &stack_buffer;
    // The table can grow between the call that sizes it and the one that
    // fills it, so a too-small answer is retried a few times.
    var attempt: u8 = 0;
    while (attempt < 4) : (attempt += 1) {
        var size: u32 = @intCast(buffer.len);
        const status = get_table(@ptrCast(buffer.ptr), &size, 0, AF_INET_TABLE, TCP_TABLE_BASIC_LISTENER, 0);
        if (status == NO_ERROR) {
            const listening = listenerTableHas(buffer, port) orelse return .unknown;
            return if (listening) .listening else .not_listening;
        }
        if (status != ERROR_INSUFFICIENT_BUFFER) return .unknown;
        if (heap_buffer) |old| std.heap.page_allocator.free(old);
        heap_buffer = null;
        const grown = std.heap.page_allocator.alignedAlloc(
            u8,
            comptime .fromByteUnits(@alignOf(MibTcpRow)),
            @as(usize, size) + 64 * @sizeOf(MibTcpRow),
        ) catch return .unknown;
        heap_buffer = grown;
        buffer = grown;
    }
    return .unknown;
}

/// `MIB_TCPROW`: every field a DWORD; addresses and ports in network order,
/// and only the low 16 bits of a port are defined.
const MibTcpRow = extern struct {
    state: u32,
    local_addr: u32,
    local_port: u32,
    remote_addr: u32,
    remote_port: u32,
};
const MIB_TCP_STATE_LISTEN: u32 = 2;
const TCP_TABLE_BASIC_LISTENER: i32 = 0;
const AF_INET_TABLE: u32 = 2;
const NO_ERROR: u32 = 0;
const ERROR_INSUFFICIENT_BUFFER: u32 = 122;
/// 127.0.0.1 as the table stores it (network order, read as a native DWORD).
const LOOPBACK_ADDR: u32 = 0x0100007f;

/// Scan a `MIB_TCPTABLE` (a DWORD row count, then the rows) for a listener on
/// 127.0.0.1:`port` or the wildcard. Null when the count does not fit the
/// bytes, which is a table this code does not understand.
fn listenerTableHas(table: []align(@alignOf(MibTcpRow)) const u8, port: u16) ?bool {
    const header = @sizeOf(u32);
    if (table.len < header) return null;
    const count = std.mem.readInt(u32, table[0..header], .little);
    if (count > (table.len - header) / @sizeOf(MibTcpRow)) return null;
    const rows: [*]const MibTcpRow = @ptrCast(@alignCast(table.ptr + header));
    const wanted_port: u16 = std.mem.nativeToBig(u16, port);
    for (rows[0..count]) |row| {
        if (row.state != MIB_TCP_STATE_LISTEN) continue;
        if (@as(u16, @truncate(row.local_port)) != wanted_port) continue;
        if (row.local_addr == LOOPBACK_ADDR or row.local_addr == 0) return true;
    }
    return false;
}

/// `GetExtendedTcpTable`, resolved from iphlpapi.dll at first use rather than
/// imported: the import would become a link input of every static consumer of
/// the core library, for one optional lookup.
const tcp_table = struct {
    const GetExtendedTcpTable = *const fn (
        table: ?*anyopaque,
        size: *u32,
        order: i32,
        address_family: u32,
        table_class: i32,
        reserved: u32,
    ) callconv(.winapi) u32;

    extern "kernel32" fn LoadLibraryExW(name: [*:0]const u16, file: ?*anyopaque, flags: u32) callconv(.winapi) ?*anyopaque;
    extern "kernel32" fn GetProcAddress(module: *anyopaque, name: [*:0]const u8) callconv(.winapi) ?*const anyopaque;

    /// Only the system directory: a DLL beside the executable or in the
    /// working directory must never be picked up under a system DLL's name.
    const LOAD_LIBRARY_SEARCH_SYSTEM32: u32 = 0x00000800;
    const unresolved: usize = 0;
    const unavailable: usize = 1;

    /// The function's address once resolved; `unavailable` when it cannot be.
    /// Two threads resolving at once both load the same module (reference
    /// counted, never freed) and store the same address.
    var address = std.atomic.Value(usize).init(unresolved);

    fn resolve() ?GetExtendedTcpTable {
        var current = address.load(.acquire);
        if (current == unresolved) {
            current = lookup();
            address.store(current, .release);
        }
        if (current == unavailable) return null;
        return @ptrFromInt(current);
    }

    fn lookup() usize {
        const module = LoadLibraryExW(std.unicode.utf8ToUtf16LeStringLiteral("iphlpapi.dll"), null, LOAD_LIBRARY_SEARCH_SYSTEM32) orelse
            return unavailable;
        const function = GetProcAddress(module, "GetExtendedTcpTable") orelse return unavailable;
        return @intFromPtr(function);
    }
};

// ============================================================================
// UDS(Unix domain socket)—— **POSIX only**(U10-B 本地绑定;设计:Windows 走 web 绑定)。
// 复用 acceptConn/recv/send/closeSocket/set*Timeout(POSIX 下 UDS fd 与 TCP fd 同接口)。
// ============================================================================

/// sun_path 上限(macOS 104,含结尾 NUL)。超限 path 直接 BindFailed。
const SUN_PATH_MAX = 104;

// path([]const u8)→ 栈上 NUL 结尾 C 串(unlink/chmod 用)。越界返 null。
fn pathZ(path: []const u8, buf: *[SUN_PATH_MAX + 1]u8) ?[*:0]const u8 {
    if (path.len == 0 or path.len >= SUN_PATH_MAX) return null;
    @memcpy(buf[0..path.len], path);
    buf[path.len] = 0;
    return @ptrCast(buf);
}

fn unixAddr(path: []const u8) std.c.sockaddr.un {
    var addr = std.c.sockaddr.un{ .family = std.c.AF.UNIX, .path = undefined };
    @memset(&addr.path, 0);
    @memcpy(addr.path[0..path.len], path);
    return addr;
}

/// 绑 UDS <path>:(仅陈旧 socket 才)unlink → socket → bind → chmod 0600 → listen。**POSIX only**
/// (Windows 直接 SocketFailed,comptime gate 不编译 posix 分支)。
///
/// **鉴权诚实说明**:UDS 的唯一访问控制 = 文件权限。chmod 0600 让仅属主可连,但存在两点边界(Linus
/// review B/C):① **bind→chmod 有 TOCTOU 窗口**——bind 按 `0666 & ~umask` 建文件,chmod 之后才收紧;
/// 默认 umask 022 下窗口内是 0644(无 o+w,connect 需写权限 → 仍连不上,无害),仅在**极宽松 umask(0)**
/// 才短暂可利用。真正 race-free 需 0700 私有父目录(推荐把 socket 放在如 `~/.metacodes/`);② 传统 BSD
/// 曾忽略 socket 文件权限(靠父目录),Linux/现代 macOS 在 connect 检查故 0600 有效。**结论**:0600 是
/// best-effort 收紧,不是跨所有 POSIX 的硬鉴权;本地单用户可用,勿当强安全边界。
pub fn listenUnix(path: []const u8, backlog: u31) Error!Socket {
    if (is_windows) return error.SocketFailed;
    var zbuf: [SUN_PATH_MAX + 1]u8 = undefined;
    const pz = pathZ(path, &zbuf) orelse return error.BindFailed;
    // **仅当 path 已是 socket 才 unlink**(footgun 防护,Linus-C):`--uds /some/regular/file` 绝不该删
    // 用户的普通文件。非 socket 存在 → 不删,后续 bind 报 BindFailed(EADDRINUSE),不静默毁数据。
    if (pfs.isSocket(pz)) _ = std.c.unlink(pz); // 可移植 stat（非 socket / 不存在 → 不删）
    const s = socketCloexec(std.c.AF.UNIX, std.c.SOCK.STREAM) orelse return error.SocketFailed;
    errdefer closeSocket(s);
    var addr = unixAddr(path);
    if (std.c.bind(s, @ptrCast(&addr), @sizeOf(@TypeOf(addr))) < 0) return error.BindFailed;
    _ = std.c.chmod(pz, 0o600); // 收紧到属主(best-effort;窗口/BSD 边界见上)
    if (std.c.listen(s, backlog) < 0) return error.ListenFailed;
    return s;
}

/// recv 返回 <0 后判定:是超时(EAGAIN/EWOULDBLOCK)或被信号打断(EINTR)= 可重试,而非真错误(应关连接)。
/// POSIX;Windows 只有 SO_RCVTIMEO 的超时(WSAETIMEDOUT)可重试。
pub fn recvRetriable() bool {
    if (is_windows) return sys.WSAGetLastError() == WSAETIMEDOUT;
    const e = std.c._errno().*;
    return e == @intFromEnum(std.c.E.AGAIN) or e == @intFromEnum(std.c.E.INTR);
}

/// 连 UDS <path>(POSIX only)。测试/客户端用。
pub fn connectUnix(path: []const u8) Error!Socket {
    if (is_windows) return error.ConnectFailed;
    if (path.len == 0 or path.len >= SUN_PATH_MAX) return error.ConnectFailed;
    const s = socketCloexec(std.c.AF.UNIX, std.c.SOCK.STREAM) orelse return error.SocketFailed;
    errdefer closeSocket(s);
    var addr = unixAddr(path);
    while (std.c.connect(s, @ptrCast(&addr), @sizeOf(@TypeOf(addr))) < 0) {
        const tag = pfs.errnoTag(pfs.lastErrno()) orelse return error.ConnectFailed;
        switch (tag) {
            .INTR => continue,
            .ISCONN => {
                if (rawSocketErrorPosix(s) != .clear) return error.ConnectFailed;
                break;
            },
            .INPROGRESS, .ALREADY => {
                while (!pollWritable(s, 50)) {
                    if (!pfs.lastErrnoIs(.INTR)) return error.ConnectFailed;
                }
                if (rawSocketErrorPosix(s) != .clear) return error.ConnectFailed;
                break;
            },
            else => return error.ConnectFailed,
        }
    }
    return s;
}

/// unlink 一个 UDS path(关停时清 socket 文件)。best-effort。
pub fn unlinkUnixPath(path: []const u8) void {
    var zbuf: [SUN_PATH_MAX + 1]u8 = undefined;
    const pz = pathZ(path, &zbuf) orelse return;
    _ = std.c.unlink(pz);
}

/// 收。返回读到字节数;0=对端关闭;<0=错误(含超时)。语义同 POSIX read。
pub fn recv(s: Socket, buf: []u8) isize {
    if (is_windows) {
        const n = sys.recv(s, buf.ptr, @intCast(buf.len), 0);
        if (n == SOCKET_ERROR) return -1;
        return n;
    }
    return std.c.read(s, buf.ptr, buf.len);
}

/// 发。返回写出字节数;<=0=错误。语义同 POSIX write。
pub fn send(s: Socket, buf: []const u8) isize {
    if (is_windows) {
        const n = sys.send(s, buf.ptr, @intCast(buf.len), 0);
        if (n == SOCKET_ERROR) return -1;
        return n;
    }
    return std.c.write(s, buf.ptr, buf.len);
}

pub fn lastSocketFailure() enum { interrupted, peer_closed, other } {
    if (is_windows) {
        const WSAEINTR = 10004;
        const WSAECONNABORTED = 10053;
        const WSAECONNRESET = 10054;
        return switch (sys.WSAGetLastError()) {
            WSAEINTR => .interrupted,
            WSAECONNABORTED, WSAECONNRESET => .peer_closed,
            else => .other,
        };
    }
    if (pfs.lastErrnoIs(.INTR)) return .interrupted;
    if (pfs.lastErrnoIs(.PIPE) or pfs.lastErrnoIs(.CONNRESET)) return .peer_closed;
    return .other;
}

pub fn closeSocket(s: Socket) void {
    if (is_windows) {
        _ = sys.closesocket(s);
    } else {
        _ = std.c.close(s);
    }
}

/// Interrupt blocking I/O without releasing the socket handle. Listener owners
/// must call this before close+join: on Linux, closing a descriptor in one
/// thread does not reliably wake another thread already blocked in accept(2).
/// `shutdown(SHUT_RDWR)` does, on POSIX and Winsock alike.
pub fn shutdownSocket(s: Socket) void {
    if (is_windows) {
        _ = sys.shutdown(s, 2); // SD_BOTH
    } else {
        _ = std.c.shutdown(s, std.c.SHUT.RDWR);
    }
}

/// 收超时。POSIX=timeval;Windows=DWORD 毫秒(关键差异:同 optname 不同参数类型)。
pub fn setRecvTimeoutMs(s: Socket, ms: u32) void {
    setTimeoutMs(s, .recv, ms);
}

/// 发超时(SSE 长写不许被卡死客户端钉住线程)。
pub fn setSendTimeoutMs(s: Socket, ms: u32) void {
    setTimeoutMs(s, .send, ms);
}

// optname 在 POSIX 是 u32、Windows 是 i32,类型不一,故不跨平台传参,分支内各取常量。
fn setTimeoutMs(s: Socket, which: enum { recv, send }, ms: u32) void {
    if (is_windows) {
        const opt: i32 = switch (which) {
            .recv => ws2.SO.RCVTIMEO,
            .send => ws2.SO.SNDTIMEO,
        };
        const timeout: u32 = ms; // Windows SO_*TIMEO 取 DWORD 毫秒
        _ = sys.setsockopt(s, ws2.SOL.SOCKET, opt, @ptrCast(&timeout), @sizeOf(u32));
    } else {
        const opt: u32 = switch (which) {
            .recv => std.c.SO.RCVTIMEO,
            .send => std.c.SO.SNDTIMEO,
        };
        const tv = std.c.timeval{
            .sec = @intCast(ms / 1000),
            .usec = @intCast((ms % 1000) * 1000),
        };
        _ = std.c.setsockopt(s, std.c.SOL.SOCKET, opt, &tv, @sizeOf(std.c.timeval));
    }
}

// ============================================================================
// Tests(POSIX 真回环:listen→connect→send→recv→close 全链)
// ============================================================================

const testing = std.testing;

// 注意:测试体**不**加 `if (is_windows) return` 早退——那会让 windows 分支因懒分析被
// 整个跳过(W5 rng 同款陷阱:标准库 lazy analysis 不分析无 reachable caller 的分支)。
// 保留对 listenLoopback/recv/send 的引用,`zig test --test-no-exec -target windows` 才会
// 真编译 windows 分支抓类型错;POSIX `zig test` 则真执行回环。
test "loopback listen/connect/send/recv roundtrip" {
    const listener = try listenLoopback(0, 4);
    defer closeSocket(listener.sock);
    try testing.expect(listener.port != 0);

    const client = try connectLoopback(listener.port);
    defer closeSocket(client);

    const conn = acceptConn(listener.sock) orelse return error.AcceptFailed;
    defer closeSocket(conn);

    const msg = "ping";
    try testing.expectEqual(@as(isize, 4), send(client, msg));

    var buf: [16]u8 = undefined;
    const n = recv(conn, &buf);
    try testing.expectEqual(@as(isize, 4), n);
    try testing.expectEqualSlices(u8, msg, buf[0..@intCast(n)]);
}

test "parseIpLiteral accepts IPv4 and IPv6 literals and refuses everything else" {
    const v4 = try parseIpLiteral("10.1.2.3", 8080);
    try testing.expectEqual(IpAddress.Family.ip4, @as(IpAddress.Family, v4));
    try testing.expectEqualSlices(u8, &.{ 10, 1, 2, 3 }, &v4.ip4.bytes);
    try testing.expectEqual(@as(u16, 8080), v4.getPort());
    try testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0 }, &(try parseIpLiteral("0.0.0.0", 0)).ip4.bytes);

    const v6 = try parseIpLiteral("::1", 7);
    try testing.expectEqualSlices(u8, &std.Io.net.Ip6Address.loopback(0).bytes, &v6.ip6.bytes);
    try testing.expectEqual(@as(u16, 7), v6.getPort());
    // A URL spells IPv6 in brackets; the bracketed form is the same address.
    try testing.expectEqualSlices(u8, &v6.ip6.bytes, &(try parseIpLiteral("[::1]", 7)).ip6.bytes);
    try testing.expect(isUnspecifiedAddress(try parseIpLiteral("::", 0)));

    for ([_][]const u8{ "", "localhost", "example.com", "127.0.0.1:80", "1.2.3", "256.0.0.1", "01.2.3.4", "[127.0.0.1]", "[::1", ":::", "1::2::3", "::1 " }) |bad| {
        try testing.expectError(error.InvalidAddress, parseIpLiteral(bad, 0));
    }
    try testing.expectError(error.ScopedAddress, parseIpLiteral("fe80::1%en0", 0));
    try testing.expectError(error.Ipv4Mapped, parseIpLiteral("::ffff:127.0.0.1", 0));
    // Longer than any IPv6 literal: refused before std's parser (u8 indices) sees it.
    try testing.expectError(error.InvalidAddress, parseIpLiteral("1%" ++ "a" ** 300, 0));
    try testing.expectError(error.InvalidAddress, parseIpLiteral("1" ** 46, 0));
}

test "isLoopbackAddress: 127/8 and ::1 only; the unspecified addresses are not loopback" {
    for ([_][]const u8{ "127.0.0.1", "127.1.2.3", "::1" }) |text| {
        try testing.expect(isLoopbackAddress(try parseIpLiteral(text, 0)));
    }
    for ([_][]const u8{ "0.0.0.0", "::", "10.0.0.1", "192.168.1.5", "::2", "fe80::1", "2001:db8::1" }) |text| {
        try testing.expect(!isLoopbackAddress(try parseIpLiteral(text, 0)));
    }
    try testing.expect(isUnspecifiedAddress(try parseIpLiteral("0.0.0.0", 0)));
    try testing.expect(!isUnspecifiedAddress(try parseIpLiteral("127.0.0.1", 0)));
    try testing.expect(!isUnspecifiedAddress(try parseIpLiteral("::1", 0)));
}

test "listenAddress on an explicit IPv4 address reports the kernel-assigned port" {
    const listener = try listenAddress(try parseIpLiteral("127.0.0.1", 0), 4);
    defer closeSocket(listener.sock);
    try testing.expect(listener.port != 0);
    // The reported port is the bound one: a client reaches it there.
    const client = try connectAddress(try parseIpLiteral("127.0.0.1", listener.port));
    defer closeSocket(client);
    const conn = acceptConn(listener.sock) orelse return error.AcceptFailed;
    defer closeSocket(conn);
    try testing.expectEqual(@as(isize, 2), send(client, "v4"));
    var buf: [4]u8 = undefined;
    try testing.expectEqual(@as(isize, 2), recv(conn, &buf));
}

/// Whether this host can listen on [::1], asked of std's own socket layer so
/// a defect in `listenAddress` cannot turn into a skip.
fn ipv6LoopbackAvailable() bool {
    var threaded = @import("signal.zig").threadedIo(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const address: IpAddress = .{ .ip6 = .loopback(0) };
    var server = address.listen(io, .{}) catch return false;
    server.deinit(io);
    return true;
}

test "IPv6 [::1] listen/connect/send/recv roundtrip with the real port read back" {
    if (!ipv6LoopbackAvailable()) return error.SkipZigTest; // no IPv6 on this host (e.g. a v4-only container)
    const listener = try listenAddress(try parseIpLiteral("::1", 0), 4);
    defer closeSocket(listener.sock);
    try testing.expect(listener.port != 0);
    try testing.expect(!inheritable(listener.sock));

    const client = try connectAddress(try parseIpLiteral("::1", listener.port));
    defer closeSocket(client);
    const conn = acceptConn(listener.sock) orelse return error.AcceptFailed;
    defer closeSocket(conn);

    try testing.expectEqual(@as(isize, 4), send(client, "ping"));
    var buf: [16]u8 = undefined;
    const n = recv(conn, &buf);
    try testing.expectEqual(@as(isize, 4), n);
    try testing.expectEqualSlices(u8, "ping", buf[0..@intCast(n)]);
}

/// Whether a child process could inherit `s`. An unreadable flag counts as
/// inheritable, so a failed lookup cannot pass a test.
fn inheritable(s: Socket) bool {
    if (is_windows) {
        var flags: u32 = 0;
        if (sys.GetHandleInformation(@ptrFromInt(s), &flags) == 0) return true;
        return flags & HANDLE_FLAG_INHERIT != 0;
    }
    const flags = std.c.fcntl(s, std.c.F.GETFD);
    return flags < 0 or flags & std.c.FD_CLOEXEC == 0;
}

test "loopback listener, client and accepted socket are not inheritable" {
    const listener = try listenLoopback(0, 4);
    defer closeSocket(listener.sock);
    const client = try connectLoopback(listener.port);
    defer closeSocket(client);
    const conn = acceptConn(listener.sock) orelse return error.AcceptFailed;
    defer closeSocket(conn);
    try testing.expect(!inheritable(listener.sock));
    try testing.expect(!inheritable(client));
    try testing.expect(!inheritable(conn));
}

test "a child spawned after listen and accept holds neither the port nor the connection" {
    // A Bash job started while `--web` served a page used to inherit the
    // listener and the page's SSE connection. Once metacodes had closed both
    // (or was gone), the job still held them: the next `--web` on the port
    // failed to bind, and the browser waited on a stream nobody would end.
    // On Windows every CreateProcess passes no handles or an explicit list.
    if (is_windows) return error.SkipZigTest;
    // Forks a real child; see `procSpawnTestsEnabled` in process.zig.
    if (std.c.getenv("METACODES_PROC_TEST") == null) return error.SkipZigTest;
    const listener = try listenLoopback(0, 4);
    var listening = true;
    defer if (listening) closeSocket(listener.sock);
    const client = try connectLoopback(listener.port);
    defer closeSocket(client);
    const conn = acceptConn(listener.sock) orelse return error.AcceptFailed;
    var connected = true;
    defer if (connected) closeSocket(conn);

    const null_fd = std.c.open("/dev/null", .{ .ACCMODE = .WRONLY, .CLOEXEC = true }, @as(std.c.mode_t, 0));
    if (null_fd < 0) return error.SkipZigTest;
    defer _ = std.c.close(null_fd);
    const child = try pproc.spawnToFiles(&.{ "/bin/sleep", "30", null }, null_fd, null_fd, null);
    defer {
        pproc.killJob(child);
        pproc.reapBlocking(child);
    }

    closeSocket(conn);
    connected = false;
    try testing.expect(pollReadable(client, 2000));
    var buf: [8]u8 = undefined;
    try testing.expectEqual(@as(isize, 0), recv(client, &buf));

    closeSocket(listener.sock);
    listening = false;
    const again = try listenLoopback(listener.port, 4);
    closeSocket(again.sock);
}

test "a second listener on a loopback port in use is refused" {
    // A gateway or daemon that has not exited keeps its port to itself: the
    // next instance fails at bind instead of splitting the traffic with it.
    // POSIX SO_REUSEADDR admits no second listening socket on the address,
    // and Windows binds with SO_EXCLUSIVEADDRUSE, which also refuses a
    // socket that asks to reuse the address.
    const held = try listenLoopback(0, 4);
    defer closeSocket(held.sock);
    try testing.expectError(error.BindFailed, listenLoopback(held.port, 4));
}

test "pollReadable tracks pending loopback connection" {
    const listener = try listenLoopback(0, 4);
    defer closeSocket(listener.sock);
    try testing.expect(!pollReadable(listener.sock, 50));
    const client = try connectLoopback(listener.port);
    defer closeSocket(client);
    try testing.expect(pollReadable(listener.sock, 1000));
    const conn = acceptConn(listener.sock) orelse return error.AcceptFailed;
    closeSocket(conn);
}

test "pollReadable reports a peer that closed without sending" {
    // A port probe (connect, then close) must not look like a silent peer:
    // the TinyKG service once spent its whole 30 s request deadline on one.
    const listener = try listenLoopback(0, 4);
    defer closeSocket(listener.sock);
    const client = try connectLoopback(listener.port);
    const conn = acceptConn(listener.sock) orelse {
        closeSocket(client);
        return error.AcceptFailed;
    };
    defer closeSocket(conn);
    try testing.expect(!pollReadable(conn, 50));
    closeSocket(client);
    try testing.expect(pollReadable(conn, 2000));
    var buf: [8]u8 = undefined;
    try testing.expect(recv(conn, &buf) <= 0);
}

test "shutdownSocket wakes a blocked accept before close" {
    const listener = try listenLoopback(0, 4);
    errdefer closeSocket(listener.sock);

    var entered = std.atomic.Value(bool).init(false);
    const Probe = struct {
        fn run(sock: Socket, started: *std.atomic.Value(bool)) void {
            started.store(true, .release);
            if (acceptConn(sock)) |conn| closeSocket(conn);
        }
    };
    const thread = try std.Thread.spawn(.{}, Probe.run, .{ listener.sock, &entered });
    while (!entered.load(.acquire)) std.atomic.spinLoopHint();
    // `entered` is set immediately before accept; give the new thread time to
    // cross into the blocking syscall so this specifically covers the Linux
    // close-vs-accept shutdown bug instead of merely shutting down first.
    psync.sleepMs(20);
    shutdownSocket(listener.sock);
    closeSocket(listener.sock);
    thread.join();
}

test "UDS listen/connect/send/recv roundtrip(POSIX)" {
    if (is_windows) return; // UDS 仅 POSIX(此早退不影响 windows 分析:上面 pub fn 已被 acceptConn 等引用)
    // 唯一 path,避免并发测试撞(pid + 栈地址熵;此 Zig 0.16 无 std.time.nanoTimestamp)。
    // 刻意留在 /tmp:sun_path 上限 104 字节,macOS $TMPDIR(/var/folders/…)会超;本测试 POSIX-only。
    var pbuf: [64]u8 = undefined;
    const ts: u64 = @as(u64, @intCast(pproc.currentPid())) ^ @intFromPtr(&pbuf);
    const path = try std.fmt.bufPrint(&pbuf, "/tmp/cc-zig-uds-test-{x}.sock", .{ts & 0xffffffff});

    const listener = listenUnix(path, 4) catch |e| {
        std.debug.print("listenUnix failed: {s}\n", .{@errorName(e)});
        return e;
    };
    defer {
        closeSocket(listener);
        unlinkUnixPath(path);
    }

    // 鉴权:socket 文件应为 0600(chmod)——S2 给"文件权限即鉴权"这条声明加牙。
    {
        var zbuf: [SUN_PATH_MAX + 1]u8 = undefined;
        const pz = pathZ(path, &zbuf).?;
        const mode = pfs.statMode(pz, true) orelse return error.TestUnexpectedResult;
        try testing.expect((mode & 0o170000) == 0o140000); // S_IFSOCK:是 socket
        try testing.expectEqual(@as(u32, 0o600), mode & 0o777); // 仅属主 rw(chmod 生效)
    }

    const client = try connectUnix(path);
    defer closeSocket(client);
    const conn = acceptConn(listener) orelse return error.AcceptFailed;
    defer closeSocket(conn);
    try testing.expect(!inheritable(listener));
    try testing.expect(!inheritable(client));
    try testing.expect(!inheritable(conn));

    const msg = "ndjson\n";
    try testing.expectEqual(@as(isize, msg.len), send(client, msg));
    var buf: [32]u8 = undefined;
    const n = recv(conn, &buf);
    try testing.expectEqual(@as(isize, msg.len), n);
    try testing.expectEqualSlices(u8, msg, buf[0..@intCast(n)]);
}

test "setNonblocking sets and clears only the POSIX NONBLOCK flag" {
    if (is_windows) return error.SkipZigTest;
    const sock = try newTcp(.ip4);
    defer closeSocket(sock);
    const original = std.c.fcntl(sock, std.c.F.GETFL);
    try testing.expect(original >= 0);
    const nonblock: c_int = @bitCast(@as(u32, @bitCast(std.c.O{ .NONBLOCK = true })));
    const append: c_int = @bitCast(@as(u32, @bitCast(std.c.O{ .APPEND = true })));
    try testing.expect(std.c.fcntl(sock, std.c.F.SETFL, original | append) >= 0);
    const baseline = std.c.fcntl(sock, std.c.F.GETFL);
    try testing.expect(baseline >= 0);
    try testing.expect(baseline & append != 0);
    try testing.expect(baseline & nonblock == 0);

    for ([_]bool{ true, true, false, false, true, false }) |enable| {
        try testing.expect(setNonblocking(sock, enable));
        const expected = if (enable) baseline | nonblock else baseline;
        try testing.expectEqual(expected, std.c.fcntl(sock, std.c.F.GETFL));
    }
}

test "sendSome returns would_block when a nonblocking loopback peer does not read" {
    const listener = try listenLoopback(0, 4);
    defer closeSocket(listener.sock);
    const client = try connectLoopback(listener.port);
    defer closeSocket(client);
    const conn = acceptConn(listener.sock) orelse return error.AcceptFailed;
    defer closeSocket(conn);
    try testing.expect(setNonblocking(client, true));

    var done = std.atomic.Value(bool).init(false);
    var expired = std.atomic.Value(bool).init(false);
    const Watchdog = struct {
        fn run(sock: Socket, finished: *std.atomic.Value(bool), timed_out: *std.atomic.Value(bool)) void {
            for (0..500) |_| {
                if (finished.load(.acquire)) return;
                psync.sleepMs(10);
            }
            timed_out.store(true, .release);
            shutdownSocket(sock);
        }
    };
    const watchdog = try std.Thread.spawn(.{}, Watchdog.run, .{ client, &done, &expired });
    defer {
        done.store(true, .release);
        watchdog.join();
    }

    const payload = [_]u8{0x5a} ** (64 * 1024);
    var sent_any = false;
    for (0..4096) |_| {
        switch (sendSome(client, &payload)) {
            .sent => |n| {
                try testing.expect(n > 0 and n <= payload.len);
                sent_any = true;
            },
            .would_block => {
                try testing.expect(!expired.load(.acquire));
                try testing.expect(sent_any);
                return;
            },
            .failed => return error.SendFailed,
        }
    }
    return error.SendBufferNeverFilled;
}

test "setRecvTimeout makes blocking recv return on idle" {
    const listener = try listenLoopback(0, 4);
    defer closeSocket(listener.sock);
    const client = try connectLoopback(listener.port);
    defer closeSocket(client);
    const conn = acceptConn(listener.sock) orelse return error.AcceptFailed;
    defer closeSocket(conn);

    setRecvTimeoutMs(conn, 50); // 50ms 后无数据应超时返回 <0
    var buf: [8]u8 = undefined;
    const n = recv(conn, &buf); // 对端不发,应超时
    try testing.expect(n < 0);
}

test "recvRetriable: a receive timeout is retriable, a receive after a local shutdown is not" {
    const listener = try listenLoopback(0, 4);
    defer closeSocket(listener.sock);
    const client = try connectLoopback(listener.port);
    defer closeSocket(client);
    const conn = acceptConn(listener.sock) orelse return error.AcceptFailed;
    defer closeSocket(conn);

    setRecvTimeoutMs(conn, 50);
    var buf: [8]u8 = undefined;
    try testing.expect(recv(conn, &buf) < 0);
    try testing.expect(recvRetriable());

    shutdownSocket(conn);
    const n = recv(conn, &buf);
    try testing.expect(n == 0 or (n < 0 and !recvRetriable()));
}

test "loopbackListenState sees a listener come and go without connecting to it" {
    const listener = try listenLoopback(0, 4);
    var open = true;
    defer if (open) closeSocket(listener.sock);
    const expect_open: ListenState = if (is_windows) .listening else .unknown;
    try testing.expectEqual(expect_open, loopbackListenState(listener.port));
    // Nothing reached the listener: an empty probe connection is what held
    // the single-threaded TinyKG service for its whole request deadline.
    try testing.expect(!pollReadable(listener.sock, 0));

    closeSocket(listener.sock);
    open = false;
    const expect_closed: ListenState = if (is_windows) .not_listening else .unknown;
    try testing.expectEqual(expect_closed, loopbackListenState(listener.port));
}

test "listenerTableHas matches a listener on 127.0.0.1 or the wildcard at the port" {
    const port: u16 = 8799;
    const wire_port: u32 = std.mem.nativeToBig(u16, port);
    const Row = MibTcpRow;
    const rows = [_]Row{
        // Another interface, another port, and a connection (not a listener).
        .{ .state = MIB_TCP_STATE_LISTEN, .local_addr = 0x0201a8c0, .local_port = wire_port, .remote_addr = 0, .remote_port = 0 },
        .{ .state = MIB_TCP_STATE_LISTEN, .local_addr = LOOPBACK_ADDR, .local_port = std.mem.nativeToBig(u16, port + 1), .remote_addr = 0, .remote_port = 0 },
        .{ .state = 5, .local_addr = LOOPBACK_ADDR, .local_port = wire_port, .remote_addr = LOOPBACK_ADDR, .remote_port = 1234 },
        // The upper 16 bits of a port are undefined in the real table.
        .{ .state = MIB_TCP_STATE_LISTEN, .local_addr = LOOPBACK_ADDR, .local_port = 0xabcd_0000 | wire_port, .remote_addr = 0, .remote_port = 0 },
        .{ .state = MIB_TCP_STATE_LISTEN, .local_addr = 0, .local_port = wire_port, .remote_addr = 0, .remote_port = 0 },
    };
    var words: [1 + rows.len * (@sizeOf(Row) / @sizeOf(u32))]u32 = undefined;
    const bytes: []align(@alignOf(Row)) u8 = std.mem.sliceAsBytes(&words);
    @memcpy(bytes[@sizeOf(u32)..], std.mem.sliceAsBytes(&rows));

    const Case = struct { count: u32, expected: ?bool };
    for ([_]Case{
        .{ .count = 3, .expected = false },
        .{ .count = 4, .expected = true },
        .{ .count = 0, .expected = false },
        .{ .count = rows.len + 1, .expected = null }, // more rows than bytes
    }) |case| {
        std.mem.writeInt(u32, bytes[0..4], case.count, .little);
        try testing.expectEqual(case.expected, listenerTableHas(bytes, port));
    }
    // Only the wildcard row listens on the port.
    std.mem.writeInt(u32, bytes[0..4], 1, .little);
    @memcpy(bytes[4..][0..@sizeOf(Row)], std.mem.asBytes(&rows[4]));
    try testing.expectEqual(@as(?bool, true), listenerTableHas(bytes, port));
    try testing.expectEqual(@as(?bool, null), listenerTableHas(bytes[0..2], port));
}

fn countNetTestSignal(_: std.posix.SIG) callconv(.c) void {
    _ = net_test_signal_hits.fetchAdd(1, .acq_rel);
}

var net_test_signal_hits: std.atomic.Value(u32) = .init(0);

test "connectAddress finishes when a signal without SA_RESTART interrupts connect" {
    if (is_windows) return error.SkipZigTest;
    net_test_signal_hits.store(0, .release);

    const action: std.posix.Sigaction = .{
        .handler = .{ .handler = countNetTestSignal },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    var previous: std.posix.Sigaction = undefined;
    std.posix.sigaction(std.posix.SIG.USR1, &action, &previous);
    defer std.posix.sigaction(std.posix.SIG.USR1, &previous, null);

    const listener = try listenLoopback(0, 1);
    defer closeSocket(listener.sock);

    var fillers: [32]Socket = undefined;
    var filler_count: usize = 0;
    defer {
        for (fillers[0..filler_count]) |sock| closeSocket(sock);
    }

    var queue_saturated = false;
    while (filler_count < fillers.len) {
        const sock = try newTcp(.ip4);
        if (!setNonblocking(sock, true)) {
            closeSocket(sock);
            return error.TestUnexpectedResult;
        }
        const addr = sockaddrOf(loopback(listener.port));
        const rc = std.c.connect(sock, @ptrCast(&addr.raw), addr.len);
        if (rc < 0 and !pollWritable(sock, 15)) {
            closeSocket(sock);
            queue_saturated = true;
            break;
        }
        fillers[filler_count] = sock;
        filler_count += 1;
    }
    if (!queue_saturated) return error.SkipZigTest;

    const Worker = struct {
        port: u16,
        tid_bits: std.atomic.Value(usize) = .init(0),
        ready: std.atomic.Value(bool) = .init(false),
        done: std.atomic.Value(bool) = .init(false),
        outcome: Error!Socket = error.ConnectFailed,

        fn run(self: *@This()) void {
            self.tid_bits.store(@intFromPtr(std.c.pthread_self()), .release);
            self.ready.store(true, .release);
            self.outcome = connectLoopback(self.port);
            self.done.store(true, .release);
        }
    };

    var worker = Worker{ .port = listener.port };
    const thread = try std.Thread.spawn(.{}, Worker.run, .{&worker});
    while (!worker.ready.load(.acquire)) psync.sleepMs(1);
    psync.sleepMs(25);
    const tid: std.c.pthread_t = @ptrFromInt(worker.tid_bits.load(.acquire));
    _ = std.c.pthread_kill(tid, std.posix.SIG.USR1);
    psync.sleepMs(15);

    var accepted: [fillers.len + 1]Socket = undefined;
    var accepted_count: usize = 0;
    defer for (accepted[0..accepted_count]) |sock| closeSocket(sock);
    var answered = false;
    var rounds: usize = 0;
    while (!answered and rounds < 150) : (rounds += 1) {
        if (accepted_count < accepted.len and pollReadable(listener.sock, 100)) {
            if (acceptConn(listener.sock)) |conn| {
                accepted[accepted_count] = conn;
                accepted_count += 1;
                _ = send(conn, "ok");
            }
        }
        if (!worker.done.load(.acquire)) continue;
        const sock = worker.outcome catch break;
        answered = pollReadable(sock, 10);
    }

    thread.join();
    try testing.expect(net_test_signal_hits.load(.acquire) >= 1);
    const client_sock = try worker.outcome;
    defer closeSocket(client_sock);
    try testing.expect(answered);
    var got: [2]u8 = undefined;
    try testing.expectEqual(@as(isize, 2), recv(client_sock, &got));
    try testing.expectEqualStrings("ok", &got);
}

test "connectPosixWithOps reuses proven EISCONN and interrupted handshakes without swallowing unprovable or programmer errors" {
    if (is_windows) return error.SkipZigTest;

    const Fake = struct {
        var connect_calls: u32 = 0;
        var poll_calls: u32 = 0;
        var nonblock_state: bool = false;
        var connect_result: ConnectCallResult = .connected;
        var poll_sequence: [4]PollOutResult = .{ .ready, .ready, .ready, .ready };
        var so_error_result: SocketErrorResult = .clear;
        var peer_result: PeerNameResult = .connected;

        fn reset() void {
            connect_calls = 0;
            poll_calls = 0;
            nonblock_state = false;
            connect_result = .connected;
            poll_sequence = .{ .ready, .ready, .ready, .ready };
            so_error_result = .clear;
            peer_result = .connected;
        }

        fn setNb(_: c_int, enable: bool) bool {
            nonblock_state = enable;
            return true;
        }

        fn doConnect(_: c_int, _: *const std.c.sockaddr, _: std.c.socklen_t) ConnectCallResult {
            connect_calls += 1;
            return connect_result;
        }

        fn doPoll(_: c_int, _: i32) PollOutResult {
            const idx = @min(poll_calls, poll_sequence.len - 1);
            poll_calls += 1;
            return poll_sequence[idx];
        }

        fn getErr(_: c_int) SocketErrorResult {
            return so_error_result;
        }

        fn getPeer(_: c_int) PeerNameResult {
            return peer_result;
        }

        const ops: PosixConnectOps = .{
            .set_nonblocking = setNb,
            .connect = doConnect,
            .poll_out = doPoll,
            .socket_error = getErr,
            .peer_name = getPeer,
        };
    };

    const addr = posixSockaddrOf(&loopback(443));

    Fake.reset();
    Fake.connect_result = .already_connected;
    Fake.so_error_result = .clear;
    Fake.peer_result = .connected;
    try connectPosixWithOps(7, @ptrCast(&addr.raw), addr.len, null, .none, Fake.ops);
    try testing.expectEqual(@as(u32, 1), Fake.connect_calls);
    try testing.expectEqual(@as(u32, 0), Fake.poll_calls);
    try testing.expect(!Fake.nonblock_state);

    Fake.reset();
    Fake.connect_result = .pending;
    Fake.poll_sequence = .{ .interrupted, .timed_out, .ready, .ready };
    Fake.so_error_result = .clear;
    Fake.peer_result = .connected;
    try connectPosixWithOps(7, @ptrCast(&addr.raw), addr.len, null, .none, Fake.ops);
    try testing.expectEqual(@as(u32, 1), Fake.connect_calls);
    try testing.expectEqual(@as(u32, 3), Fake.poll_calls);
    try testing.expect(!Fake.nonblock_state);

    Fake.reset();
    Fake.connect_result = .already_connected;
    Fake.so_error_result = .clear;
    Fake.peer_result = .not_connected;
    try testing.expectError(
        error.ConnectionResetByPeer,
        connectPosixWithOps(7, @ptrCast(&addr.raw), addr.len, null, .none, Fake.ops),
    );
    try testing.expectEqual(@as(u32, 1), Fake.connect_calls);

    Fake.reset();
    Fake.connect_result = .pending;
    Fake.poll_sequence = .{ .interrupted, .ready, .ready, .ready };
    Fake.so_error_result = .{ .err = .CONNREFUSED };
    Fake.peer_result = .not_connected;
    try testing.expectError(
        error.ConnectionRefused,
        connectPosixWithOps(7, @ptrCast(&addr.raw), addr.len, null, .none, Fake.ops),
    );

    Fake.reset();
    Fake.connect_result = .{ .failed = .BADF };
    try testing.expectError(
        error.Unexpected,
        connectPosixWithOps(7, @ptrCast(&addr.raw), addr.len, null, .none, Fake.ops),
    );
}
