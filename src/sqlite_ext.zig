const std = @import("std");
const abi = @import("sqlite_abi.zig");
const api = @import("sqlite_api.zig");
const spinip = @import("abi.zig");

// The SQLite shell over the library's C ABI: the same measurements, two
// shapes a query can use.
//
//   select spinip_rank('cdn.jsdelivr.net');   -- the JSON, as a scalar
//   select * from spinip_edges where host = 'cdn.jsdelivr.net';
//   select * from spinip_pins;
//
// The measurement blocks the query while it runs — that is what measuring
// is. The cached answers (spinip_pins, spinip_cached) do not.

const Db = api.sqlite3;
const Context = api.sqlite3_context;
const Value = api.sqlite3_value;

const SQLITE_OK = 0;
const SQLITE_ERROR = 1;
const SQLITE_UTF8 = 1;
const SQLITE_DETERMINISTIC = 0x0800;
const SQLITE_INDEX_CONSTRAINT_EQ = 2;

/// SQLite hands the extension its function pointers at load time.
var routines: ?*const api.ApiRoutines = null;

/// One context for the whole library: the runtime (an `Io`, the
/// environment) is not something to build per query.
var context: ?*spinip.Ctx = null;

/// SQLite may call the extension from several threads; the context is not
/// thread-safe, so the calls that use it are serialized.
var lock: std.atomic.Value(u32) = .init(0);

fn acquire() void {
    while (lock.cmpxchgStrong(0, 1, .acquire, .monotonic) != null) {
        std.atomic.spinLoopHint();
    }
}

fn release() void {
    lock.store(0, .release);
}

fn routinesOrDie() *const api.ApiRoutines {
    return routines orelse unreachable;
}

/// Copy a string into SQLite's own memory: the caller frees it with
/// sqlite3_free, and SQLite takes the destructor with it.
fn resultText(ctx: ?*Context, text: []const u8) void {
    const r = routinesOrDie();
    const mem = r.malloc64(text.len + 1) orelse {
        r.result_error(ctx, "out of memory", -1);
        return;
    };
    const dst: [*]u8 = @ptrCast(mem);
    @memcpy(dst[0..text.len], text);
    dst[text.len] = 0;
    r.result_text(ctx, dst, @intCast(text.len), r.free);
}

fn resultError(ctx: ?*Context, text: []const u8) void {
    routinesOrDie().result_error(ctx, @ptrCast(text.ptr), -1);
}

// ------------------------------------------------------------- the scalars

fn versionFunc(ctx: ?*Context, argc: c_int, argv: ?*[*c]?*Value) callconv(.c) void {
    _ = argc;
    _ = argv;
    resultText(ctx, std.mem.span(spinip.spinip_version()));
}

/// The ranking of a domain, as the JSON `spinip test <host> --json` prints.
fn rankFunc(ctx: ?*Context, argc: c_int, argv: ?*[*c]?*Value) callconv(.c) void {
    if (argc != 1) {
        resultError(ctx, "spinip_rank takes one argument: the domain");
        return;
    }
    const r = routinesOrDie();
    const host = r.value_text((@as([*]?*Value, @ptrCast(argv.?)))[0]);
    const c = context orelse {
        resultError(ctx, "the library is not initialized");
        return;
    };
    acquire();
    defer release();

    var out: [*c]u8 = null;
    var len: usize = 0;
    const rc = spinip.spinip_rank(c, host, &out, &len);
    if (rc != 0) {
        resultError(ctx, std.mem.span(spinip.spinip_last_error(c)));
        return;
    }
    defer spinip.spinip_free(out, len);
    resultText(ctx, std.mem.span(out)[0..len]);
}

