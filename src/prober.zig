const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const net = Io.net;
const tls = std.crypto.tls;
const deadline = @import("deadline.zig");

const posix = std.posix;

// Probe funnel: L1 TCP reachability prunes dead nodes cheaply, L2 does a real
// TLS/SNI handshake to measure what users actually wait for, L3 downloads
// over TLS for throughput. Each stage only sees the previous stage's
// survivors so slow nodes never reach the expensive stages.

pub const l1_keep = 60;
pub const l2_keep = 15;

const tcp_connect_timeout_ns: u64 = 800 * std.time.ns_per_ms;
const tls_connect_timeout_ns: u64 = 3 * std.time.ns_per_s;
const http_total_ns: u64 = 2 * std.time.ns_per_s;

/// The lite-mode L3 cap: first 64 KiB via a real Range header. Whole-scan
/// traffic stays under ~1.5 MB even with a full top-15 funnel.
pub const lite_body_bytes: u64 = 64 * 1024;

/// A candidate that died somewhere in the funnel, labeled with the layer
/// that watched it die — the SRE answer to "node timed out" vs "edge
/// refused this SNI".
pub const Dead = struct {
    ip: [4]u8,
    stage: enum { tcp, tls, http },
    /// The TLS layer can tell refusals from timeouts: the certificate did
    /// not cover the SNI (or the server alerted mid-handshake).
    sni_refused: bool = false,
};

pub const Result = struct {
    ip: [4]u8,
    rtt_ms: f64 = 0,
    tls_ms: f64 = 0,
    ttfb_ms: f64 = 0,
    throughput_mbps: f64 = 0,
    colo: [16]u8 = @splat(0),
    /// Status-line code; 0 = the answer never got far enough to have one.
    http_status: u16 = 0,

    pub fn coloSlice(r: *const Result) []const u8 {
        return std.mem.sliceTo(&r.colo, 0);
    }
};

/// Windows has no timed socket operation, so every probe step runs in a
/// thread of its own and the caller walks away from it when the deadline
/// passes.
///
/// The whole step stays in that thread — the TLS client, the socket, the
/// request. Nothing the thread built is used after it ends; only plain
/// values cross back.
fn runProbe(
    io: Io,
    slot: *deadline.Slot,
    budget_ns: u64,
    comptime task: anytype,
    args: std.meta.ArgsTuple(@TypeOf(task)),
) !void {
    const thread = std.Thread.spawn(.{ .stack_size = deadline.probe_stack_size }, task, args) catch |err| {
        std.debug.print("DBG spawn err={s}\n", .{@errorName(err)});
        return err;
    };
    if (!slot.waitDone(io, budget_ns)) {
        std.debug.print("DBG probe timed out after {d} ns\n", .{budget_ns});
        return error.Timeout;
    }
    thread.join();
}

// std.Io's POSIX connect is a `@panic("TODO")` when a timeout is set in
// 0.17.1, so L1 uses the classic non-blocking socket + poll dance instead.
// Windows has no connect at all in this shape: its probe steps run in a
// thread of their own (see runProbe).
fn connectTcp(io: Io, ip: [4]u8, timeout_ns: u64) net.IpAddress.ConnectError!net.Stream {
    if (comptime builtin.os.tag == .windows) return error.Unexpected;
    _ = io;
    const timeout_ms: i32 = @intCast(@min(timeout_ns / std.time.ns_per_ms, std.math.maxInt(i32)));
    const fd = connectTcpPosix(ip, 443, timeout_ms) catch |err| switch (err) {
        error.Timeout => return error.Timeout,
        else => return error.ConnectionRefused,
    };
    return .{ .socket = .{ .handle = fd, .address = .{ .ip4 = .{ .bytes = ip, .port = 443 } } } };
}

/// The connect without a deadline of its own: the caller puts it under
/// one.
fn connectRaw(io: Io, ip: [4]u8) net.IpAddress.ConnectError!net.Stream {
    var addr: net.IpAddress = .{ .ip4 = .{ .bytes = ip, .port = 443 } };
    return addr.connect(io, .{ .mode = .stream });
}

const ConnectSlot = struct {
    base: deadline.Slot = .{},
    rtt_ms: f64 = 0,
    err: ?net.IpAddress.ConnectError = null,
};

fn connectTask(io: Io, slot: *ConnectSlot, ip: [4]u8) void {
    const stream = connectRaw(io, ip) catch |err| {
        std.debug.print("DBG connectTask err={s}\n", .{@errorName(err)});
        slot.err = err;
        slot.base.finish();
        return;
    };
    std.debug.print("DBG connectTask ok\n", .{});
    const t0 = Io.Timestamp.now(io, .awake);
    // The socket is closed here: nothing about it crosses the thread.
    stream.close(io);
    slot.rtt_ms = elapsedMs(t0, Io.Timestamp.now(io, .awake));
    slot.base.finish();
}

const ConnectFastError = error{ Timeout, ConnectionRefused, SystemResources };

// `SOCK.NONBLOCK` on darwin is a Zig-only shim value the kernel rejects in
// socket(), so the socket is created plain and the real O_NONBLOCK flag —
// bitcast out of the packed struct std.c.O uses on darwin/linux — is
// toggled with fcntl instead.
const o_nonblock: c_int = @bitCast(@as(u32, @bitCast(std.c.O{ .NONBLOCK = true })));

