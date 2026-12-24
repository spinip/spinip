const std = @import("std");

const is_windows = @import("builtin").os.tag == .windows;

/// A `std.process.Init` for library use: the CLI gets one from the process
/// startup, a shared library has to build its own.
pub const Host = struct {
    gpa: std.mem.Allocator,
    arena_state: std.heap.ArenaAllocator,
    threaded: std.Io.Threaded,
    environ_map: std.process.Environ.Map,
    preopens: std.process.Preopens,
    process: std.process.Init,

    /// Fills the struct in place: `Io.Threaded` points at itself, so it must
    /// not be copied into its final home.
    pub fn setup(self: *Host) !void {
        const gpa = if (@import("builtin").link_libc) std.heap.c_allocator else std.heap.smp_allocator;

        // The arguments are ours: the library never reads the process's own
        // command line, and Windows spells the vector in UTF-16.
        const args: std.process.Args.Vector = if (is_windows) &[_]u16{} else blk: {
            const argv0 = [_][*:0]const u8{"spinip"};
            break :blk &argv0;
        };

        // The real environment: the library needs HOME and friends.
        const environ: std.process.Environ.Block = if (is_windows) .{ .use_global = true } else if (@import("builtin").link_libc) blk: {
            const raw: [*:null]const ?[*:0]const u8 = @ptrCast(@constCast(std.c.environ));
            var n: usize = 0;
            while (raw[n] != null) : (n += 1) {}
            break :blk .{ .slice = raw[0..n :null] };
        } else .{};

        self.gpa = gpa;
        self.arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        self.threaded = std.Io.Threaded.init(gpa, .{
            .argv0 = .init(.{ .vector = args }),
            .environ = .{ .block = environ },
        });
        self.environ_map = std.process.Environ.createMap(.{ .block = environ }, gpa) catch return error.Environment;
        self.preopens = std.process.Preopens.init(self.arena_state.allocator()) catch return error.Preopens;

        self.process = .{
            .minimal = .{ .args = .{ .vector = args }, .environ = .{ .block = environ } },
            .arena = &self.arena_state,
            .gpa = gpa,
            .io = self.threaded.io(),
            .environ_map = &self.environ_map,
            .preopens = self.preopens,
        };
    }

    pub fn deinit(self: *Host) void {
        self.environ_map.deinit();
        self.threaded.deinit();
        self.arena_state.deinit();
    }
};
