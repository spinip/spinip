const std = @import("std");
const Io = std.Io;

// The Windows socket path, spelled out in the classic style.
//
// Zig's Io talks to `\Device\Afd` directly on Windows and issues
// overlapped I/O. Its concurrent net_read path — the one `operateTimeout`
// needs — is unimplemented there, so the Io has no timed socket read on
// Windows. A blocking Winsock socket does have one: `SO_RCVTIMEO`.
//
// So on Windows the probe speaks Winsock itself: a blocking socket, a
// connect bounded by `select`, and a receive timeout re-armed with the
// time left before every read.
//
// The Io does not use Winsock at all, so `WSAStartup` is ours to call.

pub const is_windows = @import("builtin").os.tag == .windows;

pub const Socket = usize;

pub const Error = error{
    /// The socket could not be created or configured.
    SocketFailed,
    /// The peer refused the connection.
    ConnectionRefused,
    /// The deadline passed before the connection was made.
    Timeout,
    /// The socket died under us.
    ConnectionReset,
    WriteFailed,
    ReadFailed,
};

// ------------------------------------------------------------- the bindings

const SockaddrIn = extern struct {
    family: u16,
    port: u16,
    addr: u32,
    zero: [8]u8,
};

const WsaPollFd = extern struct {
    fd: usize,
    events: i16,
    revents: i16,
};

const POLLWRNORM: i16 = 0x0010;
const POLLERR: i16 = 0x0001;
const POLLHUP: i16 = 0x0002;
const POLLNVAL: i16 = 0x0004;

const ws2_32 = struct {
    extern "ws2_32" fn WSAStartup(version: u16, data: *anyopaque) i32;
    extern "ws2_32" fn WSAGetLastError() i32;
    /// Winsock's socket() returns INVALID_SOCKET (a SOCKET_ERROR) on
    /// failure; an optional has no guaranteed representation in the Windows
    /// calling convention, so the error value is returned as-is.
    extern "ws2_32" fn socket(af: i32, socket_type: i32, protocol: i32) usize;
    extern "ws2_32" fn connect(s: usize, addr: ?*SockaddrIn, len: u32) i32;
    extern "ws2_32" fn closesocket(s: usize) i32;
    extern "ws2_32" fn setsockopt(s: usize, level: i32, name: i32, value: ?*anyopaque, len: i32) i32;
    extern "ws2_32" fn getsockopt(s: usize, level: i32, name: i32, value: ?*anyopaque, len: ?*i32) i32;
    extern "ws2_32" fn ioctlsocket(s: usize, cmd: u32, arg: *u32) i32;
    /// WSAPoll's timeout is in milliseconds, plain and unambiguous —
    /// select's timeval is not.
    extern "ws2_32" fn WSAPoll(fds: [*]WsaPollFd, nfds: u32, timeout: i32) i32;
    extern "ws2_32" fn recv(s: usize, buf: [*]u8, len: i32, flags: i32) i32;
    extern "ws2_32" fn send(s: usize, buf: [*]const u8, len: i32, flags: i32) i32;
};

const AF_INET = 2;
const SOCK_STREAM = 1;
const IPPROTO_TCP = 6;
const SOL_SOCKET = 0xffff;
const SO_SNDTIMEO = 0x1005;
const SO_RCVTIMEO = 0x1006;
const SO_ERROR = 0x1007;
const FIONBIO: u32 = 0x8004667e;
const SOCKET_ERROR = std.math.maxInt(usize);

const WSAEWOULDBLOCK = 10035;
const WSAETIMEDOUT = 10060;
const WSAECONNRESET = 10054;
const WSAECONNABORTED = 10053;
const WSAEHOSTUNREACH = 10065;
const WSAENETUNREACH = 10051;
const WSAEINVAL = 10022;

/// Winsock has to be started before any socket exists. The Io does not use
/// it, so nothing else does it either.
///
/// The scan connects dozens of candidates at once, so the start has to be
/// exactly-once: the flag goes up after the call, not before it — a
/// thread that saw "started" while Winsock was still coming up would find
/// every socket call answering WSAENOTINITIALISED.
var winsock_state = std.atomic.Value(u32).init(0);

fn ensureWinsock() void {
    if (!is_windows) return;
    while (true) {
        const state = winsock_state.load(.acquire);
        if (state == 2) return;
        if (state == 0) {
            if (winsock_state.cmpxchgStrong(0, 1, .acq_rel, .acquire) == null) {
                var data: [512]u8 = @splat(0);
                const rc = ws2_32.WSAStartup(0x0202, &data);
                if (rc != 0) std.debug.print("DBG WSAStartup failed: {d}\n", .{rc});
                winsock_state.store(2, .release);
                return;
            }
            continue;
        }
        // Another thread is starting it; wait for the flag.
        std.Thread.yield() catch {};
    }
}

fn lastError() i32 {
    return ws2_32.WSAGetLastError();
}

