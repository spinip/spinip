const std = @import("std");
const Io = std.Io;

const sudo = @import("sudo.zig");

// `spinip service start|stop|restart` — periodic re-verification of the
// pins, scheduled by the platform's service manager (launchd daemon on
// macOS, system timer on Linux, scheduled task on Windows). spinip itself
// stays run-to-exit; only the schedule is resident, and it belongs to the
// service manager. The job runs as root so the 6 a.m. hosts write needs no
// interactive password; installing and removing the job costs one sudo.

pub const interval_secs: u32 = 6 * 60 * 60;

pub const Command = enum { start, stop, restart };

pub fn run(io: Io, arena: std.mem.Allocator, cmd: Command, home: ?[]const u8, out: *Io.Writer) !void {
    switch (@import("builtin").os.tag) {
        .macos => try macos(io, arena, cmd, home, out),
        .linux => try linux(io, arena, cmd, home, out),
        .windows => try windows(io, arena, cmd, out),
        else => {
            std.debug.print("spinip: service management is not supported on this platform\n", .{});
            std.process.exit(1);
        },
    }
}

/// What went wrong, in words a reader can act on.
pub fn explain(err: anyerror) []const u8 {
    return switch (err) {
        error.EscalationFailed => "the privileged step could not start — is sudo installed?",
        error.CommandFailed => "the privileged command failed",
        error.Unsupported => "not supported on this platform",
        else => @errorName(err),
    };
}

// ---------------------------------------------------------------- macOS

const label = "com.spinip.spinip";
const plist_dst = "/Library/LaunchDaemons/com.spinip.spinip.plist";
const log_path = "/var/log/spinip.log";

fn macos(io: Io, arena: std.mem.Allocator, cmd: Command, home: ?[]const u8, out: *Io.Writer) !void {
    switch (cmd) {
        .start => try macosStart(io, arena, home, out),
        .stop => try macosStop(io, arena, out),
        .restart => {
            try macosStop(io, arena, out);
            try macosStart(io, arena, home, out);
        },
    }
}

fn renderPlist(allocator: std.mem.Allocator, exe: []const u8, home: []const u8) ![]u8 {
    return std.fmt.allocPrint(allocator,
        \\<?xml version="1.0" encoding="UTF-8"?>
        \\<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        \\<plist version="1.0">
        \\<dict>
        \\    <key>Label</key>
        \\    <string>{s}</string>
        \\    <key>ProgramArguments</key>
        \\    <array>
        \\        <string>{s}</string>
        \\        <string>apply</string>
        \\    </array>
        \\    <key>EnvironmentVariables</key>
        \\    <dict>
        \\        <key>HOME</key>
        \\        <string>{s}</string>
        \\    </dict>
        \\    <key>RunAtLoad</key>
        \\    <true/>
        \\    <key>StartInterval</key>
        \\    <integer>{d}</integer>
        \\    <key>StandardOutPath</key>
        \\    <string>{s}</string>
        \\    <key>StandardErrorPath</key>
        \\    <string>{s}</string>
        \\</dict>
        \\</plist>
    , .{ label, exe, home, interval_secs, log_path, log_path });
}

fn macosStart(io: Io, arena: std.mem.Allocator, home: ?[]const u8, out: *Io.Writer) !void {
    const h = home orelse {
        std.debug.print("spinip: $HOME is not set; cannot stage the service definition\n", .{});
        std.process.exit(1);
    };
    const exe = try std.process.executablePathAlloc(io, arena);
    const plist = try renderPlist(arena, exe, h);

    var home_dir = try Io.Dir.openDirAbsolute(io, h, .{});
    defer home_dir.close(io);
    var af = try home_dir.createFileAtomic(io, ".local/cache/spinip/service.plist", .{ .make_path = true, .replace = true });
    defer af.deinit(io);
    try af.file.writeStreamingAll(io, plist);
    try af.replace(io);

    const staged = try std.fmt.allocPrint(arena, "{s}/.local/cache/spinip/service.plist", .{h});
    const script = try std.fmt.allocPrint(
        arena,
        "cp '{s}' '{s}' && chmod 644 '{s}' && chown root:wheel '{s}' && (launchctl bootout system/{s} 2>/dev/null || true) && launchctl bootstrap system '{s}'",
        .{ staged, plist_dst, plist_dst, plist_dst, label, plist_dst },
    );
    try sudo.run(io, arena, script, null);
    try out.print("[service] launchd daemon installed: {s} every {d} h, RunAtLoad verifies now (log: {s})\n", .{ label, interval_secs / 3600, log_path });
}

