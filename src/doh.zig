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

/// A domain's DoH answer in both halves: the merged A records, and the
/// CNAME chain names (dot-trimmed, deduped). The alias half is evidence
/// DNS rotation otherwise hides — `cdn.jsdelivr.net.cdn.cloudflare.net`
/// names the pool this resolution landed on.
pub const Resolution = struct {
    ips: [][4]u8,
    aliases: []const []const u8,
};

/// Merge the answers of every reachable resolver, keeping order and
/// uniqueness. Fails with NoAnswers when no resolver yields a usable record.
pub fn resolveDomain(io: Io, arena: std.mem.Allocator, domain: []const u8, progress: *Io.Writer) !Resolution {
    var unique: std.ArrayList([4]u8) = .empty;
    var aliases: std.ArrayList([]const u8) = .empty;

    for (resolvers) |r| {
        const path = try std.fmt.allocPrint(arena, "{s}?name={s}&type=A", .{ r.query_path, domain });
        const body = prober.httpsGet(io, arena, r.ip, r.sni, path, "application/dns-json", request_total_ns) catch |err| {
            progress.print("spinip: {s} unreachable ({s})\n", .{ r.sni, @errorName(err) }) catch {};
            continue;
        };
        const answers = try answersFromJson(arena, body);
        for (answers.ips) |ip| {
            if (!containsIp(unique.items, ip)) try unique.append(arena, ip);
        }
        for (answers.aliases) |alias| {
            if (!containsStr(aliases.items, alias)) try aliases.append(arena, alias);
        }
    }

    if (unique.items.len == 0) return error.NoAnswers;
    return .{ .ips = unique.items, .aliases = aliases.items };
}

fn containsIp(ips: []const [4]u8, ip: [4]u8) bool {
    for (ips) |u| {
        if (std.mem.eql(u8, &u, &ip)) return true;
    }
    return false;
}

fn containsStr(items: []const []const u8, s: []const u8) bool {
    for (items) |u| {
        if (std.mem.eql(u8, u, s)) return true;
    }
    return false;
}

const Answers = struct { ips: []const [4]u8, aliases: []const []const u8 };

fn answersFromJson(arena: std.mem.Allocator, body: []const u8) !Answers {
    const empty = Answers{ .ips = &.{}, .aliases = &.{} };
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{}) catch return empty;
    const answers = (if (parsed == .object) parsed.object.get("Answer") else null) orelse return empty;
    if (answers != .array) return empty;

    var ips: std.ArrayList([4]u8) = .empty;
    var aliases: std.ArrayList([]const u8) = .empty;
    for (answers.array.items) |item| {
        if (item != .object) continue;
        const t = item.object.get("type") orelse continue;
        if (t != .integer) continue;
        const data = item.object.get("data") orelse continue;
        if (data != .string) continue;
        switch (t.integer) {
            1 => { // A record
                const ip = parseIp4(data.string) orelse continue;
                try ips.append(arena, ip);
            },
            5 => { // CNAME: the chain names the pool this answer came from
                var name = data.string;
                if (name.len > 0 and name[name.len - 1] == '.') name = name[0 .. name.len - 1];
                if (name.len > 0) try aliases.append(arena, name);
            },
            else => {},
        }
    }
    return .{ .ips = ips.items, .aliases = aliases.items };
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

test "answersFromJson keeps A records and CNAMEs, skips AAAA" {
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
    const answers = try answersFromJson(a, body);
    try std.testing.expectEqual(@as(usize, 2), answers.ips.len);
    try std.testing.expectEqual([4]u8{ 140, 82, 112, 3 }, answers.ips[0]);
    try std.testing.expectEqual([4]u8{ 140, 82, 113, 4 }, answers.ips[1]);
    try std.testing.expectEqual(@as(usize, 1), answers.aliases.len);
    try std.testing.expectEqualStrings("x.com.cdn-provider.net", answers.aliases[0]);
}

test "answersFromJson tolerates answers-less error replies" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const answers = try answersFromJson(arena_state.allocator(), "{\"Status\":3}");
    try std.testing.expectEqual(@as(usize, 0), answers.ips.len);
    try std.testing.expectEqual(@as(usize, 0), answers.aliases.len);
}

test "parseIp4 rejects ports, IPv6 and junk" {
    try std.testing.expectEqual([4]u8{ 1, 2, 3, 4 }, parseIp4("1.2.3.4").?);
    try std.testing.expect(parseIp4("1.2.3.4:443") == null);
    try std.testing.expect(parseIp4("2a04:4e42::361") == null);
    try std.testing.expect(parseIp4("1.2.3") == null);
}