fn connectTcpPosix(ip: [4]u8, port: u16, timeout_ms: i32) ConnectFastError!posix.socket_t {
    const fd = std.c.socket(posix.AF.INET, posix.SOCK.STREAM, posix.IPPROTO.TCP);
    if (fd < 0) return error.SystemResources;
    var failed = true;
    defer if (failed) {
        _ = posix.system.close(fd);
    };

    const flags = std.c.fcntl(fd, posix.F.GETFL, @as(c_int, 0));
    if (flags >= 0) {
        _ = std.c.fcntl(fd, posix.F.SETFL, flags | o_nonblock);
    }

    var sa: posix.sockaddr.in = .{
        .family = posix.AF.INET,
        .port = std.mem.nativeToBig(u16, port),
        // The u32 field's memory must equal the octets verbatim, so the
        // host-endian bitcast of the byte array is the address — not a
        // big-endian integer read, which would store it reversed.
        .addr = @bitCast(ip),
    };
    // EINPROGRESS or immediate failure both land in poll; poll+getpeername
    // decide the outcome, so errno parsing is unnecessary here.
    _ = std.c.connect(fd, @ptrCast(&sa), @sizeOf(posix.sockaddr.in));

    var fds = [1]posix.pollfd{.{ .fd = fd, .events = posix.POLL.OUT | posix.POLL.ERR, .revents = 0 }};
    const ready = posix.poll(&fds, timeout_ms) catch return error.SystemResources;
    if (ready == 0) return error.Timeout;

    // A refused peer wakes poll via POLLERR, and getpeername on that socket
    // returns EINVAL on darwin — which std maps to `unreachable`. The
    // canonical SO_ERROR check decides the outcome without that trap.
    var so_err: c_int = 0;
    var so_len: posix.socklen_t = @sizeOf(c_int);
    if (std.c.getsockopt(fd, std.c.SOL.SOCKET, std.c.SO.ERROR, &so_err, &so_len) != 0 or so_err != 0) {
        return error.ConnectionRefused;
    }

    if (flags >= 0) {
        _ = std.c.fcntl(fd, posix.F.SETFL, flags);
    }
    failed = false;
    return fd;
}

fn elapsedMs(from: Io.Timestamp, to: Io.Timestamp) f64 {
    const ns = Io.Timestamp.durationTo(from, to).nanoseconds;
    return @as(f64, @floatFromInt(ns)) / std.time.ns_per_ms;
}

// ---------------------------------------------------------------- L1: TCP

const TcpShared = struct {
    io: Io,
    ips: []const [4]u8,
    results: []?f64,
    next: std.atomic.Value(usize) = .init(0),
};

fn tcpWorker(shared: *TcpShared) void {
    while (true) {
        const i = shared.next.fetchAdd(1, .monotonic);
        if (i >= shared.ips.len) return;
        shared.results[i] = probeRtt(shared.io, shared.ips[i], tcp_connect_timeout_ns) catch {
            shared.results[i] = null;
            continue;
        };
    }
}

/// The L1 measurement: connect, time it, close it. On Windows the whole
/// thing happens in a thread of its own — the connect has no timeout
/// there, so the deadline is the thread's.
fn probeRtt(io: Io, ip: [4]u8, timeout_ns: u64) net.IpAddress.ConnectError!f64 {
    if (comptime builtin.os.tag == .windows) {
        // The slot lives on the heap: an abandoned thread may still write
        // into it long after this function has returned.
        const slot = std.heap.page_allocator.create(ConnectSlot) catch return error.SystemResources;
        slot.* = .{};
        runProbe(io, &slot.base, timeout_ns, connectTask, .{ io, slot, ip }) catch {
            return error.Timeout;
        };
        defer std.heap.page_allocator.destroy(slot);
        if (slot.err) |e| return e;
        return slot.rtt_ms;
    }
    const t0 = Io.Timestamp.now(io, .awake);
    const stream = try connectTcp(io, ip, timeout_ns);
    const t1 = Io.Timestamp.now(io, .awake);
    stream.close(io);
    return elapsedMs(t0, t1);
}

pub const L1 = struct { ip: [4]u8, rtt_ms: f64 };

/// Connects every candidate with a bounded thread count, returning the
/// survivors sorted by TCP RTT, at most `l1_keep`.
pub fn tcpFunnel(io: Io, arena: std.mem.Allocator, ips: []const [4]u8, concurrency: usize) ![]L1 {
    const results = try arena.alloc(?f64, ips.len);
    var shared = TcpShared{ .io = io, .ips = ips, .results = results };

    const n_threads = @max(1, @min(concurrency, ips.len));
    const threads = try arena.alloc(std.Thread, n_threads);
    var spawned: usize = 0;
    for (threads) |*t| {
        t.* = std.Thread.spawn(.{}, tcpWorker, .{&shared}) catch break;
        spawned += 1;
    }
    if (spawned == 0) tcpWorker(&shared);
    for (threads[0..spawned]) |*t| t.join();

    var out: std.ArrayList(L1) = .empty;
    for (results, ips) |r, ip| {
        const rtt = r orelse continue;
        try out.append(arena, .{ .ip = ip, .rtt_ms = rtt });
    }
    std.mem.sort(L1, out.items, {}, l1Less);
    const kept = out.items[0..@min(l1_keep, out.items.len)];
    const final = try arena.dupe(L1, kept);
    out.deinit(arena);
    return final;
}

fn l1Less(_: void, a: L1, b: L1) bool {
    return a.rtt_ms < b.rtt_ms;
}

// ---------------------------------------------------------------- TLS conn

