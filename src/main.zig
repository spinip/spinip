const std = @import("std");
const Io = std.Io;

const atomic = @import("atomic.zig");
const cache = @import("cache.zig");
const cidr = @import("cidr.zig");
const config = @import("config.zig");
const doh = @import("doh.zig");
const flush = @import("flush.zig");
const prober = @import("prober.zig");
const service = @import("service.zig");
const sites = @import("sites.zig");
const domtable = @import("domains.zig");

pub const version = "0.9.0";

const usage =
    \\spinip — speed-pin the fastest edge IPs to your /etc/hosts
    \\
    \\Usage:
    \\  spinip                       show the current data: cached rankings per preset, instantly
    \\  spinip info                  the default, spelled out: instant cache replay, never probes
    \\  spinip check                 run the verification and show the winners — reads only, never writes
    \\  spinip speedtest <domain>...  speedtest a site: DoH-resolve it, find which CDNs serve it, rank the answer's edges
    \\                                a URL with a path downloads that path, so bandwidth is measurable
    \\  spinip test <domain|url>...   the same, spelled the short way
    \\  spinip domains                list the domain table: the names each provider answers for
    \\  spinip site                  list the built-in service library: known hosts and a probe path that returns bytes
    \\  spinip plan <name>...        the same measurement, written to a file: /etc/hosts stays as it is
    \\  spinip install [<file>]      put a generated block into /etc/hosts (one sudo, no measuring)
    \\  spinip apply <name>...       pin to /etc/hosts (the only sudo step). A name is a hostname, a
    \\                                service (hf | github | jsdelivr | cdnjs | steam | epic | riot), a
    \\                                provider (cloudflare | fastly | cloudfront | bunny | gcore |
    \\                                imperva | cachefly | frontdoor | github) or a group (cdn | code)
    \\  spinip apply                 pin the whole set: every name the domain table knows, every name
    \\                                each service is reached by, and whatever this machine had pinned
    \\  spinip host                  show the host table: what spinip has pinned in /etc/hosts
    \\  spinip clean                 remove the spinip block from /etc/hosts
    \\  spinip service <cmd>         periodic re-verification: start | stop | restart
    \\  spinip <preset>...           same as --preset: cloudflare | cf | fastly | cloudfront | bunny | gcore | imperva | cachefly | frontdoor | afd | github | gh
    \\  spinip <group>...            a subset of presets: cdn (the eight CDNs) | code (github) | cloud (none yet)
    \\  spinip [options] <domain>... shorthand for `spinip test <domain>...`
    \\
    \\Options:
    \\  -h, --help                     show this help
    \\      --version                  print version
    \\  -v, --verbose                  the table view: aligned columns, top 3 (default: compact tree)
    \\  -V, --very-verbose             everything: full table, scan narration, cnames
    \\      --dry-run                  alias of `check`
    \\      --force                    rescan every target now, ignoring the cache
    \\      --no-cache                 ignore the scan cache (~/.local/cache/spinip)
    \\      --lite                     metered links: cap every download at the first 64 KiB (bounds a whole scan to a few MB on the wire, whatever the link speed); lite measurements keep their own cache
    \\      --prefer <name>            domain tests only: race just this provider's candidates (cloudflare | cf | fastly | ...)
    \\      --preset <name>            built-in CIDR set: cloudflare | fastly | cloudfront | bunny | gcore | imperva | cachefly | frontdoor
    \\      --domains <path>           a custom domain table (TSV: name, tab, provider) instead of the built-in one
    \\      --out <path>              write the generated block here instead of the default
    \\                                (~/.local/cache/spinip/hosts.txt; "-" is stdout)
    \\      --install <path>          install a block generated earlier (the same as `spinip install <path>`)
    \\      --no-verify               trust each provider's edge for its names: no per-name check, fast, unproven
    \\      --config <path>            provider config (spinip.json): the candidate list for a preset
    \\      --concurrency <n>          max parallel probes (default 128)
    \\      --tsv                      wide TSV: one row per target — preset, top1..3, dns default, on, status
    \\      --tty                      force the human view (default when stdout is a tty)
    \\      --yml                      one YAML document per section
    \\      --json                     one JSON array of section objects
    \\
    \\Output mode defaults to auto: a tty gets the human view, a pipe gets
    \\the wide TSV. The four flags override auto and are mutually
    \\exclusive. Scan narration is a -V feature and goes to stderr unless
    \\the human view is on, so piped output stays parseable.
    \\
    \\The human view has three tiers: the default is a compact tree (top 3
    \\plus the dns default), -v widens to the aligned table, -V adds every
    \\row and narrates the scan. Output is streaming: each target is
    \\printed the moment it is measured. Machine modes always carry the
    \\complete data.
    \\
    \\Runs are incremental: the cached best IP is re-verified with a single
    \\handshake; while it stays healthy nothing is rescanned. If it degraded,
    \\the previously ranked IPs are retried in order and the first healthy
    \\one is promoted — only when none of them answer is the full sweep
    \\redone. The first run (or --force) scans everything.
    \\
    \\Every ranking carries a dns baseline: the first DoH answer for the
    \\host, measured with the same funnel, so pinned-vs-default reads as a
    \\direct row comparison.
    \\
    \\The defaults: `spinip apply` with no name covers everything spinip
    \\knows; every name is checked against the edge it is pinned to
    \\(`--no-verify` skips that check); a pin is written only when it beats
    \\the resolver's own answer, weighed over a one-megabyte transfer; and
    \\nothing but `spinip apply` and `spinip install` ever writes
    \\/etc/hosts.
    \\
    \\What `spinip apply` accelerates by default: every name in the domain
    \\table — 6,572 names over seven providers (cloudflare 4,355,
    \\cloudfront 1,458, fastly 499, imperva 145, frontdoor 53, bunny 32,
    \\github 30) — plus every name each service is reached by — github (3),
    \\hf (3), jsdelivr, cdnjs, steam, epic, riot — plus whatever this
    \\machine had pinned. The table is a file in the repository
    \\(src/domains.tsv) and `spinip domains` prints it; `--domains <file>`
    \\uses another one.
    \\
    \\`apply` pins a hostname: the edge is written against the name you
    \\asked for, so the speed that was measured lands on the traffic you
    \\actually make. With no name it pins the whole built-in service set —
    \\every name each service is reached by (`spinip site` lists them) —
    \\plus whatever this machine had pinned before. A provider's own site
    \\is not a pin target — `spinip check <provider>` measures a provider
    \\instead. The pins go
    \\into /etc/hosts between spinip markers; everything outside the
    \\markers is left untouched. The write goes through sudo only for that
    \\one file, and `spinip clean` removes the block and restores the file.
    \\
    \\`service start` registers a launchd daemon (macOS), systemd timer
    \\(Linux) or scheduled task (Windows) that runs `spinip apply` every 6 h
    \\as root, so degraded pins are replaced without a terminal. spinip
    \\itself still runs and exits; the schedule belongs to the service
    \\manager, and installing or removing it costs one sudo.
    \\
    \\spinip is intended for lawful network connectivity testing, operations
    \\monitoring, and evaluation of self-hosted multi-node links only.
    \\
;

const Action = enum { apply, plan, install, check, clean, service, info, host, site, speedtest, domains };

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();

    var stdout_buffer: [4096]u8 = undefined;
    var stdout_file_writer: Io.File.Writer = .init(.stdout(), init.io, &stdout_buffer);
    const out = &stdout_file_writer.interface;
    defer out.flush() catch {};

    var stderr_buffer: [4096]u8 = undefined;
    var stderr_file_writer: Io.File.Writer = .init(.stderr(), init.io, &stderr_buffer);
    const err_out = &stderr_file_writer.interface;
    defer err_out.flush() catch {};

    const args = try init.minimal.args.toSlice(arena);

    const code = try run(init, out, err_out, args);
    if (code != 0) std.process.exit(code);
}

/// The CLI itself, without the process-level parts: it never exits, and the
/// output goes wherever the caller says. A shared library calls this
/// in-process — the same code path the binary takes, so the two cannot
/// drift apart.
pub fn run(init: std.process.Init, out: *Io.Writer, err_out: *Io.Writer, args: []const []const u8) !u8 {
    const code = try runInner(init, out, err_out, args);
    // The process-level exit skips defers, and the reason lives in the
    // stderr buffer — without this flush every error would exit silently.
    if (code != 0) err_out.flush() catch {};
    return code;
}