// -------------------------------------------------------------- the socket

/// Connect to `ip:port`, giving up after `timeout_ms`.
///
/// The connect is non-blocking and waited for with `select`: a black
/// hole costs the timeout, not the operating system's own patience.
pub fn connect(io: Io, ip: [4]u8, port: u16, timeout_ms: u32) !Socket {
    if (!is_windows) return error.SocketFailed;
    ensureWinsock();

    const started = Io.Timestamp.now(io, .awake).nanoseconds;
    const s = ws2_32.socket(AF_INET, SOCK_STREAM, IPPROTO_TCP);
    if (s == SOCKET_ERROR) {
        std.debug.print("DBG socket() failed: {d}\n", .{lastError()});
        return error.SocketFailed;
    }
    errdefer _ = ws2_32.closesocket(s);

    var nonblocking: u32 = 1;
    if (ws2_32.ioctlsocket(s, FIONBIO, &nonblocking) != 0) {
        std.debug.print("DBG ioctlsocket failed: {d}\n", .{lastError()});
        return error.SocketFailed;
    }

    var addr = SockaddrIn{
        .family = AF_INET,
        .port = std.mem.nativeToBig(u16, port),
        .addr = std.mem.nativeToBig(u32, @as(u32, ip[0]) << 24 | @as(u32, ip[1]) << 16 | @as(u32, ip[2]) << 8 | ip[3]),
        .zero = @splat(0),
    };
    if (ws2_32.connect(s, &addr, @sizeOf(SockaddrIn)) == SOCKET_ERROR) {
        const err = lastError();
        if (err != WSAEWOULDBLOCK) {
            std.debug.print("DBG connect failed: {d}\n", .{err});
            return error.ConnectionRefused;
        }
    }

    var pollfds = [_]WsaPollFd{.{ .fd = s, .events = POLLWRNORM, .revents = 0 }};
    const ready = ws2_32.WSAPoll(&pollfds, 1, @intCast(timeout_ms));
    if (ready == 0) {
        const elapsed = @divTrunc(Io.Timestamp.now(io, .awake).nanoseconds - started, std.time.ns_per_ms);
        std.debug.print("DBG poll timed out after {d} ms elapsed={d} ms\n", .{ timeout_ms, elapsed });
        return error.Timeout;
    }
    if (ready == SOCKET_ERROR) {
        std.debug.print("DBG poll failed: {d}\n", .{lastError()});
        return error.SocketFailed;
    }
    if (pollfds[0].revents & (POLLERR | POLLHUP | POLLNVAL) != 0) {
        // The connect failed; SO_ERROR carries the reason.
    }

    var so_error: i32 = 0;
    var len: i32 = @sizeOf(i32);
    _ = ws2_32.getsockopt(s, SOL_SOCKET, SO_ERROR, @ptrCast(&so_error), &len);
    if (so_error != 0) {
        std.debug.print("DBG connect so_error={d}\n", .{so_error});
        return error.ConnectionRefused;
    }

    // Back to blocking: a blocking socket is what SO_RCVTIMEO works on.
    var blocking: u32 = 0;
    if (ws2_32.ioctlsocket(s, FIONBIO, &blocking) != 0) {
        std.debug.print("DBG ioctlsocket(blocking) failed: {d}\n", .{lastError()});
        return error.SocketFailed;
    }
    try setTimeout(s, SO_RCVTIMEO, timeout_ms);
    try setTimeout(s, SO_SNDTIMEO, timeout_ms);
    return s;
}

/// Give the socket a receive (or send) timeout, in milliseconds.
pub fn setTimeout(s: Socket, option: i32, timeout_ms: u32) !void {
    if (!is_windows) return error.SocketFailed;
    var millis: u32 = timeout_ms;
    if (ws2_32.setsockopt(s, SOL_SOCKET, option, @ptrCast(&millis), @sizeOf(u32)) != 0) return error.SocketFailed;
}

pub fn close(s: Socket) void {
    if (!is_windows) return;
    _ = ws2_32.closesocket(s);
}

/// Receive into `buf`. A socket that timed out gives error.Timeout; a
/// peer that hung up gives error.ConnectionReset.
pub fn recv(s: Socket, buf: []u8) !usize {
    if (!is_windows) return error.ReadFailed;
    if (buf.len == 0) return 0;
    const n = ws2_32.recv(s, buf.ptr, @intCast(buf.len), 0);
    if (n == SOCKET_ERROR) {
        return switch (lastError()) {
            WSAETIMEDOUT => error.Timeout,
            WSAECONNRESET, WSAECONNABORTED => error.ConnectionReset,
            else => error.ReadFailed,
        };
    }
    return @intCast(n);
}