const Conn = struct {
    stream: net.Stream,
    net_writer: net.Stream.Writer,
    deadline_reader: DeadlineReader,
    client: tls.Client,
    read_buf: []u8,
    write_buf: []u8,
    app_read: []u8,
    app_write: []u8,
    /// True when the buffers came from the page allocator rather than an
    /// arena: on Windows the handshake runs in a task that may still be
    /// winding down, so its memory must not be reused under it.
    owned: bool = false,

    fn deinit(self: *Conn, io: Io) void {
        self.stream.close(io);
        if (!self.owned) return;
        const alloc = std.heap.page_allocator;
        alloc.free(self.read_buf);
        alloc.free(self.write_buf);
        alloc.free(self.app_read);
        alloc.free(self.app_write);
        alloc.destroy(self);
    }
};

const Handshook = struct { conn: *Conn, tls_ms: f64 };

/// The handshake under a deadline.
///
/// On POSIX the socket operations carry their own deadlines. On Windows
/// they do not, so the whole connect-and-handshake runs as an async task
/// that a watchdog cancels when the deadline passes.
/// The handshake and its time.
///
/// On POSIX the socket operations carry their own deadlines. On Windows
/// they do not, so the handshake runs in a thread of its own and only the
/// time crosses back: the TLS client and its socket stay in that thread.
fn handshakeTime(io: Io, arena: std.mem.Allocator, ip: [4]u8, host: []const u8) !f64 {
    if (comptime builtin.os.tag == .windows) {
        // The slot lives on the heap: an abandoned thread may still write
        // into it long after this function has returned.
        const slot = std.heap.page_allocator.create(TlsSlot) catch return error.OutOfMemory;
        slot.* = .{};
        runProbe(io, &slot.base, tls_connect_timeout_ns, tlsProbeTask, .{ io, slot, ip, host }) catch {
            return error.Timeout;
        };
        defer std.heap.page_allocator.destroy(slot);
        if (slot.err) |e| return e;
        return slot.tls_ms;
    }
    const hs = try tlsConnectInner(io, arena, ip, host, false);
    const ms = hs.tls_ms;
    hs.conn.deinit(io);
    return ms;
}

const TlsSlot = struct {
    base: deadline.Slot = .{},
    tls_ms: f64 = 0,
    err: ?anyerror = null,
};

fn tlsProbeTask(io: Io, slot: *TlsSlot, ip: [4]u8, host: []const u8) void {
    const hs = tlsConnectInner(io, std.heap.page_allocator, ip, host, true) catch |err| {
        slot.err = err;
        slot.base.finish();
        return;
    };
    slot.tls_ms = hs.tls_ms;
    // The connection dies with the thread that made it.
    hs.conn.deinit(io);
    slot.base.finish();
}

fn tlsConnectInner(io: Io, allocator: std.mem.Allocator, ip: [4]u8, host: []const u8, owned: bool) !Handshook {
    const c = try allocator.create(Conn);
    c.owned = owned;
    c.read_buf = try allocator.alloc(u8, tls.Client.min_buffer_len);
    c.write_buf = try allocator.alloc(u8, tls.Client.min_buffer_len);
    c.app_read = try allocator.alloc(u8, tls.Client.min_buffer_len);
    c.app_write = try allocator.alloc(u8, 4096);

    const t0 = Io.Timestamp.now(io, .awake);
    // POSIX bounds the connect itself; on Windows the deadline is the
    // task's, and the connect is one of the things it covers.
    c.stream = if (comptime builtin.os.tag == .windows)
        try connectRaw(io, ip)
    else
        try connectTcp(io, ip, tls_connect_timeout_ns);
    errdefer c.deinit(io);
    c.net_writer = net.Stream.writer(c.stream, io, c.write_buf);
    // Handshake reads get a deadline too, so a server that accepts the TCP
    // connect but stalls the handshake cannot hang the caller.
    c.deadline_reader = DeadlineReader.init(
        io,
        c.stream.socket.handle,
        .{ .deadline = .{ .raw = Io.Timestamp.now(io, .awake).addDuration(.{ .nanoseconds = @intCast(tls_connect_timeout_ns) }), .clock = .awake } },
        c.read_buf,
    );

    var entropy: [tls.Client.Options.entropy_len]u8 = undefined;
    io.random(&entropy);
    c.client = try tls.Client.init(&c.deadline_reader.interface, &c.net_writer.interface, .{
        // .explicit is what makes the ClientHello carry the SNI name; the
        // probe does not need a trusted chain, so CA verification stays off.
        .host = .{ .explicit = host },
        .ca = .no_verification,
        .write_buffer = c.app_write,
        .read_buffer = c.app_read,
        .entropy = &entropy,
        .realtime_now = Io.Timestamp.now(io, .real),
    });
    return .{ .conn = c, .tls_ms = elapsedMs(t0, Io.Timestamp.now(io, .awake)) };
}

/// One connect + handshake with funnel deadlines, for the health-check
/// path. Returns null when the IP no longer answers in time.
pub fn verifyProbe(io: Io, arena: std.mem.Allocator, ip: [4]u8, host: []const u8) ?f64 {
    return handshakeTime(io, arena, ip, host) catch null;
}

/// A re-tested IP still counts as "matching the cached best" while its
/// handshake stays within this factor of the baseline (single handshakes
/// jitter by tens of percent).
pub const degrade_tolerance: f64 = 1.5;

// ---------------------------------------------------------------- L2: TLS

const TlsShared = struct {
    io: Io,
    ips: []const [4]u8,
    results: []?f64,
    errors: []?anyerror,
    host: []const u8,
    next: std.atomic.Value(usize) = .init(0),
};