fn runInner(init: std.process.Init, out: *Io.Writer, err_out: *Io.Writer, args: []const []const u8) !u8 {
    const arena = init.arena.allocator();

    // A provider config is loaded before the arguments are parsed: the
    // config can introduce preset names the binary never heard of, and
    // those names have to be accepted as plain arguments.
    var cfg: config.Config = .{};
    if (configPathIn(args)) |path| {
        cfg = config.load(init.io, arena, path) catch |err| {
            err_out.flush() catch {};
            std.debug.print("spinip: reading {s} failed: {s}\n", .{ path, @errorName(err) });
            return 2;
        };
    }

    var parsed = try parseArgs(args, err_out, cfg);
    if (!parsed.ok) {
        // The reason lives in the stderr buffer — without this flush every
        // parse error would exit silently.
        err_out.flush() catch {};
        return 2;
    }
    if (parsed.help) {
        try out.writeAll(usage);
        return 0;
    }
    if (parsed.version) {
        try out.writeAll("spinip " ++ version ++ "\n");
        return 0;
    }

    const action = parsed.action;
    const force = parsed.force;
    const no_cache = parsed.no_cache;
    const lite = parsed.lite;
    const prefer = parsed.prefer;
    const verbosity = parsed.verbosity;
    const concurrency = parsed.concurrency;
    // The lite cap is one number threaded everywhere a download happens, so
    // candidates and baselines always share one measurement mode.
    const max_body: u64 = if (lite) prober.lite_body_bytes else 0;
    const mode_flag = parsed.mode_flag;
    const service_cmd = parsed.service_cmd;
    const domains = parsed.domainSlice();
    const paths = parsed.pathSlice();

    const mode: Mode = mode_flag orelse if (Io.File.stdout().isTty(init.io) catch false) .tty else .tsv;
    const human = mode == .tty;

    switch (action) {
        .install => {
            // A block generated earlier goes in, without measuring
            // anything again.
            const path = try planPath(arena, init.environ_map.get("HOME"), parsed.install);
            const cwd = Io.Dir.cwd();
            const text = cwd.readFileAlloc(init.io, path, arena, .limited(8 << 20)) catch |err| {
                if (err == error.FileNotFound) {
                    std.debug.print("spinip: there is no plan at {s} — run `spinip plan` first\n", .{path});
                } else {
                    std.debug.print("spinip: reading {s} failed: {s}\n", .{ path, @errorName(err) });
                }
                return 1;
            };
            const outcome = atomic.installBlock(init.io, arena, text, init.environ_map.get("HOME")) catch |err| {
                std.debug.print("spinip: writing {s} failed: {s}\n", .{ atomic.hosts_path, @errorName(err) });
                return 1;
            };
            var emitter = Emitter{ .mode = mode, .verbosity = verbosity, .arena = arena, .out = out, .now = cache.nowSeconds(init.io) };
            try emitter.emit(.{
                .kind = .hosts,
                .phase = "hosts",
                .outcome = switch (outcome) {
                    .written => "written",
                    .unchanged => "unchanged",
                },
                .pins = &.{},
                .note = try std.fmt.allocPrint(arena, "installed from {s}", .{path}),
            });
            if (outcome == .written) _ = flush.flush(init.io, arena);
            try emitter.done();
        },
        .clean => {
            const outcome = atomic.cleanHosts(init.io, arena, init.environ_map.get("HOME")) catch |err| {
                std.debug.print("spinip: cleaning {s} failed: {s}\n", .{ atomic.hosts_path, @errorName(err) });
                return 1;
            };
            var note: []const u8 = "";
            if (outcome == .written and flush.flush(init.io, arena)) note = "resolver cache flushed";
            var emitter = Emitter{ .mode = mode, .verbosity = verbosity, .arena = arena, .out = out, .now = cache.nowSeconds(init.io) };
            try emitter.emit(.{ .kind = .status, .phase = "clean", .outcome = switch (outcome) {
                .written => "written",
                .unchanged => "unchanged",
            }, .note = note });
            try emitter.done();
        },
        .info => {
            const targets = targetsFor(arena, parsed.presetSlice(), cfg);
            const home = init.environ_map.get("HOME");
            var home_dir: ?Io.Dir = if (home) |h| Io.Dir.openDirAbsolute(init.io, h, .{}) catch null else null;
            defer if (home_dir) |*d| d.close(init.io);

            var emitter = Emitter{ .mode = mode, .verbosity = verbosity, .arena = arena, .out = out, .now = cache.nowSeconds(init.io) };
            for (targets) |target| {
                const def = target.def;
                var replayed = false;
                if (home_dir) |hd| {
                    const key = try std.fmt.allocPrint(arena, "preset:{s}", .{def.name});
                    if (cache.loadAny(init.io, arena, hd, key) catch null) |e| {
                        try emitter.emit(.{
                            .kind = .ranking,
                            .preset = def.name,
                            .source = "cache",
                            .status = "cached",
                            .scanned_at = e.scanned_at,
                            .rows = try rowsFromCache(arena, e.results),
                            .baseline = baselineFromCache(arena, e.baseline),
                        });
                        replayed = true;
                    }
                }
                if (!replayed) try emitter.emit(.{
                    .kind = .ranking,
                    .preset = def.name,
                    .source = "cache",
                    .status = "no-data",
                    .note = "no cached scan yet · spinip check first",
                });
            }
            try emitter.done();
        },
        .host => {
            const pins = atomic.listPins(init.io, arena) catch |err| {
                std.debug.print("spinip: reading {s} failed: {s}\n", .{ atomic.hosts_path, @errorName(err) });
                return 1;
            };
            var emitter = Emitter{ .mode = mode, .verbosity = verbosity, .arena = arena, .out = out, .now = cache.nowSeconds(init.io) };
            if (pins.len == 0) {
                try emitter.emit(.{ .kind = .status, .phase = "host", .outcome = "none" });
            } else {
                try emitter.emit(.{ .kind = .hosts, .phase = "host", .outcome = "pinned", .pins = pins });
            }
            try emitter.done();
        },
        .service => {
            service.run(init.io, arena, service_cmd, init.environ_map.get("HOME"), out) catch |err| {
                std.debug.print("spinip: {s}\n", .{service.explain(err)});
                return 1;
            };
        },
        .domains => {
            const table = try loadTable(init, arena, parsed.domains_file);
            try out.print("{s:<12} {s:<44} {s}\n", .{ "provider", "names", "count" });
            for (try table.providers(arena)) |p| {
                const names = try table.namesFor(arena, p);
                // A few names, then the count: the table has thousands of
                // them and the point is the shape, not the list.
                var line: std.ArrayList(u8) = .empty;
                for (names[0..@min(names.len, 6)], 0..) |n, i| {
                    if (i > 0) try line.appendSlice(arena, " ");
                    try line.appendSlice(arena, n);
                }
                if (names.len > 6) try line.appendSlice(arena, " …");
                try out.print("{s:<12} {s:<60} {d} names\n", .{ p, line.items, names.len });
            }
            try out.print("\n{d} names, {d} providers · spinip --domains <file> uses another table\n", .{
                table.entries.len,
                (try table.providers(arena)).len,
            });
        },
        .site => {
            for (sites.all) |svc| {
                // Every name the service is reached by: a hosts entry
                // speaks about one name, so a service is pinned name by
                // name.
                var names: std.ArrayList(u8) = .empty;
                for (svc.names, 0..) |n, i| {
                    if (i > 0) try names.appendSlice(arena, " ");
                    try names.appendSlice(arena, n);
                }
                try out.print("{s:<12} {s:<56} {s:<26} {s}\n", .{ svc.name, names.items, svc.path, svc.what });
            }
        },
        .speedtest => {
            const home = init.environ_map.get("HOME");
            var home_dir: ?Io.Dir = if (home) |h| Io.Dir.openDirAbsolute(init.io, h, .{}) catch null else null;
            defer if (home_dir) |*d| d.close(init.io);
            var discard_buf: [256]u8 = undefined;
            var discarding: Io.Writer.Discarding = .init(&discard_buf);
            const probe_out = if (verbosity == .full) (if (human) out else err_out) else &discarding.writer;
            const now = cache.nowSeconds(init.io);
            var emitter = Emitter{ .mode = mode, .verbosity = verbosity, .arena = arena, .out = out, .now = now };

            for (domains, 0..) |domain, di| {
                const path = paths[di];
                try probe_out.print("spinip: resolving {s} over DoH...\n", .{domain});
                const res = doh.resolveDomain(init.io, arena, domain, probe_out) catch |err| {
                    try emitter.emit(.{
                        .kind = .ranking,
                        .preset = domain,
                        .path = path,
                        .source = "doh",
                        .status = "failed",
                        .scanned_at = now,
                        .note = if (err == error.NoAnswers) "no A records from any resolver" else @errorName(err),
                    });
                    continue;
                };
                const ips = res.ips;
                const cdns = cidr.classifyIps(arena, ips) catch &[_]cidr.CdnMatch{};

                // --prefer narrows the race before it starts; it never
                // reweights results after the fact, and the via/on answers
                // below still see the full pool — facts about the domain do
                // not bend to a preference.
                var raced = ips;
                var prefer_note: []const u8 = "";
                if (prefer) |pname| {
                    const def = cidr.findPreset(pname).?;
                    const ranges = cidr.parseAll(arena, def.cidrs) catch &.{};
                    var kept: std.ArrayList([4]u8) = .empty;
                    for (ips) |ip| {
                        var in_ranges = false;
                        for (ranges) |r| {
                            if (r.contains(ip)) {
                                in_ranges = true;
                                break;
                            }
                        }
                        if (in_ranges) try kept.append(arena, ip);
                    }
                    if (kept.items.len > 0) {
                        raced = kept.items;
                        prefer_note = try std.fmt.allocPrint(arena, "prefer {s}: kept {d}/{d} candidates", .{ pname, raced.len, ips.len });
                    } else {
                        prefer_note = try std.fmt.allocPrint(arena, "prefer {s}: matched none of {d} candidates · ranking all", .{ pname, ips.len });
                    }
                }

                // The preset cache already ranks every edge of every CDN —
                // same machines, same TLS path, so rescanning a whole table
                // per domain adds nothing. What it cannot answer is
                // membership: which of the five CDNs serve this domain at
                // all. Ask each one directly — its known-good edges, one
                // handshake + request with the domain's own SNI, and read
                // the verdict: real answer vs the CDN's unknown-domain page.
                var slots: [cidr.presets.len]?bool = undefined;
                @memset(&slots, null);
                var on_cached: [cidr.presets.len]bool = undefined;
                @memset(&on_cached, false);
                {
                    var domain_cache: []const cache.ProbeResult = &.{};
                    if (home_dir) |hd| {
                        const dkey = try std.fmt.allocPrint(arena, "domain:{s}{s}", .{ domain, if (std.mem.eql(u8, path, "/")) "" else path });
                        if (cache.loadAny(init.io, arena, hd, dkey) catch null) |e| {
                            domain_cache = e.results;
                            for (e.on) |nm| {
                                for (&cidr.presets, 0..) |*p, pi| {
                                    if (std.mem.eql(u8, p.name, nm)) on_cached[pi] = true;
                                }
                            }
                        }
                    }
                    var sh = MembershipShared{
                        .io = init.io,
                        .domain = domain,
                        .slots = &slots,
                        .home_dir = home_dir,
                        .domain_results = domain_cache,
                    };
                    var threads: [cidr.presets.len]std.Thread = undefined;
                    var spawned: usize = 0;
                    for (0..cidr.presets.len) |pi| {
                        threads[pi] = std.Thread.spawn(.{}, membershipWorker, .{ &sh, pi }) catch break;
                        spawned += 1;
                    }
                    for (0..cidr.presets.len) |pi| {
                        if (pi < spawned) threads[pi].join() else membershipWorker(&sh, pi);
                    }
                }
                const onFromSlots = try arena.dupe(?bool, &slots);

                var dead: std.ArrayList(prober.Dead) = .empty;
                const results = prober.run(init.io, arena, raced, domain, path, @min(concurrency, 32), probe_out, max_body, &dead) catch |err| {
                    var on_failed: std.ArrayList([]const u8) = .empty;
                    for (&cidr.presets, 0..) |*p, pi| {
                        if ((onFromSlots[pi] orelse false) or on_cached[pi]) try on_failed.append(arena, p.name);
                    }
                    try emitter.emit(.{
                        .kind = .ranking,
                        .preset = domain,
                        .path = path,
                        .source = "doh",
                        .status = "failed",
                        .scanned_at = now,
                        .probed = raced.len,
                        .resolved = ips.len,
                        .cdns = cdns,
                        .is_domain = true,
                        .on = on_failed.items,
                        .aliases = res.aliases,
                        .note = try std.fmt.allocPrint(arena, "probe failed ({s})", .{@errorName(err)}),
                    });
                    continue;
                };
                // The dns default for a domain test is the first DoH answer —
                // what a resolver hands out first. Its funnel row IS the
                // baseline when it survived the scan; under --prefer it was
                // likely filtered out of the race, so measure it separately —
                // one probe, same cap, and the preference stays comparable.
                var baseline: ?prober.Result = null;
                for (results) |r| {
                    if (std.mem.eql(u8, &r.ip, &ips[0])) {
                        baseline = r;
                        break;
                    }
                }
                if (baseline == null and raced.ptr != ips.ptr)
                    baseline = prober.measureOne(init.io, arena, ips[0], domain, path, max_body);
                const rows = try rowsFromScan(arena, results);
                // A funnel row is itself membership evidence: it handshook
                // with this domain's SNI and answered, so its CDN serves it.
                var on_flags: [cidr.presets.len]bool = undefined;
                @memset(&on_flags, false);
                for (0..cidr.presets.len) |pi| {
                    on_flags[pi] = (onFromSlots[pi] orelse false) or on_cached[pi];
                }
                for (rows) |*r| {
                    const ip4 = parseIp4(r.ip) orelse continue;
                    r.cdn = cidr.classifyIp(arena, ip4) orelse "";
                    for (&cidr.presets, 0..) |*p, pi| {
                        if (std.mem.eql(u8, p.name, r.cdn)) on_flags[pi] = true;
                    }
                }
                for (&cidr.presets, 0..) |*p, pi| {
                    if (on_flags[pi]) {
                        if (onFromSlots[pi] orelse false) {
                            // Probed true — already said by `on`, no line needed.
                        } else if (onFromSlots[pi] == null and on_cached[pi]) {
                            try probe_out.print("spinip: {s} served {s} in an earlier round — remembered from cache\n", .{ p.name, domain });
                        } else {
                            try probe_out.print("spinip: {s} serves {s} — this round's dns answer lands there\n", .{ p.name, domain });
                        }
                    } else if (onFromSlots[pi]) |serves| {
                        if (!serves) try probe_out.print("spinip: {s}: no probed edge serves {s}\n", .{ p.name, domain });
                    } else {
                        try probe_out.print("spinip: {s} membership unknown — no probe reached a live edge\n", .{p.name});
                    }
                }
                var on: std.ArrayList([]const u8) = .empty;
                for (&cidr.presets, 0..) |*p, pi| {
                    if (on_flags[pi]) try on.append(arena, p.name);
                }
                // Dead candidates, attributed by layer: the SRE half of the
                // answer. "Node timed out" and "edge refused this SNI" are
                // different incidents; silence merges them.
                var failures: std.ArrayList(Failure) = .empty;
                for (dead.items) |d| {
                    const ip_buf = try arena.alloc(u8, 16);
                    try failures.append(arena, .{
                        .ip = cidr.formatIp4(d.ip, ip_buf),
                        .stage = switch (d.stage) {
                            .tcp => "tcp",
                            .tls => "tls",
                            .http => "http",
                        },
                        .reason = switch (d.stage) {
                            .tcp => "no answer within the L1 window",
                            .tls => if (d.sni_refused) "certificate does not cover this SNI" else "handshake refused or timed out",
                            .http => "handshake ok, answer never produced a first byte",
                        },
                    });
                }
                // Cached under domain:<name>; `on` unions across runs so the
                // membership answer outlives any single DNS round. Lite runs
                // keep their own entry.
                const key = try std.fmt.allocPrint(arena, "domain:{s}{s}", .{ domain, if (lite) "@lite" else "" });
                if (!no_cache) saveScan(init, arena, key, results, baseline, on.items);
                // Nothing downloaded means the bandwidth axis is missing, not
                // slow. Say why, instead of leaving every row at 0.0 Mb/s.
                var no_body_note: []const u8 = "";
                {
                    var any_bytes = false;
                    var status_seen: u16 = 0;
                    for (results) |r| {
                        if (r.throughput_mbps > 0) any_bytes = true;
                        if (status_seen == 0) status_seen = r.http_status;
                    }
                    if (!any_bytes) {
                        no_body_note = if (status_seen == 0)
                            try std.fmt.allocPrint(arena, "bandwidth not measurable — {s} answered without a body; ranking is by handshake latency", .{path})
                        else
                            try std.fmt.allocPrint(arena, "bandwidth not measurable — {s} answers http {d} with no body; ranking is by handshake latency", .{ path, status_seen });
                    }
                }
                const baseline_note: []const u8 = if (baseline == null)
                    "no dns baseline · the resolver's answer did not survive the scan · nothing to compare against"
                else
                    "";
                const section_note = try joinNotes(arena, &[_][]const u8{ prefer_note, no_body_note, baseline_note });
                try emitter.emit(.{
                    .kind = .ranking,
                    .preset = domain,
                    .path = path,
                    .source = "doh",
                    .scanned_at = now,
                    .probed = raced.len,
                    .resolved = ips.len,
                    .rows = rows,
                    .baseline = baselineFromResult(arena, baseline),
                    .cdns = cdns,
                    .is_domain = true,
                    .on = on.items,
                    .aliases = res.aliases,
                    .failures = failures.items,
                    .note = section_note,
                });
            }
            try emitter.emit(.{ .kind = .status, .phase = "test", .outcome = "measured" });
            try emitter.done();
        },
        .apply, .plan => {
            // A hosts entry speaks about exactly one name. Pinning a
            // provider's own site (speed.cloudflare.com) says nothing about
            // the site the reader visits, so the pin target is a hostname —
            // the one whose traffic should get faster.
            var discard_buf: [256]u8 = undefined;
            var discarding: Io.Writer.Discarding = .init(&discard_buf);
            const probe_out = if (verbosity == .full) (if (human) out else err_out) else &discarding.writer;
            const now = cache.nowSeconds(init.io);
            var emitter = Emitter{ .mode = mode, .verbosity = verbosity, .arena = arena, .out = out, .now = now };
            var pins: std.ArrayList(atomic.Entry) = .empty;

            const home = init.environ_map.get("HOME");
            var home_dir: ?Io.Dir = if (home) |h| Io.Dir.openDirAbsolute(init.io, h, .{}) catch null else null;
            defer if (home_dir) |*d| d.close(init.io);

            // What to pin, in the order the reader named it:
            //   a hostname      — measured on its own
            //   a service name  — every name that service is reached by
            //   a provider      — every name the domain table gives it
            //   a group         — the providers in it
            //   nothing         — the whole set: the table and the services
            // Two kinds of target, and the difference is what the run
            // costs:
            //   precise — a name the reader named. It is measured on its
            //             own: its own DNS answer, its own race.
            //   macro   — a provider's names from the domain table. One
            //             edge is measured for the provider, and every
            //             name is checked against it, one by one.
            var precise: std.ArrayList([]const u8) = .empty;
            var macro: std.ArrayList(MacroGroup) = .empty;
            const table = try loadTable(init, arena, parsed.domains_file);

            for (parsed.domainSlice()) |host| try appendTarget(arena, &precise, host);
            for (parsed.serviceSlice()) |svc_name| {
                const svc = sites.find(svc_name) orelse continue;
                for (svc.names) |n| try appendTarget(arena, &precise, n);
            }
            for (parsed.presetSlice()) |alias| {
                if (cidr.isGroup(alias)) {
                    for (cidr.presets) |pr| {
                        if (!std.mem.eql(u8, pr.group, alias)) continue;
                        try appendMacro(arena, &macro, table, pr.name);
                    }
                } else if (cidr.findPreset(alias)) |pr| {
                    try appendMacro(arena, &macro, table, pr.name);
                }
            }
            // A name two providers serve (jsdelivr is on Fastly and
            // Cloudflare) cannot take one provider's edge: which one is
            // faster is a question only a measurement answers. Those names
            // are measured on their own.
            for (macro.items) |g| {
                for (g.names) |n| {
                    if (tableProviders(table, n) > 1) try appendTarget(arena, &precise, n);
                }
            }
            for (macro.items) |*g| {
                var kept: std.ArrayList([]const u8) = .empty;
                for (g.names) |n| {
                    if (tableProviders(table, n) > 1) continue;
                    try kept.append(arena, n);
                }
                g.names = kept.items;
            }
            if (parsed.site) |d| {
                try appendTarget(arena, &precise, d);
                for (try siteNames(init, arena, d, probe_out)) |n| try appendTarget(arena, &precise, n);
            }
            if (macro.items.len == 0 and precise.items.len == 0 and cfg.accelerate.len > 0) {
                // The user wrote down what they want accelerated: that
                // list is the whole set.
                for (cfg.accelerate) |n| try appendTarget(arena, &precise, n);
            }
            if (macro.items.len == 0 and precise.items.len == 0) {
                // The default is the whole set: every provider's names
                // from the domain table, every name each service is
                // reached by, and whatever this machine had pinned before.
                for (try table.providers(arena)) |p| try appendMacro(arena, &macro, table, p);
                for (sites.all) |svc| {
                    for (svc.names) |n| try appendTarget(arena, &precise, n);
                }
                const existing = atomic.listPins(init.io, arena) catch &[_]atomic.Entry{};
                for (existing) |p| {
                    // A pin of a provider's own site is left alone: it is
                    // not a hostname anybody asked for.
                    if (isProviderName(p.owner)) continue;
                    try appendTarget(arena, &precise, p.host);
                }
            }

            // The macro path first: one edge per provider, every name
            // checked against it.
            for (macro.items) |group| {
                const def = cidr.findPreset(group.provider) orelse continue;
                const edge = try providerBestEdge(init, arena, def, home_dir, probe_out, concurrency, max_body) orelse continue;
                try pinProviderNames(init, arena, def, edge, group.names, &pins, probe_out, max_body);
            }

            for (precise.items) |host| {
                // A name the macro path already pinned is not measured a
                // second time.
                var already = false;
                for (pins.items) |p| {
                    if (std.mem.eql(u8, p.owner, host)) {
                        already = true;
                        break;
                    }
                }
                if (already) continue;
                const path = resolvePath(host, host);
                var candidates: std.ArrayList([4]u8) = .empty;
                // A config can name the addresses for this hostname itself:
                // then that list is the whole pool, and the resolver is not
                // asked anything.
                var configured = false;
                var resolved: usize = 0;
                var dns_default: ?[4]u8 = null;
                if (cfg.findHost(host)) |e| {
                    for (e.ips) |ip| try candidates.append(arena, ip);
                    configured = true;
                } else {
                    try probe_out.print("spinip: resolving {s} over DoH...\n", .{host});
                    const res = doh.resolveDomain(init.io, arena, host, probe_out) catch |err| {
                        try emitter.emit(.{
                            .kind = .ranking,
                            .preset = host,
                            .path = path,
                            .source = "doh",
                            .status = "failed",
                            .scanned_at = now,
                            .is_domain = true,
                            .note = try std.fmt.allocPrint(arena, "resolution failed ({s})", .{@errorName(err)}),
                        });
                        continue;
                    };
                    resolved = res.ips.len;
                    dns_default = res.ips[0];
                    for (res.ips) |ip| try candidates.append(arena, ip);
                    // The provider edges that carry this host join the pool:
                    // a pin is only worth writing when the edge answers for
                    // the name being pinned, and a provider's edge pool is
                    // bigger than the four addresses a resolver hands out.
                    const serving = try servingProviders(init, arena, host, path);
                    for (serving) |pname| {
                        const def = cidr.findPreset(pname) orelse continue;
                        for (try providerEdges(init, arena, def, probe_out, concurrency, max_body)) |ip| try candidates.append(arena, ip);
                    }
                }
                var dead: std.ArrayList(prober.Dead) = .empty;
                const results = prober.run(init.io, arena, candidates.items, host, path, @min(concurrency, 32), probe_out, max_body, &dead) catch |err| {
                    try emitter.emit(.{
                        .kind = .ranking,
                        .preset = host,
                        .path = path,
                        .source = "doh",
                        .status = "failed",
                        .scanned_at = now,
                        .probed = candidates.items.len,
                        .resolved = resolved,
                        .is_domain = true,
                        .note = try std.fmt.allocPrint(arena, "probe failed ({s})", .{@errorName(err)}),
                    });
                    continue;
                };
                // The dns default is the resolver's own first answer, measured
                // the same way as the candidates: the pin is worth writing
                // only when a measured edge beats it. A configured pool has
                // no resolver behind it, so there is no default to beat.
                var baseline: ?prober.Result = null;
                if (dns_default) |ip0| {
                    for (results) |r| {
                        if (std.mem.eql(u8, &r.ip, &ip0)) {
                            baseline = r;
                            break;
                        }
                    }
                    if (baseline == null) baseline = prober.measureOne(init.io, arena, ip0, host, path, max_body);
                }
                const rows = try rowsFromScan(arena, results);
                const base = baselineFromResult(arena, baseline);

                var note: []const u8 = (try bandwidthNote(arena, rows)) orelse "";
                var entry: ?atomic.Entry = null;
                if (results.len > 0) {
                    const best = results[0];
                    switch (judgePin(best, baseline, results)) {
                        .pin => {
                            var ip_buf: [16]u8 = undefined;
                            // The address is copied into the arena: the
                            // buffer it was formatted in is this scope's,
                            // and the entry outlives it.
                            const ip = try arena.dupe(u8, cidr.formatIp4(best.ip, &ip_buf));
                            entry = try hostPinEntry(arena, host, ip, best.tls_ms, best.throughput_mbps, best.bandwidth_known, best.coloSlice());
                        },
                        .pool_even => note = try joinNotes(arena, &[_][]const u8{
                            "the pool is even — every edge measures the same, so a pin would change nothing",
                            note,
                        }),
                        .slower_than_default => note = try joinNotes(arena, &[_][]const u8{
                            try std.fmt.allocPrint(arena, "the dns default downloads faster ({d:.1} vs {d:.1} Mb/s) — not pinned", .{
                                if (base) |x| x.mbps else 0,
                                best.throughput_mbps,
                            }),
                            note,
                        }),
                        .slower_handshake => note = try joinNotes(arena, &[_][]const u8{
                            try std.fmt.allocPrint(arena, "the winner answers later ({d:.0} vs {d:.0} ms), and the reference transfer still does not come sooner — not pinned", .{
                                best.tls_ms,
                                if (base) |x| x.tls_ms else 0,
                            }),
                            note,
                        }),
                    }
                }
                if (entry) |e| try pins.append(arena, e);
                try emitter.emit(.{
                    .kind = .ranking,
                    .preset = host,
                    .path = path,
                    .source = if (configured) "config" else "doh",
                    .scanned_at = now,
                    .probed = candidates.items.len,
                    .resolved = resolved,
                    .rows = rows,
                    .baseline = base,
                    .is_domain = true,
                    .note = note,
                });
            }

            // The pins of a provider's own site are gone with the model
            // that made them: they carried no traffic, and a name must not
            // carry two addresses.
            var drop: std.ArrayList([]const u8) = .empty;
            for (&cidr.presets) |*p| try drop.append(arena, p.name);
            var dropped: usize = 0;
            for (atomic.listPins(init.io, arena) catch &[_]atomic.Entry{}) |p| {
                if (isProviderName(p.owner)) dropped += 1;
            }

            if (pins.items.len == 0) {
                try emitter.emit(.{ .kind = .status, .phase = "hosts", .outcome = "untouched" });
            } else if (action == .plan) {
                // The plan: what would be written, written to a file
                // instead of into /etc/hosts. The hosts file stays as it
                // is until the plan is installed.
                const text = try atomic.blockText(init.io, arena, pins.items, drop.items);
                const path = try planPath(arena, init.environ_map.get("HOME"), parsed.out);
                if (std.mem.eql(u8, path, "-")) {
                    try out.writeAll(text);
                } else {
                    const home_dir_path = init.environ_map.get("HOME") orelse "";
                    var plan_dir = Io.Dir.openDirAbsolute(init.io, home_dir_path, .{}) catch {
                        std.debug.print("spinip: {s} is not readable\n", .{home_dir_path});
                        return 1;
                    };
                    defer plan_dir.close(init.io);
                    var af = plan_dir.createFileAtomic(init.io, path, .{ .make_path = true, .replace = true }) catch |err| {
                        std.debug.print("spinip: writing {s} failed: {s}\n", .{ path, @errorName(err) });
                        return 1;
                    };
                    defer af.deinit(init.io);
                    try af.file.writeStreamingAll(init.io, text);
                    try af.replace(init.io);
                    try emitter.emit(.{
                        .kind = .hosts,
                        .phase = "hosts",
                        .outcome = "written",
                        .pins = pins.items,
                        .note = try std.fmt.allocPrint(arena, "plan written to {s} — {s} untouched; install it with `spinip install`", .{ path, atomic.hosts_path }),
                    });
                }
            } else {
                const outcome = atomic.writeHostsDropping(init.io, arena, pins.items, init.environ_map.get("HOME"), drop.items) catch |err| {
                    std.debug.print("spinip: writing {s} failed: {s}\n", .{ atomic.hosts_path, @errorName(err) });
                    return 1;
                };
                var note: []const u8 = "";
                if (outcome == .written and flush.flush(init.io, arena)) note = "resolver cache flushed";
                if (dropped > 0) {
                    note = try joinNotes(arena, &[_][]const u8{
                        note,
                        try std.fmt.allocPrint(arena, "{d} pin(s) of a provider's own site removed — a hosts entry speaks about one name, and those carried no traffic", .{dropped}),
                    });
                }
                try emitter.emit(.{
                    .kind = .hosts,
                    .phase = "hosts",
                    .outcome = switch (outcome) {
                        .written => "written",
                        .unchanged => "unchanged",
                    },
                    .pins = pins.items,
                    .note = note,
                });
            }
            try emitter.done();
        },
        .check => {

            const targets = targetsFor(arena, parsed.presetSlice(), cfg);

            const home = init.environ_map.get("HOME");
            var home_dir: ?Io.Dir = if (home) |h| Io.Dir.openDirAbsolute(init.io, h, .{}) catch null else null;
            defer if (home_dir) |*d| d.close(init.io);
            const use_cache = !no_cache and home_dir != null;
            const now = cache.nowSeconds(init.io);

            // The tty view narrates to stdout; machine modes keep stdout pure
            // data and send the scan narration to stderr instead. Below -V
            // the narration is dropped entirely — quiet by default.
            var discard_buf: [256]u8 = undefined;
            var discarding: Io.Writer.Discarding = .init(&discard_buf);
            const probe_out = if (verbosity == .full) (if (human) out else err_out) else &discarding.writer;

            var emitter = Emitter{ .mode = mode, .verbosity = verbosity, .arena = arena, .out = out, .now = now };
            var sections: std.ArrayList(Section) = .empty;

            // Per preset, in table order: a cached ranking is verified, not
            // trusted — one handshake against the cached best decides
            // between instant replay, a walk over the known-good IPs, or a
            // full rescan. --force skips the cache entirely. Each preset is
            // emitted the moment it settles — streaming, not batched.
            for (targets) |target| {
                const def = target.def;
                const before = sections.items.len;
                // Lite measurements get their own cache key: a 64 KiB burst
                // rate and a two-second window rate are different truths
                // about the same edge, and neither should overwrite the other.
                // A config's candidates get their own too — they are not the
                // addresses the range sampler would have drawn, so a cached
                // ranking of those is a ranking of something else.
                var key_suffix: []const u8 = if (lite) "@lite" else "";
                if (target.ips) |given| {
                    key_suffix = try std.fmt.allocPrint(arena, "{s}@cfg{x:0>8}", .{ key_suffix, fingerprint(target.def.host, given) });
                }
                var entry: ?cache.Entry = null;
                if (use_cache and !force) {
                    const key = try std.fmt.allocPrint(arena, "preset:{s}{s}", .{ def.name, key_suffix });
                    entry = cache.loadAny(init.io, arena, home_dir.?, key) catch null;
                }
                if (entry) |e| {
                    if (try revalidatePreset(init, arena, home_dir.?, def, e, &sections, probe_out, max_body)) |best| {
                        // The re-verification printed this ranking already.
                        // The verdict against the dns default belongs on that
                        // same section — a second copy of the same rows
                        // would print the provider twice.
                        const base = baselineFromCache(arena, e.baseline);
                        if (!worthPinning(best.throughput_mbps, best.throughput_mbps > 0, if (base) |b| b.mbps else 0, if (base) |b| b.mbps_known else false)) {
                            if (base) |b| {
                                const last = sections.items.len - 1;
                                sections.items[last].note = try joinNotes(arena, &[_][]const u8{
                                    sections.items[last].note,
                                    try std.fmt.allocPrint(arena, "the dns default is faster ({d:.1} vs {d:.1} Mb/s)", .{ b.mbps, best.throughput_mbps }),
                                });
                            }
                        }
                        for (sections.items[before..]) |sec| try emitter.emit(sec);
                        sections.shrinkRetainingCapacity(before);
                        continue;
                    }
                }
                if (scanPreset(init, arena, def, target.ips, concurrency, probe_out, max_body)) |scan| {
                    const key = try std.fmt.allocPrint(arena, "preset:{s}{s}", .{ def.name, key_suffix });
                    const baseline = measureBaseline(init, arena, def.host, probe_out, max_body);
                    if (!no_cache) saveScan(init, arena, key, scan.results, baseline.result, &.{});
                    const rows = try rowsFromScan(arena, scan.results);
                    try sections.append(arena, .{
                        .kind = .ranking,
                        .preset = def.name,
                        .path = def.path,
                        .source = "scan",
                        .scanned_at = now,
                        .probed = scan.probed,
                        .rows = rows,
                        .baseline = baselineFromResult(arena, baseline.result),
                        .note = if (baseline.result == null and baseline.reason.len > 0)
                            try std.fmt.allocPrint(arena, "no dns baseline · {s} · nothing to compare against", .{baseline.reason})
                        else
                            (try bandwidthNote(arena, rows)) orelse "",
                    });
                    if (scan.results.len > 0) {
                        const best = scan.results[0];
                        const base_mbps = if (baseline.result) |b| b.throughput_mbps else 0;
                        const base_known = if (baseline.result) |b| b.bandwidth_known else false;
                        if (!worthPinning(best.throughput_mbps, best.bandwidth_known, base_mbps, base_known) and base_known) {
                            sections.items[sections.items.len - 1].note = try joinNotes(arena, &[_][]const u8{
                                sections.items[sections.items.len - 1].note,
                                try std.fmt.allocPrint(arena, "the dns default is faster ({d:.1} vs {d:.1} Mb/s)", .{ base_mbps, best.throughput_mbps }),
                            });
                        }
                    }
                } else |err| {
                    std.debug.print("spinip: scan of {s} failed: {s}\n", .{ def.name, @errorName(err) });
                    if (entry) |e| {
                        try sections.append(arena, .{
                            .kind = .ranking,
                            .preset = def.name,
                            .source = "cache",
                            .status = "scan-failed",
                            .scanned_at = e.scanned_at,
                            .rows = try rowsFromCache(arena, e.results),
                            .baseline = baselineFromCache(arena, e.baseline),
                            .note = try std.fmt.allocPrint(arena, "scan failed ({s}) · cached ranking shown · --force rescans", .{@errorName(err)}),
                        });
                    } else {
                        try sections.append(arena, .{
                            .kind = .ranking,
                            .preset = def.name,
                            .source = "scan",
                            .status = "failed",
                            .scanned_at = now,
                            .note = try std.fmt.allocPrint(arena, "scan failed ({s})", .{@errorName(err)}),
                        });
                    }
                }
                for (sections.items[before..]) |sec| try emitter.emit(sec);
                sections.shrinkRetainingCapacity(before);
            }

            try emitter.emit(.{ .kind = .status, .phase = "check", .outcome = "untouched" });

            try emitter.done();
        },
    }
    return 0;
}

