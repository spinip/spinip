const std = @import("std");
const Io = std.Io;

// One privileged step per command: the CLI stays unprivileged, and every
// root-owned change (the hosts swap, the service install/removal) is a
// single auditable `sh -c` script with no user-controlled arguments —
// paths are generated here and single-quoted.
//
// Two failures are told apart, because they need different answers:
// `EscalationFailed` means the privileged step never started (no sudo
// binary, or sudo refused); `CommandFailed` means it ran and said no.
// The child's own stderr is shown, so "systemctl: not found" reaches the
// reader instead of being swallowed behind a bare error name.

pub const Failure = error{
    /// The privilege step never started: sudo is missing or not executable.
    EscalationFailed,
    /// The privileged command ran and exited non-zero.
    CommandFailed,
};

pub fn isRoot() bool {
    return std.c.getuid() == 0;
}

pub const sudo_exe = "sudo";

/// The argv a privileged step runs under. Root has nothing to escalate to
/// — containers and CI runners have no sudo at all — so the script goes
/// straight to /bin/sh. Split out so the choice is testable without a
/// machine.
pub fn argvFor(script: []const u8, as_root: bool) []const []const u8 {
    return argvForExe(script, as_root, sudo_exe);
}

pub fn argvForExe(script: []const u8, as_root: bool, exe: []const u8) []const []const u8 {
    return if (as_root)
        &.{ "/bin/sh", "-c", script }
    else
        &.{ exe, "/bin/sh", "-c", script };
}

pub fn run(io: Io, arena: std.mem.Allocator, script: []const u8, stdin_content: ?[]const u8) !void {
    if (comptime @import("builtin").os.tag == .windows) return error.Unsupported;
    const as_root = isRoot();
    if (stdin_content) |content| return runWithStdin(io, script, content, as_root);
    return runCaptured(io, arena, script, as_root, sudo_exe);
}

/// No stdin: capture both streams so a failure can be reported with the
/// command's own diagnosis instead of a bare error name.
fn runCaptured(io: Io, arena: std.mem.Allocator, script: []const u8, as_root: bool, exe: []const u8) !void {
    const result = std.process.run(arena, io, .{ .argv = argvForExe(script, as_root, exe) }) catch |err| switch (err) {
        error.FileNotFound => return error.EscalationFailed,
        else => return err,
    };
    if (result.term.success()) return;
    if (result.stderr.len > 0) std.debug.print("{s}", .{result.stderr});
    if (result.stdout.len > 0) std.debug.print("{s}", .{result.stdout});
    return error.CommandFailed;
}

/// With stdin: the hosts swap pipes its new content in. The child writes
/// nothing to stdout here, so both streams are inherited — the reader sees
/// the shell's own complaint live, and no pipe can fill up and stall.
fn runWithStdin(io: Io, script: []const u8, content: []const u8, as_root: bool) !void {
    var child = try std.process.spawn(io, .{
        .argv = argvFor(script, as_root),
        .stdin = .pipe,
        .stdout = .inherit,
        .stderr = .inherit,
    });
    defer child.kill(io);

    // A refused sudo closes the pipe early; the wait below reports it.
    child.stdin.?.writeStreamingAll(io, content) catch |err| switch (err) {
        error.BrokenPipe => {},
        else => return err,
    };
    child.stdin.?.close(io);
    child.stdin = null;

    const term = try child.wait(io);
    if (!term.success()) return error.CommandFailed;
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

test "root runs the script directly, everyone else goes through sudo" {
    const as_root = argvFor("true", true);
    try testing.expectEqualStrings("/bin/sh", as_root[0]);
    try testing.expectEqualStrings("-c", as_root[1]);
    try testing.expectEqualStrings("true", as_root[2]);
    try testing.expectEqual(@as(usize, 3), as_root.len);

    const as_user = argvFor("true", false);
    try testing.expectEqualStrings("sudo", as_user[0]);
    try testing.expectEqualStrings("/bin/sh", as_user[1]);
    try testing.expectEqualStrings("-c", as_user[2]);
    try testing.expectEqualStrings("true", as_user[3]);
    try testing.expectEqual(@as(usize, 4), as_user.len);
}

test "a failing privileged script reports CommandFailed, not a sudo problem" {
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Root runs the script as-is, so a failing script is the script's own
    // failure — not an escalation failure.
    try testing.expectError(
        error.CommandFailed,
        runCaptured(io, arena, "exit 3", true, sudo_exe),
    );
}

test "a missing sudo binary is an escalation failure" {
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Nothing named this exists on any PATH, so the spawn itself fails.
    try testing.expectError(
        error.EscalationFailed,
        runCaptured(io, arena, "true", false, "spinip-no-such-sudo"),
    );
}