fn tlsWorker(shared: *TlsShared) void {
    var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    while (true) {
        const i = shared.next.fetchAdd(1, .monotonic);
        if (i >= shared.ips.len) return;
        _ = arena_state.reset(.retain_capacity);

        const ms = handshakeTime(shared.io, arena, shared.ips[i], shared.host) catch |err| {
            shared.results[i] = null;
            shared.errors[i] = err;
            continue;
        };
        shared.results[i] = ms;
    }
}

pub const L2 = struct { ip: [4]u8, tls_ms: f64 };

/// A TLS refusal the client can distinguish from a timeout: the certificate
/// does not cover the SNI, or the server alerted mid-handshake.
fn isSniRefusal(err: ?anyerror) bool {
    return switch (err orelse return false) {
        error.CertificateHostMismatch => true,
        else => false,
    };
}

pub fn tlsFunnel(io: Io, arena: std.mem.Allocator, survivors: []const L1, host: []const u8, concurrency: usize, dead: ?*std.ArrayList(Dead)) ![]L2 {
    const ips = try arena.alloc([4]u8, survivors.len);
    const results = try arena.alloc(?f64, survivors.len);
    const errors = try arena.alloc(?anyerror, survivors.len);
    @memset(errors, null);
    for (survivors, ips) |s, *ip| ip.* = s.ip;

    var shared = TlsShared{ .io = io, .ips = ips, .results = results, .errors = errors, .host = host };
    const n_threads = @max(1, @min(@min(concurrency, 64), ips.len));
    const threads = try arena.alloc(std.Thread, n_threads);
    var spawned: usize = 0;
    for (threads) |*t| {
        t.* = std.Thread.spawn(.{}, tlsWorker, .{&shared}) catch break;
        spawned += 1;
    }
    if (spawned == 0) tlsWorker(&shared);
    for (threads[0..spawned]) |*t| t.join();

    var out: std.ArrayList(L2) = .empty;
    for (results, ips, errors) |r, ip, err| {
        const ms = r orelse {
            if (dead) |d| d.append(arena, .{ .ip = ip, .stage = .tls, .sni_refused = isSniRefusal(err) }) catch {};
            continue;
        };
        try out.append(arena, .{ .ip = ip, .tls_ms = ms });
    }
    std.mem.sort(L2, out.items, {}, l2Less);
    const kept = out.items[0..@min(l2_keep, out.items.len)];
    const final = try arena.dupe(L2, kept);
    out.deinit(arena);
    return final;
}

fn l2Less(_: void, a: L2, b: L2) bool {
    return a.tls_ms < b.tls_ms;
}

// ------------------------------------------------- L3: HTTP throughput

