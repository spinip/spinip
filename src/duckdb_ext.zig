const std = @import("std");
const api = @import("duckdb_api.zig");
const spinip = @import("abi.zig");

// The DuckDB shell over the library's C ABI: the same measurements, the
// shape DuckDB asks for.
//
//   select spinip_rank('cdn.jsdelivr.net');        -- the JSON, as a scalar
//   select * from spinip_edges('cdn.jsdelivr.net'); -- the rows, as a table
//   select * from spinip_pins;                     -- what spinip has pinned
//
// DuckDB derives an extension's entry point from its file name: a file
// called "spinip.duckdb_extension" is loaded as "spinip_init_c_api".

const Db = api.duckdb_database;
const Connection = api.duckdb_connection;
const Context = api.duckdb_extension_info;
const Access = api.duckdb_extension_access;
const LogicalType = api.duckdb_logical_type;
const ScalarFunction = api.duckdb_scalar_function;
const TableFunction = api.duckdb_table_function;
const DataChunk = api.duckdb_data_chunk;
const Vector = api.duckdb_vector;
const FunctionInfo = api.duckdb_function_info;
const BindInfo = api.duckdb_bind_info;
const InitInfo = api.duckdb_init_info;

const DUCKDB_TYPE_BIGINT = 5;
const DUCKDB_TYPE_DOUBLE = 11;
const DUCKDB_TYPE_VARCHAR = 17;

/// The API version this extension is built against: the oldest one it
/// needs. DuckDB accepts any v1.x at or below its own, and the members are
/// only ever appended — so the same file keeps working on a newer DuckDB.
const api_version = "v1.2.0";

/// The functions DuckDB handed us at load time.
var ext_api: api.ExtApiV1 = undefined;

/// One context for the whole library: the runtime is not something to
/// build per query.
var context: ?*spinip.Ctx = null;

/// DuckDB may call the extension from several threads; the context is not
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

fn varcharType() LogicalType {
    return ext_api.duckdb_create_logical_type(DUCKDB_TYPE_VARCHAR);
}

fn bigintType() LogicalType {
    return ext_api.duckdb_create_logical_type(DUCKDB_TYPE_BIGINT);
}

fn doubleType() LogicalType {
    return ext_api.duckdb_create_logical_type(DUCKDB_TYPE_DOUBLE);
}

/// Write a string into a vector: DuckDB keeps the bytes, we let go.
fn assignString(vector: Vector, index: u64, text: []const u8) void {
    ext_api.duckdb_vector_assign_string_element_len(vector, index, text.ptr, text.len);
}

// ------------------------------------------------------------- the scalars

fn versionFunc(info: FunctionInfo, input: DataChunk, output: Vector) callconv(.c) void {
    _ = info;
    _ = input;
    assignString(output, 0, std.mem.span(spinip.spinip_version()));
}

/// The ranking of a domain, as the JSON `spinip test <host> --json` prints.
fn rankFunc(info: FunctionInfo, input: DataChunk, output: Vector) callconv(.c) void {
    const c = context orelse {
        ext_api.duckdb_function_set_error(info, "the spinip library is not initialized");
        return;
    };
    const host = argumentString(input, 0) orelse {
        ext_api.duckdb_function_set_error(info, "spinip_rank takes one argument: the domain");
        return;
    };

    acquire();
    defer release();

    var out: [*c]u8 = null;
    var len: usize = 0;
    const rc = spinip.spinip_rank(c, host.ptr, &out, &len);
    if (rc != 0) {
        ext_api.duckdb_function_set_error(info, spinip.spinip_last_error(c));
        return;
    }
    defer spinip.spinip_free(out, len);
    assignString(output, 0, std.mem.span(out)[0..len]);
}

/// The cached ranking of a preset — no probing.
fn cachedFunc(info: FunctionInfo, input: DataChunk, output: Vector) callconv(.c) void {
    const c = context orelse {
        ext_api.duckdb_function_set_error(info, "the spinip library is not initialized");
        return;
    };
    const preset = argumentString(input, 0) orelse {
        ext_api.duckdb_function_set_error(info, "spinip_cached takes one argument: the preset");
        return;
    };

    acquire();
    defer release();

    var out: [*c]u8 = null;
    var len: usize = 0;
    const rc = spinip.spinip_cached(c, preset.ptr, &out, &len);
    if (rc != 0) {
        ext_api.duckdb_function_set_error(info, spinip.spinip_last_error(c));
        return;
    }
    defer spinip.spinip_free(out, len);
    assignString(output, 0, std.mem.span(out)[0..len]);
}

