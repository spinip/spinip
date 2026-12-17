const std = @import("std");
const Io = std.Io;

const cache = @import("cache.zig");
const cidr = @import("cidr.zig");
const prober = @import("prober.zig");

const version = "0.1.0";

const usage =
    \\spinip — speed-pin the fastest edge IPs to your /etc/hosts
    \\
    \\Usage:
    \\  spinip                       scan all built-in presets (cloudflare, fastly, cloudfront)
    \\  spinip --preset <name>       scan one provider
    \\  spinip [options] <domain>... probe a domain's own IPs (Milestone 3)
    \\  spinip clean                 remove the spinip block from /etc/hosts
    \\
    \\Options:
    \\  -h, --help                     show this help
    \\  -V, --version                  print version
    \\      --dry-run                  probe and print the ranking; don't write /etc/hosts
    \\      --force                    rescan every target now, ignoring the cache
    \\      --check                    health-check current pins only (0.5 s)
    \\      --no-cache                 ignore the scan cache (~/.local/cache/spinip)
    \\      --preset <name>            built-in CIDR set: cloudflare | fastly | cloudfront
    \\      --config <path>            provider config (spinip.json)
    \\      --concurrency <n>          max parallel probes (default 128)
    \\
    \\Runs are incremental: rankings under one day old come straight from the
    \\cache, and when everything is cached each run rescans only the single
    \\oldest preset, so a daily run rotates through providers instead of
    \\redoing the full sweep. The first run (or --force) scans everything.
    \\
    \\spinip is intended for lawful network connectivity testing, operations
    \\monitoring, and evaluation of self-hosted multi-node links only.
    \\
;

const Action = enum { run, clean };

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();

    var stdout_buffer: [4096]u8 = undefined;
    var stdout_file_writer: Io.File.Writer = .init(.stdout(), init.io, &stdout_buffer);
    const out = &stdout_file_writer.interface;
    defer out.flush() catch {};

    const args = try init.minimal.args.toSlice(arena);

    var action: Action = .run;
    var dry_run = false;
    var force = false;
    var check = false;
    var no_cache = false;
    var preset: ?[]const u8 = null;
    var config: ?[]const u8 = null;
    var concurrency: u16 = 128;

    var domains: [64][]const u8 = undefined;
    var n_domains: usize = 0;

    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg: []const u8 = args[i];
        if (is(arg, "-h") or is(arg, "--help")) {
            try out.writeAll(usage);
            return;
        } else if (is(arg, "-V") or is(arg, "--version")) {
            try out.writeAll("spinip " ++ version ++ "\n");
            return;
        } else if (is(arg, "--dry-run")) {
            dry_run = true;
        } else if (is(arg, "--force")) {
            force = true;
        } else if (is(arg, "--check")) {
            check = true;
        } else if (is(arg, "--no-cache")) {
            no_cache = true;
        } else if (is(arg, "--preset")) {
            preset = try valueOf(args, &i, "--preset");
        } else if (is(arg, "--config")) {
            config = try valueOf(args, &i, "--config");
        } else if (is(arg, "--concurrency")) {
            const v = try valueOf(args, &i, "--concurrency");
            concurrency = std.fmt.parseInt(u16, v, 10) catch {
                std.debug.print("spinip: --concurrency expects a number\n", .{});
                std.process.exit(2);
            };
        } else if (is(arg, "clean") and n_domains == 0) {
            action = .clean;
        } else if (arg.len > 0 and arg[0] == '-') {
            std.debug.print("spinip: unknown option: {s}\n\n", .{arg});
            std.debug.print("{s}", .{usage});
            std.process.exit(2);
        } else if (n_domains < domains.len) {
            domains[n_domains] = arg;
            n_domains += 1;
        }
    }

    switch (action) {
        .clean => {
            // TODO(M2): atomic.zig — strip the spinip block, keep everything else.
            std.debug.print("spinip: `clean` is not implemented yet (Milestone 2)\n", .{});
            std.process.exit(1);
        },
        .run => {
            if (config != null) {
                std.debug.print("spinip: --config arrives with Milestone 3; use --preset meanwhile\n", .{});
                std.process.exit(1);
            }
            if (check) {
                std.debug.print("spinip: --check arrives with Milestone 3\n", .{});
                std.process.exit(1);
            }

            const targets: []const *const cidr.Preset = if (preset) |p| blk: {
                const def = cidr.findPreset(p) orelse {
                    std.debug.print("spinip: unknown preset '{s}' (cloudflare | fastly | cloudfront)\n", .{p});
                    std.process.exit(2);
                };
                const one = try arena.alloc(*const cidr.Preset, 1);
                one[0] = def;
                break :blk one;
            } else if (n_domains > 0) {
                std.debug.print(
                    "spinip: discovering candidates for a bare domain arrives with Milestone 3 (DoH aggregation);\nuse --preset <cloudflare|fastly|cloudfront> meanwhile\n",
                    .{},
                );
                std.process.exit(1);
            } else blk: {
                const all = try arena.alloc(*const cidr.Preset, cidr.presets.len);
                for (&cidr.presets, all) |*pr, *slot| slot.* = pr;
                break :blk all;
            };

            if (!dry_run) {
                std.debug.print("spinip: writing /etc/hosts arrives with Milestone 2 — this run only prints rankings\n", .{});
            }

            const home = init.environ_map.get("HOME");
            var home_dir: ?Io.Dir = if (home) |h| Io.Dir.openDirAbsolute(init.io, h, .{}) catch null else null;
            defer if (home_dir) |*d| d.close(init.io);
            const use_cache = !no_cache and home_dir != null;
            const now = cache.nowSeconds(init.io);

            // A preset with no cached entry is always scanned (the first run
            // generates everything); a stale one is refreshed at most one per
            // run, oldest first, so daily runs rotate through providers in
            // order instead of redoing the full sweep. --force rescans all.
            const State = struct {
                def: *const cidr.Preset,
                entry: ?cache.Entry,
                rescan: bool,
            };
            var states = try arena.alloc(State, targets.len);
            for (targets, 0..) |def, idx| {
                var e: ?cache.Entry = null;
                if (use_cache and !force) {
                    const key = try std.fmt.allocPrint(arena, "preset:{s}", .{def.name});
                    e = cache.loadAny(init.io, arena, home_dir.?, key) catch null;
                }
                states[idx] = .{ .def = def, .entry = e, .rescan = e == null };
            }
            if (force) {
                for (states) |*s| s.rescan = true;
            } else {
                var oldest: ?usize = null;
                for (states, 0..) |*s, idx| {
                    const e = s.entry orelse continue;
                    if (cache.isValid(e, now)) continue;
                    if (oldest == null or e.scanned_at < states[oldest.?].entry.?.scanned_at) oldest = idx;
                }
                if (oldest) |o| states[o].rescan = true;
            }

            for (states) |*s| {
                if (s.rescan) {
                    if (scanPreset(init, arena, s.def, concurrency, out)) |scan| {
                        const key = try std.fmt.allocPrint(arena, "preset:{s}", .{s.def.name});
                        if (!no_cache) saveScan(init, arena, key, scan.results);
                        try printRanking(out, s.def.name, scan.probed, scan.results);
                        continue;
                    } else |err| {
                        std.debug.print("spinip: scan of {s} failed: {s}\n", .{ s.def.name, @errorName(err) });
                        // Fall back to any cached ranking below.
                    }
                }
                if (s.entry) |e| try printCached(arena, out, e, now);
            }

            if (dry_run) {
                try out.print("\n--dry-run: /etc/hosts untouched (pinning arrives with Milestone 2)\n", .{});
            }
        },
    }
}