/// The cached ranking of a preset — no probing.
fn cachedFunc(ctx: ?*Context, argc: c_int, argv: ?*[*c]?*Value) callconv(.c) void {
    if (argc != 1) {
        resultError(ctx, "spinip_cached takes one argument: the preset");
        return;
    }
    const r = routinesOrDie();
    const preset = r.value_text((@as([*]?*Value, @ptrCast(argv.?)))[0]);
    const c = context orelse {
        resultError(ctx, "the library is not initialized");
        return;
    };
    acquire();
    defer release();

    var out: [*c]u8 = null;
    var len: usize = 0;
    const rc = spinip.spinip_cached(c, preset, &out, &len);
    if (rc != 0) {
        resultError(ctx, std.mem.span(spinip.spinip_last_error(c)));
        return;
    }
    defer spinip.spinip_free(out, len);
    resultText(ctx, std.mem.span(out)[0..len]);
}

// ------------------------------------------------------- the virtual tables

const EdgeRow = struct {
    rank: i64 = 0,
    ip: []const u8 = "",
    tls_ms: f64 = 0,
    ttfb_ms: f64 = 0,
    mbps: f64 = 0,
    colo: []const u8 = "",
    http_status: i64 = 0,
    cdn: []const u8 = "",
};

const PinRow = struct {
    owner: []const u8 = "",
    ip: []const u8 = "",
    host: []const u8 = "",
};

fn jsonString(value: ?std.json.Value) []const u8 {
    const v = value orelse return "";
    return switch (v) {
        .string => |s| s,
        else => "",
    };
}

fn jsonNumber(value: ?std.json.Value) f64 {
    const v = value orelse return 0;
    return switch (v) {
        .float => |f| f,
        .integer => |i| @floatFromInt(i),
        .number_string => |s| std.fmt.parseFloat(f64, s) catch 0,
        else => 0,
    };
}

fn jsonInt(value: ?std.json.Value) i64 {
    const v = value orelse return 0;
    return switch (v) {
        .integer => |i| i,
        .float => |f| @intFromFloat(f),
        else => 0,
    };
}

fn objectGet(value: std.json.Value, key: []const u8) ?std.json.Value {
    return switch (value) {
        .object => |o| o.get(key),
        else => null,
    };
}

/// The measurement's rows, read out of the JSON the library produced.
/// The strings point into the parsed document, which lives in the caller's
/// arena until the next run.
fn edgesFromJson(arena: std.mem.Allocator, text: []const u8) ![]EdgeRow {
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{});
    const root = parsed;

    // The CLI prints one section per line; take the first ranking.
    var section: ?std.json.Value = null;
    switch (root) {
        .array => |a| {
            if (a.items.len > 0) section = a.items[0];
        },
        .object => |o| {
            var it = o.iterator();
            while (it.next()) |entry| {
                if (std.mem.eql(u8, jsonString(objectGet(entry.value_ptr.*, "kind")), "ranking")) {
                    section = entry.value_ptr.*;
                    break;
                }
            }
            if (section == null) section = root;
        },
        else => {},
    }

    const items: []const std.json.Value = if (section) |sec| blk: {
        const rows_value = objectGet(sec, "rows") orelse break :blk &[_]std.json.Value{};
        break :blk switch (rows_value) {
            .array => |a| a.items,
            else => &[_]std.json.Value{},
        };
    } else &[_]std.json.Value{};

    var rows = try arena.alloc(EdgeRow, items.len);
    for (items, 0..) |item, i| {
        const obj = switch (item) {
            .object => |o| o,
            else => continue,
        };
        rows[i] = .{
            .rank = jsonInt(obj.get("rank")),
            .ip = jsonString(obj.get("ip")),
            .tls_ms = jsonNumber(obj.get("tls_ms")),
            .ttfb_ms = jsonNumber(obj.get("ttfb_ms")),
            .mbps = jsonNumber(obj.get("mbps")),
            .colo = jsonString(obj.get("colo")),
            .http_status = jsonInt(obj.get("http")),
            .cdn = jsonString(obj.get("cdn")),
        };
    }
    return rows;
}