/// What spinip has pinned into the hosts file, as JSON.
fn pinsFunc(info: FunctionInfo, input: DataChunk, output: Vector) callconv(.c) void {
    _ = input;
    const c = context orelse {
        ext_api.duckdb_function_set_error(info, "the spinip library is not initialized");
        return;
    };
    acquire();
    defer release();

    var out: [*c]u8 = null;
    var len: usize = 0;
    const rc = spinip.spinip_pins(c, &out, &len);
    if (rc != 0) {
        ext_api.duckdb_function_set_error(info, spinip.spinip_last_error(c));
        return;
    }
    defer spinip.spinip_free(out, len);
    assignString(output, 0, std.mem.span(out)[0..len]);
}

/// The first argument of a scalar call, as a string.
fn argumentString(input: DataChunk, index: u64) ?[]const u8 {
    const vector = ext_api.duckdb_data_chunk_get_vector(input, index) orelse return null;
    const data = ext_api.duckdb_vector_get_data(vector) orelse return null;
    const strings: [*]api.duckdb_string_t = @ptrCast(@alignCast(data));
    const text = ext_api.duckdb_string_t_data(&strings[0]) orelse return null;
    const len = ext_api.duckdb_string_t_length(strings[0]);
    return std.mem.span(text)[0..len];
}

// ------------------------------------------------------- the table functions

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

fn edgesFromJson(arena: std.mem.Allocator, text: []const u8) ![]EdgeRow {
    const root = try std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{});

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

fn pinsFromJson(arena: std.mem.Allocator, text: []const u8) ![]PinRow {
    const root = try std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{});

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

/// What one query measured. The rows live in an arena that the query's
/// teardown frees.
const EdgesState = struct {
    arena: std.heap.ArenaAllocator,
    host: []const u8 = "",
    rows: []EdgeRow,
    /// How many rows have been handed over already: DuckDB asks for the
    /// table in batches, one vector at a time.
    pos: usize = 0,

    fn deinit(self: *EdgesState) void {
        self.arena.deinit();
        // The host string came from DuckDB's allocator, so it goes back there.
        if (self.host.len > 0) ext_api.duckdb_free(@constCast(@ptrCast(self.host.ptr)));
    }
};

const PinsState = struct {
    arena: std.heap.ArenaAllocator,
    rows: []PinRow,
    pos: usize = 0,

    fn deinit(self: *PinsState) void {
        self.arena.deinit();
    }
};

/// DuckDB calls this when the query is done with the state.
fn freeEdgesState(ptr: ?*anyopaque) callconv(.c) void {
    const s: *EdgesState = @ptrCast(@alignCast(ptr.?));
    s.deinit();
    ext_api.duckdb_free(ptr);
}

fn freePinsState(ptr: ?*anyopaque) callconv(.c) void {
    const s: *PinsState = @ptrCast(@alignCast(ptr.?));
    s.deinit();
    ext_api.duckdb_free(ptr);
}

