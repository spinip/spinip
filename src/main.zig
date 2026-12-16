const std = @import("std");
const Io = std.Io;

const version = "0.1.0";

const usage =
    \\spinip — speed-pin the fastest edge IPs to your /etc/hosts
    \\
    \\Usage:
    \\  spinip [options] <domain>...
    \\  spinip clean                   remove the spinip block from /etc/hosts
    \\
    \\Options:
    \\  -h, --help                     show this help
    \\  -V, --version                  print version
    \\      --dry-run                  probe and print the ranking; don't write /etc/hosts
    \\      --force                    rescan even if current pins look healthy
    \\      --check                    health-check current pins only (0.5 s)
    \\      --preset <name>            built-in CIDR set: cloudflare | fastly | cloudfront
    \\      --config <path>            provider config (spinip.json)
    \\      --concurrency <n>          max parallel probes (default 128)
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
            if (n_domains == 0 and preset == null and config == null) {
                std.debug.print("{s}", .{usage});
                std.process.exit(2);
            }
            // TODO(M1): probe funnel — L1 TCP, L2 TLS/SNI, L3 HTTP throughput.
            try out.print(
                "spinip {s}: probe engine not implemented yet (Milestone 1) — {d} domain(s), dry-run={}, force={}, check={}, concurrency={d}\n",
                .{ version, n_domains, dry_run, force, check, concurrency },
            );
        },
    }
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
