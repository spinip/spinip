const std = @import("std");
const Io = std.Io;

// One sudo invocation per privileged step: the CLI stays unprivileged, and
// every root-owned change (the hosts swap, the service install/removal) is
// a single auditable `sh -c` script with no user-controlled arguments —
// paths are generated here and single-quoted.

pub fn run(io: Io, script: []const u8, stdin_content: ?[]const u8) !void {
    if (comptime @import("builtin").os.tag == .windows) return error.Unsupported;

    // Root (containers, CI) has nothing to escalate — and may not even have
    // sudo installed.
    const as_root = std.c.getuid() == 0;

    var child = try std.process.spawn(io, .{
        .argv = if (as_root) &.{ "/bin/sh", "-c", script } else &.{ "sudo", "/bin/sh", "-c", script },
        .stdin = if (stdin_content != null) .pipe else .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
    });
    defer child.kill(io);

    if (stdin_content) |content| {
        // A refused sudo closes the pipe early; the wait below reports it.
        child.stdin.?.writeStreamingAll(io, content) catch |err| switch (err) {
            error.BrokenPipe => {},
            else => return err,
        };
        child.stdin.?.close(io);
        child.stdin = null;
    }
    const term = try child.wait(io);
    if (!term.success()) return error.SudoFailed;
}