fn edgesBind(bind: BindInfo) callconv(.c) void {
    _ = ext_api.duckdb_bind_add_result_column(bind, "rank", bigintType());
    _ = ext_api.duckdb_bind_add_result_column(bind, "ip", varcharType());
    _ = ext_api.duckdb_bind_add_result_column(bind, "tls_ms", doubleType());
    _ = ext_api.duckdb_bind_add_result_column(bind, "ttfb_ms", doubleType());
    _ = ext_api.duckdb_bind_add_result_column(bind, "mbps", doubleType());
    _ = ext_api.duckdb_bind_add_result_column(bind, "colo", varcharType());
    _ = ext_api.duckdb_bind_add_result_column(bind, "http_status", bigintType());
    _ = ext_api.duckdb_bind_add_result_column(bind, "cdn", varcharType());

    var value = ext_api.duckdb_bind_get_parameter(bind, 0);
    const host = ext_api.duckdb_get_varchar(value);
    ext_api.duckdb_destroy_value(&value);
    if (host == null) {
        ext_api.duckdb_bind_set_error(bind, "spinip_edges takes one argument: the domain");
        return;
    }

    const state = ext_api.duckdb_malloc(@sizeOf(EdgesState)) orelse {
        ext_api.duckdb_bind_set_error(bind, "out of memory");
        return;
    };
    const s: *EdgesState = @ptrCast(@alignCast(state));
    s.* = .{
        .arena = std.heap.ArenaAllocator.init(std.heap.page_allocator),
        .rows = &.{},
    };
    // The host to measure travels as the bind data; the rows come back
    // from the init phase.
    // DuckDB frees the bind data when the query is done.
    ext_api.duckdb_bind_set_bind_data(bind, state, @constCast(@ptrCast(&freeEdgesState)));
    // The host travels as the bind data; the rows come back from the init
    // phase. The string is copied, because DuckDB frees the value it handed us.
    s.rows = &.{};
    const host_text = std.mem.span(host);
    const saved = ext_api.duckdb_malloc(host_text.len + 1) orelse {
        ext_api.duckdb_free(host);
        ext_api.duckdb_bind_set_error(bind, "out of memory");
        return;
    };
    const dst: [*]u8 = @ptrCast(saved);
    @memcpy(dst[0..host_text.len], host_text);
    dst[host_text.len] = 0;
    ext_api.duckdb_free(host);
    s.host = dst[0..host_text.len];
}

fn edgesInit(init: InitInfo) callconv(.c) void {
    const data = ext_api.duckdb_init_get_bind_data(init) orelse {
        ext_api.duckdb_init_set_error(init, "spinip_edges: no bind data");
        return;
    };
    const s: *EdgesState = @ptrCast(@alignCast(data));

    const c = context orelse {
        ext_api.duckdb_init_set_error(init, "the spinip library is not initialized");
        return;
    };
    acquire();
    defer release();

    var out: [*c]u8 = null;
    var len: usize = 0;
    const rc = spinip.spinip_rank(c, s.host.ptr, &out, &len);
    if (rc != 0) {
        ext_api.duckdb_init_set_error(init, spinip.spinip_last_error(c));
        return;
    }
    defer spinip.spinip_free(out, len);

    const arena = s.arena.allocator();
    const text = arena.dupe(u8, std.mem.span(out)[0..len]) catch {
        ext_api.duckdb_init_set_error(init, "out of memory");
        return;
    };
    s.rows = edgesFromJson(arena, text) catch {
        ext_api.duckdb_init_set_error(init, "the measurement could not be read");
        return;
    };
    ext_api.duckdb_init_set_init_data(init, s, null);
}

fn edgesFunction(info: FunctionInfo, output: DataChunk) callconv(.c) void {
    const data = ext_api.duckdb_function_get_init_data(info) orelse return;
    const s: *EdgesState = @ptrCast(@alignCast(data));

    const rows = s.rows;
    if (s.pos >= rows.len) {
        ext_api.duckdb_data_chunk_set_size(output, 0);
        return;
    }

    // One vector at a time: the table comes out in batches.
    const batch = @min(rows.len - s.pos, @as(usize, ext_api.duckdb_vector_size()));
    const count: u64 = @intCast(batch);
    ext_api.duckdb_data_chunk_set_size(output, count);

    const rank_data: [*]i64 = @ptrCast(@alignCast(ext_api.duckdb_vector_get_data(
        ext_api.duckdb_data_chunk_get_vector(output, 0),
    ).?));
    const tls_data: [*]f64 = @ptrCast(@alignCast(ext_api.duckdb_vector_get_data(
        ext_api.duckdb_data_chunk_get_vector(output, 2),
    ).?));
    const ttfb_data: [*]f64 = @ptrCast(@alignCast(ext_api.duckdb_vector_get_data(
        ext_api.duckdb_data_chunk_get_vector(output, 3),
    ).?));
    const mbps_data: [*]f64 = @ptrCast(@alignCast(ext_api.duckdb_vector_get_data(
        ext_api.duckdb_data_chunk_get_vector(output, 4),
    ).?));
    const http_data: [*]i64 = @ptrCast(@alignCast(ext_api.duckdb_vector_get_data(
        ext_api.duckdb_data_chunk_get_vector(output, 6),
    ).?));
    const ip_vector = ext_api.duckdb_data_chunk_get_vector(output, 1);
    const colo_vector = ext_api.duckdb_data_chunk_get_vector(output, 5);
    const cdn_vector = ext_api.duckdb_data_chunk_get_vector(output, 7);

    for (rows[s.pos..][0..batch], 0..) |row, i| {
        const index: u64 = @intCast(i);
        rank_data[index] = row.rank;
        tls_data[index] = row.tls_ms;
        ttfb_data[index] = row.ttfb_ms;
        mbps_data[index] = row.mbps;
        http_data[index] = row.http_status;
        assignString(ip_vector, index, row.ip);
        assignString(colo_vector, index, row.colo);
        assignString(cdn_vector, index, row.cdn);
    }
    s.pos += batch;
}

