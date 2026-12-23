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
// The task writes its result into a slot the caller owns. The caller
// awaits the group, which fails with error.Timeout when the watchdog won.

/// What a task writes its result into. The caller owns the slot; the
/// `done` flag says when the task is finished with it.
pub const Slot = struct {
    done: std.atomic.Value(bool) = .init(false),
    err: ?anyerror = null,

    pub fn finish(self: *Slot) void {
        self.done.store(true, .release);
    }

    /// Wait for a cancelled task to actually return. A task that was
    /// cancelled mid-syscall comes back within a moment; one that is stuck
    /// in something the Io cannot cancel does not, and the caller must
    /// then treat its memory as still in use.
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
/// The task's arguments are passed through to `Io.async`, and the task
/// must return `Cancelable!void` — it writes its result into a slot the
/// caller owns. Returns error.Timeout when the deadline passed first.
pub fn run(
    io: Io,
    timeout: Io.Timeout,
    comptime task: anytype,
    args: std.meta.ArgsTuple(@TypeOf(task)),
) !void {
    var group: Io.Group = .init;
    group.async(io, task, args);

    var watchdog = Watchdog{ .io = io, .group = &group, .timeout = timeout };
    const thread = std.Thread.spawn(.{}, Watchdog.run, .{&watchdog}) catch {
        // No watchdog, no deadline: the task still runs, just unbounded.
        group.await(io) catch return error.Timeout;
        return;
    };
    defer thread.join();

    group.await(io) catch return error.Timeout;
    watchdog.stop();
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
    try run(io, timeoutIn(io, 10 * std.time.ns_per_s), Task.run, .{.{ .slot = &slot }});
    try testing.expect(slot.done.load(.acquire));
    try testing.expect(slot.err == null);
}

test "a task that overruns is cancelled" {
    const io = testing.io;

    const Task = struct {
        slot: *Slot,
        fn run(self: @This()) void {
            // Longer than the deadline below.
            Io.Clock.sleep(.{ .clock = .awake, .raw = .{ .nanoseconds = 30 * std.time.ns_per_s } }, io) catch {};
            self.slot.finish();
        }
    };

    var slot = Slot{};
    try testing.expectError(
        error.Timeout,
        run(io, timeoutIn(io, 5 * std.time.ns_per_s), Task.run, .{.{ .slot = &slot }}),
    );
    // The task is still winding down; the caller waits for it before
    // reusing its memory.
    _ = slot.waitDone(io, 5 * std.time.ns_per_s);
}