/// Io.Reader over the raw socket that fails the read once `deadline` passes,
/// so a stalling server cannot hang the scan. The TLS client sits on top of
/// this and treats the failure as end-of-stream; throughput is computed from
/// whatever arrived before it.
const DeadlineReader = struct {
    io: Io,
    handle: net.Socket.Handle,
    deadline: Io.Timeout,
    interface: Io.Reader,

    fn init(io: Io, handle: net.Socket.Handle, timeout: Io.Timeout, buffer: []u8) DeadlineReader {
        return .{
            .io = io,
            .handle = handle,
            .deadline = timeout,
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
        const self: *DeadlineReader = @alignCast(@fieldParentPtr("interface", io_r));
        // `fillUnbuffered` passes an empty first buffer to ask the vtable to
        // fill the Reader's own buffer instead; writableVector handles both
        // that and the direct-stream case. Mirrors net.Stream.Reader.readVec.
        var iovecs: [8][]u8 = undefined;
        const dest_n, const data_size = try io_r.writableVector(&iovecs, data);
        const dest = iovecs[0..dest_n];
        // The timed read is a POSIX path: the Io's concurrent net_read is
        // unimplemented on Windows, where it answers ConcurrencyUnavailable.
        // There the read waits for the socket instead, and the deadline is
        // the operating system's own.
        const op = if (comptime @import("builtin").os.tag == .windows)
            self.io.operate(
                .{ .net_read = .{ .socket_handle = self.handle, .data = dest } },
            ) catch return error.ReadFailed
        else
            self.io.operateTimeout(
                .{ .net_read = .{ .socket_handle = self.handle, .data = dest } },
                self.deadline,
            ) catch return error.ReadFailed;
        const rr = op.net_read catch return error.ReadFailed;
        if (rr.data_len == 0) return error.EndOfStream;
        if (rr.data_len > data_size) {
            io_r.end += rr.data_len - data_size;
            return data_size;
        }
        return rr.data_len;
    }
};

const HttpShared = struct {
    io: Io,
    host: []const u8,
    path: []const u8,
    inputs: []const L2,
    results: []Result,
    max_body: u64,
    next: std.atomic.Value(usize) = .init(0),
    failed: std.atomic.Value(usize) = .init(0),
};

fn httpWorker(shared: *HttpShared) void {
    var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    while (true) {
        const i = shared.next.fetchAdd(1, .monotonic);
        if (i >= shared.inputs.len) return;
        _ = arena_state.reset(.retain_capacity);

        shared.results[i] = httpProbe(shared.io, arena, shared.inputs[i], shared.host, shared.path, shared.max_body) catch blk: {
            // Counted, not printed here: worker threads share no writer, and
            // the summary goes through `progress` so quiet mode stays quiet.
            _ = shared.failed.fetchAdd(1, .monotonic);
            break :blk failedResult(shared.inputs[i].ip);
        };
    }
}

fn failedResult(ip: [4]u8) Result {
    return .{ .ip = ip, .throughput_mbps = 0 };
}

fn httpProbe(io: Io, arena: std.mem.Allocator, in: L2, host: []const u8, path: []const u8, max_body: u64) !Result {
    if (comptime builtin.os.tag == .windows) {
        // The whole request runs in a thread of its own: the TLS client
        // and its socket stay in that thread, and only the numbers cross
        // back.
        const slot = std.heap.page_allocator.create(HttpSlot) catch return error.OutOfMemory;
        slot.* = .{};
        runProbe(io, &slot.base, http_total_ns + tls_connect_timeout_ns, httpProbeTask, .{ io, slot, arena, in, host, path, max_body }) catch {
            return error.Timeout;
        };
        defer std.heap.page_allocator.destroy(slot);
        if (slot.err) |e| return e;
        return slot.result.?;
    }
    return httpProbeInner(io, arena, in, host, path, max_body);
}

const HttpSlot = struct {
    base: deadline.Slot = .{},
    result: ?Result = null,
    err: ?anyerror = null,
};

fn httpProbeTask(io: Io, slot: *HttpSlot, arena: std.mem.Allocator, in: L2, host: []const u8, path: []const u8, max_body: u64) void {
    slot.result = httpProbeInner(io, arena, in, host, path, max_body) catch |err| {
        slot.err = err;
        slot.base.finish();
        return;
    };
    slot.base.finish();
}

/// One HTTPS GET, measured. The handshake is bounded by its own deadline;
/// once the request is out the reader's deadline is re-armed to the
/// download window, so slow handshakes on high-RTT links cannot starve
/// the throughput measurement.
fn httpProbeInner(io: Io, arena: std.mem.Allocator, in: L2, host: []const u8, path: []const u8, max_body: u64) !Result {
    const hs = try tlsConnectInner(io, arena, in.ip, host, false);
    const c = hs.conn;

    const t_req = Io.Timestamp.now(io, .awake);

    var req_buf: [512]u8 = undefined;
    const req = getRequest(&req_buf, host, path, max_body);
    c.client.writer.writeAll(req) catch return error.WriteFailed;
    // Flushing the TLS writer only lands encrypted records in the stream
    // writer's buffer; the stream writer must be flushed too or the request
    // never reaches the socket (std.http.Connection.flush does both).
    c.client.writer.flush() catch return error.WriteFailed;
    c.net_writer.interface.flush() catch return error.WriteFailed;
    c.deadline_reader.deadline = .{ .deadline = .{ .raw = Io.Timestamp.now(io, .awake).addDuration(.{ .nanoseconds = @intCast(http_total_ns) }), .clock = .awake } };

    var headers: std.ArrayList(u8) = .empty;
    var first_byte_at: ?Io.Timestamp = null;
    var status: u16 = 0;
    while (headers.items.len < 16 * 1024) {
        const line = c.client.reader.takeSentinel('\n') catch break;
        if (first_byte_at == null) first_byte_at = Io.Timestamp.now(io, .awake);
        if (std.mem.trim(u8, line, " \t\r\n").len == 0) break; // end of headers
        if (status == 0) status = parseStatus(line);
        try headers.appendSlice(arena, std.mem.trim(u8, line, " \t\r\n"));
        try headers.append(arena, '\n');
    }

    var body_buf: [64 * 1024]u8 = undefined;
    var body_bytes: u64 = 0;
    while (true) {
        const n = c.client.reader.readSliceShort(&body_buf) catch break;
        if (n == 0) break;
        body_bytes += n;
        // Lite mode: the cap arrives, the measurement is over — hanging up
        // is the entire point of the mode.
        if (max_body > 0 and body_bytes >= max_body) break;
    }
    const t_end = Io.Timestamp.now(io, .awake);
    c.deinit(io);

    // The funnel passes the L2 handshake time in; a standalone call (in.tls_ms
    // == 0) falls back to the handshake this very connection just did.
    var res = Result{ .ip = in.ip, .tls_ms = if (in.tls_ms > 0) in.tls_ms else hs.tls_ms, .http_status = status };
    if (first_byte_at) |fb| {
        res.ttfb_ms = elapsedMs(t_req, fb);
        // Throughput is measured over the download itself (first byte to
        // end), not from request start, so TTFB wait does not dilute it.
        const dl_s = elapsedMs(fb, t_end) / 1000.0;
        if (dl_s > 0.001 and body_bytes > 0) {
            res.throughput_mbps = (@as(f64, @floatFromInt(body_bytes)) * 8.0 / 1_000_000.0) / dl_s;
        }
    }
    parseColo(headers.items, &res.colo);
    return res;
}

/// The funnel's GET, with the lite-mode Range header when a cap is set.
fn getRequest(buf: []u8, host: []const u8, path: []const u8, max_body: u64) []const u8 {
    if (max_body > 0) {
        return std.fmt.bufPrint(buf, "GET {s} HTTP/1.1\r\nHost: {s}\r\nUser-Agent: spinip (github.com/spinip/spinip)\r\nAccept: */*\r\nRange: bytes=0-{d}\r\nConnection: close\r\n\r\n", .{ path, host, max_body - 1 }) catch unreachable;
    }
    return std.fmt.bufPrint(buf, "GET {s} HTTP/1.1\r\nHost: {s}\r\nUser-Agent: spinip (github.com/spinip/spinip)\r\nAccept: */*\r\nConnection: close\r\n\r\n", .{ path, host }) catch unreachable;
}

/// "HTTP/1.1 200 OK" -> 200; anything unshapely is 0 (no status seen).
fn parseStatus(line: []const u8) u16 {
    const sp = std.mem.indexOfScalar(u8, line, ' ') orelse return 0;
    const rest = line[sp + 1 ..];
    if (rest.len < 3) return 0;
    return std.fmt.parseInt(u16, rest[0..3], 10) catch 0;
}

/// One full measurement of a single IP — handshake plus HTTP download, the
/// same treatment the funnel gives a candidate. This is the baseline path:
/// what the DNS default would have given you, measured identically. Returns
/// null when the IP does not answer.
pub fn measureOne(io: Io, arena: std.mem.Allocator, ip: [4]u8, host: []const u8, path: []const u8, max_body: u64) ?Result {
    return httpProbe(io, arena, .{ .ip = ip, .tls_ms = 0 }, host, path, max_body) catch null;
}

/// Like `measureOne`, but keeps the reason: a caller that has to explain a
/// missing measurement needs to know which layer dropped it.
pub fn measureOneErr(io: Io, arena: std.mem.Allocator, ip: [4]u8, host: []const u8, path: []const u8, max_body: u64) !Result {
    return httpProbe(io, arena, .{ .ip = ip, .tls_ms = 0 }, host, path, max_body);
}

const BytesSlot = struct {
    base: deadline.Slot = .{},
    bytes: ?[]u8 = null,
    err: ?anyerror = null,
};

fn httpsGetTask(io: Io, slot: *BytesSlot, arena: std.mem.Allocator, ip: [4]u8, host: []const u8, path: []const u8, accept: []const u8, total_ns: u64) void {
    slot.bytes = httpsGetInner(io, arena, ip, host, path, accept, total_ns) catch |err| {
        slot.err = err;
        slot.base.finish();
        return;
    };
    slot.base.finish();
}

/// One HTTPS GET with a custom path and Accept header, returning the whole
/// response body. Not part of the funnel: this is how the DoH resolver talks
/// to public resolvers, so no metrics are taken — just bytes.
pub fn httpsGet(
    io: Io,
    arena: std.mem.Allocator,
    ip: [4]u8,
    host: []const u8,
    path: []const u8,
    accept: []const u8,
    total_ns: u64,
) ![]u8 {
    return httpsGetInner(io, arena, ip, host, path, accept, total_ns);
}

fn httpsGetInner(
    io: Io,
    arena: std.mem.Allocator,
    ip: [4]u8,
    host: []const u8,
    path: []const u8,
    accept: []const u8,
    total_ns: u64,
) ![]u8 {
    if (comptime builtin.os.tag == .windows) {
        const slot = std.heap.page_allocator.create(BytesSlot) catch return error.OutOfMemory;
        slot.* = .{};
        runProbe(io, &slot.base, total_ns + tls_connect_timeout_ns, httpsGetTask, .{ io, slot, arena, ip, host, path, accept, total_ns }) catch {
            return error.Timeout;
        };
        defer std.heap.page_allocator.destroy(slot);
        if (slot.err) |e| return e;
        return slot.bytes.?;
    }
    const c = (try tlsConnectInner(io, arena, ip, host, false)).conn;
    errdefer c.deinit(io);

    var req_buf: [1024]u8 = undefined;
    const req = try std.fmt.bufPrint(&req_buf, "GET {s} HTTP/1.1\r\nHost: {s}\r\nUser-Agent: spinip (github.com/spinip/spinip)\r\nAccept: {s}\r\nConnection: close\r\n\r\n", .{ path, host, accept });
    c.client.writer.writeAll(req) catch return error.WriteFailed;
    c.client.writer.flush() catch return error.WriteFailed;
    c.net_writer.interface.flush() catch return error.WriteFailed;
    c.deadline_reader.deadline = .{ .deadline = .{ .raw = Io.Timestamp.now(io, .awake).addDuration(.{ .nanoseconds = @intCast(total_ns) }), .clock = .awake } };

    var status_line: ?[]const u8 = null;
    while (true) {
        const line = c.client.reader.takeSentinel('\n') catch break;
        const trimmed = std.mem.trim(u8, line, " \t\r\n");
        if (trimmed.len == 0) break; // end of headers
        if (status_line == null) status_line = trimmed;
    }
    if (status_line) |s| {
        if (std.mem.indexOf(u8, s, " 200") == null) return error.HttpStatus;
    } else return error.EmptyBody;

    var body: std.ArrayList(u8) = .empty;
    var buf: [16 * 1024]u8 = undefined;
    while (true) {
        const n = c.client.reader.readSliceShort(&buf) catch break;
        if (n == 0) break;
        try body.appendSlice(arena, buf[0..n]);
    }
    // Close only after the last read: a closed fd handed back to the
    // reader is a debug-build panic (EBADF) and garbage in release.
    c.deinit(io);
    if (body.items.len == 0) return error.EmptyBody;
    return body.items;
}

/// One edge's answer to "do you serve this domain?", for CDN membership.
/// Handshakes with the domain's own SNI and fetches `/`. Three verdicts:
/// true (serves), false (this edge declines the domain — the certificate
/// does not cover it, the server alerts on the SNI, or the answer is the
/// CDN's own unknown-domain page), null (no answer — a dead edge says
/// nothing about the domain).
pub fn sniProbe(io: Io, arena: std.mem.Allocator, ip: [4]u8, domain: []const u8) ?bool {
    if (comptime builtin.os.tag == .windows) {
        const slot = std.heap.page_allocator.create(BoolSlot) catch return null;
        slot.* = .{};
        runProbe(io, &slot.base, tls_connect_timeout_ns + 3 * std.time.ns_per_s, sniProbeTask, .{ io, slot, arena, ip, domain }) catch {
            return null;
        };
        defer std.heap.page_allocator.destroy(slot);
        if (slot.err) |e| return switch (e) {
            error.CertificateHostMismatch, error.TlsAlert => false,
            else => null,
        };
        return slot.value.?;
    }
    return sniProbeInner(io, arena, ip, domain);
}

const BoolSlot = struct {
    base: deadline.Slot = .{},
    value: ?bool = null,
    err: ?anyerror = null,
};

fn sniProbeTask(io: Io, slot: *BoolSlot, arena: std.mem.Allocator, ip: [4]u8, domain: []const u8) void {
    slot.value = sniProbeInner(io, arena, ip, domain);
    slot.base.finish();
}

fn sniProbeInner(io: Io, arena: std.mem.Allocator, ip: [4]u8, domain: []const u8) ?bool {
    const c = (tlsConnectInner(io, arena, ip, domain, false) catch |err| switch (err) {
        // The handshake got as far as the certificate: the edge is alive
        // and does not host the domain. A server-side alert is the same
        // statement in one round trip (CloudFront does this).
        error.CertificateHostMismatch, error.TlsAlert => return false,
        else => return null,
    }).conn;

    var req_buf: [512]u8 = undefined;
    const req = std.fmt.bufPrint(&req_buf, "GET / HTTP/1.1\r\nHost: {s}\r\nUser-Agent: spinip (github.com/spinip/spinip)\r\nAccept: */*\r\nConnection: close\r\n\r\n", .{domain}) catch {
        c.deinit(io);
        return null;
    };
    c.client.writer.writeAll(req) catch {
        c.deinit(io);
        return null;
    };
    c.client.writer.flush() catch {
        c.deinit(io);
        return null;
    };
    c.net_writer.interface.flush() catch {
        c.deinit(io);
        return null;
    };
    c.deadline_reader.deadline = .{ .deadline = .{ .raw = Io.Timestamp.now(io, .awake).addDuration(.{ .nanoseconds = @intCast(3 * std.time.ns_per_s) }), .clock = .awake } };

    var buf: [8 * 1024]u8 = undefined;
    const n = c.client.reader.readSliceShort(&buf) catch {
        c.deinit(io);
        return null;
    };
    c.deinit(io);
    if (n == 0) return null;

    const lower = arena.dupe(u8, buf[0..n]) catch return null;
    for (lower) |*ch| ch.* = std.ascii.toLower(ch.*);
    if (std.mem.indexOf(u8, lower, " 421 ") != null) return false;
    if (std.mem.indexOf(u8, lower, " 530 ") != null) return false;
    const refusals = [_][]const u8{
        "unknown domain", // fastly: "Fastly error: unknown domain:"
        "error code: 1", // cloudflare zone errors 1000-1999 (1001 not-a-zone, 1016 origin dns, ...)
        "error 10", // same pages, short form ("Error 1016")
        "not part of cloudflare",
        "nosuchdistribution", // cloudfront XML
        "we can't connect to the listener", // cloudfront text form
    };
    for (refusals) |needle| {
        if (std.mem.indexOf(u8, lower, needle) != null) return false;
    }
    return true;
}

fn parseColo(headers: []const u8, out: *[16]u8) void {
    // cf-ray: 9f8e7d6c5b4LAX — colo after the last '-'
    if (headerValue(headers, "cf-ray:")) |v| {
        if (std.mem.lastIndexOfScalar(u8, v, '-')) |dash| {
            copyColo(out, v[dash + 1 ..]);
            return;
        }
    }
    // x-served-by: cache-hkg5521-HKG (Fastly)
    if (headerValue(headers, "x-served-by:")) |v| {
        if (std.mem.lastIndexOfScalar(u8, v, '-')) |dash| {
            copyColo(out, v[dash + 1 ..]);
            return;
        }
    }
    // x-amz-cf-pop: SIN52-P16 (CloudFront)
    if (headerValue(headers, "x-amz-cf-pop:")) |v| {
        if (std.mem.indexOfScalar(u8, v, '-')) |dash| {
            copyColo(out, v[0..dash]);
            return;
        }
    }
}

fn headerValue(headers: []const u8, name: []const u8) ?[]const u8 {
    var it = std.mem.splitScalar(u8, headers, '\n');
    while (it.next()) |line| {
        if (line.len < name.len) continue;
        if (std.ascii.eqlIgnoreCase(line[0..name.len], name)) {
            return std.mem.trim(u8, line[name.len..], " \t");
        }
    }
    return null;
}

fn copyColo(out: *[16]u8, v: []const u8) void {
    const n = @min(v.len, out.len - 1);
    for (v[0..n], out[0..n]) |ch, *o| o.* = ch;
    out[n] = 0;
}

/// Full funnel: candidates in, ranked results out (best first). `max_body`
/// caps the L3 download (lite mode); `dead`, when given, collects every
/// candidate that fell out, labeled with the layer that dropped it.
pub fn run(io: Io, arena: std.mem.Allocator, ips: []const [4]u8, host: []const u8, path: []const u8, concurrency: usize, progress: *Io.Writer, max_body: u64, dead: ?*std.ArrayList(Dead)) ![]Result {
    try progress.print("L1 TCP: probing {d} candidates (800 ms timeout)...\n", .{ips.len});
    const l1 = try tcpFunnel(io, arena, ips, concurrency);
    if (l1.len == 0) return error.NoReachableCandidates;
    try progress.print("L1 TCP: {d} alive, keeping top {d}\n", .{ l1.len, l1.len });
    if (dead) |d| {
        // Candidates the TCP layer never answered for. In a preset scan the
        // keep line hides merely-slow ones; in a domain test the pool is
        // small enough that missing means dead.
        for (ips) |ip| {
            var alive = false;
            for (l1) |s| {
                if (std.mem.eql(u8, &s.ip, &ip)) {
                    alive = true;
                    break;
                }
            }
            if (!alive) d.append(arena, .{ .ip = ip, .stage = .tcp }) catch {};
        }
    }

    try progress.print("L2 TLS: handshaking top {d} with SNI {s}...\n", .{ l1.len, host });
    const l2 = try tlsFunnel(io, arena, l1, host, concurrency, dead);
    if (l2.len == 0) return error.NoTlsCandidates;
    try progress.print("L2 TLS: {d} handshaked, keeping top {d}\n", .{ l2.len, l2.len });

    if (max_body > 0) {
        try progress.print("L3 HTTP: downloading first {d} KiB over TLS from top {d} (lite)...\n", .{ max_body / 1024, l2.len });
    } else {
        try progress.print("L3 HTTP: downloading 2 s over TLS from top {d}...\n", .{l2.len});
    }
    const results = try arena.alloc(Result, l2.len);
    var shared = HttpShared{ .io = io, .host = host, .path = path, .inputs = l2, .results = results, .max_body = max_body };
    const n_threads = @max(1, @min(@min(concurrency, 16), l2.len));
    const threads = try arena.alloc(std.Thread, n_threads);
    var spawned: usize = 0;
    for (threads) |*t| {
        t.* = std.Thread.spawn(.{}, httpWorker, .{&shared}) catch break;
        spawned += 1;
    }
    if (spawned == 0) httpWorker(&shared);
    for (threads[0..spawned]) |*t| t.join();
    const l3_failed = shared.failed.load(.monotonic);
    if (l3_failed > 0) try progress.print("L3 HTTP: {d} of {d} probes failed\n", .{ l3_failed, l2.len });

    // L3 failures are dropped, not zeroed into the ranking — a row whose
    // download never produced a first byte says nothing about speed, and
    // letting it sit at the top reads like a recommendation.
    var ranked: std.ArrayList(Result) = .empty;
    for (results) |r| {
        if (r.ttfb_ms == 0 and r.throughput_mbps == 0) {
            if (dead) |d| d.append(arena, .{ .ip = r.ip, .stage = .http }) catch {};
            continue;
        }
        try ranked.append(arena, r);
    }
    if (ranked.items.len == 0) return error.NoHttpCandidates;
    std.mem.sort(Result, ranked.items, {}, resultLess);
    return ranked.toOwnedSlice(arena);
}

fn resultLess(_: void, a: Result, b: Result) bool {
    if (a.throughput_mbps != b.throughput_mbps) return a.throughput_mbps > b.throughput_mbps;
    return a.tls_ms < b.tls_ms;
}

test "colo parsing" {
    var colo: [16]u8 = @splat(0);
    parseColo("cf-ray: 9f8e7d6c5b4a-SJC\nserver: cloudflare\n", &colo);
    try std.testing.expectEqualStrings("SJC", std.mem.sliceTo(&colo, 0));

    var colo2: [16]u8 = @splat(0);
    parseColo("x-served-by: cache-hkg5521-HKG\n", &colo2);
    try std.testing.expectEqualStrings("HKG", std.mem.sliceTo(&colo2, 0));

    var colo3: [16]u8 = @splat(0);
    parseColo("x-amz-cf-pop: SIN52-P16\n", &colo3);
    try std.testing.expectEqualStrings("SIN52", std.mem.sliceTo(&colo3, 0));

    var colo4: [16]u8 = @splat(0);
    parseColo("server: nginx\n", &colo4);
    try std.testing.expectEqualStrings("", std.mem.sliceTo(&colo4, 0));
}

test "headerValue is case-insensitive" {
    const h = "CF-RAY: abc-LAX\n";
    try std.testing.expectEqualStrings("abc-LAX", headerValue(h, "cf-ray:").?);
}

test "getRequest asks for the path it was given, and caps only when asked" {
    var buf: [512]u8 = undefined;
    const root = getRequest(&buf, "example.com", "/", 0);
    try std.testing.expect(std.mem.startsWith(u8, root, "GET / HTTP/1.1\r\n"));
    try std.testing.expect(std.mem.indexOf(u8, root, "Range:") == null);

    // A path is what makes bandwidth measurable: without it every candidate
    // on a redirecting or erroring root measures 0.0 MB/s.
    const file = getRequest(&buf, "cdn.jsdelivr.net", "/npm/vue@3/dist/vue.global.js", 0);
    try std.testing.expect(std.mem.startsWith(u8, file, "GET /npm/vue@3/dist/vue.global.js HTTP/1.1\r\n"));
    try std.testing.expect(std.mem.indexOf(u8, file, "Host: cdn.jsdelivr.net\r\n") != null);

    const lite = getRequest(&buf, "example.com", "/big.bin", lite_body_bytes);
    try std.testing.expect(std.mem.startsWith(u8, lite, "GET /big.bin HTTP/1.1\r\n"));
    try std.testing.expect(std.mem.indexOf(u8, lite, "Range: bytes=0-65535\r\n") != null);
}

test "parseStatus reads the code, or reports none" {
    try std.testing.expectEqual(@as(u16, 200), parseStatus("HTTP/1.1 200 OK"));
    try std.testing.expectEqual(@as(u16, 403), parseStatus("HTTP/1.1 403 Forbidden"));
    try std.testing.expectEqual(@as(u16, 0), parseStatus("HTTP/1.1"));
    try std.testing.expectEqual(@as(u16, 0), parseStatus("garbage"));
}