const Scan = struct { probed: usize, results: []prober.Result };

/// The presets a run covers: the named ones in table order, or the whole
/// table. Names are validated at parse time.
/// One thing a run measures: a preset, and the candidates it measures.
/// A config file can replace a preset's sampled ranges with a fixed list —
/// the same IPs every time, which is what makes a run repeatable.
const Target = struct {
    def: *const cidr.Preset,
    ips: ?[]const [4]u8 = null,
};

fn targetsFor(arena: std.mem.Allocator, names: []const []const u8, cfg: config.Config) []const Target {
    if (names.len == 0) {
        const all = arena.alloc(Target, cidr.presets.len) catch @panic("oom");
        for (&cidr.presets, all) |*pr, *slot| {
            slot.* = .{ .def = pr, .ips = if (cfg.find(pr.name)) |e| e.ips else null };
        }
        return all;
    }
    var out: std.ArrayList(Target) = .empty;
    for (names) |nm| {
        const entry = cfg.find(nm);
        if (cidr.findPreset(nm)) |pr| {
            // A config may name a different host for a known preset, so the
            // copy is made when the host differs, not always.
            if (entry) |e| {
                if (e.host) |h| {
                    const copy = arena.create(cidr.Preset) catch @panic("oom");
                    copy.* = pr.*;
                    copy.host = h;
                    out.append(arena, .{ .def = copy, .ips = e.ips }) catch @panic("oom");
                } else {
                    out.append(arena, .{ .def = pr, .ips = e.ips }) catch @panic("oom");
                }
            } else {
                out.append(arena, .{ .def = pr }) catch @panic("oom");
            }
            continue;
        }
        // A preset the binary does not know: the config gave it a host and
        // its candidates, so it is measured like any other.
        if (entry) |e| {
            const pr = arena.create(cidr.Preset) catch @panic("oom");
            pr.* = .{
                .name = e.name,
                .group = "cdn",
                .host = e.host orelse "",
                .cidrs = &.{},
            };
            out.append(arena, .{ .def = pr, .ips = e.ips }) catch @panic("oom");
        }
    }
    return out.items;
}

const Positional = enum { preset, group, site, domain, invalid };

/// Bare arguments are either known preset names or domains (anything with a
/// dot after scheme/path stripping). Preset names never contain a dot, so
/// the split is unambiguous.
fn classifyPositional(arg: []const u8, cfg: config.Config) Positional {
    if (cidr.findPreset(arg) != null) return .preset;
    if (cfg.find(arg) != null) return .preset;
    if (cidr.isGroup(arg)) return .group;
    if (sites.find(arg) != null) return .site;
    if (std.mem.indexOfScalar(u8, stripToDomain(arg), '.') != null) return .domain;
    return .invalid;
}

/// `https://cdn.jsdelivr.net/npm/vue@3/dist/vue.global.js` →
/// `/npm/vue@3/dist/vue.global.js`. A bare host gets "/".
fn pathOf(arg: []const u8) []const u8 {
    var s = arg;
    if (std.mem.startsWith(u8, s, "https://")) {
        s = s["https://".len..];
    } else if (std.mem.startsWith(u8, s, "http://")) {
        s = s["http://".len..];
    }
    if (std.mem.indexOfScalar(u8, s, '/')) |slash| return s[slash..];
    return "/";
}

/// The path a test downloads: the one the user typed, or the built-in
/// library's when they typed none — many hosts answer their root with a
/// redirect or an error page, and every candidate then measures 0.0 Mb/s.
fn resolvePath(arg: []const u8, host: []const u8) []const u8 {
    const typed = pathOf(arg);
    if (!std.mem.eql(u8, typed, "/")) return typed;
    if (sites.findByHost(host)) |svc| {
        if (svc.body) return svc.path;
    }
    if (cidr.pathForHost(host)) |p| return p;
    return "/";
}

/// `https://github.com/org/repo` → `github.com`, so URLs paste cleanly.
fn stripToDomain(arg: []const u8) []const u8 {
    var s = arg;
    if (std.mem.startsWith(u8, s, "https://")) {
        s = s["https://".len..];
    } else if (std.mem.startsWith(u8, s, "http://")) {
        s = s["http://".len..];
    }
    if (std.mem.indexOfScalar(u8, s, '/')) |slash| s = s[0..slash];
    return s;
}

fn addPreset(buf: *[16][]const u8, n: *usize, name: []const u8) void {
    for (buf[0..n.*]) |p| {
        if (std.mem.eql(u8, p, name)) return;
    }
    if (n.* < buf.len) {
        buf[n.*] = name;
        n.* += 1;
    }
}

/// The argv contract as data: how flags, verbs, presets and domains combine
/// is decided here and pinned by unit tests — the surface most easily
/// broken by well-meant small changes.
const Parsed = struct {
    action: Action = .info,
    action_explicit: bool = false,
    force: bool = false,
    dry_run: bool = false,
    no_cache: bool = false,
    /// Cap L3 at the first 64 KiB (metered links); measurements live in
    /// their own cache namespace.
    lite: bool = false,
    /// Restrict a domain test's candidate pool to one provider's ranges.
    /// Canonical preset name (aliases resolved at parse time).
    prefer: ?[]const u8 = null,
    verbosity: Verbosity = .quiet,
    presets: [16][]const u8 = undefined,
    n_presets: usize = 0,
    config: ?[]const u8 = null,
    concurrency: u16 = 128,
    mode_flag: ?Mode = null,
    service_cmd: service.Command = .start,
    domains: [64][]const u8 = undefined,
    /// Service names given on the command line: `spinip apply hf` means
    /// every name the Hugging Face service is reached by.
    services: [16][]const u8 = undefined,
    n_services: usize = 0,
    /// The file to install: a block generated earlier, put into
    /// /etc/hosts without measuring anything again.
    install: ?[]const u8 = null,
    /// Write the generated block here instead of into /etc/hosts. "-"
    /// means stdout.
    out: ?[]const u8 = null,
    /// A custom domain table (TSV: name, tab, provider). Replaces the
    /// table compiled into the binary.
    domains_file: ?[]const u8 = null,
    /// Pin this domain and the names its pages load from the same edge
    /// network: a hosts entry speaks about one name, so a site is only
    /// accelerated name by name.
    site: ?[]const u8 = null,
    /// Request path per domain — what a test downloads. Defaults to "/",
    /// unless the built-in site library knows a path that returns bytes.
    paths: [64][]const u8 = undefined,
    n_domains: usize = 0,
    help: bool = false,
    version: bool = false,
    /// false = rejected; the reason is already on the error writer.
    ok: bool = true,

    fn presetSlice(p: *const Parsed) []const []const u8 {
        return p.presets[0..p.n_presets];
    }

    fn serviceSlice(p: *const Parsed) []const []const u8 {
        return p.services[0..p.n_services];
    }

    fn domainSlice(p: *const Parsed) []const []const u8 {
        return p.domains[0..p.n_domains];
    }

    fn pathSlice(p: *const Parsed) []const []const u8 {
        return p.paths[0..p.n_domains];
    }
};

/// `spinip` with no verb is `info`: an instant read of the current data.
/// Probing is `check`, writing hosts is `apply` — both explicit.
fn parseArgs(args: []const []const u8, errors: *Io.Writer, cfg: config.Config) !Parsed {
    var p: Parsed = .{};
    // The list of accepted preset names, built from the code so it cannot
    // drift: the buffer has to outlive the message it goes into.
    var names_buf: [256]u8 = undefined;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg: []const u8 = args[i];
        if (is(arg, "-h") or is(arg, "--help")) {
            p.help = true;
            return p;
        } else if (is(arg, "--version")) {
            p.version = true;
            return p;
        } else if (is(arg, "-v") or is(arg, "--verbose")) {
            p.verbosity = .normal;
        } else if (is(arg, "-V") or is(arg, "--very-verbose")) {
            p.verbosity = .full;
        } else if (is(arg, "--dry-run")) {
            p.dry_run = true;
        } else if (is(arg, "--force")) {
            p.force = true;
        } else if (is(arg, "--no-cache")) {
            p.no_cache = true;
        } else if (is(arg, "--lite")) {
            p.lite = true;
        } else if (is(arg, "--prefer")) {
            const v = valueOf(args, &i) orelse return missing(errors, &p, "missing value for --prefer\n", .{});
            const def = cidr.findPreset(v) orelse
                return missing(errors, &p, "unknown provider '{s}' (cloudflare | cf | fastly | cloudfront | bunny | gcore | imperva | cachefly | frontdoor | afd)\n", .{v});
            p.prefer = def.name;
        } else if (is(arg, "--preset")) {
            const v = valueOf(args, &i) orelse return missing(errors, &p, "missing value for --preset\n", .{});
            if (cidr.isGroup(v)) {
                if (!cidr.expandGroup(v, &p.presets, &p.n_presets))
                    return missing(errors, &p, "group '{s}' has no presets yet\n", .{v});
            } else {
                if (cidr.findPreset(v)) |def| {
                    addPreset(&p.presets, &p.n_presets, def.name);
                } else if (cfg.find(v) != null) {
                    addPreset(&p.presets, &p.n_presets, v);
                } else {
                    const names = cidr.acceptedNamesLine(names_buf[0..]);
                    return missing(errors, &p, "unknown preset '{s}' ({s})\n", .{ v, names });
                }
            }
        } else if (is(arg, "--out")) {
            const v = valueOf(args, &i) orelse return missing(errors, &p, "missing value for --out\n", .{});
            p.out = v;
        } else if (is(arg, "--install")) {
            const v = valueOf(args, &i) orelse return missing(errors, &p, "missing value for --install\n", .{});
            p.install = v;
        } else if (is(arg, "--domains")) {
            const v = valueOf(args, &i) orelse return missing(errors, &p, "missing value for --domains\n", .{});
            p.domains_file = v;
        } else if (is(arg, "--site")) {
            const v = valueOf(args, &i) orelse return missing(errors, &p, "missing value for --site\n", .{});
            p.site = v;
        } else if (is(arg, "--config")) {
            p.config = valueOf(args, &i) orelse return missing(errors, &p, "missing value for --config\n", .{});
        } else if (is(arg, "--concurrency")) {
            const v = valueOf(args, &i) orelse return missing(errors, &p, "missing value for --concurrency\n", .{});
            p.concurrency = std.fmt.parseInt(u16, v, 10) catch
                return missing(errors, &p, "--concurrency expects a number\n", .{});
        } else if (is(arg, "--tsv") or is(arg, "--tty") or is(arg, "--yml") or is(arg, "--json")) {
            if (p.mode_flag != null)
                return missing(errors, &p, "{s} conflicts with an earlier output flag (--tsv | --tty | --yml | --json)\n", .{arg});
            p.mode_flag = if (is(arg, "--tsv")) .tsv else if (is(arg, "--tty")) .tty else if (is(arg, "--yml")) .yml else .json;
        } else if (is(arg, "apply") and p.n_domains == 0) {
            p.action = .apply;
            p.action_explicit = true;
        } else if (is(arg, "check") and p.n_domains == 0) {
            p.action = .check;
            p.action_explicit = true;
        } else if ((is(arg, "speedtest") or is(arg, "test")) and p.n_domains == 0) {
            p.action = .speedtest;
            p.action_explicit = true;
        } else if (is(arg, "info") and p.n_domains == 0) {
            p.action = .info;
            p.action_explicit = true;
        } else if (is(arg, "host") and p.n_domains == 0) {
            p.action = .host;
            p.action_explicit = true;
        } else if (is(arg, "plan") and p.n_domains == 0) {
            p.action = .plan;
            p.action_explicit = true;
        } else if (is(arg, "install") and p.n_domains == 0) {
            // The file is optional: without one, the plan waits in the
            // default place.
            p.action = .install;
            p.action_explicit = true;
            // The file is the next argument, unless it is a flag.
            if (i + 1 < args.len and args[i + 1].len > 0 and args[i + 1][0] != '-') {
                i += 1;
                p.install = args[i];
            }
        } else if (is(arg, "domains") and p.n_domains == 0) {
            p.action = .domains;
            p.action_explicit = true;
        } else if (is(arg, "site") and p.n_domains == 0) {
            p.action = .site;
            p.action_explicit = true;
        } else if (is(arg, "clean") and p.n_domains == 0) {
            p.action = .clean;
            p.action_explicit = true;
        } else if (is(arg, "service") and p.n_domains == 0) {
            const sub = valueOf(args, &i) orelse return missing(errors, &p, "missing value for service (start | stop | restart)\n", .{});
            if (is(sub, "start")) {
                p.service_cmd = .start;
            } else if (is(sub, "stop")) {
                p.service_cmd = .stop;
            } else if (is(sub, "restart")) {
                p.service_cmd = .restart;
            } else {
                return missing(errors, &p, "unknown service command '{s}' (start | stop | restart)\n", .{sub});
            }
            p.action = .service;
            p.action_explicit = true;
        } else if (arg.len > 0 and arg[0] == '-') {
            try errors.print("spinip: unknown option: {s}\n\n", .{arg});
            try errors.writeAll(usage);
            p.ok = false;
            return p;
        } else if (p.n_domains < p.domains.len) {
            switch (classifyPositional(arg, cfg)) {
                // Preset names read as plain arguments: `spinip check cloudflare`.
                .preset => addPreset(&p.presets, &p.n_presets, if (cidr.findPreset(arg)) |pr| pr.name else arg),
                .group => {
                    if (!cidr.expandGroup(arg, &p.presets, &p.n_presets))
                        return missing(errors, &p, "group '{s}' has no presets yet\n", .{arg});
                },
                .site => {
                    const svc = sites.find(arg).?;
                    p.domains[p.n_domains] = svc.names[0];
                    p.paths[p.n_domains] = svc.path;
                    p.n_domains += 1;
                    if (p.n_services < p.services.len) {
                        p.services[p.n_services] = svc.name;
                        p.n_services += 1;
                    }
                },
                .domain => {
                    const host = stripToDomain(arg);
                    p.domains[p.n_domains] = host;
                    p.paths[p.n_domains] = resolvePath(arg, host);
                    p.n_domains += 1;
                },
                .invalid => {
                    const names = cidr.acceptedNamesLine(names_buf[0..]);
                    return missing(errors, &p, "'{s}' is neither a preset ({s}) nor a domain — to measure a site, use `spinip test {s}`\n", .{ arg, names, arg });
                },
            }
        }
    }

    // `spinip --force` promises a rescan, but the default verb is info,
    // which never probes — promote it to check. An explicit verb keeps its
    // own meaning: `spinip info --force` stays a cache replay, `clean` stays
    // clean.
    if ((p.force or p.dry_run) and !p.action_explicit) p.action = .check;

    // A named domain is an explicit ask for live numbers, so it routes the
    // read-only verbs into the speedtest. apply still refuses — pinning a
    // bare domain arrives with Milestone 3.
    if (p.n_domains > 0) {
        if (p.action == .info or p.action == .check) p.action = .speedtest;
    }
    // apply takes names: a hostname, a service, a provider or a group.
    // A provider means "every name the domain table gives it" — the
    // names that provider answers for, not the provider's own site.
    if (p.action == .speedtest and p.n_domains == 0)
        return missing(errors, &p, "test needs at least one domain, e.g. `spinip test github.com`\n", .{});
    // --prefer narrows a domain test's race; everywhere else it has nothing
    // to say (a preset already is one provider).
    if (p.prefer != null and p.n_presets > 0)
        return missing(errors, &p, "--prefer applies to domain tests; a named preset is already one provider\n", .{});
    if (p.prefer != null and p.n_domains == 0)
        return missing(errors, &p, "--prefer applies to domain tests, e.g. `spinip test cdn.jsdelivr.net --prefer cloudflare`\n", .{});
    return p;
}

