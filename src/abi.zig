const std = @import("std");
const Io = std.Io;

const main = @import("main.zig");
const Host = @import("host.zig").Host;

// The SQLite shell lives in the same library: one file, two doors.
comptime {
    _ = @import("sqlite_ext.zig");
    _ = @import("duckdb_ext.zig");
}

/// The library's handle. One per thread that wants to measure: it owns the
/// runtime (an `Io`, the environment) and the last error.
pub const Ctx = struct {
    host: Host,
    err_buf: [512]u8 = undefined,
    err_len: usize = 0,

    pub fn create() ?*Ctx {
        const gpa = std.heap.c_allocator;
        const ctx = gpa.create(Ctx) catch return null;
        ctx.* = .{ .host = undefined };
        ctx.host.setup() catch {
            gpa.destroy(ctx);
            return null;
        };
        return ctx;
    }

    pub fn destroy(self: *Ctx) void {
        const gpa = std.heap.c_allocator;
        self.host.deinit();
        gpa.destroy(self);
    }

    pub fn setError(self: *Ctx, comptime fmt: []const u8, args: anytype) void {
        const text = std.fmt.bufPrint(&self.err_buf, fmt, args) catch blk: {
            break :blk self.err_buf[0..0];
        };
        self.err_len = text.len;
    }

    pub fn lastError(self: *Ctx) [:0]const u8 {
        return self.err_buf[0..self.err_len :0];
    }
};

/// Run a spinip command in-process and hand back what it printed.
///
/// The arguments are the CLI's own: `spinip_run(ctx, ["check","cloudflare"],
/// 2, &out)` does what `spinip check cloudflare` does. The output is the
/// stdout the command produced — the same bytes the binary would print.
fn runInProcess(ctx: *Ctx, args: []const []const u8) ![]u8 {
    const gpa = ctx.host.gpa;

    // Each call gets a fresh arena: the host may ask a hundred times.
    _ = ctx.host.arena_state.reset(.retain_capacity);

    var stdout = Io.Writer.Allocating.init(gpa);
    defer stdout.deinit();
    var stderr = Io.Writer.Allocating.init(gpa);
    defer stderr.deinit();

    const code = try main.run(ctx.host.process, &stdout.writer, &stderr.writer, args);

    const written = stdout.writer.buffer[0..stdout.writer.end];
    const result = try gpa.dupe(u8, written);
    if (code != 0) {
        const err_text = stderr.writer.buffer[0..stderr.writer.end];
        ctx.setError("{s}", .{std.mem.trimEnd(u8, err_text, "\n")});
        gpa.free(result);
        return error.CommandFailed;
    }
    return result;
}

fn copyOut(gpa: std.mem.Allocator, text: []const u8, out: [*c][*c]u8, out_len: *usize) c_int {
    const buf = gpa.dupe(u8, text) catch return 1;
    out.* = @ptrCast(buf.ptr);
    out_len.* = buf.len;
    return 0;
}

/// Create a handle. Free it with spinip_ctx_free.
pub export fn spinip_ctx_new() ?*Ctx {
    return Ctx.create();
}

/// Free a handle created by spinip_ctx_new.
pub export fn spinip_ctx_free(ctx: ?*Ctx) void {
    if (ctx) |c| c.destroy();
}

/// Run a command in-process. `argv` holds the arguments without the program
/// name; the output the command printed comes back in `out`, which the
/// caller frees with spinip_free.
pub export fn spinip_run(ctx: ?*Ctx, argv: [*c]const ?[*:0]const u8, argc: c_int, out: [*c][*c]u8, out_len: *usize) c_int {
    const c = ctx orelse return 1;
    const gpa = c.host.gpa;

    var list: std.ArrayList([]const u8) = .empty;
    defer list.deinit(gpa);
    list.append(gpa, "spinip") catch return 1;
    var i: usize = 0;
    while (i < @as(usize, @intCast(@max(argc, 0)))) : (i += 1) {
        const arg = argv[i] orelse continue;
        list.append(gpa, std.mem.span(arg)) catch return 1;
    }

    const text = runInProcess(c, list.items) catch return 1;
    defer gpa.free(text);
    return copyOut(gpa, text, out, out_len);
}

/// Measure a domain and return the ranking as JSON — what `spinip test
/// <host> --json` prints.
pub export fn spinip_rank(ctx: ?*Ctx, host: [*c]const u8, out: [*c][*c]u8, out_len: *usize) c_int {
    const c = ctx orelse return 1;
    const gpa = c.host.gpa;
    const args = [_][]const u8{ "spinip", "test", std.mem.span(host), "--json" };
    const text = runInProcess(c, &args) catch return 1;
    defer gpa.free(text);
    return copyOut(gpa, text, out, out_len);
}

/// The cached ranking of a preset — no probing.
pub export fn spinip_cached(ctx: ?*Ctx, preset: [*c]const u8, out: [*c][*c]u8, out_len: *usize) c_int {
    const c = ctx orelse return 1;
    const gpa = c.host.gpa;
    const args = [_][]const u8{ "spinip", "info", std.mem.span(preset), "--json" };
    const text = runInProcess(c, &args) catch return 1;
    defer gpa.free(text);
    return copyOut(gpa, text, out, out_len);
}

/// What spinip has pinned into the hosts file — as JSON.
pub export fn spinip_pins(ctx: ?*Ctx, out: [*c][*c]u8, out_len: *usize) c_int {
    const c = ctx orelse return 1;
    const gpa = c.host.gpa;
    const args = [_][]const u8{ "spinip", "host", "--json" };
    const text = runInProcess(c, &args) catch return 1;
    defer gpa.free(text);
    return copyOut(gpa, text, out, out_len);
}

/// The version of the library.
pub export fn spinip_version() [*c]const u8 {
    return "spinip " ++ main.version;
}

/// Free a string the library handed out. The length is the one the call
/// that produced it reported.
pub export fn spinip_free(p: ?*anyopaque, len: usize) void {
    if (p) |ptr| std.heap.c_allocator.free(@as([*]u8, @ptrCast(ptr))[0..len]);
}

/// The last error, as a C string.
pub export fn spinip_last_error(ctx: ?*Ctx) [*c]const u8 {
    const c = ctx orelse return "no context";
    return c.lastError();
}