/// Send all of `data`, looping over partial sends.
pub fn sendAll(s: Socket, data: []const u8) !usize {
    if (!is_windows) return error.WriteFailed;
    var sent: usize = 0;
    while (sent < data.len) {
        const n = ws2_32.send(s, data[sent..].ptr, @intCast(data.len - sent), 0);
        if (n == SOCKET_ERROR) {
            return switch (lastError()) {
                WSAETIMEDOUT => error.Timeout,
                else => error.WriteFailed,
            };
        }
        if (n == 0) return error.WriteFailed;
        sent += @intCast(n);
    }
    return sent;
}

// ------------------------------------------------------------------ reading

/// An `Io.Reader` over a blocking Winsock socket.
///
/// The receive timeout is re-armed with the time left before every read,
/// so a socket that goes quiet costs the deadline rather than the whole
/// budget.
pub const Reader = struct {
    socket: Socket,
    io: Io,
    /// When the read must give up. `.none` means "no deadline".
    deadline: Io.Timeout = .none,
    interface: Io.Reader,

    pub fn init(socket: Socket, io: Io, buffer: []u8) Reader {
        return .{
            .socket = socket,
            .io = io,
            .interface = .{
                .vtable = &.{ .stream = streamImpl, .readVec = readVec },
                .buffer = buffer,
                .seek = 0,
                .end = 0,
            },
        };
    }

    fn streamImpl(io_r: *Io.Reader, io_w: *Io.Writer, limit: Io.Limit) Io.Reader.StreamError!usize {
        const dest = limit.slice(try io_w.writableSliceGreedy(1));
        var data: [1][]u8 = .{dest};
        const n = try readVec(io_r, &data);
        io_w.advance(n);
        return n;
    }

    fn readVec(io_r: *Io.Reader, data: [][]u8) Io.Reader.Error!usize {
        const self: *Reader = @alignCast(@fieldParentPtr("interface", io_r));
        try self.arm();

        var iovecs: [8][]u8 = undefined;
        const dest_n, const data_size = try io_r.writableVector(&iovecs, data);
        const dest = iovecs[0..dest_n];
        if (dest.len == 0) return 0;

        const n = recv(self.socket, dest[0]) catch |err| switch (err) {
            error.Timeout => return error.ReadFailed,
            error.ConnectionReset => return error.EndOfStream,
            else => return error.ReadFailed,
        };
        if (n == 0) return error.EndOfStream;
        if (n > data_size) {
            io_r.end += n - data_size;
            return data_size;
        }
        return n;
    }

    /// Re-arm the receive timeout with the time left, so the deadline is
    /// the deadline and not "the budget, again and again".
    fn arm(self: *Reader) error{ReadFailed}!void {
        const remaining = self.deadline.toDurationFromNow(self.io) orelse return;
        const ns = remaining.raw.nanoseconds;
        if (ns <= 0) return error.ReadFailed;
        const ms: u32 = @intCast(@min(@divTrunc(ns, std.time.ns_per_ms) + 1, std.math.maxInt(u32)));
        setTimeout(self.socket, SO_RCVTIMEO, ms) catch return error.ReadFailed;
    }
};

// ------------------------------------------------------------------ writing

/// An `Io.Writer` over a blocking Winsock socket.
pub const Writer = struct {
    socket: Socket,
    io: Io,
    interface: Io.Writer,

    pub fn init(socket: Socket, io: Io, buffer: []u8) Writer {
        return .{
            .socket = socket,
            .io = io,
            .interface = .{
                .vtable = &.{ .drain = drain },
                .buffer = buffer,
            },
        };
    }

    /// The buffered bytes go first, then the given data; the number of
    /// bytes taken from the data is what the caller gets back.
    fn drain(io_w: *Io.Writer, data: []const []const u8, splat: usize) Io.Writer.Error!usize {
        _ = splat;
        const w: *Writer = @alignCast(@fieldParentPtr("interface", io_w));
        const buffered = io_w.buffered();
        if (buffered.len > 0) {
            _ = sendAll(w.socket, buffered) catch return error.WriteFailed;
            io_w.end = 0;
        }
        var written: usize = 0;
        for (data) |chunk| {
            if (chunk.len == 0) continue;
            written += sendAll(w.socket, chunk) catch return error.WriteFailed;
        }
        return written;
    }
};

// ------------------------------------------------------------------- tests

const testing = std.testing;

test "the timeout helpers agree with Winsock's numbering" {
    // These are Winsock's, not POSIX's: on POSIX SO_RCVTIMEO is 0x0c.
    try testing.expectEqual(@as(i32, 0x1006), SO_RCVTIMEO);
    try testing.expectEqual(@as(i32, 0x1005), SO_SNDTIMEO);
    try testing.expectEqual(@as(i32, 0x1007), SO_ERROR);
}

test "the pollfd has the layout Winsock expects" {
    try testing.expectEqual(@as(usize, 8), @sizeOf(usize));
    try testing.expectEqual(@as(usize, 0), @offsetOf(WsaPollFd, "events"));
    try testing.expectEqual(@as(usize, 2), @sizeOf(i16));
}
