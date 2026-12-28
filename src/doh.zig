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

/// Multi-CDN domains steer per client region: one resolver answer sees one
/// pool per round. EDNS-client-subnet asks the resolver to resolve as if
/// the client sat in each of these prefixes, so one run sees every branch
/// the steering offers (jsdelivr: the China subnet lands on Fastly, the
/// US/Japan ones on Cloudflare). Subnets are arbitrary but geographically
/// stable prefixes — steering only reads the geography.
const ecs_subnets = [_][]const u8{ "1.2.4.0/24", "203.104.128.0/24", "45.57.0.0/24" };

/// A domain's DoH answer in both halves: the merged A records, and the
/// CNAME chain names (dot-trimmed, deduped). The alias half is evidence
/// DNS rotation otherwise hides — `cdn.jsdelivr.net.cdn.cloudflare.net`
/// names the pool this resolution landed on.
pub const Resolution = struct {
    ips: [][4]u8,
    aliases: []const []const u8,
};

const Query = struct {
    r: Resolver,
    ecs: ?[]const u8 = null,
};

const QueryShared = struct {
    io: Io,
    domain: []const u8,
    queries: []const Query,
    /// One answer slot per query, allocated in the matching per-query arena.
    answers: []Answers,
    failures: []?[]const u8,
    answers_arenas: []std.heap.ArenaAllocator,
};

fn queryWorker(sh: *QueryShared, i: usize) void {
    const q = sh.queries[i];
    const ta = sh.answers_arenas[i].allocator();
    const path = if (q.ecs) |ecs|
        std.fmt.allocPrint(ta, "{s}?name={s}&type=A&edns_client_subnet={s}", .{ q.r.query_path, sh.domain, ecs }) catch return
    else
        std.fmt.allocPrint(ta, "{s}?name={s}&type=A", .{ q.r.query_path, sh.domain }) catch return;
    const body = prober.httpsGet(sh.io, ta, q.r.ip, q.r.sni, path, "application/dns-json", request_total_ns) catch |err| {
        sh.failures[i] = std.fmt.allocPrint(ta, "{s}", .{@errorName(err)}) catch null;
        return;
    };
    sh.answers[i] = answersFromJson(ta, body) catch Answers{ .ips = &.{}, .aliases = &.{} };
}

/// Merge the answers of every reachable resolver — plain queries plus one
/// ECS query per steering subnet — keeping order and uniqueness. All
/// queries run in parallel, so one unreachable resolver costs its own
/// timeout, not the sum. Fails with NoAnswers when nothing yields a
/// usable record.
/// One resolver, one answer: the fast path. A caller that only needs
/// *an* address — to compare a candidate edge against what the resolver
/// would have handed out — does not need every branch of a multi-CDN
/// steering, and the fan-out is ten queries per name.
pub fn resolveOne(io: Io, arena: std.mem.Allocator, domain: []const u8, progress: *Io.Writer) !Resolution {
    _ = progress;
    var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena_state.deinit();
    const ta = arena_state.allocator();

    const r = resolvers[0];
    const path = try std.fmt.allocPrint(ta, "{s}?name={s}&type=A", .{ r.query_path, domain });
    const body = try prober.httpsGet(io, ta, r.ip, r.sni, path, "application/dns-json", request_total_ns);
    const answers = try answersFromJson(ta, body);
    if (answers.ips.len == 0) return error.NoAnswers;
    return .{ .ips = try arena.dupe([4]u8, answers.ips), .aliases = try arena.dupe([]const u8, answers.aliases) };
}

pub fn resolveDomain(io: Io, arena: std.mem.Allocator, domain: []const u8, progress: *Io.Writer) !Resolution {
    // Plain queries hit every resolver; ECS queries ride the JSON /resolve
    // APIs that honor edns_client_subnet (AliDNS here — verified).
    var queries: [resolvers.len + ecs_subnets.len]Query = undefined;
    for (resolvers, 0..) |r, i| queries[i] = .{ .r = r };
    for (ecs_subnets, 0..) |ecs, i| queries[resolvers.len + i] = .{ .r = resolvers[resolvers.len - 1], .ecs = ecs };

    var arenas: [queries.len]std.heap.ArenaAllocator = undefined;
    for (&arenas) |*a| a.* = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer for (&arenas) |*a| a.deinit();

    const answers = try arena.alloc(Answers, queries.len);
    const failures = try arena.alloc(?[]const u8, queries.len);
    @memset(answers, .{ .ips = &.{}, .aliases = &.{} });
    @memset(failures, null);
    var sh = QueryShared{
        .io = io,
        .domain = domain,
        .queries = &queries,
        .answers = answers,
        .failures = failures,
        .answers_arenas = &arenas,
    };

    var threads: [queries.len]std.Thread = undefined;
    var spawned: usize = 0;
    for (0..queries.len) |i| {
        threads[i] = std.Thread.spawn(.{}, queryWorker, .{ &sh, i }) catch break;
        spawned += 1;
    }
    for (0..queries.len) |i| {
        if (i < spawned) threads[i].join() else queryWorker(&sh, i);
    }

    for (queries, 0..) |q, i| {
        if (failures[i]) |err_name| {
            const label = if (q.ecs) |ecs|
                std.fmt.allocPrint(arena, "ecs {s} via {s}", .{ ecs, q.r.sni }) catch q.r.sni
            else
                q.r.sni;
            progress.print("spinip: {s} unreachable ({s})\n", .{ label, err_name }) catch {};
        }
    }

    var unique: std.ArrayList([4]u8) = .empty;
    var aliases: std.ArrayList([]const u8) = .empty;
    for (answers) |a| {
        for (a.ips) |ip| {
            if (!containsIp(unique.items, ip)) try unique.append(arena, ip);
        }
        for (a.aliases) |alias| {
            // Worker arenas die on return; alias strings must outlive them.
            const owned = try arena.dupe(u8, alias);
            if (!containsStr(aliases.items, owned)) try aliases.append(arena, owned);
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