/// The pins, read out of the JSON the library produced.
fn pinsFromJson(arena: std.mem.Allocator, text: []const u8) ![]PinRow {
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{});
    const root = parsed;

    const section: ?std.json.Value = switch (root) {
        .array => |a| if (a.items.len > 0) a.items[0] else null,
        .object => root,
        else => null,
    };
    const items: []const std.json.Value = if (section) |sec| blk: {
        const pins_value = objectGet(sec, "pins") orelse break :blk &[_]std.json.Value{};
        break :blk switch (pins_value) {
            .array => |a| a.items,
            else => &[_]std.json.Value{},
        };
    } else &[_]std.json.Value{};

    var rows = try arena.alloc(PinRow, items.len);
    for (items, 0..) |item, i| {
        const o = switch (item) {
            .object => |o| o,
            else => continue,
        };
        rows[i] = .{
            .owner = jsonString(o.get("owner")),
            .ip = jsonString(o.get("ip")),
            .host = jsonString(o.get("host")),
        };
    }
    return rows;
}

const EdgesVtab = struct {
    base: abi.Vtab,
    host: []const u8,
    arena: std.heap.ArenaAllocator,
    rows: []EdgeRow = &.{},
    parsed_alive: bool = false,
};

const EdgesCursor = struct {
    base: abi.VtabCursor,
    vtab: *EdgesVtab,
    pos: usize = 0,
};

const PinsVtab = struct {
    base: abi.Vtab,
    arena: std.heap.ArenaAllocator,
    rows: []PinRow = &.{},
};

const PinsCursor = struct {
    base: abi.VtabCursor,
    vtab: *PinsVtab,
    pos: usize = 0,
};

fn edgesConnect(db: ?*Db, pAux: ?*anyopaque, argc: c_int, argv: [*c]const ?[*:0]const u8, ppVTab: *?*abi.Vtab, pzErr: *?[*c]u8) callconv(.c) c_int {
    _ = pAux;
    if (routinesOrDie().declare_vtab(db, "CREATE TABLE x(rank INTEGER, ip TEXT, tls_ms REAL, ttfb_ms REAL, mbps REAL, colo TEXT, http_status INTEGER, cdn TEXT, host TEXT HIDDEN)") != SQLITE_OK) {
        return SQLITE_ERROR;
    }
    const gpa = std.heap.c_allocator;
    const vtab = gpa.create(EdgesVtab) catch return SQLITE_ERROR;
    vtab.* = .{ .base = .{ .pModule = &edges_module, .nRef = 1, .zErrMsg = null }, .host = "", .arena = std.heap.ArenaAllocator.init(std.heap.page_allocator) };
    // A host given at CREATE time is the default; a constraint overrides it.
    if (argc > 3) {
        const arg = argv[3];
        if (arg) |a| vtab.host = std.mem.span(a);
    }
    ppVTab.* = @ptrCast(&vtab.base);
    pzErr.* = null;
    return SQLITE_OK;
}

fn edgesDisconnect(vtab: ?*abi.Vtab) callconv(.c) c_int {
    const v: *EdgesVtab = @fieldParentPtr("base", vtab.?);
    v.arena.deinit();
    std.heap.c_allocator.destroy(v);
    return SQLITE_OK;
}

fn edgesBestIndex(vtab: ?*abi.Vtab, info: ?*abi.IndexInfo) callconv(.c) c_int {
    _ = vtab;
    const i = info orelse return SQLITE_ERROR;
    // The host column is the last one; a constraint on it says which
    // domain to measure.
    const host_column: c_int = 8;
    var found = false;
    var c: usize = 0;
    while (c < @as(usize, @intCast(@max(i.nConstraint, 0)))) : (c += 1) {
        const cons = i.aConstraint.?[c];
        if (cons.iColumn == host_column and cons.usable != 0 and cons.op == SQLITE_INDEX_CONSTRAINT_EQ) {
            i.aConstraintUsage.?[c].argvIndex = 1;
            i.aConstraintUsage.?[c].omit = 1;
            found = true;
            break;
        }
    }
    i.idxNum = if (found) 1 else 0;
    i.estimatedCost = 1000;
    return SQLITE_OK;
}

