const std = @import("std");
const Io = std.Io;

// A deadline for work the Io cannot bound itself.
//
// On POSIX the socket operations carry their own deadlines: the read goes
// through `operateTimeout`, which polls. On Windows the Io has neither a
// timed socket read nor a timed connect — its concurrent net_read path
// answers ConcurrencyUnavailable, and `netConnectIpWindows` panics on a
// timeout — so the work runs as an async task and a watchdog cancels it
// when the deadline passes.
//
// The task writes its result into a slot the caller owns and says when it
// is done. The caller waits for that, not for the group: the Io asserts
// against awaiting a group while it is being cancelled, and the watchdog
// does exactly that.

/// What a task writes its result into. The caller owns the slot; the
/// `done` flag says when the task is finished with it.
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

/// The watchdog: it waits until the deadline and then cancels the group.
/// The work finishing early wakes it, and it lets the work alone.
const Watchdog = struct {
    io: Io,
    group: *Io.Group,
    timeout: Io.Timeout,
    mutex: Io.Mutex = .init,
    cond: Io.Condition = .init,
    finished: bool = false,

    fn stop(self: *Watchdog) void {
        self.mutex.lock(self.io) catch return;
        defer self.mutex.unlock(self.io);
        self.finished = true;
        self.cond.broadcast(self.io);
    }

    fn run(self: *Watchdog) void {
        self.mutex.lock(self.io) catch return;
        defer self.mutex.unlock(self.io);
        self.cond.waitTimeout(self.io, &self.mutex, self.timeout) catch |err| switch (err) {
            error.Timeout => {},
            error.Canceled => return,
        };
        if (!self.finished) self.group.cancel(self.io);
    }
};

/// Run `task` under `timeout`.
///
/// The task's arguments are passed through to `Io.async`; the task must
/// write its result into the slot and call `slot.finish()` when it is
/// done. `budget_ns` is how long the task may take past the deadline
/// before the caller stops waiting for it.
pub fn run(
    io: Io,
    timeout: Io.Timeout,
    slot: *Slot,
    comptime task: anytype,
    args: std.meta.ArgsTuple(@TypeOf(task)),
    budget_ns: u64,
) !void {
    var group: Io.Group = .init;
    group.async(io, task, args);

    var watchdog = Watchdog{ .io = io, .group = &group, .timeout = timeout };
    const thread = std.Thread.spawn(.{}, Watchdog.run, .{&watchdog}) catch {
        // No watchdog, no deadline: the task still runs, just unbounded.
        _ = slot.waitDone(io, budget_ns);
        return;
    };
    defer thread.join();

    // Wait for the task itself. The group is never awaited: the Io
    // asserts against an await racing a cancel, and the watchdog is
    // exactly such a cancel.
    const finished = slot.waitDone(io, budget_ns);
    watchdog.stop();
    if (!finished) return error.Timeout;
}

/// A deadline as an `Io.Timeout`: `ns` from now on the awake clock.
pub fn timeoutIn(_: Io, ns: u64) Io.Timeout {
    return .{ .duration = .{ .clock = .awake, .raw = .{ .nanoseconds = @intCast(ns) } } };
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

test "a task that finishes in time is not cancelled" {
    const io = testing.io;

    const Task = struct {
        slot: *Slot,
        fn run(self: @This()) void {
            self.slot.err = null;
            self.slot.finish();
        }
    };

    var slot = Slot{};
    try run(
        io,
        timeoutIn(io, 10 * std.time.ns_per_s),
        &slot,
        Task.run,
        .{.{ .slot = &slot }},
        10 * std.time.ns_per_s,
    );
    try testing.expect(slot.done.load(.acquire));
    try testing.expect(slot.err == null);
}

test "a task that overruns is cancelled" {
    const io = testing.io;

    const Task = struct {
        slot: *Slot,
        fn run(self: @This()) void {
            // Longer than the deadline below.
            io.sleep(.{ .nanoseconds = 30 * std.time.ns_per_s }, .awake) catch {};
            self.slot.finish();
        }
    };

    var slot = Slot{};
    try testing.expectError(
        error.Timeout,
        run(
            io,
            timeoutIn(io, 5 * std.time.ns_per_s),
            &slot,
            Task.run,
            .{.{ .slot = &slot }},
            50 * std.time.ns_per_s,
        ),
    );
    // The task is still winding down; the caller waits for it before
    // reusing its memory.
    _ = slot.waitDone(io, 5 * std.time.ns_per_s);
}