/// The path given to --config, found before the arguments are parsed: the
/// config can introduce preset names, and those names have to be accepted
/// as plain arguments.
fn configPathIn(args: []const []const u8) ?[]const u8 {
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--config") and i + 1 < args.len) return args[i + 1];
    }
    return null;
}

fn missing(errors: *Io.Writer, p: *Parsed, comptime fmt: []const u8, args: anytype) !Parsed {
    try errors.print("spinip: " ++ fmt, args);
    p.ok = false;
    return p.*;
}

const MembershipShared = struct {
    io: Io,
    domain: []const u8,
    /// One verdict per preset: true = serves the domain, false = explicit
    /// refusal (cert mismatch, TLS alert, or the CDN's unknown-domain
    /// page), null = no probe reached an edge.
    slots: []?bool,
    home_dir: ?Io.Dir,
    /// This domain's own previous test result — its rows are edges that
    /// already served the domain, the strongest probe candidates there
    /// are (DNS rotation hides pools; the cache remembers them).
    domain_results: []const cache.ProbeResult = &.{},
};

/// Probes one preset for domain membership. Probe IPs, best first: this
/// domain's own cached rows that fall in the preset's ranges, then the
/// preset's own cache (its ranked best edges); with neither a light L1
/// pass over a 64-IP sample finds live edges. A refusal is per-edge —
/// shared-pool CDNs keep a domain's config on some edges only — so the
/// worker samples several and only a serve settles `on`. Each worker
/// owns its arena — the shared state is written per-index.
fn membershipWorker(sh: *MembershipShared, idx: usize) void {
    const p = &cidr.presets[idx];
    var thread_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer thread_arena.deinit();
    const ta = thread_arena.allocator();

    var probe_ips: [10][4]u8 = undefined;
    var n: usize = 0;
    for (sh.domain_results) |r| {
        if (n >= 2) break;
        const ip4 = parseIp4(r.ip) orelse continue;
        if (cidr.classifyIp(ta, ip4)) |nm| {
            if (std.mem.eql(u8, nm, p.name)) {
                probe_ips[n] = ip4;
                n += 1;
            }
        }
    }
    if (sh.home_dir) |hd| {
        const key = std.fmt.allocPrint(ta, "preset:{s}", .{p.name}) catch return;
        if (cache.loadAny(sh.io, ta, hd, key) catch null) |e| {
            for (e.results[0..@min(e.results.len, 8)]) |r| {
                if (n >= probe_ips.len) break;
                if (parseIp4(r.ip)) |ip4| {
                    probe_ips[n] = ip4;
                    n += 1;
                }
            }
        }
    }
    if (n == 0) {
        var seed: [8]u8 = undefined;
        sh.io.random(&seed);
        var rng = cidr.Rng.seed(seed);
        const ranges = cidr.parseAll(ta, p.cidrs) catch return;
        const sample = cidr.sample(ta, ranges, &rng) catch return;
        const l1 = prober.tcpFunnel(sh.io, ta, sample[0..@min(sample.len, 64)], 32) catch return;
        for (l1[0..@min(l1.len, 4)]) |row| {
            probe_ips[n] = row.ip;
            n += 1;
        }
    }
    if (n == 0) return;

    var serves = false;
    var refused = false;
    for (probe_ips[0..n]) |ip| {
        if (prober.sniProbe(sh.io, ta, ip, sh.domain)) |verdict| {
            if (verdict) {
                serves = true;
                break;
            }
            refused = true;
        }
    }
    sh.slots[idx] = if (serves) true else if (refused) false else null;
}

/// The providers that carry this host, asked one by one. The verdict comes
/// from an SNI probe against a provider's edges: a CDN that does not carry
/// the name either refuses the handshake or answers with its
/// unknown-domain page.
fn servingProviders(init: std.process.Init, arena: std.mem.Allocator, host: []const u8, path: []const u8) ![]const []const u8 {
    const home = init.environ_map.get("HOME");
    var home_dir: ?Io.Dir = if (home) |h| Io.Dir.openDirAbsolute(init.io, h, .{}) catch null else null;
    defer if (home_dir) |*d| d.close(init.io);

    var slots: [cidr.presets.len]?bool = undefined;
    @memset(&slots, null);
    var domain_cache: []const cache.ProbeResult = &.{};
    if (home_dir) |hd| {
        const dkey = try std.fmt.allocPrint(arena, "domain:{s}{s}", .{ host, if (std.mem.eql(u8, path, "/")) "" else path });
        if (cache.loadAny(init.io, arena, hd, dkey) catch null) |e| domain_cache = e.results;
    }
    var sh = MembershipShared{
        .io = init.io,
        .domain = host,
        .slots = &slots,
        .home_dir = home_dir,
        .domain_results = domain_cache,
    };
    var threads: [cidr.presets.len]std.Thread = undefined;
    var spawned: usize = 0;
    for (0..cidr.presets.len) |pi| {
        threads[pi] = std.Thread.spawn(.{}, membershipWorker, .{ &sh, pi }) catch break;
        spawned += 1;
    }
    for (0..cidr.presets.len) |pi| {
        if (pi < spawned) threads[pi].join() else membershipWorker(&sh, pi);
    }
    var out: std.ArrayList([]const u8) = .empty;
    for (&cidr.presets, 0..) |*p, pi| {
        if (slots[pi] orelse false) try out.append(arena, p.name);
    }
    return out.items;
}

/// The edges of one provider, ranked: its cached best when the cache is
/// fresh, a fresh sweep of its published ranges when it is not. These are
/// the candidates a hostname is raced against — the resolver only ever
/// hands out a handful of them.
fn providerEdges(init: std.process.Init, arena: std.mem.Allocator, def: *const cidr.Preset, probe_out: *Io.Writer, concurrency: u16, max_body: u64) ![]const [4]u8 {
    const home = init.environ_map.get("HOME");
    var home_dir: ?Io.Dir = if (home) |h| Io.Dir.openDirAbsolute(init.io, h, .{}) catch null else null;
    defer if (home_dir) |*d| d.close(init.io);

    const key = try std.fmt.allocPrint(arena, "preset:{s}", .{def.name});
    var out: std.ArrayList([4]u8) = .empty;
    if (home_dir) |hd| {
        if (cache.load(init.io, arena, hd, key) catch null) |e| {
            for (e.results[0..@min(e.results.len, 8)]) |r| {
                if (parseIp4(r.ip)) |ip| try out.append(arena, ip);
            }
        }
    }
    if (out.items.len == 0) {
        const scan = try scanPreset(init, arena, def, null, concurrency, probe_out, max_body);
        if (home_dir != null) saveScan(init, arena, key, scan.results, null, &.{});
        for (scan.results[0..@min(scan.results.len, 8)]) |r| try out.append(arena, r.ip);
    }
    return out.items;
}

/// A short digest of what a run measures: the host and the candidate
/// list. It keeps two different measurements of the same preset name from
/// sharing one cache entry.
fn fingerprint(host: []const u8, ips: []const [4]u8) u64 {
    var h = std.hash.Wyhash.init(0);
    h.update(host);
    for (ips) |ip| h.update(&ip);
    return h.final();
}

fn scanPreset(init: std.process.Init, arena: std.mem.Allocator, def: *const cidr.Preset, static_ips: ?[]const [4]u8, concurrency: u16, out: *Io.Writer, max_body: u64) !Scan {
    // A config's candidates are used as given — the same addresses, in the
    // same order, every run. Otherwise the preset's published ranges are
    // sampled.
    const ips: []const [4]u8 = if (static_ips) |given| given else blk: {
        var seed: [8]u8 = undefined;
        init.io.random(&seed);
        var rng = cidr.Rng.seed(seed);
        const cidrs = try cidr.parseAll(arena, def.cidrs);
        break :blk try cidr.sample(arena, cidrs, &rng);
    };
    const results = try prober.run(init.io, arena, ips, def.host, def.path, def.concurrency orelse concurrency, out, max_body, null);
    return .{ .probed = ips.len, .results = results };
}

/// Health-check path for a cached ranking: verify the cached best with a
/// single handshake; if it degraded, walk the previously ranked IPs in
/// order and stop at the first one still within the baseline's tolerance.
/// Returns the effective best row when the cache answer suffices (replay
/// or repair); null when the caller must run the full sweep.
fn revalidatePreset(
    init: std.process.Init,
    arena: std.mem.Allocator,
    home_dir: Io.Dir,
    def: *const cidr.Preset,
    entry_in: cache.Entry,
    sections: *std.ArrayList(Section),
    probe_out: *Io.Writer,
    max_body: u64,
) !?cache.ProbeResult {
    var entry = entry_in;
    if (entry.results.len == 0) return null;
    // A cache written before baselines existed (or whose baseline never
    // measured) self-heals here: one DoH lookup plus one probe, far short
    // of a rescan — otherwise the comparison would wait for a --force.
    if (entry.baseline == null) {
        const measured = measureBaseline(init, arena, def.host, probe_out, max_body);
        if (measured.result) |b| {
            entry.baseline = toCacheResult(arena, b);
            cache.save(init.io, arena, home_dir, entry) catch |err| {
                std.debug.print("spinip: cache write failed: {s}\n", .{@errorName(err)});
            };
        }
    }
    const baseline = entry.results[0].tls_ms;
    if (!(baseline > 0)) return null;
    const limit = baseline * prober.degrade_tolerance;

    const best = entry.results[0];
    if (prober.verifyProbe(init.io, arena, parseIp4(best.ip) orelse return null, def.host)) |ms| {
        if (ms <= limit) {
            try sections.append(arena, .{
                .kind = .ranking,
                .preset = def.name,
                .source = "cache",
                .status = "ok",
                .scanned_at = entry.scanned_at,
                .rows = try rowsFromCache(arena, entry.results),
                .baseline = baselineFromCache(arena, entry.baseline),
                .note = try std.fmt.allocPrint(arena, "best {s} healthy · {d:.0} ms vs {d:.0} ms baseline · nothing rescanned", .{ best.ip, ms, baseline }),
            });
            return best;
        }
    }

    // Degraded: walk the previously ranked IPs and *measure* the ones that
    // answer. A handshake only proves the edge is alive — promoting an alive
    // but slow edge would pin it in place of a faster alt, which is the one
    // mistake this path cannot afford.
    const max_probe = 3;
    var probed: [max_probe]?prober.Result = undefined;
    for (&probed) |*slot| slot.* = null;
    var probed_ranks: [max_probe]usize = undefined;
    var probed_n: usize = 0;
    for (entry.results[1..], 1..) |r, rank| {
        if (probed_n == max_probe) break;
        const ip = parseIp4(r.ip) orelse continue;
        const ms = prober.verifyProbe(init.io, arena, ip, def.host) orelse continue;
        if (ms > limit) continue;
        const m = prober.measureOne(init.io, arena, ip, def.host, def.path, max_body) orelse continue;
        probed[probed_n] = m;
        probed_ranks[probed_n] = rank;
        probed_n += 1;
    }
    // Nothing measurable: the caller falls back to a full sweep.
    if (probed_n == 0) return null;

    // Among the candidates we just measured, the fastest one wins.
    var best_i: usize = 0;
    for (1..probed_n) |i| {
        if (probed[i].?.throughput_mbps > probed[best_i].?.throughput_mbps) best_i = i;
    }

    const results = try arena.alloc(cache.ProbeResult, entry.results.len);
    var w: usize = 0;
    {
        const m = probed[best_i].?;
        var ip_buf: [16]u8 = undefined;
        results[w] = .{ .ip = cidr.formatIp4(m.ip, &ip_buf), .tls_ms = m.tls_ms, .ttfb_ms = m.ttfb_ms, .throughput_mbps = m.throughput_mbps, .colo = arena.dupe(u8, m.coloSlice()) catch "", .http_status = m.http_status };
        w += 1;
    }
    for (0..probed_n) |i| {
        if (i == best_i) continue;
        const m = probed[i].?;
        var ip_buf: [16]u8 = undefined;
        results[w] = .{ .ip = cidr.formatIp4(m.ip, &ip_buf), .tls_ms = m.tls_ms, .ttfb_ms = m.ttfb_ms, .throughput_mbps = m.throughput_mbps, .colo = arena.dupe(u8, m.coloSlice()) catch "", .http_status = m.http_status };
        w += 1;
    }
    // The rest of the old ranking keeps its order, so the next degraded walk
    // retries known-good IPs first.
    for (entry.results, 0..) |old, idx| {
        if (w == results.len) break;
        var already_measured = false;
        for (0..probed_n) |i| {
            if (probed_ranks[i] == idx) {
                already_measured = true;
                break;
            }
        }
        if (already_measured) continue;
        results[w] = old;
        w += 1;
    }
        const now = cache.nowSeconds(init.io);
        const refreshed = cache.Entry{ .key = entry.key, .scanned_at = now, .results = results, .baseline = entry.baseline };
        cache.save(init.io, arena, home_dir, refreshed) catch |err| {
            std.debug.print("spinip: cache write failed: {s}\n", .{@errorName(err)});
        };
        try sections.append(arena, .{
            .kind = .ranking,
            .preset = def.name,
            .source = "revalidate",
            .status = "degraded-recovered",
            .scanned_at = now,
            .rows = try rowsFromCache(arena, refreshed.results),
            .baseline = baselineFromCache(arena, refreshed.baseline),
            // The re-measurement may not have found a body to download: say
            // so, instead of printing a bandwidth of zero.
            .note = if (results[0].throughput_mbps > 0)
                try std.fmt.allocPrint(arena, "best {s} degraded · recovered with {s} ({d:.0} ms, {d:.1} Mb/s re-measured) · ranking updated", .{ best.ip, results[0].ip, results[0].tls_ms, results[0].throughput_mbps })
            else
                try std.fmt.allocPrint(arena, "best {s} degraded · recovered with {s} ({d:.0} ms, no bandwidth re-measured) · ranking is by handshake latency", .{ best.ip, results[0].ip, results[0].tls_ms }),
        });
        return refreshed.results[0];
}

fn parseIp4(text: []const u8) ?[4]u8 {
    const addr = std.Io.net.Ip4Address.parse(text, 0) catch return null;
    return addr.bytes;
}

/// Whether pinning this edge is justified at all.
///
/// A pin trades the resolver's guarantee for measured speed — so it is only
/// worth making when the measured edge is actually faster than what the
/// resolver would have handed us. An edge that cannot serve a download is
/// worse than no pin at all: it would break the site it was meant to speed
/// up.
fn worthPinning(best_mbps: f64, best_known: bool, base_mbps: f64, base_known: bool) bool {
    // No baseline to compare against: we have nothing against it.
    if (!base_known) return true;
    // The winner cannot serve a download — pinning it would break the site.
    if (!best_known) return false;
    return best_mbps > base_mbps;
}

/// Is this the name of a provider in the built-in table?
fn isProviderName(name: []const u8) bool {
    for (&cidr.presets) |*p| {
        if (std.mem.eql(u8, p.name, name)) return true;
    }
    return false;
}

/// The size a pin is judged on: one megabyte. Below it the handshake
/// decides what a request feels like, above it the bandwidth does — so a
/// megabyte is where the two axes meet, and every verdict says so.
pub const reference_bytes: f64 = 1024 * 1024;