fn edgesOpen(vtab: ?*abi.Vtab, ppCursor: *?*abi.VtabCursor) callconv(.c) c_int {
    const v: *EdgesVtab = @fieldParentPtr("base", vtab.?);
    const cursor = std.heap.c_allocator.create(EdgesCursor) catch return SQLITE_ERROR;
    cursor.* = .{ .base = .{ .pVtab = &v.base }, .vtab = v };
    ppCursor.* = &cursor.base;
    return SQLITE_OK;
}

fn edgesClose(cursor: ?*abi.VtabCursor) callconv(.c) c_int {
    const c: *EdgesCursor = @fieldParentPtr("base", cursor.?);
    std.heap.c_allocator.destroy(c);
    return SQLITE_OK;
}

fn edgesFilter(cursor: ?*abi.VtabCursor, idxNum: c_int, idxStr: ?[*:0]const u8, argc: c_int, argv: ?*[*c]?*Value) callconv(.c) c_int {
    _ = idxStr;
    const c: *EdgesCursor = @fieldParentPtr("base", cursor.?);
    const v = c.vtab;
    c.pos = 0;
    v.rows = &.{};

    var host = v.host;
    if (idxNum == 1 and argc >= 1) {
        host = std.mem.span(routinesOrDie().value_text((@as([*]?*Value, @ptrCast(argv.?)))[0]));
    }
    if (host.len == 0) {
        v.base.zErrMsg = null;
        return SQLITE_ERROR;
    }

    const ctx = context orelse return SQLITE_ERROR;
    acquire();
    defer release();

    var out: [*c]u8 = null;
    var len: usize = 0;
    const rc = spinip.spinip_rank(ctx, host.ptr, &out, &len);
    if (rc != 0) {
        return SQLITE_ERROR;
    }
    defer spinip.spinip_free(out, len);

    _ = v.arena.reset(.retain_capacity);
    const arena = v.arena.allocator();
    const text = arena.dupe(u8, out[0..len]) catch return SQLITE_ERROR;
    v.rows = edgesFromJson(arena, text) catch return SQLITE_ERROR;
    return SQLITE_OK;
}

fn edgesNext(cursor: ?*abi.VtabCursor) callconv(.c) c_int {
    const c: *EdgesCursor = @fieldParentPtr("base", cursor.?);
    c.pos += 1;
    return SQLITE_OK;
}

fn edgesEof(cursor: ?*abi.VtabCursor) callconv(.c) c_int {
    const c: *EdgesCursor = @fieldParentPtr("base", cursor.?);
    return if (c.pos >= c.vtab.rows.len) 1 else 0;
}

fn edgesColumn(cursor: ?*abi.VtabCursor, ctx: ?*Context, col: c_int) callconv(.c) c_int {
    const c: *EdgesCursor = @fieldParentPtr("base", cursor.?);
    const rows = c.vtab.rows;
    if (c.pos >= rows.len) return SQLITE_ERROR;
    const row = rows[c.pos];
    switch (col) {
        0 => routinesOrDie().result_int64(ctx, row.rank),
        1 => resultText(ctx, row.ip),
        2 => routinesOrDie().result_double(ctx, row.tls_ms),
        3 => routinesOrDie().result_double(ctx, row.ttfb_ms),
        4 => routinesOrDie().result_double(ctx, row.mbps),
        5 => resultText(ctx, row.colo),
        6 => routinesOrDie().result_int64(ctx, row.http_status),
        7 => resultText(ctx, row.cdn),
        else => routinesOrDie().result_null(ctx),
    }
    return SQLITE_OK;
}

fn edgesRowid(cursor: ?*abi.VtabCursor, rowid: ?*i64) callconv(.c) c_int {
    const c: *EdgesCursor = @fieldParentPtr("base", cursor.?);
    rowid.?.* = @intCast(c.pos + 1);
    return SQLITE_OK;
}