fn macosStop(io: Io, arena: std.mem.Allocator, out: *Io.Writer) !void {
    const script = try std.fmt.allocPrint(
        arena,
        "(launchctl bootout system/{s} 2>/dev/null || true) && rm -f '{s}'",
        .{ label, plist_dst },
    );
    try sudo.run(io, arena, script, null);
    try out.print("[service] launchd daemon removed\n", .{});
}

// ---------------------------------------------------------------- Linux

fn renderServiceUnit(allocator: std.mem.Allocator, exe: []const u8, home: []const u8) ![]u8 {
    return std.fmt.allocPrint(allocator,
        \\[Unit]
        \\Description=spinip periodic edge re-pin
        \\
        \\[Service]
        \\Type=oneshot
        \\ExecStart={s} apply
        \\Environment=HOME={s}
        \\
    , .{ exe, home });
}

fn renderTimerUnit(allocator: std.mem.Allocator, interval: u32) ![]u8 {
    return std.fmt.allocPrint(allocator,
        \\[Unit]
        \\Description=run spinip periodically
        \\
        \\[Timer]
        \\OnBootSec=5min
        \\OnUnitActiveSec={d}s
        \\Persistent=true
        \\
        \\[Install]
        \\WantedBy=timers.target
        \\
    , .{interval});
}

fn linux(io: Io, arena: std.mem.Allocator, cmd: Command, home: ?[]const u8, out: *Io.Writer) !void {
    switch (cmd) {
        .start => try linuxStart(io, arena, home, out),
        .stop => try linuxStop(io, arena, out),
        .restart => {
            try linuxStop(io, arena, out);
            try linuxStart(io, arena, home, out);
        },
    }
}

/// True when systemd is the running init on this machine.
fn systemdRunning(io: Io) bool {
    var dir = Io.Dir.openDirAbsolute(io, "/run/systemd", .{}) catch return false;
    defer dir.close(io);
    dir.access(io, "system", .{}) catch return false;
    return true;
}

fn linuxStart(io: Io, arena: std.mem.Allocator, home: ?[]const u8, out: *Io.Writer) !void {
    // systemd is the only scheduler on Linux. A container whose PID 1 is
    // not systemd has nothing to schedule into — say that plainly instead
    // of letting "systemctl: not found" surface as a bare failure.
    if (!systemdRunning(io)) {
        std.debug.print("spinip: systemd is not running here, so the timer cannot be installed\n", .{});
        std.process.exit(1);
    }
    const h = home orelse {
        std.debug.print("spinip: $HOME is not set; cannot stage the service definition\n", .{});
        std.process.exit(1);
    };
    const exe = try std.process.executablePathAlloc(io, arena);
    const service_unit = try renderServiceUnit(arena, exe, h);
    const timer_unit = try renderTimerUnit(arena, interval_secs);

    var home_dir = try Io.Dir.openDirAbsolute(io, h, .{});
    defer home_dir.close(io);
    var svc = try home_dir.createFileAtomic(io, ".local/cache/spinip/spinip.service", .{ .make_path = true, .replace = true });
    defer svc.deinit(io);
    try svc.file.writeStreamingAll(io, service_unit);
    try svc.replace(io);
    var tim = try home_dir.createFileAtomic(io, ".local/cache/spinip/spinip.timer", .{ .make_path = true, .replace = true });
    defer tim.deinit(io);
    try tim.file.writeStreamingAll(io, timer_unit);
    try tim.replace(io);

    const script = try std.fmt.allocPrint(
        arena,
        "cp '{s}/.local/cache/spinip/spinip.service' /etc/systemd/system/spinip.service && cp '{s}/.local/cache/spinip/spinip.timer' /etc/systemd/system/spinip.timer && systemctl daemon-reload && systemctl enable --now spinip.timer",
        .{ h, h },
    );
    try sudo.run(io, arena, script, null);
    try out.print("[service] systemd timer installed: spinip.timer every {d} h (journal: journalctl -t spinip)\n", .{interval_secs / 3600});
}