/// How long a transfer of `bytes` takes over this edge: the handshake,
/// then the bytes.
fn transfer_ms(tls_ms: f64, mbps: f64, bytes: f64) f64 {
    if (!(mbps > 0)) return std.math.inf(f64);
    return tls_ms + bytes * 8 / (mbps * 1000);
}

/// What a pin would buy, and what it would cost.
pub const PinVerdict = enum {
    /// The winner delivers the reference transfer sooner — pin it.
    pin,
    /// The resolver's own edge is also the best one, and the pool around
    /// it is even: a pin would change nothing.
    pool_even,
    /// The resolver's answer downloads faster — a pin would slow the site.
    slower_than_default,
    /// The winner answers later, and there is no bandwidth to make up for
    /// it — a pin would add latency to every request.
    slower_handshake,
};

/// Is the measured edge worth pinning for this host?
///
/// Two axes, and both of them count: the handshake is paid on every
/// request, the bandwidth only matters once there are bytes to move. The
/// arbiter is the reference transfer — a megabyte — because that is where
/// the two meet. A winner that is 2× slower to handshake but 7× faster to
/// download still delivers a megabyte sooner, and a winner that is slower
/// on both axes never does.
///
/// DNS hands out a *pool*, though: without a pin, a rotation may drop the
/// reader on its slowest member. When the pool is uneven, pinning the
/// best edge removes that risk, so even the resolver's own edge is worth
/// pinning.
fn judgePin(best: prober.Result, base: ?prober.Result, pool: []const prober.Result) PinVerdict {
    const b = base orelse return .pin;
    if (std.mem.eql(u8, &best.ip, &b.ip)) {
        for (pool) |r| {
            if (std.mem.eql(u8, &r.ip, &best.ip)) continue;
            if (r.bandwidth_known and best.bandwidth_known) {
                if (r.throughput_mbps < best.throughput_mbps * 0.8) return .pin;
            } else if (r.tls_ms > best.tls_ms * 1.5) {
                return .pin;
            }
        }
        return .pool_even;
    }
    if (best.bandwidth_known and b.bandwidth_known) {
        const t_best = transfer_ms(best.tls_ms, best.throughput_mbps, reference_bytes);
        const t_base = transfer_ms(b.tls_ms, b.throughput_mbps, reference_bytes);
        if (t_best < t_base) return .pin;
        if (best.throughput_mbps < b.throughput_mbps) return .slower_than_default;
        return .slower_handshake;
    }
    // One of them has no bandwidth to compare: the handshake decides.
    if (best.tls_ms <= b.tls_ms) return .pin;
    return .slower_handshake;
}

/// One provider's fastest edge, and the facts a pin note needs.
const Edge = struct {
    ip: [4]u8,
    tls_ms: f64,
    mbps: f64,
    mbps_known: bool,
    colo: []const u8,
};

/// The fastest edge of one provider, measured the way `check` measures
/// it: the cached ranking while it is fresh, a fresh sweep when it is not.
fn providerBestEdge(init: std.process.Init, arena: std.mem.Allocator, def: *const cidr.Preset, home_dir: ?Io.Dir, probe_out: *Io.Writer, concurrency: u16, max_body: u64) !?Edge {
    const key = try std.fmt.allocPrint(arena, "preset:{s}", .{def.name});
    if (home_dir) |hd| {
        if (cache.load(init.io, arena, hd, key) catch null) |e| {
            if (e.results.len > 0) {
                const r = e.results[0];
                const ip = parseIp4(r.ip) orelse return null;
                return Edge{
                    .ip = ip,
                    .tls_ms = r.tls_ms,
                    .mbps = r.throughput_mbps,
                    .mbps_known = r.throughput_mbps > 0,
                    .colo = try arena.dupe(u8, r.colo),
                };
            }
        }
    }
    // A provider whose edges do not answer is a fact about the network,
    // not a reason to end the run: the other providers still have names.
    const scan = scanPreset(init, arena, def, null, concurrency, probe_out, max_body) catch |err| {
        std.debug.print("spinip: the {s} sweep failed: {s}\n", .{ def.name, @errorName(err) });
        return null;
    };
    if (home_dir != null) saveScan(init, arena, key, scan.results, null, &.{});
    if (scan.results.len == 0) return null;
    const r = scan.results[0];
    return Edge{
        .ip = r.ip,
        .tls_ms = r.tls_ms,
        .mbps = r.throughput_mbps,
        .mbps_known = r.bandwidth_known,
        .colo = try arena.dupe(u8, r.coloSlice()),
    };
}

/// Pin every name of one provider to that provider's fastest edge.
///
/// This is the shape the Cloudflare IP tools use — one address, every
/// name the provider answers for — but checked **name by name**: the edge
/// has to answer for the name, and the pin is only written when it beats
/// the resolver's own answer for that name.
fn pinProviderNames(
    init: std.process.Init,
    arena: std.mem.Allocator,
    def: *const cidr.Preset,
    edge: Edge,
    names: []const []const u8,
    pins: *std.ArrayList(atomic.Entry),
    probe_out: *Io.Writer,
    max_body: u64,
) !void {
    if (names.len == 0) return;
    var ip_buf: [16]u8 = undefined;
    const edge_text = try arena.dupe(u8, cidr.formatIp4(edge.ip, &ip_buf));
    const rate_text = try rate(arena, edge.mbps, edge.mbps_known);

    // The names are checked in parallel: a table with thousands of them
    // would take an hour one at a time, and they are independent checks.
    const workers: usize = @min(names.len, 32);
    var shared = PinShared{
        .io = init.io,
        .edge = edge,
        .edge_text = edge_text,
        .rate = rate_text,
        .provider = def.name,
        .names = names,
        .max_body = max_body,
        .results = try arena.alloc(?atomic.Entry, names.len),
    };
    @memset(shared.results, null);

    // Each worker owns an arena that outlives it: the entries it writes
    // point into it, and they are read after the join.
    var arenas: [32]std.heap.ArenaAllocator = undefined;
    for (0..workers) |w| arenas[w] = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer for (0..workers) |w| arenas[w].deinit();

    var threads: [32]std.Thread = undefined;
    var spawned: usize = 0;
    for (0..workers) |w| {
        threads[w] = std.Thread.spawn(.{}, pinWorker, .{ &shared, w, workers, &arenas[w] }) catch break;
        spawned += 1;
    }
    // A run over thousands of names takes minutes; it says so while it
    // works, from one thread that owns the narration writer.
    const ticker = std.Thread.spawn(.{}, pinProgress, .{ &shared, def.name, probe_out }) catch null;
    for (0..spawned) |w| threads[w].join();
    for (0..workers) |w| pinWorker(&shared, w, workers, &arenas[w]);
    shared.done.store(true, .release);
    if (ticker) |t| t.join();

    // The entries are copied into the caller's arena while the workers'
    // arenas are still alive; they die with this function.
    const checked = shared.checked.load(.monotonic);
    const pinned = shared.pinned.load(.monotonic);
    try probe_out.print("  {s}: {d} names checked, {d} pinned\n", .{ def.name, checked, pinned });
    for (shared.results) |r| {
        if (r) |e| {
            try pins.append(arena, .{
                .owner = try arena.dupe(u8, e.owner),
                .ip = try arena.dupe(u8, e.ip),
                .host = try arena.dupe(u8, e.host),
                .note = try arena.dupe(u8, e.note),
            });
        }
    }
}

/// The narration while the names are checked: how many are done, how many
/// were pinned.
fn pinProgress(sh: *PinShared, provider: []const u8, probe_out: *Io.Writer) void {
    var last: usize = 0;
    while (true) {
        // The Io's own sleep, on the same clock everything else uses.
        Io.Clock.Duration.sleep(.{ .raw = .{ .nanoseconds = 2 * std.time.ns_per_s }, .clock = .awake }, sh.io) catch {};
        const checked = sh.checked.load(.monotonic);
        if (checked == last) {
            // Nothing new: either the run is over or it is stuck. The
            // workers stop first, so a quiet minute means the work is
            // done.
            if (sh.done.load(.acquire)) return;
            continue;
        }
        last = checked;
        probe_out.print("  {s}: {d} names checked, {d} pinned\n", .{ provider, checked, sh.pinned.load(.monotonic) }) catch {};
    }
}

/// The work one pin worker does for the names it owns.
const PinShared = struct {
    io: Io,
    edge: Edge,
    edge_text: []const u8,
    rate: []const u8,
    provider: []const u8,
    names: []const []const u8,
    max_body: u64,
    /// Take the edge on trust: no handshake, no comparison — the way the
    /// Cloudflare IP tools do it.
    no_verify: bool = false,
    results: []?atomic.Entry,
    /// How many names were checked and how many were pinned — the run
    /// speaks while it works, because a table with thousands of names
    /// takes minutes.
    checked: std.atomic.Value(usize) = .init(0),
    pinned: std.atomic.Value(usize) = .init(0),
    /// Set when the workers are done, so the narration thread stops.
    done: std.atomic.Value(bool) = .init(false),
};

fn pinWorker(sh: *PinShared, worker: usize, workers: usize, arena_state: *std.heap.ArenaAllocator) void {
    const arena = arena_state.allocator();

    var i = worker;
    while (i < sh.names.len) : (i += workers) {
        const name = sh.names[i];
        // Does the edge answer for this name? One handshake with the
        // name's own SNI: a provider edge carries the names it serves,
        // and nothing else.
        const ms = prober.verifyProbe(sh.io, arena, sh.edge.ip, name) orelse {
            _ = sh.checked.fetchAdd(1, .monotonic);
            continue;
        };
        // The resolver's own answer, measured the same way — the bar a
        // pin has to clear. Only the handshake is compared here: a
        // download per name would make a table with thousands of names
        // take hours, and the handshake is the part every request pays.
        var discard_buf: [8]u8 = undefined;
        var discarding: Io.Writer.Discarding = .init(&discard_buf);
        const res = doh.resolveOne(sh.io, arena, name, &discarding.writer) catch {
            _ = sh.checked.fetchAdd(1, .monotonic);
            continue;
        };
        if (res.ips.len == 0) {
            _ = sh.checked.fetchAdd(1, .monotonic);
            continue;
        }
        if (!sh.no_verify) {
            const base_ms = prober.verifyProbe(sh.io, arena, res.ips[0], name) orelse continue;
            if (ms > base_ms * 1.2) continue;
        }
        const note = if (sh.edge.colo.len > 0)
            std.fmt.allocPrint(arena, " {s} edge · tls {d:.0}ms {s} {s}", .{ sh.provider, ms, sh.rate, sh.edge.colo }) catch continue
        else
            std.fmt.allocPrint(arena, " {s} edge · tls {d:.0}ms {s}", .{ sh.provider, ms, sh.rate }) catch continue;
        const owner = arena.dupe(u8, name) catch continue;
        const host = arena.dupe(u8, name) catch continue;
        sh.results[i] = .{ .owner = owner, .ip = sh.edge_text, .host = host, .note = note };
        _ = sh.checked.fetchAdd(1, .monotonic);
        _ = sh.pinned.fetchAdd(1, .monotonic);
    }
}

/// The rate as it is written down: a number when it was measured, and a
/// question mark when there was nothing to measure.
fn rate(arena: std.mem.Allocator, mbps: f64, known: bool) ![]const u8 {
    if (!known) return "??Mb/s";
    return std.fmt.allocPrint(arena, "{d:.1}Mb/s", .{mbps});
}

/// Where a generated block waits to be installed: beside the scan cache,
/// where the tool already keeps what it has measured.
pub const default_plan_path = ".local/cache/spinip/hosts.txt";

/// The plan file in hand: the default one, or the one the reader named.
fn planPath(arena: std.mem.Allocator, home: ?[]const u8, named: ?[]const u8) ![]const u8 {
    if (named) |p| return p;
    const h = home orelse return error.NoHome;
    return std.fmt.allocPrint(arena, "{s}/{s}", .{ h, default_plan_path });
}

/// The domain table in hand: the one compiled into the binary, or the
/// custom file that replaces it.
fn loadTable(init: std.process.Init, arena: std.mem.Allocator, path: ?[]const u8) !domtable.Table {
    const file = path orelse return domtable.Table.parse(arena, domtable.Table.builtin);
    const cwd = Io.Dir.cwd();
    const text = cwd.readFileAlloc(init.io, file, arena, .limited(8 << 20)) catch |err| {
        std.debug.print("spinip: reading {s} failed: {s}\n", .{ file, @errorName(err) });
        return error.CannotReadTable;
    };
    return domtable.Table.parse(arena, text);
}

/// How many providers the table says serve this name.
fn tableProviders(table: domtable.Table, name: []const u8) usize {
    var n: usize = 0;
    for (table.entries) |e| {
        if (std.mem.eql(u8, e.name, name)) n += 1;
    }
    return n;
}

/// A provider and the names the domain table gives it.
const MacroGroup = struct { provider: []const u8, names: []const []const u8 };

/// Add a provider's names to the macro list, once.
fn appendMacro(arena: std.mem.Allocator, groups: *std.ArrayList(MacroGroup), table: domtable.Table, provider: []const u8) !void {
    for (groups.items) |g| {
        if (std.mem.eql(u8, g.provider, provider)) return;
    }
    const names = try table.namesFor(arena, provider);
    if (names.len == 0) return;
    try groups.append(arena, .{ .provider = provider, .names = names });
}

/// Add a name to the target list, once. Two services can share a host —
/// jsDelivr's two measuring paths, the Hugging Face service and its
/// transfer host — and a name measured twice is a name written twice.
fn appendTarget(arena: std.mem.Allocator, targets: *std.ArrayList([]const u8), name: []const u8) !void {
    for (targets.items) |t| {
        if (std.mem.eql(u8, t, name)) return;
    }
    try targets.append(arena, name);
}

/// The names a site's own pages point at, kept only when the same edge
/// network serves them.
///
/// A hosts entry speaks about one name, so a site is accelerated name by
/// name — and only the names on the same provider can share one address.
/// The provider is read off the resolved addresses (the published ranges),
/// which costs one lookup and no probing.
fn siteNames(init: std.process.Init, arena: std.mem.Allocator, domain: []const u8, probe_out: *Io.Writer) ![]const []const u8 {
    const res = doh.resolveDomain(init.io, arena, domain, probe_out) catch return &.{};
    if (res.ips.len == 0) return &.{};

    var providers: std.ArrayList([]const u8) = .empty;
    for (res.ips) |ip| {
        const p = cidr.classifyIp(arena, ip) orelse continue;
        var seen = false;
        for (providers.items) |q| {
            if (std.mem.eql(u8, q, p)) {
                seen = true;
                break;
            }
        }
        if (!seen) try providers.append(arena, p);
    }
    if (providers.items.len == 0) return &.{};

    const body = prober.httpsGet(init.io, arena, res.ips[0], domain, "/", "text/html", 5 * std.time.ns_per_s) catch return &.{};

    var out: std.ArrayList([]const u8) = .empty;
    for (try extractHosts(arena, body)) |cand| {
        if (out.items.len >= 16) break;
        if (std.mem.eql(u8, cand, domain)) continue;
        const r = doh.resolveDomain(init.io, arena, cand, probe_out) catch continue;
        var same = false;
        for (r.ips) |ip| {
            const p = cidr.classifyIp(arena, ip) orelse continue;
            for (providers.items) |q| {
                if (std.mem.eql(u8, q, p)) {
                    same = true;
                    break;
                }
            }
            if (same) break;
        }
        if (same) try out.append(arena, cand);
    }
    return out.items;
}

/// The hostnames a page points at: every absolute or protocol-relative
/// URL in it.
fn extractHosts(arena: std.mem.Allocator, body: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    while (i + 2 < body.len) : (i += 1) {
        if (body[i] != '/' or body[i + 1] != '/') continue;
        const start = i + 2;
        var j = start;
        var dots: usize = 0;
        while (j < body.len) : (j += 1) {
            const c = body[j];
            if (c == '/') break;
            if (c == ':' or c == '?' or c == '#' or c == '"' or c == '\'' or c == '<' or c == '>') break;
            if (c == '.') {
                dots += 1;
                continue;
            }
            if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_') break;
        }
        const host = body[start..j];
        if (dots < 1 or host.len < 4) continue;
        if (!std.ascii.isAlphabetic(host[host.len - 1])) continue;
        var seen = false;
        for (out.items) |h| {
            if (std.mem.eql(u8, h, host)) {
                seen = true;
                break;
            }
        }
        if (!seen) try out.append(arena, host);
        i = j - 1;
    }
    return out.items;
}

/// The dns-default measurement: the first answer DoH returns for `host`,
/// given the same handshake + download treatment as the funnel. DoH
/// bypasses /etc/hosts, so the number stays honest even when the host is
/// already pinned.
/// Join the notes of a section with the same separator everywhere.
fn joinNotes(arena: std.mem.Allocator, parts: []const []const u8) ![]const u8 {
    var buf: std.ArrayList(u8) = .empty;
    for (parts) |p| {
        if (p.len == 0) continue;
        if (buf.items.len > 0) try buf.appendSlice(arena, " · ");
        try buf.appendSlice(arena, p);
    }
    return buf.items;
}

/// The dns baseline: the resolver's own answer, measured the same way as
/// the candidates. `reason` says why there is none — a missing comparison
/// must never be a silent gap.
const BaselineProbe = struct {
    result: ?prober.Result = null,
    reason: []const u8 = "",
};

fn measureBaseline(init: std.process.Init, arena: std.mem.Allocator, host: []const u8, out: *Io.Writer, max_body: u64) BaselineProbe {
    const res = doh.resolveDomain(init.io, arena, host, out) catch {
        return .{ .reason = "the dns lookup failed" };
    };
    if (res.ips.len == 0) return .{ .reason = "the host has no A record" };
    var ip_buf: [16]u8 = undefined;
    const ip_text = cidr.formatIp4(res.ips[0], &ip_buf);
    const m = prober.measureOneErr(init.io, arena, res.ips[0], host, "/", max_body) catch |err| {
        const reason = std.fmt.allocPrint(arena, "the resolver's answer {s} did not answer ({s})", .{ ip_text, @errorName(err) }) catch "out of memory";
        return .{ .reason = reason };
    };
    return .{ .result = m };
}

/// The hosts line for a preset's winner: the pair that was actually
/// measured, tagged with its owner so later partial runs preserve it.
/// One hosts line for a hostname. The owner is the hostname itself: the
/// line belongs to that name, and a later run that measures the same name
/// replaces it in place.
fn hostPinEntry(arena: std.mem.Allocator, host: []const u8, ip: []const u8, tls_ms: f64, throughput_mbps: f64, mbps_known: bool, colo: []const u8) !atomic.Entry {
    const r = try rate(arena, throughput_mbps, mbps_known);
    const note = if (colo.len > 0)
        try std.fmt.allocPrint(arena, " tls {d:.0}ms {s} {s}", .{ tls_ms, r, colo })
    else
        try std.fmt.allocPrint(arena, " tls {d:.0}ms {s}", .{ tls_ms, r });
    return .{ .owner = host, .ip = ip, .host = host, .note = note };
}

