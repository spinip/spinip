const std = @import("std");
const Io = std.Io;

// Post-write DNS cache flush. hosts(5) edits are not always picked up
// immediately: macOS in particular keeps serving cached answers until
// mDNSResponder is signaled. Best effort — a failed command is skipped
// silently, worst case the old answer lives until its TTL expires.

/// Runs the platform's cache-flush commands; returns true when at least one
/// succeeded.
pub fn flush(io: Io, allocator: std.mem.Allocator) bool {
    const commands: []const []const []const u8 = switch (@import("builtin").os.tag) {
        .macos => &.{
            &.{ "dscacheutil", "-flushcache" },
            &.{ "killall", "-HUP", "mDNSResponder" },
        },
        .linux => &.{
            &.{ "resolvectl", "flush-caches" },
            &.{ "systemd-resolve", "--flush-caches" }, // pre-247 name; absent on current systems
        },
        .windows => &.{
            &.{ "ipconfig", "/flushdns" },
        },
        else => &.{},
    };
    var any = false;
    for (commands) |argv| {
        const result = std.process.run(allocator, io, .{
            .argv = argv,
            .stdout_limit = .limited(16 << 10),
            .stderr_limit = .limited(16 << 10),
        }) catch continue;
        if (result.term.success()) any = true;
    }
    return any;
}
