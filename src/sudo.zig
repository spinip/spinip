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

pub fn run(io: Io, arena: std.mem.Allocator, script: []const u8) !void {
    if (comptime @import("builtin").os.tag == .windows) return error.Unsupported;
    return runCaptured(io, arena, script, isRoot(), sudo_exe);
}

/// No stdin: the child's stdout is dropped (a privileged step's chatter
/// must not land in spinip's machine output) and its stderr is inherited,
/// so the reader sees the command's own diagnosis — "systemctl: not
/// found" — as it happens, not swallowed behind an error name.
///
/// Nothing is piped: a pipe the parent never drains is a pipe the child
/// can fill and stall on.
fn runCaptured(io: Io, arena: std.mem.Allocator, script: []const u8, as_root: bool, exe: []const u8) !void {
    _ = arena;
    var child = std.process.spawn(io, .{
        .argv = argvForExe(script, as_root, exe),
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .inherit,
    }) catch |err| switch (err) {
        error.FileNotFound => return error.EscalationFailed,
        else => return err,
    };
    defer child.kill(io);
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