/// What the bandwidth column is missing, said once for the whole ranking.
/// A host that answers without a body has no bandwidth to report — which
/// is not the same as slow — so those edges are ranked by handshake
/// latency. The cell says "??", the section says why.
fn bandwidthNote(arena: std.mem.Allocator, rows: []const Row) !?[]const u8 {
    var known: usize = 0;
    for (rows) |r| {
        if (r.mbps_known) known += 1;
    }
    if (known == rows.len) return null;
    if (known == 0)
        return try std.fmt.allocPrint(arena, "no edge returned a body — bandwidth is unknown for all of them, so the ranking is by handshake latency", .{});
    return try std.fmt.allocPrint(arena, "bandwidth unknown for {d} of {d} edges — they answered without a body, so those are ranked by handshake latency", .{ rows.len - known, rows.len });
}

fn toCacheResult(arena: std.mem.Allocator, r: prober.Result) ?cache.ProbeResult {
    const ip_buf = arena.alloc(u8, 16) catch return null;
    return .{
        .ip = cidr.formatIp4(r.ip, ip_buf),
        .tls_ms = r.tls_ms,
        .ttfb_ms = r.ttfb_ms,
        .throughput_mbps = r.throughput_mbps,
        .colo = arena.dupe(u8, r.coloSlice()) catch return null,
        .http_status = r.http_status,
    };
}

fn saveScan(init: std.process.Init, arena: std.mem.Allocator, key: []const u8, results: []const prober.Result, baseline: ?prober.Result, on: []const []const u8) void {
    const home = init.environ_map.get("HOME") orelse return;
    var home_dir = Io.Dir.openDirAbsolute(init.io, home, .{}) catch return;
    defer home_dir.close(init.io);

    const cache_results = arena.alloc(cache.ProbeResult, results.len) catch return;
    for (results, cache_results) |r, *cr| {
        cr.* = toCacheResult(arena, r) orelse return;
    }
    cache.save(init.io, arena, home_dir, .{
        .key = key,
        .scanned_at = cache.nowSeconds(init.io),
        .results = cache_results,
        .baseline = if (baseline) |b| toCacheResult(arena, b) else null,
        .on = on,
    }) catch |err| {
        std.debug.print("spinip: cache write failed: {s}\n", .{@errorName(err)});
    };
}

fn is(arg: []const u8, flag: []const u8) bool {
    return std.mem.eql(u8, arg, flag);
}

// ---------------------------------------------------------- output modes

const Mode = enum { tsv, tty, yml, json };

const Row = struct {
    rank: usize,
    ip: []const u8,
    tls_ms: f64,
    ttfb_ms: f64,
    mbps: f64,
    /// False when the download produced no bytes: the host answered, but
    /// there was nothing to measure — which is not the same as zero.
    mbps_known: bool = true,
    colo: []const u8,
    /// Which preset table this edge belongs to (domain rankings only).
    cdn: []const u8 = "",
    /// HTTP status-line code; 0 = no status was seen.
    http: u16 = 0,
};

/// The dns default, shown as its own row next to a ranking so the
/// pinned-vs-default comparison reads directly.
const Baseline = struct {
    ip: []const u8,
    tls_ms: f64,
    ttfb_ms: f64,
    mbps_known: bool = true,
    mbps: f64,
    colo: []const u8,
    http: u16 = 0,
    /// Which provider's published range the resolver's answer falls in.
    cdn: []const u8 = "",
};

/// A candidate that died in the funnel, with the layer that watched it die.
const Failure = struct {
    ip: []const u8,
    stage: []const u8,
    reason: []const u8,
};

fn baselineFromCache(arena: std.mem.Allocator, p: ?cache.ProbeResult) ?Baseline {
    return if (p) |b| .{
        .ip = b.ip,
        .tls_ms = b.tls_ms,
        .ttfb_ms = b.ttfb_ms,
        .mbps = b.throughput_mbps,
        .mbps_known = b.throughput_mbps > 0,
        .colo = b.colo,
        .http = b.http_status,
        .cdn = if (cidr.parseIp4(b.ip)) |ip| (cidr.classifyIp(arena, ip) orelse "") else "",
    } else null;
}

fn baselineFromResult(arena: std.mem.Allocator, r: ?prober.Result) ?Baseline {
    const res = r orelse return null;
    const ip_buf = arena.alloc(u8, 16) catch return null;
    return .{
        .ip = cidr.formatIp4(res.ip, ip_buf),
        .tls_ms = res.tls_ms,
        .ttfb_ms = res.ttfb_ms,
        .mbps = res.throughput_mbps,
        .mbps_known = res.bandwidth_known,
        .colo = arena.dupe(u8, res.coloSlice()) catch return null,
        .http = res.http_status,
        .cdn = cidr.classifyIp(arena, res.ip) orelse "",
    };
}

/// One `---` section of the document. Rankings carry provenance meta plus
/// rows; hosts carries phase/outcome plus the pins; status is meta only.
const Section = struct {
    kind: enum { ranking, hosts, status },
    preset: []const u8 = "",
    /// What a test downloaded from this host. Shown so a 0.0 Mb/s ranking
    /// is never a mystery: the reader sees which path was asked for.
    path: []const u8 = "",
    source: []const u8 = "",
    status: []const u8 = "",
    scanned_at: i64 = 0,
    probed: usize = 0,
    rows: []const Row = &.{},
    baseline: ?Baseline = null,
    /// Domain rankings carry which CDN(s) the resolved IPs belong to.
    cdns: []const cidr.CdnMatch = &.{},
    is_domain: bool = false,
    /// DoH answer size — the denominator of the `via` line, kept separate
    /// from `probed` once candidates grow beyond the DNS answer.
    resolved: usize = 0,
    /// CDNs that serve this domain, probed by SNI membership — the count
    /// answers "how many CDNs is this site on", independent of DNS rotation.
    on: []const []const u8 = &.{},
    /// CNAME chain names from the DoH answer — they name the pool this
    /// resolution landed on.
    aliases: []const []const u8 = &.{},
    /// Candidates that died, labeled with the layer that dropped them
    /// (domain tests — the pool is small enough that every member matters).
    failures: []const Failure = &.{},
    phase: []const u8 = "",
    outcome: []const u8 = "",
    pins: []const atomic.Entry = &.{},
    /// One-line story for the tty view (why this section looks like it does).
    note: []const u8 = "",
};

fn rowsFromScan(arena: std.mem.Allocator, results: []const prober.Result) ![]Row {
    const rows = try arena.alloc(Row, results.len);
    for (results, 0..) |r, idx| {
        const ip_buf = try arena.alloc(u8, 16);
        rows[idx] = .{
            .rank = idx + 1,
            .ip = cidr.formatIp4(r.ip, ip_buf),
            .tls_ms = r.tls_ms,
            .ttfb_ms = r.ttfb_ms,
            .mbps = r.throughput_mbps,
            .mbps_known = r.bandwidth_known,
            .colo = try arena.dupe(u8, r.coloSlice()),
            .http = r.http_status,
        };
    }
    return rows;
}

fn rowsFromCache(arena: std.mem.Allocator, results: []const cache.ProbeResult) ![]const Row {
    const rows = try arena.alloc(Row, results.len);
    for (results, 0..) |r, idx| {
        rows[idx] = .{
            .rank = idx + 1,
            .ip = r.ip,
            .tls_ms = r.tls_ms,
            .ttfb_ms = r.ttfb_ms,
            .mbps = r.throughput_mbps,
            .mbps_known = r.throughput_mbps > 0,
            .colo = r.colo,
            .http = r.http_status,
        };
    }
    return rows;
}

const Verbosity = enum { quiet, normal, full };

/// Streaming renderer: every section is written — and flushed — the moment
/// it is produced, so a multi-target run shows each target as it lands
/// instead of batching everything to the end.
const Emitter = struct {
    mode: Mode,
    verbosity: Verbosity,
    arena: std.mem.Allocator,
    out: *Io.Writer,
    now: i64,
    n: usize = 0,
    /// The wide table's header goes out once, before the first ranking row.
    tsv_table_open: bool = false,

    fn emit(self: *Emitter, s: Section) !void {
        switch (self.mode) {
            .tsv => try self.emitTsv(s),
            .yml => {
                const one = [1]Section{s};
                try renderYml(self.arena, self.out, &one);
            },
            .json => {
                // The array brackets and commas live here so each object
                // streams out as it is produced.
                if (self.n == 0) try self.out.writeAll("[");
                if (self.n > 0) try self.out.writeAll(",");
                const one = [1]Section{s};
                try renderJsonSection(self.arena, self.out, &one);
            },
            .tty => try renderTtySection(self.arena, self.out, s, self.now, self.verbosity),
        }
        self.n += 1;
        self.out.flush() catch {};
    }

    /// The pipe default is a wide table: one row per target, the top 3
    /// edges side by side with the dns default, so every target reads as
    /// a direct comparison. Non-ranking sections keep the `---` meta block.
    fn emitTsv(self: *Emitter, s: Section) !void {
        if (s.kind != .ranking) {
            try renderTsvMeta(self.out, s);
            return;
        }
        if (!self.tsv_table_open) {
            try self.out.writeAll("preset\ttop1\ttop2\ttop3\tdns\ton\tstatus\n");
            self.tsv_table_open = true;
        }
        const cells = [7][]const u8{
            s.preset,
            if (s.rows.len > 0) s.rows[0].ip else "",
            if (s.rows.len > 1) s.rows[1].ip else "",
            if (s.rows.len > 2) s.rows[2].ip else "",
            if (s.baseline) |b| b.ip else "",
            joinComma(self.arena, s.on) catch "",
            s.status,
        };
        for (cells, 0..) |c, i| {
            if (i > 0) try self.out.writeAll("\t");
            try self.out.writeAll(c);
        }
        try self.out.writeAll("\n");
    }

    fn done(self: *Emitter) !void {
        if (self.mode == .json) {
            if (self.n == 0) try self.out.writeAll("[");
            try self.out.writeAll("]\n");
        }
        self.out.flush() catch {};
    }
};

fn joinComma(arena: std.mem.Allocator, names: []const []const u8) ![]const u8 {
    var buf: std.ArrayList(u8) = .empty;
    for (names, 0..) |nm, i| {
        if (i > 0) try buf.append(arena, ',');
        try buf.appendSlice(arena, nm);
    }
    return buf.toOwnedSlice(arena);
}

fn renderTsvMeta(out: *Io.Writer, s: Section) !void {
    try out.writeAll("---\n");
    switch (s.kind) {
        .hosts => {
            try out.print("phase: {s}\n", .{s.phase});
            try out.print("outcome: {s}\n", .{s.outcome});
            if (s.note.len > 0) try out.print("note: {s}\n", .{s.note});
            try out.writeAll("---\nowner\tip\thost\n");
            for (s.pins) |p| {
                try out.print("{s}\t{s}\t{s}\n", .{ p.owner, p.ip, p.host });
            }
        },
        .status => {
            try out.print("phase: {s}\n", .{s.phase});
            try out.print("outcome: {s}\n", .{s.outcome});
            if (s.note.len > 0) try out.print("note: {s}\n", .{s.note});
            try out.writeAll("---\n");
        },
        .ranking => unreachable,
    }
}

/// The bandwidth cell: a number when the download produced bytes, and
/// "??" when the host answered without one. The tree carries the unit with
/// it; the table has the unit in its header.
fn mbpsCell(known: bool, mbps: f64, buf: []u8) []const u8 {
    if (!known) return "?? Mb/s";
    return std.fmt.bufPrint(buf, "{d:.1} Mb/s", .{mbps}) catch "?? Mb/s";
}

fn mbpsCellBare(known: bool, mbps: f64, buf: []u8) []const u8 {
    if (!known) return "??";
    return std.fmt.bufPrint(buf, "{d:.1}", .{mbps}) catch "??";
}

fn ageShort(arena: std.mem.Allocator, at: i64, now: i64) ![]const u8 {
    const s = now - at;
    if (s < 60) return "just now";
    if (s < 3600) return std.fmt.allocPrint(arena, "{d}m ago", .{@divTrunc(s, 60)});
    if (s < 86400) return std.fmt.allocPrint(arena, "{d}h ago", .{@divTrunc(s, 3600)});
    return std.fmt.allocPrint(arena, "{d}d ago", .{@divTrunc(s, 86400)});
}

/// The tty view renders the same section structure as the machine modes —
/// extra spacing, highlight and alignment, never different data. Three
/// tiers: the default is a compact tree (top 3 + dns), -v widens to the
/// aligned table, -V lists every row.
fn renderTtySection(arena: std.mem.Allocator, out: *Io.Writer, s: Section, now: i64, verbosity: Verbosity) !void {
    try out.writeAll("\n");
    switch (s.kind) {
        .ranking => {
            try out.print("\x1b[1m{s}\x1b[0m", .{s.preset});
            if (s.path.len > 0 and !std.mem.eql(u8, s.path, "/")) try out.print(" \x1b[2m{s}\x1b[0m", .{s.path});
            if (s.rows.len > 0) try out.print(" — top {d} edge IPs", .{s.rows.len});
            if (s.status.len == 0) {
                try out.print(" · {d} candidates probed", .{s.probed});
            } else if (std.mem.eql(u8, s.status, "ok")) {
                try out.writeAll(" · ✅");
            } else if (std.mem.eql(u8, s.status, "degraded-recovered")) {
                try out.writeAll(" · ♻️ \x1b[33mdegraded → recovered\x1b[0m");
            } else if (std.mem.eql(u8, s.status, "cached")) {
                try out.writeAll(" · 💾 \x1b[36mcached\x1b[0m");
            } else if (std.mem.eql(u8, s.status, "no-data")) {
                try out.writeAll(" · \x1b[2m∅ no data\x1b[0m");
            } else {
                try out.print(" · ❌ \x1b[31m{s}\x1b[0m", .{s.status});
            }
            // Which CDN the resolved IPs belong to is worth saying even
            // when the probe itself failed — it answers "what is this
            // site on" without needing a single byte of throughput.
            if (s.cdns.len > 0) {
                try out.writeAll(" · via ");
                for (s.cdns, 0..) |c, idx| {
                    if (idx > 0) try out.writeAll(", ");
                    if (s.resolved > 0 or s.probed > 0) {
                        try out.print("{s} {d}/{d}", .{ c.name, c.count, if (s.resolved > 0) s.resolved else s.probed });
                    } else {
                        try out.print("{s} {d}", .{ c.name, c.count });
                    }
                }
            } else if (s.is_domain) {
                try out.writeAll(" · \x1b[2mno known cdn\x1b[0m");
            }
            if (s.on.len > 0) {
                try out.writeAll(" · 📡 \x1b[1mon\x1b[0m ");
                for (s.on, 0..) |p, idx| {
                    if (idx > 0) try out.writeAll(" + ");
                    try out.writeAll(p);
                }
            }
            if (s.scanned_at > 0) try out.print(" · {s}", .{try ageShort(arena, s.scanned_at, now)});
            try out.writeAll("\n");
            if (s.note.len > 0) try out.print("  \x1b[2m{s}\x1b[0m\n", .{s.note});
            if (verbosity != .quiet) for (s.aliases) |a| try out.print("  \x1b[2mcname → {s}\x1b[0m\n", .{a});
            if (s.rows.len == 0) {
                try out.writeAll("  \x1b[2m∅ no ranked results\x1b[0m\n");
                return;
            }
            if (verbosity == .quiet) {
                try renderTree(out, s);
            } else {
                if (s.is_domain) {
                    try out.print("  \x1b[1m{s:<3} {s:<16} {s:>8} {s:>8} {s:>8}  {s:<5} {s:<11} {s}\x1b[0m\n", .{ "#", "ip", "tls ms", "ttfb ms", "Mb/s", "http", "cdn", "colo" });
                } else {
                    try out.print("  \x1b[1m{s:<3} {s:<16} {s:>8} {s:>8} {s:>8}  {s:<5} {s}\x1b[0m\n", .{ "#", "ip", "tls ms", "ttfb ms", "Mb/s", "http", "colo" });
                }
                const shown = if (verbosity == .full) s.rows.len else @min(3, s.rows.len);
                for (s.rows[0..shown]) |r| {
                    const status: []const u8 = if (r.http > 0) try std.fmt.allocPrint(arena, "{d}", .{r.http}) else "-";
                    if (s.is_domain) {
                        var mbps_buf: [32]u8 = undefined;
                        try out.print("  {d:<3} {s:<16} {d:>8.1} {d:>8.1} {s:>8}  {s:<5} {s:<11} {s}\n", .{ r.rank, r.ip, r.tls_ms, r.ttfb_ms, mbpsCellBare(r.mbps_known, r.mbps, mbps_buf[0..]), status, if (r.cdn.len > 0) r.cdn else "-", r.colo });
                    } else {
                        var mbps_buf: [32]u8 = undefined;
                        try out.print("  {d:<3} {s:<16} {d:>8.1} {d:>8.1} {s:>8}  {s:<5} {s}\n", .{ r.rank, r.ip, r.tls_ms, r.ttfb_ms, mbpsCellBare(r.mbps_known, r.mbps, mbps_buf[0..]), status, r.colo });
                    }
                }
                if (verbosity != .full and s.rows.len > shown) {
                    try out.print("  \x1b[2m… {d} more rows · -V for the full table\x1b[0m\n", .{s.rows.len - shown});
                }
                if (s.baseline) |b| {
                    const bstatus: []const u8 = if (b.http > 0) try std.fmt.allocPrint(arena, "{d}", .{b.http}) else "-";
                    if (s.is_domain) {
                        var mbps_buf: [32]u8 = undefined;
                        try out.print("  \x1b[2mdns {s:<16} {d:>8.1} {d:>8.1} {s:>8}  {s:<5} {s:<11} {s}\x1b[0m\n", .{ b.ip, b.tls_ms, b.ttfb_ms, mbpsCellBare(b.mbps_known, b.mbps, mbps_buf[0..]), bstatus, if (b.cdn.len > 0) b.cdn else "-", b.colo });
                    } else {
                        var mbps_buf: [32]u8 = undefined;
                        try out.print("  \x1b[2mdns {s:<16} {d:>8.1} {d:>8.1} {s:>8}  {s:<5} {s}\x1b[0m\n", .{ b.ip, b.tls_ms, b.ttfb_ms, mbpsCellBare(b.mbps_known, b.mbps, mbps_buf[0..]), bstatus, b.colo });
                    }
                }
                for (s.failures) |f| {
                    try out.print("  \x1b[2m✗ {s:<16} {s}: {s}\x1b[0m\n", .{ f.ip, f.stage, f.reason });
                }
            }
            if (s.baseline != null) {
                try printVerdict(arena, out, s);
            } else {
                // No baseline is itself information: say it instead of
                // silently dropping the comparison.
                if (std.mem.eql(u8, s.source, "config")) {
                    try out.writeAll("  \x1b[33m⚠️ no dns default · the candidates are the configured list\x1b[0m\n");
                } else {
                    try out.writeAll("  \x1b[33m⚠️ dns default unavailable · no comparison\x1b[0m\n");
                }
            }
        },
        .hosts => {
            if (std.mem.eql(u8, s.phase, "host")) {
                try out.print("📌 \x1b[1mcurrently pinned\x1b[0m · from {s}\n", .{atomic.hosts_path});
            } else if (std.mem.eql(u8, s.outcome, "written")) {
                try out.print("✅ pinned into {s} · \x1b[2mspinip clean undoes\x1b[0m\n", .{atomic.hosts_path});
            } else {
                try out.print("✅ {s} already holds this run's pins\n", .{atomic.hosts_path});
            }
            for (s.pins) |p| {
                try out.print("  {s:<16} {s:<26} {s:<12} \x1b[2m{s}\x1b[0m\n", .{ p.ip, p.host, p.owner, p.note });
            }
            if (s.note.len > 0) try out.print("  \x1b[2m{s}\x1b[0m\n", .{s.note});
        },
        .status => {
            if (std.mem.eql(u8, s.phase, "check")) {
                try out.print("✅ check — {s} untouched · \x1b[2mspinip apply <hostname> pins a host\x1b[0m\n", .{atomic.hosts_path});
            } else if (std.mem.eql(u8, s.phase, "host")) {
                try out.print("no spinip block in {s} · \x1b[2mspinip apply <hostname> pins a host\x1b[0m\n", .{atomic.hosts_path});
            } else if (std.mem.eql(u8, s.phase, "clean")) {
                if (std.mem.eql(u8, s.outcome, "written")) {
                    try out.print("🧹 removed the spinip block from {s}\n", .{atomic.hosts_path});
                } else {
                    try out.print("no spinip block in {s}\n", .{atomic.hosts_path});
                }
            } else if (std.mem.eql(u8, s.phase, "test")) {
                try out.print("🔬 test — measured live, nothing written\n", .{});
            } else {
                try out.print("⚠️ nothing verified — {s} untouched\n", .{atomic.hosts_path});
            }
            if (s.note.len > 0) try out.print("  \x1b[2m{s}\x1b[0m\n", .{s.note});
        },
    }
}