fn pinsBind(bind: BindInfo) callconv(.c) void {
    _ = ext_api.duckdb_bind_add_result_column(bind, "owner", varcharType());
    _ = ext_api.duckdb_bind_add_result_column(bind, "ip", varcharType());
    _ = ext_api.duckdb_bind_add_result_column(bind, "host", varcharType());

    const state = ext_api.duckdb_malloc(@sizeOf(PinsState)) orelse {
        ext_api.duckdb_bind_set_error(bind, "out of memory");
        return;
    };
    const s: *PinsState = @ptrCast(@alignCast(state));
    s.* = .{
        .arena = std.heap.ArenaAllocator.init(std.heap.page_allocator),
        .rows = &.{},
    };
    ext_api.duckdb_bind_set_bind_data(bind, state, @constCast(@ptrCast(&freePinsState)));
}

fn pinsInit(init: InitInfo) callconv(.c) void {
    const data = ext_api.duckdb_init_get_bind_data(init) orelse {
        ext_api.duckdb_init_set_error(init, "spinip_pins: no bind data");
        return;
    };
    const s: *PinsState = @ptrCast(@alignCast(data));

    const c = context orelse {
        ext_api.duckdb_init_set_error(init, "the spinip library is not initialized");
        return;
    };
    acquire();
    defer release();

    var out: [*c]u8 = null;
    var len: usize = 0;
    const rc = spinip.spinip_pins(c, &out, &len);
    if (rc != 0) {
        ext_api.duckdb_init_set_error(init, spinip.spinip_last_error(c));
        return;
    }
    defer spinip.spinip_free(out, len);

    const arena = s.arena.allocator();
    const text = arena.dupe(u8, std.mem.span(out)[0..len]) catch {
        ext_api.duckdb_init_set_error(init, "out of memory");
        return;
    };
    s.rows = pinsFromJson(arena, text) catch {
        ext_api.duckdb_init_set_error(init, "the pins could not be read");
        return;
    };
    ext_api.duckdb_init_set_init_data(init, s, null);
}

fn pinsFunction(info: FunctionInfo, output: DataChunk) callconv(.c) void {
    const data = ext_api.duckdb_function_get_init_data(info) orelse return;
    const s: *PinsState = @ptrCast(@alignCast(data));

    const rows = s.rows;
    if (s.pos >= rows.len) {
        ext_api.duckdb_data_chunk_set_size(output, 0);
        return;
    }

    const batch = @min(rows.len - s.pos, @as(usize, ext_api.duckdb_vector_size()));
    const count: u64 = @intCast(batch);
    ext_api.duckdb_data_chunk_set_size(output, count);

    const owner_vector = ext_api.duckdb_data_chunk_get_vector(output, 0);
    const ip_vector = ext_api.duckdb_data_chunk_get_vector(output, 1);
    const host_vector = ext_api.duckdb_data_chunk_get_vector(output, 2);

    for (rows[s.pos..][0..batch], 0..) |row, i| {
        const index: u64 = @intCast(i);
        assignString(owner_vector, index, row.owner);
        assignString(ip_vector, index, row.ip);
        assignString(host_vector, index, row.host);
    }
    s.pos += batch;
}

// ------------------------------------------------------------------ the entry

