const std = @import("std");

// CIDR sets and per-/24 sampling. Anycast providers publish their edge
// ranges as CIDR lists; probing every address would melt home routers, so
// we take at most one candidate per /24 and cap the total candidate count.

pub const max_candidates = 2000;

pub const Cidr = struct {
    base: [4]u8,
    prefix: u8,

    pub fn contains(c: Cidr, ip: [4]u8) bool {
        const mask = prefixMask(c.prefix);
        for (c.base, ip, 0..) |b, i, x| {
            if ((b & mask[x]) != (i & mask[x])) return false;
        }
        return true;
    }
};

fn prefixMask(prefix: u8) [4]u8 {
    var mask = [4]u8{ 0, 0, 0, 0 };
    var remaining = prefix;
    for (&mask) |*octet| {
        if (remaining >= 8) {
            octet.* = 0xff;
            remaining -= 8;
        } else if (remaining > 0) {
            octet.* = ~@as(u8, 0) << @intCast(8 - remaining);
            remaining = 0;
        } else break;
    }
    return mask;
}

pub const ParseError = error{Invalid};

pub fn parse(text: []const u8) ParseError!Cidr {
    const slash = std.mem.indexOfScalar(u8, text, '/') orelse return error.Invalid;
    const prefix = std.fmt.parseInt(u8, text[slash + 1 ..], 10) catch return error.Invalid;
    if (prefix > 32) return error.Invalid;
    const addr = std.Io.net.Ip4Address.parse(text[0..slash], 0) catch return error.Invalid;
    return .{ .base = addr.bytes, .prefix = prefix };
}

/// Tiny xorshift64*: avoids std.Random plumbing while giving each run a
/// different host pick inside every /24, so repeat scans don't hammer the
/// same edge machine.
pub const Rng = struct {
    state: u64,

    pub fn seed(bytes: [8]u8) Rng {
        return .{ .state = @bitCast(bytes) };
    }

    pub fn next(r: *Rng) u64 {
        var x = r.state;
        x ^= x >> 12;
        x ^= x << 25;
        x ^= x >> 27;
        r.state = x;
        return x *% 0x2545F4914F6CDD1D;
    }

    pub fn bounded(r: *Rng, n: usize) usize {
        return @intCast(r.next() % @as(u64, @intCast(n)));
    }
};

/// One candidate IP per /24 subnet, striding across subnets when the
// combined space would exceed `max_candidates`. Every candidate is inside
// one of `cidrs`, and the result is deduplicated.
pub fn sample(allocator: std.mem.Allocator, cidrs: []const Cidr, rng: *Rng) ![][4]u8 {
    var total_24: u64 = 0;
    for (cidrs) |c| total_24 += countSlash24s(c);
    const stride = @max(1, (total_24 + max_candidates - 1) / max_candidates);

    var seen = std.AutoHashMap([4]u8, void).init(allocator);
    defer seen.deinit();

    var out: std.ArrayList([4]u8) = .empty;
    errdefer out.deinit(allocator);

    var n: u64 = 0;
    for (cidrs) |c| {
        const blocks = countSlash24s(c);
        var b: u64 = 0;
        while (b < blocks) : (b += 1) {
            if (n % stride != 0) {
                n += 1;
                continue;
            }
            n += 1;
            var ip = blockIp(c, b) orelse continue;
            if (c.prefix > 24) {
                // Narrower than /24: pick a host inside the subnet's last octet.
                const mask = prefixMask(c.prefix);
                const lo = c.base[3] & mask[3];
                const hi = lo | ~mask[3];
                ip[3] = lo + @as(u8, @intCast(rng.bounded(@as(usize, hi - lo) + 1)));
            } else {
                ip[3] = 1 + @as(u8, @intCast(rng.bounded(253))); // hosts 1..253
            }
            if (seen.contains(ip)) continue;
            try seen.put(ip, {});
            try out.append(allocator, ip);
        }
    }
    return out.toOwnedSlice(allocator);
}

fn countSlash24s(c: Cidr) u64 {
    if (c.prefix >= 24) return 1;
    return @as(u64, 1) << @intCast(24 - c.prefix);
}

/// The network address of the `b`-th /24 block inside `c`, or null on overflow.
fn blockIp(c: Cidr, b: u64) ?[4]u8 {
    const base_int = std.mem.readInt(u32, &c.base, .big);
    const sum = @as(u64, base_int) + b * 256;
    if (sum > 0xffff_ffff) return null;
    var out: [4]u8 = undefined;
    std.mem.writeInt(u32, &out, @intCast(sum), .big);
    return out;
}