/// The default tier: one tree per ranking — the top 3 edges plus the dns
/// default as leaves under the preset's trunk.
fn renderTree(out: *Io.Writer, s: Section) !void {
    const shown = @min(3, s.rows.len);
    const has_dns = s.baseline != null;
    const leaves = shown + @as(usize, @intFromBool(has_dns));
    for (0..leaves) |i| {
        const branch: []const u8 = if (i + 1 == leaves) "└─" else "├─";
        if (has_dns and i + 1 == leaves) {
            const b = s.baseline.?;
            var mbps_buf: [32]u8 = undefined;
            // The label is followed by a tab, not by spaces: the tree's
            // emoji are one or two columns wide depending on the
            // terminal, and only the terminal knows which. A tab stop
            // puts every row's address in the same column either way.
            try out.print("  {s} \x1b[2m🌐 dns\t{s:<16} {d:>5.0}ms {s:>10} {s}{s}\x1b[0m\n", .{ branch, b.ip, b.tls_ms, mbpsCell(b.mbps_known, b.mbps, mbps_buf[0..]), b.colo, "" });
        } else if (i == 0) {
            const r = s.rows[i];
            var mbps_buf: [32]u8 = undefined;
            try out.print("  {s} \x1b[32m\x1b[1m⚡ best\x1b[0m\t{s:<16} {d:>5.0}ms {s:>10} {s}{s}", .{ branch, r.ip, r.tls_ms, mbpsCell(r.mbps_known, r.mbps, mbps_buf[0..]), r.colo, "" });
            if (s.is_domain and r.cdn.len > 0) try out.print(" \x1b[2m{s}\x1b[0m", .{r.cdn});
            try out.writeAll("\n");
        } else {
            const r = s.rows[i];
            var mbps_buf: [32]u8 = undefined;
            try out.print("  {s} alt\t{s:<16} {d:>5.0}ms {s:>10} {s}{s}", .{ branch, r.ip, r.tls_ms, mbpsCell(r.mbps_known, r.mbps, mbps_buf[0..]), r.colo, "" });
            if (s.is_domain and r.cdn.len > 0) try out.print(" \x1b[2m{s}\x1b[0m", .{r.cdn});
            try out.writeAll("\n");
        }
    }
    if (s.rows.len > shown) {
        try out.print("  \x1b[2m… {d} more edges · -V for the full table\x1b[0m\n", .{s.rows.len - shown});
    }
}

/// The pinned-vs-default verdict under every ranking that has a baseline.
/// The pin is one row, so both comparisons read against rank 1 — the IP
/// you actually get — not the per-column table minimum. An axis below 1×
/// is told as "slower", never as a fractional "faster".
fn printVerdict(arena: std.mem.Allocator, out: *Io.Writer, s: Section) !void {
    const b = s.baseline.?;
    const best = s.rows[0];
    var winning = true;
    var tls_part: ?[]const u8 = null;
    var bw_part: ?[]const u8 = null;
    if (b.tls_ms > 0 and best.tls_ms > 0) {
        const ratio = b.tls_ms / best.tls_ms;
        if (ratio > 1.05) {
            tls_part = try std.fmt.allocPrint(arena, "tls {d:.1}× faster ({d:.0} vs {d:.0} ms)", .{ ratio, best.tls_ms, b.tls_ms });
        } else if (ratio < 0.95) {
            winning = false;
            tls_part = try std.fmt.allocPrint(arena, "tls {d:.1}× slower ({d:.0} vs {d:.0} ms)", .{ 1.0 / ratio, best.tls_ms, b.tls_ms });
        } else {
            tls_part = try std.fmt.allocPrint(arena, "tls on par ({d:.0} vs {d:.0} ms)", .{ best.tls_ms, b.tls_ms });
        }
    }
    if (b.mbps > 0 and best.mbps > 0) {
        const ratio = best.mbps / b.mbps;
        if (ratio > 1.05) {
            bw_part = try std.fmt.allocPrint(arena, "bandwidth {d:.1}× more ({d:.1} vs {d:.1} Mb/s)", .{ ratio, best.mbps, b.mbps });
        } else if (ratio < 0.95) {
            winning = false;
            bw_part = try std.fmt.allocPrint(arena, "bandwidth {d:.1}× less ({d:.1} vs {d:.1} Mb/s)", .{ 1.0 / ratio, best.mbps, b.mbps });
        } else {
            bw_part = try std.fmt.allocPrint(arena, "bandwidth on par ({d:.1} vs {d:.1} Mb/s)", .{ best.mbps, b.mbps });
        }
    }
    // The two axes trade against each other, so the verdict says what the
    // trade is worth: how long the reference transfer takes on each edge.
    var transfer_part: ?[]const u8 = null;
    if (b.mbps > 0 and best.mbps > 0) {
        const t_best = transfer_ms(best.tls_ms, best.mbps, reference_bytes);
        const t_base = transfer_ms(b.tls_ms, b.mbps, reference_bytes);
        winning = t_best < t_base;
        transfer_part = try std.fmt.allocPrint(arena, "a 1 MB transfer takes {d:.2} s vs {d:.2} s", .{ t_best / 1000, t_base / 1000 });
    }
    if (tls_part != null or bw_part != null) {
        const color = if (winning) "\x1b[1m\x1b[32m" else "\x1b[1m\x1b[33m";
        // Nothing is pinned by a ranking any more — a provider scan never
        // writes, and a domain ranking writes its winner under the host's
        // own name. The row is simply the best one.
        const subject = "best";
        try out.print("  {s}⚡ {s} vs dns default", .{ color, subject });
        if (tls_part) |p| try out.print(" · {s}", .{p});
        if (bw_part) |p| try out.print(" · {s}", .{p});
        if (transfer_part) |p| try out.print(" · {s}", .{p});
        try out.writeAll("\x1b[0m\n");
    }
}

fn ymlQuote(arena: std.mem.Allocator, s: []const u8) ![]const u8 {
    var buf: std.ArrayList(u8) = .empty;
    try buf.append(arena, '"');
    for (s) |ch| switch (ch) {
        '"' => try buf.appendSlice(arena, "\\\""),
        '\\' => try buf.appendSlice(arena, "\\\\"),
        '\n' => try buf.appendSlice(arena, "\\n"),
        else => try buf.append(arena, ch),
    };
    try buf.append(arena, '"');
    return buf.toOwnedSlice(arena);
}

fn renderYml(arena: std.mem.Allocator, out: *Io.Writer, sections: []const Section) !void {
    for (sections) |s| {
        try out.writeAll("---\n");
        switch (s.kind) {
            .ranking => {
                // The same tag the JSON output carries, so a client reads
                // one shape whichever format it asked for.
                try out.writeAll("kind: ranking\n");
                try out.print("preset: {s}\n", .{try ymlQuote(arena, s.preset)});
                if (s.path.len > 0 and !std.mem.eql(u8, s.path, "/")) try out.print("path: {s}\n", .{try ymlQuote(arena, s.path)});
                try out.print("source: {s}\n", .{try ymlQuote(arena, s.source)});
                if (s.status.len > 0) try out.print("status: {s}\n", .{try ymlQuote(arena, s.status)});
                if (s.scanned_at > 0) try out.print("scanned_at: {d}\n", .{s.scanned_at});
                if (s.probed > 0) try out.print("probed: {d}\n", .{s.probed});
                if (s.resolved > 0) try out.print("resolved: {d}\n", .{s.resolved});
                if (s.on.len > 0) {
                    try out.writeAll("on: [");
                    for (s.on, 0..) |p, idx| {
                        if (idx > 0) try out.writeAll(", ");
                        try out.writeAll(try ymlQuote(arena, p));
                    }
                    try out.writeAll("]\n");
                }
                if (s.baseline) |b| try out.print("baseline: {{ ip: {s}, tls_ms: {d:.2}, ttfb_ms: {d:.2}, mbps: {d:.2}, colo: {s}, http: {d} }}\n", .{
                    try ymlQuote(arena, b.ip), b.tls_ms, b.ttfb_ms, b.mbps, try ymlQuote(arena, b.colo), b.http,
                });
                if (s.cdns.len > 0) {
                    try out.writeAll("cdn: [");
                    for (s.cdns, 0..) |c, idx| {
                        if (idx > 0) try out.writeAll(", ");
                        try out.print("{{ name: {s}, count: {d} }}", .{ try ymlQuote(arena, c.name), c.count });
                    }
                    try out.writeAll("]\n");
                } else if (s.is_domain) {
                    try out.writeAll("cdn: []\n");
                }
                if (s.aliases.len > 0) {
                    try out.writeAll("aliases: [");
                    for (s.aliases, 0..) |a, idx| {
                        if (idx > 0) try out.writeAll(", ");
                        try out.writeAll(try ymlQuote(arena, a));
                    }
                    try out.writeAll("]\n");
                }
                if (s.note.len > 0) try out.print("note: {s}\n", .{try ymlQuote(arena, s.note)});
                if (s.failures.len > 0) {
                    try out.writeAll("failures:\n");
                    for (s.failures) |f| {
                        try out.print("  - {{ ip: {s}, stage: {s}, reason: {s} }}\n", .{
                            try ymlQuote(arena, f.ip), try ymlQuote(arena, f.stage), try ymlQuote(arena, f.reason),
                        });
                    }
                }
                if (s.rows.len == 0) {
                    try out.writeAll("rows: []\n");
                } else {
                    try out.writeAll("rows:\n");
                    for (s.rows) |r| {
                        if (s.is_domain) {
                            try out.print("  - {{ rank: {d}, ip: {s}, tls_ms: {d:.2}, ttfb_ms: {d:.2}, mbps: {d:.2}, colo: {s}, http: {d}, cdn: {s} }}\n", .{
                                r.rank, try ymlQuote(arena, r.ip), r.tls_ms, r.ttfb_ms, r.mbps, try ymlQuote(arena, r.colo), r.http, try ymlQuote(arena, if (r.cdn.len > 0) r.cdn else "-"),
                            });
                        } else {
                            try out.print("  - {{ rank: {d}, ip: {s}, tls_ms: {d:.2}, ttfb_ms: {d:.2}, mbps: {d:.2}, colo: {s}, http: {d} }}\n", .{
                                r.rank, try ymlQuote(arena, r.ip), r.tls_ms, r.ttfb_ms, r.mbps, try ymlQuote(arena, r.colo), r.http,
                            });
                        }
                    }
                }
            },
            .hosts => {
                try out.print("phase: {s}\n", .{try ymlQuote(arena, s.phase)});
                try out.print("outcome: {s}\n", .{try ymlQuote(arena, s.outcome)});
                if (s.note.len > 0) try out.print("note: {s}\n", .{try ymlQuote(arena, s.note)});
                if (s.pins.len == 0) {
                    try out.writeAll("pins: []\n");
                } else {
                    try out.writeAll("pins:\n");
                    for (s.pins) |p| {
                        try out.print("  - {{ owner: {s}, ip: {s}, host: {s} }}\n", .{
                            try ymlQuote(arena, p.owner), try ymlQuote(arena, p.ip), try ymlQuote(arena, p.host),
                        });
                    }
                }
            },
            .status => {
                try out.print("phase: {s}\n", .{try ymlQuote(arena, s.phase)});
                try out.print("outcome: {s}\n", .{try ymlQuote(arena, s.outcome)});
                if (s.note.len > 0) try out.print("note: {s}\n", .{try ymlQuote(arena, s.note)});
            },
        }
    }
}

const RankRowJson = struct { rank: usize, ip: []const u8, tls_ms: f64, ttfb_ms: f64, mbps: ?f64, colo: []const u8, http: u16, cdn: ?[]const u8 = null };
const BaselineJson = struct { ip: []const u8, tls_ms: f64, ttfb_ms: f64, mbps: ?f64, colo: []const u8, http: u16, cdn: ?[]const u8 = null };
const FailureJson = struct { ip: []const u8, stage: []const u8, reason: []const u8 };
const CdnJson = struct { name: []const u8, count: usize };
const PinJson = struct { owner: []const u8, ip: []const u8, host: []const u8 };

/// Objects only — the array brackets and separators are the Emitter's, so
/// JSON streams one section at a time like every other mode.
fn renderJsonSection(arena: std.mem.Allocator, out: *Io.Writer, sections: []const Section) !void {
    const opts: std.json.Stringify.Options = .{ .emit_null_optional_fields = false };
    for (sections) |s| {
        switch (s.kind) {
            .ranking => {
                const rows = try arena.alloc(RankRowJson, s.rows.len);
                for (s.rows, 0..) |r, j| {
                    rows[j] = .{ .rank = r.rank, .ip = r.ip, .tls_ms = r.tls_ms, .ttfb_ms = r.ttfb_ms, .mbps = if (r.mbps_known) r.mbps else null, .colo = r.colo, .http = r.http, .cdn = if (s.is_domain and r.cdn.len > 0) r.cdn else null };
                }
                try std.json.Stringify.value(.{
                    .kind = "ranking",
                    .preset = s.preset,
                    .source = s.source,
                    .status = if (s.status.len > 0) s.status else @as(?[]const u8, null),
                    .scanned_at = if (s.scanned_at > 0) s.scanned_at else @as(?i64, null),
                    .probed = if (s.probed > 0) s.probed else @as(?usize, null),
                    .resolved = if (s.resolved > 0) s.resolved else @as(?usize, null),
                    .on = if (s.on.len > 0) s.on else @as(?[]const []const u8, null),
                    .baseline = if (s.baseline) |b| BaselineJson{
                        .ip = b.ip,
                        .tls_ms = b.tls_ms,
                        .ttfb_ms = b.ttfb_ms,
                        .mbps = b.mbps,
                        .colo = b.colo,
                        .http = b.http,
                        .cdn = if (b.cdn.len > 0) b.cdn else null,
                    } else @as(?BaselineJson, null),
                    .failures = if (s.failures.len > 0) blk: {
                        const arr = try arena.alloc(FailureJson, s.failures.len);
                        for (s.failures, 0..) |f, j| arr[j] = .{ .ip = f.ip, .stage = f.stage, .reason = f.reason };
                        break :blk arr;
                    } else @as(?[]const FailureJson, null),
                    .cdn = if (s.is_domain) blk: {
                        const arr = try arena.alloc(CdnJson, s.cdns.len);
                        for (s.cdns, 0..) |c, j| arr[j] = .{ .name = c.name, .count = c.count };
                        break :blk arr;
                    } else @as(?[]const CdnJson, null),
                    .aliases = if (s.aliases.len > 0) s.aliases else @as(?[]const []const u8, null),
                    .note = if (s.note.len > 0) s.note else @as(?[]const u8, null),
                    .rows = rows,
                }, opts, out);
            },
            .hosts => {
                const pins = try arena.alloc(PinJson, s.pins.len);
                for (s.pins, 0..) |p, j| pins[j] = .{ .owner = p.owner, .ip = p.ip, .host = p.host };
                try std.json.Stringify.value(.{
                    .kind = "hosts",
                    .phase = s.phase,
                    .outcome = s.outcome,
                    .note = if (s.note.len > 0) s.note else @as(?[]const u8, null),
                    .pins = pins,
                }, opts, out);
            },
            .status => {
                try std.json.Stringify.value(.{
                    .kind = "status",
                    .phase = s.phase,
                    .outcome = s.outcome,
                    .note = if (s.note.len > 0) s.note else @as(?[]const u8, null),
                }, opts, out);
            },
        }
    }
}

fn valueOf(args: []const []const u8, i: *usize) ?[]const u8 {
    i.* += 1;
    if (i.* >= args.len) return null;
    return args[i.*];
}

test "version is semver-shaped" {
    try std.testing.expect(std.mem.indexOfScalar(u8, version, '.') != null);
}

test "bare arguments classify into presets and domains" {
    try std.testing.expectEqual(Positional.preset, classifyPositional("cloudflare", .{}));
    try std.testing.expectEqual(Positional.preset, classifyPositional("cf", .{}));
    try std.testing.expectEqualStrings("cloudflare", cidr.findPreset("cf").?.name);
    try std.testing.expectEqual(Positional.domain, classifyPositional("github.com", .{}));
    try std.testing.expectEqual(Positional.domain, classifyPositional("https://github.com/edwinjhlee/ai", .{}));
    try std.testing.expectEqual(Positional.domain, classifyPositional("http://bunny.net/", .{}));
    try std.testing.expectEqual(Positional.site, classifyPositional("jsdelivr", .{}));
    try std.testing.expectEqual(Positional.invalid, classifyPositional("run", .{}));
    try std.testing.expectEqualStrings("github.com", stripToDomain("github.com/org"));
    try std.testing.expectEqualStrings("github.com", stripToDomain("https://github.com/edwinjhlee"));
}

