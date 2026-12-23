const std = @import("std");
const Io = std.Io;

// A deadline for work the Io cannot bound itself.
//
// On POSIX the socket operations carry their own deadlines: the read goes
// through `operateTimeout`, which polls. On Windows the Io has neither a
// timed socket read nor a timed connect — its concurrent net_read path
// answers ConcurrencyUnavailable, and `netConnectIpWindows` panics on a
// timeout — so the work runs in a thread of its own and the caller walks
// away from it when the deadline passes.
//
// Walking away is not cancelling: the thread keeps whatever it was given
// (its memory, its socket) until it finishes on its own. That is why the
// slot a task writes into has to outlive the caller — it is allocated on
// the heap, and only freed once the thread has come back.

/// What a task writes its result into. The `done` flag says when the task
/// is finished with it.
pub const Slot = struct {
    done: std.atomic.Value(bool) = .init(false),
    err: ?anyerror = null,

    pub fn finish(self: *Slot) void {
        self.done.store(true, .release);
    }

    /// Wait for the task to finish. Returns false when it is still running
    /// after the budget — the caller must then treat the memory the task
    /// was given as still in use.
    pub fn waitDone(self: *Slot, io: Io, budget_ns: u64) bool {
        const deadline = Io.Timestamp.now(io, .awake).nanoseconds + budget_ns;
        while (!self.done.load(.acquire)) {
            if (Io.Timestamp.now(io, .awake).nanoseconds >= deadline) return false;
            io.sleep(.{ .nanoseconds = 1_000_000 }, .awake) catch {};
        }
        return true;
    }
};

/// The stack a probe thread gets. The TLS handshake is not hungry, and a
/// scan can leave a lot of threads behind when the network is bad.
pub const probe_stack_size = 512 * 1024;

/// Run `task` in a thread of its own and wait for it — but no longer than
/// `budget_ns`.
///
/// When the budget passes, the thread is abandoned: it keeps running, and
/// whatever it was given stays with it. The caller must therefore keep
/// the slot alive for as long as the thread might write to it.
pub fn run(
    io: Io,
    slot: *Slot,
    budget_ns: u64,
    comptime task: anytype,
    args: std.meta.ArgsTuple(@TypeOf(task)),
) !void {
    const thread = try std.Thread.spawn(.{ .stack_size = probe_stack_size }, task, args);
    if (!slot.waitDone(io, budget_ns)) return error.Timeout;
    thread.join();
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

test "a task that finishes in time comes back with its result" {
    const io = testing.io;

    const Task = struct {
        slot: *Slot,
        fn run(self: @This()) void {
            self.slot.err = null;
            self.slot.finish();
        }
    };

    var slot = Slot{};
    try run(io, &slot, 10 * std.time.ns_per_s, Task.run, .{.{ .slot = &slot }});
    try testing.expect(slot.done.load(.acquire));
    try testing.expect(slot.err == null);
}

test "a task that overruns is left behind, not waited for" {
    const io = testing.io;

    const Task = struct {
        slot: *Slot,
        fn run(self: @This()) void {
            io.sleep(.{ .nanoseconds = 30 * std.time.ns_per_s }, .awake) catch {};
            self.slot.finish();
        }
    };

    var slot = Slot{};
    try testing.expectError(
        error.Timeout,
        run(io, &slot, 5 * std.time.ns_per_s, Task.run, .{.{ .slot = &slot }}),
    );
    // The task is still winding down; the caller waits for it before
    // reusing its memory.
    _ = slot.waitDone(io, 5 * std.time.ns_per_s);
}