pub fn formatIp4(ip: [4]u8, buf: []u8) []const u8 {
    return std.fmt.bufPrint(buf, "{d}.{d}.{d}.{d}", .{ ip[0], ip[1], ip[2], ip[3] }) catch unreachable;
}

pub const Preset = struct {
    name: []const u8,
    /// SNI/Host used when probing this provider's ranges.
    host: []const u8,
    cidrs: []const []const u8,
};

// Official published ranges.
pub const presets = [_]Preset{
    .{
        .name = "cloudflare",
        .host = "speed.cloudflare.com",
        .cidrs = &.{
            "173.245.48.0/20", "103.21.244.0/22", "103.22.200.0/22", "103.31.4.0/22",
            "141.101.64.0/18", "108.162.192.0/18", "190.93.240.0/20", "188.114.96.0/20",
            "197.234.240.0/22", "198.41.128.0/17", "162.158.0.0/15", "104.16.0.0/13",
            "104.24.0.0/14", "172.64.0.0/13", "131.0.72.0/22",
        },
    },
    .{
        .name = "fastly",
        .host = "www.fastly.com",
        .cidrs = &.{
            "23.235.32.0/20", "43.249.72.0/22", "103.244.50.0/24", "103.245.222.0/23",
            "103.245.224.0/24", "104.156.80.0/20", "140.248.64.0/18", "146.75.0.0/16",
            "151.101.0.0/16", "157.52.64.0/18", "167.82.0.0/17", "169.60.0.0/16",
            "172.111.64.0/18", "185.31.16.0/22", "199.27.76.0/22",
        },
    },
    .{
        .name = "cloudfront",
        .host = "aws.amazon.com",
        .cidrs = &.{
            "13.32.0.0/15", "13.224.0.0/14", "52.46.0.0/17", "52.84.0.0/15",
            "99.84.0.0/16", "205.251.192.0/19", "205.251.248.0/22",
        },
    },
};

pub fn findPreset(name: []const u8) ?*const Preset {
    for (&presets) |*p| {
        if (std.mem.eql(u8, p.name, name)) return p;
    }
    return null;
}

pub fn parseAll(allocator: std.mem.Allocator, texts: []const []const u8) ![]Cidr {
    var out: std.ArrayList(Cidr) = .empty;
    errdefer out.deinit(allocator);
    for (texts) |t| try out.append(allocator, try parse(t));
    return out.toOwnedSlice(allocator);
}

test "parse and contains" {
    const c = try parse("104.16.0.0/13");
    try std.testing.expect(c.prefix == 13);
    try std.testing.expect(c.contains(.{ 104, 16, 0, 1 }));
    try std.testing.expect(c.contains(.{ 104, 23, 255, 254 }));
    try std.testing.expect(!c.contains(.{ 104, 24, 0, 1 }));
    try std.testing.expect(!c.contains(.{ 104, 15, 255, 254 }));
    try std.testing.expectError(error.Invalid, parse("104.16.0.0"));
    try std.testing.expectError(error.Invalid, parse("104.16.0.0/33"));
    try std.testing.expectError(error.Invalid, parse("104.16.0/13"));
}

test "mask math" {
    try std.testing.expectEqualSlices(u8, &.{ 255, 255, 248, 0 }, &prefixMask(21));
    try std.testing.expectEqualSlices(u8, &.{ 255, 255, 255, 252 }, &prefixMask(30));
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0 }, &prefixMask(0));
}

test "sample stays bounded and in-range" {
    const a = std.testing.allocator;
    const cloudflare = findPreset("cloudflare").?;
    const cidrs = try parseAll(a, cloudflare.cidrs);
    defer a.free(cidrs);

    var rng = Rng.seed(.{ 1, 2, 3, 4, 5, 6, 7, 8 });
    const ips = try sample(a, cidrs, &rng);
    defer a.free(ips);

    try std.testing.expect(ips.len > 500);
    try std.testing.expect(ips.len <= max_candidates);
    for (ips) |ip| {
        var inside = false;
        for (cidrs) |c| {
            if (c.contains(ip)) inside = true;
        }
        try std.testing.expect(inside);
    }
}

test "narrow cidr yields candidates" {
    const a = std.testing.allocator;
    const cidrs = try parseAll(a, &.{"103.244.50.0/24"});
    defer a.free(cidrs);
    var rng = Rng.seed(.{ 9, 9, 9, 9, 9, 9, 9, 9 });
    const ips = try sample(a, cidrs, &rng);
    defer a.free(ips);
    try std.testing.expectEqual(@as(usize, 1), ips.len);
    try std.testing.expectEqual(@as(u8, 103), ips[0][0]);
}

test "format" {
    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("1.2.3.4", formatIp4(.{ 1, 2, 3, 4 }, &buf));
}