test "a URL keeps its path, and a known host gets one from the library" {
    // The path is what makes bandwidth measurable: a redirecting or
    // erroring root leaves every candidate at 0.0 Mb/s.
    try std.testing.expectEqualStrings("/", pathOf("github.com"));
    try std.testing.expectEqualStrings("/org/repo", pathOf("github.com/org/repo"));
    try std.testing.expectEqualStrings("/npm/vue@3/dist/vue.global.js", pathOf("https://cdn.jsdelivr.net/npm/vue@3/dist/vue.global.js"));
    try std.testing.expectEqualStrings("/a?b=c", pathOf("http://example.com/a?b=c"));

    // Typed path wins; a bare known host falls back to the library.
    try std.testing.expectEqualStrings("/npm/vue@3/dist/vue.global.js", resolvePath("cdn.jsdelivr.net", "cdn.jsdelivr.net"));
    try std.testing.expectEqualStrings("/other.js", resolvePath("cdn.jsdelivr.net/other.js", "cdn.jsdelivr.net"));
    // An unknown host keeps the root — nothing invented for it.
    try std.testing.expectEqualStrings("/", resolvePath("example.com", "example.com"));
}

test "the service library resolves by name and by host" {
    try std.testing.expectEqualStrings("cdn.jsdelivr.net", sites.find("jsdelivr").?.names[0]);
    try std.testing.expect(sites.find("jsdelivr").?.body);
    try std.testing.expect(sites.find("nope") == null);
    // The measuring path belongs to the service's first name.
    try std.testing.expectEqualStrings("/npm/vue@3/dist/vue.global.js", sites.findByHost("cdn.jsdelivr.net").?.path);
    // A service is reached by several names, and the other ones are found
    // by name — that is how one site becomes several hosts entries.
    try std.testing.expectEqualStrings("github", sites.findByName("codeload.github.com").?.name);
    try std.testing.expectEqual(@as(usize, 3), sites.find("github").?.names.len);
    try std.testing.expectEqual(@as(usize, 3), sites.find("hf").?.names.len);
}

test "a group name expands to its presets" {
    try std.testing.expect(cidr.isGroup("cdn"));
    try std.testing.expect(cidr.isGroup("code"));
    try std.testing.expect(!cidr.isGroup("cloudflare"));

    const cdn = try parseOk(&.{ "spinip", "check", "cdn" });
    try std.testing.expectEqual(@as(usize, 8), cdn.n_presets);
    try std.testing.expectEqualStrings("cloudflare", cdn.presets[0]);

    const code = try parseOk(&.{ "spinip", "check", "code" });
    try std.testing.expectEqual(@as(usize, 1), code.n_presets);
    try std.testing.expectEqualStrings("github", code.presets[0]);

    // `cloud` exists but has no member that clears the admission bar yet.
    try parseReject(testing.allocator, &.{ "spinip", "check", "cloud" }, "has no presets yet");
}

test "test takes a URL, a site name, and site lists the library" {
    const url = try parseOk(&.{ "spinip", "test", "cdn.jsdelivr.net/npm/vue@3/dist/vue.global.js" });
    try std.testing.expectEqualStrings("cdn.jsdelivr.net", url.domains[0]);
    try std.testing.expectEqualStrings("/npm/vue@3/dist/vue.global.js", url.paths[0]);

    const named = try parseOk(&.{ "spinip", "test", "jsdelivr" });
    try std.testing.expectEqualStrings("cdn.jsdelivr.net", named.domains[0]);
    try std.testing.expectEqualStrings("/npm/vue@3/dist/vue.global.js", named.paths[0]);

    // A host the provider table knows gets that provider's path, so the
    // download carries bytes instead of an error page.
    const bare = try parseOk(&.{ "spinip", "test", "github.com" });
    try std.testing.expectEqualStrings("/spinip/spinip", bare.paths[0]);

    const list = try parseOk(&.{ "spinip", "site" });
    try std.testing.expectEqual(Action.site, list.action);
}

fn parseOk(args: []const []const u8) !Parsed {
    return parseOkCfg(args, .{});
}

fn parseOkCfg(args: []const []const u8, cfg: config.Config) !Parsed {
    var discard_buf: [256]u8 = undefined;
    var discarding: std.Io.Writer.Discarding = .init(&discard_buf);
    return parseArgs(args, &discarding.writer, cfg);
}

fn parseReject(allocator: std.mem.Allocator, args: []const []const u8, needle: []const u8) !void {
    var buf: std.Io.Writer.Allocating = .init(allocator);
    defer buf.deinit();
    const p = try parseArgs(args, &buf.writer, .{});
    try std.testing.expect(!p.ok);
    try std.testing.expect(std.mem.indexOf(u8, buf.written(), needle) != null);
}

test "no verb is info; --force promotes it to a live check" {
    const p0 = try parseOk(&.{"spinip"});
    try std.testing.expect(p0.ok);
    try std.testing.expectEqual(Action.info, p0.action);
    try std.testing.expect(!p0.force);

    const p1 = try parseOk(&.{ "spinip", "--force" });
    try std.testing.expect(p1.ok);
    try std.testing.expectEqual(Action.check, p1.action);

    const p2 = try parseOk(&.{ "spinip", "--force", "cloudflare" });
    try std.testing.expectEqual(Action.check, p2.action);
    try std.testing.expectEqual(@as(usize, 1), p2.n_presets);
    try std.testing.expectEqualStrings("cloudflare", p2.presets[0]);

    const p3 = try parseOk(&.{ "spinip", "--force", "afd" });
    try std.testing.expectEqualStrings("frontdoor", p3.presets[0]);

    const p4 = try parseOk(&.{ "spinip", "--dry-run" });
    try std.testing.expectEqual(Action.check, p4.action);
}

test "an explicit verb keeps its meaning next to --force" {
    const p1 = try parseOk(&.{ "spinip", "info", "--force" });
    try std.testing.expectEqual(Action.info, p1.action);
    try std.testing.expect(p1.force);

    const p2 = try parseOk(&.{ "spinip", "clean", "--force" });
    try std.testing.expectEqual(Action.clean, p2.action);

    const p3 = try parseOk(&.{ "spinip", "host" });
    try std.testing.expectEqual(Action.host, p3.action);
}

test "a bare domain routes into the speedtest; apply pins a hostname" {
    const p1 = try parseOk(&.{ "spinip", "github.com" });
    try std.testing.expectEqual(Action.speedtest, p1.action);
    try std.testing.expectEqual(@as(usize, 1), p1.n_domains);

    const p2 = try parseOk(&.{ "spinip", "test", "github.com", "https://hf.co/x" });
    try std.testing.expectEqual(Action.speedtest, p2.action);
    try std.testing.expectEqual(@as(usize, 2), p2.n_domains);
    try std.testing.expectEqualStrings("hf.co", p2.domains[1]);

    // apply pins a name, so a hostname is what it takes; a provider is
    // not a name it can write.
    const p3 = try parseOk(&.{ "spinip", "apply", "github.com" });
    try std.testing.expectEqual(Action.apply, p3.action);
    try std.testing.expectEqual(@as(usize, 1), p3.n_domains);
    try std.testing.expectEqualStrings("github.com", p3.domains[0]);

    // A provider name is an alias for the names the domain table gives it.
    const p4 = try parseOk(&.{ "spinip", "apply", "cloudflare" });
    try std.testing.expectEqual(Action.apply, p4.action);
    try std.testing.expectEqual(@as(usize, 1), p4.n_presets);
    try std.testing.expectEqualStrings("cloudflare", p4.presets[0]);

    try parseReject(std.testing.allocator, &.{ "spinip", "apply", "nonsense" }, "neither a preset");
}

test "a page's hostnames are pulled out of it" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const html =
        \\<a href="https://cdn.example.net/app.js">x</a>
        \\<img src="//img.example.org/logo.png">
        \\<script src="/local.js"></script>
        \\<p>schema.org and www.w3.org</p>
    ;
    const hosts = try extractHosts(arena, html);
    // Only the absolute and protocol-relative ones: a bare "schema.org"
    // in the text is not a host the site loads from.
    try std.testing.expectEqual(@as(usize, 2), hosts.len);
    try std.testing.expectEqualStrings("cdn.example.net", hosts[0]);
    try std.testing.expectEqualStrings("img.example.org", hosts[1]);
}

test "verbs, presets and flags parse together" {
    const p1 = try parseOk(&.{ "spinip", "service", "stop" });
    try std.testing.expectEqual(Action.service, p1.action);
    try std.testing.expectEqual(service.Command.stop, p1.service_cmd);

    const p2 = try parseOk(&.{ "spinip", "check", "cf", "--preset", "fastly", "--concurrency", "64", "--json" });
    try std.testing.expectEqual(Action.check, p2.action);
    try std.testing.expectEqual(@as(usize, 2), p2.n_presets);
    try std.testing.expectEqualStrings("cloudflare", p2.presets[0]);
    try std.testing.expectEqualStrings("fastly", p2.presets[1]);
    try std.testing.expectEqual(@as(u16, 64), p2.concurrency);
    try std.testing.expectEqual(Mode.json, p2.mode_flag.?);

    const p3 = try parseOk(&.{ "spinip", "-V", "--no-cache", "cloudflare", "cloudflare" });
    try std.testing.expectEqual(Verbosity.full, p3.verbosity);
    try std.testing.expect(p3.no_cache);
    try std.testing.expectEqual(@as(usize, 1), p3.n_presets);
}

test "malformed command lines are rejected with a reason" {
    const a = std.testing.allocator;
    try parseReject(a, &.{ "spinip", "--tsv", "--json" }, "conflicts with an earlier output flag");
    try parseReject(a, &.{ "spinip", "test" }, "test needs at least one domain");
    try parseReject(a, &.{ "spinip", "service", "explode" }, "unknown service command");
    try parseReject(a, &.{ "spinip", "--preset" }, "missing value for --preset");
    try parseReject(a, &.{ "spinip", "--preset", "akamai" }, "unknown preset 'akamai'");
    try parseReject(a, &.{ "spinip", "--concurrency", "fast" }, "expects a number");
    try parseReject(a, &.{ "spinip", "--wat" }, "unknown option");
    try parseReject(a, &.{ "spinip", "run" }, "neither a preset");
}

test "--lite and --prefer parse, and refuse the wrong homes" {
    const p1 = try parseOk(&.{ "spinip", "test", "cdn.jsdelivr.net", "--lite" });
    try std.testing.expect(p1.lite);

    const p2 = try parseOk(&.{ "spinip", "test", "cdn.jsdelivr.net", "--prefer", "cf" });
    try std.testing.expectEqualStrings("cloudflare", p2.prefer.?);
    try std.testing.expect(!p2.lite);

    const a = std.testing.allocator;
    try parseReject(a, &.{ "spinip", "check", "cloudflare", "--prefer", "fastly" }, "a named preset is already one provider");
    try parseReject(a, &.{ "spinip", "--prefer", "cloudflare" }, "applies to domain tests");
    try parseReject(a, &.{ "spinip", "test", "cdn.jsdelivr.net", "--prefer", "akamai" }, "unknown provider 'akamai'");
    try parseReject(a, &.{ "spinip", "--prefer" }, "missing value for --prefer");
}

const testing = std.testing;

test "renderers agree on the section structure" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const sections = [_]Section{
        .{ .kind = .ranking, .preset = "example.com", .source = "cache", .status = "ok", .scanned_at = 1766100000, .rows = &.{
            .{ .rank = 1, .ip = "104.18.39.127", .tls_ms = 125.3, .ttfb_ms = 131, .mbps = 11.8, .colo = "SIN", .http = 200, .cdn = "cloudflare" },
        }, .baseline = .{ .ip = "172.64.35.99", .tls_ms = 180.2, .ttfb_ms = 190.0, .mbps = 6.4, .colo = "SIN", .http = 200 }, .failures = &.{
            .{ .ip = "23.111.9.5", .stage = "tls", .reason = "refused: cert is for cdn.example.net (SNI mismatch)" },
        }, .cdns = &.{
            .{ .name = "cloudflare", .count = 1 },
        }, .is_domain = true, .resolved = 3, .probed = 2, .on = &.{ "fastly", "cloudflare" }, .aliases = &.{"example.com.cdn.cloudflare.net"} },
        .{ .kind = .hosts, .phase = "hosts", .outcome = "written", .pins = &.{
            .{ .owner = "cloudflare", .ip = "104.18.39.127", .host = "speed.cloudflare.com" },
        } },
        .{ .kind = .status, .phase = "check", .outcome = "untouched" },
    };

    {
        var buf: std.Io.Writer.Allocating = .init(testing.allocator);
        defer buf.deinit();
        var em = Emitter{ .mode = .tsv, .verbosity = .quiet, .arena = arena, .out = &buf.writer, .now = 0 };
        for (sections) |s| try em.emit(s);
        try em.done();
        const text = buf.written();
        try testing.expect(std.mem.startsWith(u8, text, "preset\ttop1\ttop2\ttop3\tdns\ton\tstatus\n"));
        try testing.expect(std.mem.indexOf(u8, text, "example.com\t104.18.39.127\t\t\t172.64.35.99\tfastly,cloudflare\tok\n") != null);
        try testing.expect(std.mem.indexOf(u8, text, "phase: hosts\noutcome: written\n---\nowner\tip\thost\ncloudflare\t104.18.39.127\tspeed.cloudflare.com\n") != null);
        try testing.expect(std.mem.endsWith(u8, text, "---\nphase: check\noutcome: untouched\n---\n"));
    }

    {
        var buf: std.Io.Writer.Allocating = .init(testing.allocator);
        defer buf.deinit();
        try renderYml(arena, &buf.writer, &sections);
        const text = buf.written();
        try testing.expect(std.mem.indexOf(u8, text, "---\nkind: ranking\npreset: \"example.com\"\nsource: \"cache\"\nstatus: \"ok\"\nscanned_at: 1766100000\n") != null);
        try testing.expect(std.mem.indexOf(u8, text, "resolved: 3\n") != null);
        try testing.expect(std.mem.indexOf(u8, text, "on: [\"fastly\", \"cloudflare\"]\n") != null);
        try testing.expect(std.mem.indexOf(u8, text, "baseline: { ip: \"172.64.35.99\", tls_ms: 180.20, ttfb_ms: 190.00, mbps: 6.40, colo: \"SIN\", http: 200 }\n") != null);
        try testing.expect(std.mem.indexOf(u8, text, "failures:\n  - { ip: \"23.111.9.5\", stage: \"tls\", reason: \"refused: cert is for cdn.example.net (SNI mismatch)\" }\n") != null);
        try testing.expect(std.mem.indexOf(u8, text, "cdn: [{ name: \"cloudflare\", count: 1 }]\n") != null);
        try testing.expect(std.mem.indexOf(u8, text, "aliases: [\"example.com.cdn.cloudflare.net\"]\n") != null);
        try testing.expect(std.mem.indexOf(u8, text, "  - { rank: 1, ip: \"104.18.39.127\", tls_ms: 125.30, ttfb_ms: 131.00, mbps: 11.80, colo: \"SIN\", http: 200, cdn: \"cloudflare\" }\n") != null);
        try testing.expect(std.mem.indexOf(u8, text, "  - { owner: \"cloudflare\", ip: \"104.18.39.127\", host: \"speed.cloudflare.com\" }\n") != null);
        try testing.expect(std.mem.indexOf(u8, text, "phase: \"check\"\noutcome: \"untouched\"\n") != null);
    }

    {
        var buf: std.Io.Writer.Allocating = .init(testing.allocator);
        defer buf.deinit();
        var em = Emitter{ .mode = .json, .verbosity = .quiet, .arena = arena, .out = &buf.writer, .now = 0 };
        for (sections) |s| try em.emit(s);
        try em.done();
        const text = buf.written();
        try testing.expect(std.mem.startsWith(u8, text, "[{"));
        try testing.expect(std.mem.endsWith(u8, text, "}]\n"));
        try testing.expect(std.mem.indexOf(u8, text, "\"preset\":\"example.com\"") != null);
        try testing.expect(std.mem.indexOf(u8, text, "\"resolved\":3") != null);
        try testing.expect(std.mem.indexOf(u8, text, "\"on\":[\"fastly\",\"cloudflare\"]") != null);
        try testing.expect(std.mem.indexOf(u8, text, "\"baseline\":{\"ip\":\"172.64.35.99\",\"tls_ms\":180.2") != null);
        try testing.expect(std.mem.indexOf(u8, text, "\"failures\":[{\"ip\":\"23.111.9.5\",\"stage\":\"tls\",\"reason\":\"refused: cert is for cdn.example.net (SNI mismatch)\"}]") != null);
        try testing.expect(std.mem.indexOf(u8, text, "\"cdn\":[{\"name\":\"cloudflare\",\"count\":1}]") != null);
        try testing.expect(std.mem.indexOf(u8, text, "\"aliases\":[\"example.com.cdn.cloudflare.net\"]") != null);
        try testing.expect(std.mem.indexOf(u8, text, "\"colo\":\"SIN\",\"http\":200,\"cdn\":\"cloudflare\"") != null);
        try testing.expect(std.mem.indexOf(u8, text, "\"phase\":\"hosts\",\"outcome\":\"written\"") != null);
        try testing.expect(std.mem.indexOf(u8, text, "\"phase\":\"check\",\"outcome\":\"untouched\"") != null);
    }

    {
        var buf: std.Io.Writer.Allocating = .init(testing.allocator);
        defer buf.deinit();
        var em = Emitter{ .mode = .tty, .verbosity = .quiet, .arena = arena, .out = &buf.writer, .now = 1766100100 };
        for (sections) |s| try em.emit(s);
        try em.done();
        const text = buf.written();
        // The tree's columns are separated by a tab: the emoji are one or two
        // columns wide depending on the terminal, and only the terminal
        // knows which.
        try testing.expect(std.mem.indexOf(u8, text, "├─ \x1b[32m\x1b[1m⚡ best\x1b[0m\t104.18.39.127") != null);
        try testing.expect(std.mem.indexOf(u8, text, "└─ \x1b[2m🌐 dns\t172.64.35.99") != null);
        try testing.expect(std.mem.indexOf(u8, text, "⚡ best vs dns default") != null);
        try testing.expect(std.mem.indexOf(u8, text, "-V for the full table") == null);
    }

    {
        var buf: std.Io.Writer.Allocating = .init(testing.allocator);
        defer buf.deinit();
        var em = Emitter{ .mode = .tty, .verbosity = .normal, .arena = arena, .out = &buf.writer, .now = 1766100100 };
        for (sections) |s| try em.emit(s);
        try em.done();
        const text = buf.written();
        try testing.expect(std.mem.indexOf(u8, text, "ttfb ms") != null);
        try testing.expect(std.mem.indexOf(u8, text, "dns 172.64.35.99") != null);
        try testing.expect(std.mem.indexOf(u8, text, "├─") == null);
    }
}

test {
    _ = @import("atomic.zig");
    _ = @import("cache.zig");
    _ = @import("cidr.zig");
    _ = @import("doh.zig");
    _ = @import("flush.zig");
    _ = @import("prober.zig");
    _ = @import("service.zig");
}