var edges_module: abi.Module = .{
    .iVersion = 0,
    .xCreate = edgesConnect,
    .xConnect = edgesConnect,
    .xBestIndex = edgesBestIndex,
    .xDisconnect = edgesDisconnect,
    .xDestroy = edgesDisconnect,
    .xOpen = edgesOpen,
    .xClose = edgesClose,
    .xFilter = edgesFilter,
    .xNext = edgesNext,
    .xEof = edgesEof,
    .xColumn = edgesColumn,
    .xRowid = edgesRowid,
    .xUpdate = undefined,
    .xBegin = undefined,
    .xSync = undefined,
    .xCommit = undefined,
    .xRollback = undefined,
    .xFindFunction = undefined,
    .xRename = undefined,
    .xSavepoint = undefined,
    .xRelease = undefined,
    .xRollbackTo = undefined,
    .xShadowName = undefined,
    .xIntegrity = undefined,
};

fn pinsConnect(db: ?*Db, pAux: ?*anyopaque, argc: c_int, argv: [*c]const ?[*:0]const u8, ppVTab: *?*abi.Vtab, pzErr: *?[*c]u8) callconv(.c) c_int {
    _ = pAux;
    _ = argc;
    _ = argv;
    if (routinesOrDie().declare_vtab(db, "CREATE TABLE x(owner TEXT, ip TEXT, host TEXT)") != SQLITE_OK) {
        return SQLITE_ERROR;
    }
    const gpa = std.heap.c_allocator;
    const vtab = gpa.create(PinsVtab) catch return SQLITE_ERROR;
    vtab.* = .{ .base = .{ .pModule = &pins_module, .nRef = 1, .zErrMsg = null }, .arena = std.heap.ArenaAllocator.init(std.heap.page_allocator) };
    ppVTab.* = @ptrCast(&vtab.base);
    pzErr.* = null;
    return SQLITE_OK;
}

fn pinsDisconnect(vtab: ?*abi.Vtab) callconv(.c) c_int {
    const v: *PinsVtab = @fieldParentPtr("base", vtab.?);
    v.arena.deinit();
    std.heap.c_allocator.destroy(v);
    return SQLITE_OK;
}

fn pinsBestIndex(vtab: ?*abi.Vtab, info: ?*abi.IndexInfo) callconv(.c) c_int {
    _ = vtab;
    const i = info orelse return SQLITE_ERROR;
    i.idxNum = 0;
    i.estimatedCost = 10;
    return SQLITE_OK;
}

fn pinsOpen(vtab: ?*abi.Vtab, ppCursor: *?*abi.VtabCursor) callconv(.c) c_int {
    const v: *PinsVtab = @fieldParentPtr("base", vtab.?);
    const cursor = std.heap.c_allocator.create(PinsCursor) catch return SQLITE_ERROR;
    cursor.* = .{ .base = .{ .pVtab = &v.base }, .vtab = v };
    ppCursor.* = &cursor.base;
    return SQLITE_OK;
}

fn pinsClose(cursor: ?*abi.VtabCursor) callconv(.c) c_int {
    const c: *PinsCursor = @fieldParentPtr("base", cursor.?);
    std.heap.c_allocator.destroy(c);
    return SQLITE_OK;
}

fn pinsFilter(cursor: ?*abi.VtabCursor, idxNum: c_int, idxStr: ?[*:0]const u8, argc: c_int, argv: ?*[*c]?*Value) callconv(.c) c_int {
    _ = idxNum;
    _ = idxStr;
    _ = argc;
    _ = argv;
    const c: *PinsCursor = @fieldParentPtr("base", cursor.?);
    const v = c.vtab;
    c.pos = 0;
    v.rows = &.{};

    const ctx = context orelse return SQLITE_ERROR;
    acquire();
    defer release();

    var out: [*c]u8 = null;
    var len: usize = 0;
    const rc = spinip.spinip_pins(ctx, &out, &len);
    if (rc != 0) return SQLITE_ERROR;
    defer spinip.spinip_free(out, len);

    _ = v.arena.reset(.retain_capacity);
    const arena = v.arena.allocator();
    const text = arena.dupe(u8, out[0..len]) catch return SQLITE_ERROR;
    v.rows = pinsFromJson(arena, text) catch return SQLITE_ERROR;
    return SQLITE_OK;
}