fn linuxStop(io: Io, arena: std.mem.Allocator, out: *Io.Writer) !void {    const script =
        "(systemctl disable --now spinip.timer 2>/dev/null || true); rm -f /etc/systemd/system/spinip.timer /etc/systemd/system/spinip.service; systemctl daemon-reload";
    try sudo.run(io, arena, script, null);
    try out.print("[service] systemd timer removed\n", .{});
}

// ---------------------------------------------------------------- Windows

fn windows(io: Io, arena: std.mem.Allocator, cmd: Command, out: *Io.Writer) !void {
    const exe = try std.process.executablePathAlloc(io, arena);
    const task = "spinip";
    const start_argv = [_][]const u8{
        "schtasks", "/Create", "/F", "/TN", task, "/RL", "HIGHEST", "/RU", "SYSTEM",
        "/SC",     "HOURLY",  "/MO", "6",     "/TR", try std.fmt.allocPrint(arena, "\"{s}\" apply", .{exe}),
    };
    const end_argv = [_][]const u8{ "schtasks", "/End", "/TN", task };
    const delete_argv = [_][]const u8{ "schtasks", "/Delete", "/F", "/TN", task };
    const run_argv = [_][]const u8{ "schtasks", "/Run", "/TN", task };

    switch (cmd) {
        .start => {
            const r = std.process.run(arena, io, .{ .argv = &start_argv }) catch |err| {
                std.debug.print("spinip: schtasks failed: {s} (service start needs an elevated shell)\n", .{@errorName(err)});
                std.process.exit(1);
            };
            if (!r.term.success()) {
                std.debug.print("spinip: schtasks refused (service start needs an elevated shell)\n", .{});
                std.process.exit(1);
            }
            _ = std.process.run(arena, io, .{ .argv = &run_argv }) catch {};
            try out.print("[service] scheduled task installed: {s} every {d} h\n", .{ task, 6 });
        },
        .stop => {
            _ = std.process.run(arena, io, .{ .argv = &end_argv }) catch {};
            const r = std.process.run(arena, io, .{ .argv = &delete_argv }) catch |err| {
                std.debug.print("spinip: schtasks failed: {s}\n", .{@errorName(err)});
                std.process.exit(1);
            };
            if (!r.term.success()) {
                std.debug.print("spinip: schtasks refused (service stop needs an elevated shell)\n", .{});
                std.process.exit(1);
            }
            try out.print("[service] scheduled task removed\n", .{});
        },
        .restart => {
            try windows(io, arena, .stop, out);
            try windows(io, arena, .start, out);
        },
    }
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

test "launchd plist carries the run verb, interval, and paths" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const plist = try renderPlist(arena, "/usr/local/bin/spinip", "/Users/alice");
    for ([_][]const u8{
        "<string>/usr/local/bin/spinip</string>",
        "<string>apply</string>",
        "<string>/Users/alice</string>",
        "<integer>21600</integer>",
        "<key>RunAtLoad</key>",
        "/var/log/spinip.log",
    }) |needle| try testing.expect(std.mem.indexOf(u8, plist, needle) != null);
}

test "systemd units carry the run verb and interval" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const svc = try renderServiceUnit(arena, "/usr/local/bin/spinip", "/home/alice");
    try testing.expect(std.mem.indexOf(u8, svc, "ExecStart=/usr/local/bin/spinip apply") != null);
    try testing.expect(std.mem.indexOf(u8, svc, "Environment=HOME=/home/alice") != null);

    const tim = try renderTimerUnit(arena, interval_secs);
    try testing.expect(std.mem.indexOf(u8, tim, "OnUnitActiveSec=21600s") != null);
    try testing.expect(std.mem.indexOf(u8, tim, "Persistent=true") != null);
}
