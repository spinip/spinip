const std = @import("std");
const Io = std.Io;
const prober = @import("prober.zig");

// DNS-over-HTTPS resolution for `spinip test <domain>`: ask several public
// resolvers for the domain's A records and merge every answer, so the probe
// sees the IPs the domain resolves to globally (not just the ones the local
// resolver would hand out). All three speak the same JSON shape.

const Resolver = struct {
    ip: [4]u8,
    sni: []const u8,
    // Cloudflare serves the JSON API under /dns-query, Google and AliDNS
    // under /resolve.
    query_path: []const u8,
};

const resolvers = [_]Resolver{
    .{ .ip = .{ 1, 1, 1, 1 }, .sni = "cloudflare-dns.com", .query_path = "/dns-query" },
    .{ .ip = .{ 8, 8, 8, 8 }, .sni = "dns.google", .query_path = "/resolve" },
    .{ .ip = .{ 223, 5, 5, 5 }, .sni = "dns.alidns.com", .query_path = "/resolve" },
};

const request_total_ns: u64 = 4 * std.time.ns_per_s;

/// Merge the A-record answers of every reachable resolver, keeping order and
/// uniqueness. Fails with NoAnswers when no resolver yields a usable record.
pub fn resolveDomain(io: Io, arena: std.mem.Allocator, domain: []const u8, progress: *Io.Writer) ![][4]u8 {
    var unique: std.ArrayList([4]u8) = .empty;

    for (resolvers) |r| {
        const path = try std.fmt.allocPrint(arena, "{s}?name={s}&type=A", .{ r.query_path, domain });
        const body = prober.httpsGet(io, arena, r.ip, r.sni, path, "application/dns-json", request_total_ns) catch |err| {
            progress.print("spinip: {s} unreachable ({s})\n", .{ r.sni, @errorName(err) }) catch {};
            continue;
        };
        for (try ipsFromJson(arena, body)) |ip| {
            var seen = false;
            for (unique.items) |u| {
                if (std.mem.eql(u8, &u, &ip)) {
                    seen = true;
                    break;
                }
            }
            if (!seen) try unique.append(arena, ip);
        }
    }

    if (unique.items.len == 0) return error.NoAnswers;
    return unique.items;
}

fn ipsFromJson(arena: std.mem.Allocator, body: []const u8) ![][4]u8 {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{}) catch return &.{};
    const answers = (if (parsed == .object) parsed.object.get("Answer") else null) orelse return &.{};
    if (answers != .array) return &.{};

    var ips: std.ArrayList([4]u8) = .empty;
    for (answers.array.items) |item| {
        if (item != .object) continue;
        const t = item.object.get("type") orelse continue;
        if (t != .integer or t.integer != 1) continue; // A records only
        const data = item.object.get("data") orelse continue;
        if (data != .string) continue;
        const ip = parseIp4(data.string) orelse continue;
        try ips.append(arena, ip);
    }
    return ips.items;
}

fn parseIp4(text: []const u8) ?[4]u8 {
    var out: [4]u8 = undefined;
    var i: usize = 0;
    var it = std.mem.splitScalar(u8, text, '.');
    while (it.next()) |part| {
        if (i == 4) return null;
        out[i] = std.fmt.parseInt(u8, part, 10) catch return null;
        i += 1;
    }
    return if (i == 4) out else null;
}

test "ipsFromJson keeps A records and skips CNAME/AAAA" {
    const arena = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(arena);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const body =
        \\{"Status":0,"Answer":[
        \\  {"name":"x.com.","type":5,"TTL":300,"data":"x.com.cdn-provider.net."},
        \\  {"name":"x.com.","type":1,"TTL":60,"data":"140.82.112.3"},
        \\  {"name":"x.com.","type":1,"TTL":60,"data":"140.82.113.4"},
        \\  {"name":"x.com.","type":28,"TTL":60,"data":"2a04:4e42::361"}
        \\]}
    ;
    const ips = try ipsFromJson(a, body);
    try std.testing.expectEqual(@as(usize, 2), ips.len);
    try std.testing.expectEqual([4]u8{ 140, 82, 112, 3 }, ips[0]);
    try std.testing.expectEqual([4]u8{ 140, 82, 113, 4 }, ips[1]);
}

test "ipsFromJson tolerates answers-less error replies" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const ips = try ipsFromJson(arena_state.allocator(), "{\"Status\":3}");
    try std.testing.expectEqual(@as(usize, 0), ips.len);
}

test "parseIp4 rejects ports, IPv6 and junk" {
    try std.testing.expectEqual([4]u8{ 1, 2, 3, 4 }, parseIp4("1.2.3.4").?);
    try std.testing.expect(parseIp4("1.2.3.4:443") == null);
    try std.testing.expect(parseIp4("2a04:4e42::361") == null);
    try std.testing.expect(parseIp4("1.2.3") == null);
}