/// DuckDB derives this name from the file name: "spinip.duckdb_extension"
/// is loaded as "spinip_init_c_api".
export fn spinip_init_c_api(info: Context, access: ?*Access) bool {
    const a = access orelse return false;
    const ptr = a.get_api(info, api_version) orelse {
        a.set_error(info, "spinip: this DuckDB does not offer the v1 extension API");
        return false;
    };
    const typed: *const api.ExtApiV1 = @ptrCast(@alignCast(ptr));
    ext_api = typed.*;

    if (context == null) {
        context = spinip.Ctx.create() orelse {
            a.set_error(info, "spinip: the library could not start");
            return false;
        };
    }

    const db = a.get_database(info) orelse {
        a.set_error(info, "spinip: no database");
        return false;
    };
    var conn: Connection = null;
    // The C signature is "duckdb_connection *out": a pointer to a pointer.
    const connect: *const fn (Db, *Connection) callconv(.c) c_int = @ptrCast(ext_api.duckdb_connect);
    if (connect(db, &conn) != 0) {
        a.set_error(info, "spinip: could not connect");
        return false;
    }
    const connection = conn orelse return false;

    registerScalars(connection);
    registerTableFunctions(connection);
    return true;
}

fn registerScalars(connection: Connection) void {
    {
        const f = ext_api.duckdb_create_scalar_function();
        ext_api.duckdb_scalar_function_set_name(f, "spinip_version");
        ext_api.duckdb_scalar_function_set_return_type(f, varcharType());
        ext_api.duckdb_scalar_function_set_function(f, @constCast(@ptrCast(&versionFunc)));
        const rc = ext_api.duckdb_register_scalar_function(connection, f);
        if (rc != 0) std.debug.print("spinip: DuckDB refused the function spinip_version ({d})\n", .{rc});
    }
    {
        const f = ext_api.duckdb_create_scalar_function();
        ext_api.duckdb_scalar_function_set_name(f, "spinip_rank");
        ext_api.duckdb_scalar_function_add_parameter(f, varcharType());
        ext_api.duckdb_scalar_function_set_return_type(f, varcharType());
        ext_api.duckdb_scalar_function_set_function(f, @constCast(@ptrCast(&rankFunc)));
        _ = ext_api.duckdb_register_scalar_function(connection, f);
    }
    {
        const f = ext_api.duckdb_create_scalar_function();
        ext_api.duckdb_scalar_function_set_name(f, "spinip_cached");
        ext_api.duckdb_scalar_function_add_parameter(f, varcharType());
        ext_api.duckdb_scalar_function_set_return_type(f, varcharType());
        ext_api.duckdb_scalar_function_set_function(f, @constCast(@ptrCast(&cachedFunc)));
        _ = ext_api.duckdb_register_scalar_function(connection, f);
    }
    {
        const f = ext_api.duckdb_create_scalar_function();
        ext_api.duckdb_scalar_function_set_name(f, "spinip_pins_json");
        ext_api.duckdb_scalar_function_set_return_type(f, varcharType());
        ext_api.duckdb_scalar_function_set_function(f, @constCast(@ptrCast(&pinsFunc)));
        _ = ext_api.duckdb_register_scalar_function(connection, f);
    }
}

fn registerTableFunctions(connection: Connection) void {
    {
        const f = ext_api.duckdb_create_table_function();
        ext_api.duckdb_table_function_set_name(f, "spinip_edges");
        ext_api.duckdb_table_function_add_parameter(f, varcharType());
        ext_api.duckdb_table_function_set_bind(f, @constCast(@ptrCast(&edgesBind)));
        ext_api.duckdb_table_function_set_init(f, @constCast(@ptrCast(&edgesInit)));
        ext_api.duckdb_table_function_set_function(f, @constCast(@ptrCast(&edgesFunction)));
        const rc = ext_api.duckdb_register_table_function(connection, f);
        if (rc != 0) std.debug.print("spinip: DuckDB refused the table function spinip_edges ({d})\n", .{rc});
    }
    {
        const f = ext_api.duckdb_create_table_function();
        ext_api.duckdb_table_function_set_name(f, "spinip_pins");
        ext_api.duckdb_table_function_set_bind(f, @constCast(@ptrCast(&pinsBind)));
        ext_api.duckdb_table_function_set_init(f, @constCast(@ptrCast(&pinsInit)));
        ext_api.duckdb_table_function_set_function(f, @constCast(@ptrCast(&pinsFunction)));
        const rc = ext_api.duckdb_register_table_function(connection, f);
        if (rc != 0) std.debug.print("spinip: DuckDB refused the table function spinip_pins ({d})\n", .{rc});
    }
}