const Scan = struct { probed: usize, results: []prober.Result };

fn scanPreset(init: std.process.Init, arena: std.mem.Allocator, def: *const cidr.Preset, concurrency: u16, out: *Io.Writer) !Scan {
    var seed: [8]u8 = undefined;
    init.io.random(&seed);
    var rng = cidr.Rng.seed(seed);
    const cidrs = try cidr.parseAll(arena, def.cidrs);
    const ips = try cidr.sample(arena, cidrs, &rng);
    const results = try prober.run(init.io, arena, ips, def.host, concurrency, out);
    return .{ .probed = ips.len, .results = results };
}

fn printRanking(out: *Io.Writer, name: []const u8, probed: usize, results: []const prober.Result) !void {
    try out.print("\n{s} — top {d} edge IPs ({d} candidates probed)\n", .{ name, results.len, probed });
    try out.print("  {s:<3} {s:<16} {s:>8} {s:>8} {s:>8}  {s}\n", .{ "#", "ip", "tls ms", "ttfb ms", "MB/s", "colo" });
    for (results, 0..) |r, idx| {
        var ip_buf: [16]u8 = undefined;
        try out.print("  {d:<3} {s:<16} {d:>8.1} {d:>8.1} {d:>8.1}  {s}\n", .{
            idx + 1, cidr.formatIp4(r.ip, &ip_buf), r.tls_ms, r.ttfb_ms, r.throughput_mbps, r.coloSlice(),
        });
    }
}

fn printCached(arena: std.mem.Allocator, out: *Io.Writer, entry: cache.Entry, now: i64) !void {
    const age = try cache.ageString(arena, entry, now);
    try out.print("\n[cache] {s}: scan from {s} ago, {d} result(s) — --force rescans now\n", .{
        entry.key, age, entry.results.len,
    });
    for (entry.results) |r| {
        try out.print("  {s}  tls {d:.1} ms  {d:.1} MB/s  {s}\n", .{
            r.ip, r.tls_ms, r.throughput_mbps, r.colo,
        });
    }
}

fn saveScan(init: std.process.Init, arena: std.mem.Allocator, key: []const u8, results: []const prober.Result) void {
    const home = init.environ_map.get("HOME") orelse return;
    var home_dir = Io.Dir.openDirAbsolute(init.io, home, .{}) catch return;
    defer home_dir.close(init.io);

    const cache_results = arena.alloc(cache.ProbeResult, results.len) catch return;
    for (results, cache_results) |r, *cr| {
        const ip_buf = arena.alloc(u8, 16) catch return;
        cr.* = .{
            .ip = cidr.formatIp4(r.ip, ip_buf),
            .tls_ms = r.tls_ms,
            .ttfb_ms = r.ttfb_ms,
            .throughput_mbps = r.throughput_mbps,
            .colo = arena.dupe(u8, r.coloSlice()) catch return,
        };
    }
    cache.save(init.io, arena, home_dir, .{
        .key = key,
        .scanned_at = cache.nowSeconds(init.io),
        .results = cache_results,
    }) catch |err| {
        std.debug.print("spinip: cache write failed: {s}\n", .{@errorName(err)});
    };
}

fn is(arg: []const u8, flag: []const u8) bool {
    return std.mem.eql(u8, arg, flag);
}

fn valueOf(args: []const []const u8, i: *usize, flag: []const u8) ![]const u8 {
    i.* += 1;
    if (i.* >= args.len) {
        std.debug.print("spinip: missing value for {s}\n", .{flag});
        std.process.exit(2);
    }
    return args[i.*];
}

test "version is semver-shaped" {
    try std.testing.expect(std.mem.indexOfScalar(u8, version, '.') != null);
}

test {
    _ = @import("cache.zig");
    _ = @import("cidr.zig");
    _ = @import("prober.zig");
}