fn pinsNext(cursor: ?*abi.VtabCursor) callconv(.c) c_int {
    const c: *PinsCursor = @fieldParentPtr("base", cursor.?);
    c.pos += 1;
    return SQLITE_OK;
}

fn pinsEof(cursor: ?*abi.VtabCursor) callconv(.c) c_int {
    const c: *PinsCursor = @fieldParentPtr("base", cursor.?);
    return if (c.pos >= c.vtab.rows.len) 1 else 0;
}

fn pinsColumn(cursor: ?*abi.VtabCursor, ctx: ?*Context, col: c_int) callconv(.c) c_int {
    const c: *PinsCursor = @fieldParentPtr("base", cursor.?);
    const rows = c.vtab.rows;
    if (c.pos >= rows.len) return SQLITE_ERROR;
    const row = rows[c.pos];
    switch (col) {
        0 => resultText(ctx, row.owner),
        1 => resultText(ctx, row.ip),
        2 => resultText(ctx, row.host),
        else => routinesOrDie().result_null(ctx),
    }
    return SQLITE_OK;
}

fn pinsRowid(cursor: ?*abi.VtabCursor, rowid: ?*i64) callconv(.c) c_int {
    const c: *PinsCursor = @fieldParentPtr("base", cursor.?);
    rowid.?.* = @intCast(c.pos + 1);
    return SQLITE_OK;
}

var pins_module: abi.Module = .{
    .iVersion = 0,
    .xCreate = pinsConnect,
    .xConnect = pinsConnect,
    .xBestIndex = pinsBestIndex,
    .xDisconnect = pinsDisconnect,
    .xDestroy = pinsDisconnect,
    .xOpen = pinsOpen,
    .xClose = pinsClose,
    .xFilter = pinsFilter,
    .xNext = pinsNext,
    .xEof = pinsEof,
    .xColumn = pinsColumn,
    .xRowid = pinsRowid,
    .xUpdate = undefined,
    .xBegin = undefined,
    .xSync = undefined,
    .xCommit = undefined,
    .xRollback = undefined,
    .xFindFunction = undefined,
    .xRename = undefined,
    .xSavepoint = undefined,
    .xRelease = undefined,
    .xRollbackTo = undefined,
    .xShadowName = undefined,
    .xIntegrity = undefined,
};

// ------------------------------------------------------------------ the entry

/// SQLite derives this name from the file name: "spinip.so" is loaded as
/// "sqlite3_spinip_init".
export fn sqlite3_spinip_init(db: ?*Db, pzErrMsg: [*c][*c]u8, pApi: ?*const api.ApiRoutines) c_int {
    const r = pApi orelse return SQLITE_ERROR;
    routines = r;

    if (context == null) {
        context = spinip.Ctx.create() orelse {
            r.result_error(null, "spinip: the library could not start", -1);
            return SQLITE_ERROR;
        };
    }

    const flags = SQLITE_UTF8 | SQLITE_DETERMINISTIC;
    _ = r.create_function_v2(db, "spinip_version", 0, flags, null, @constCast(@ptrCast(&versionFunc)), null, null, null);
    _ = r.create_function_v2(db, "spinip_rank", 1, flags, null, @constCast(@ptrCast(&rankFunc)), null, null, null);
    _ = r.create_function_v2(db, "spinip_cached", 1, flags, null, @constCast(@ptrCast(&cachedFunc)), null, null, null);

    _ = r.declare_vtab(db, "CREATE TABLE x(rank INTEGER, ip TEXT, tls_ms REAL, ttfb_ms REAL, mbps REAL, colo TEXT, http_status INTEGER, cdn TEXT, host TEXT HIDDEN)");
    _ = r.create_module(db, "spinip_edges", @constCast(@ptrCast(&edges_module)), null);

    _ = r.declare_vtab(db, "CREATE TABLE x(owner TEXT, ip TEXT, host TEXT)");
    _ = r.create_module(db, "spinip_pins", @constCast(@ptrCast(&pins_module)), null);

    pzErrMsg.* = null;
    return SQLITE_OK;
}
