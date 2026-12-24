// The SQLite structures the extension has to speak.
//
// The layouts here are part of the ABI: the host's SQLite was compiled
// against the real headers, and every offset has to match byte for byte.
// `tools/sqlite_abi_check.c` prints what the C compiler says; the Zig
// mirror in `tools/sqlite_abi_layout.zig` prints the same lines, and the
// two are diffed in CI.
//
// The api_routines struct — the one SQLite hands an extension at load
// time — is generated from the header by `tools/gen_sqlite_api.py`; it has
// 273 members and is not worth typing by hand.

const std = @import("std");

pub const sqlite3 = opaque {};
pub const sqlite3_context = opaque {};
pub const sqlite3_stmt = opaque {};
pub const sqlite3_value = opaque {};
pub const sqlite3_vfs = opaque {};
pub const sqlite3_blob = opaque {};
pub const sqlite3_backup = opaque {};

/// The module's own table handle: SQLite reads `zErrMsg` out of it.
pub const Vtab = extern struct {
    pModule: ?*Module,
    nRef: c_int,
    zErrMsg: ?[*:0]u8,
};

/// The module's own cursor handle.
pub const VtabCursor = extern struct {
    pVtab: ?*Vtab,
};

pub const IndexConstraint = extern struct {
    iColumn: c_int,
    op: u8,
    usable: u8,
    iTermOffset: c_int,
};

pub const IndexConstraintUsage = extern struct {
    argvIndex: c_int,
    omit: u8,
};

pub const IndexInfo = extern struct {
    nConstraint: c_int,
    aConstraint: ?[*]IndexConstraint,
    nOrderBy: c_int,
    aOrderBy: ?*anyopaque,
    aConstraintUsage: ?[*]IndexConstraintUsage,
    idxNum: c_int,
    idxStr: ?[*:0]u8,
    needToFreeIdxStr: c_int,
    orderByConsumed: c_int,
    estimatedCost: f64,
    estimatedRows: i64,
    idxFlags: c_int,
    colUsed: u64,
};

pub const Module = extern struct {
    iVersion: c_int,
    xCreate: *const fn (?*sqlite3, ?*anyopaque, c_int, [*c]const ?[*:0]const u8, *?*Vtab, *?[*c]u8) callconv(.c) c_int,
    xConnect: *const fn (?*sqlite3, ?*anyopaque, c_int, [*c]const ?[*:0]const u8, *?*Vtab, *?[*c]u8) callconv(.c) c_int,
    xBestIndex: *const fn (?*Vtab, ?*IndexInfo) callconv(.c) c_int,
    xDisconnect: *const fn (?*Vtab) callconv(.c) c_int,
    xDestroy: *const fn (?*Vtab) callconv(.c) c_int,
    xOpen: *const fn (?*Vtab, *?*VtabCursor) callconv(.c) c_int,
    xClose: *const fn (?*VtabCursor) callconv(.c) c_int,
    xFilter: *const fn (?*VtabCursor, c_int, ?[*:0]const u8, c_int, ?*[*c]?*sqlite3_value) callconv(.c) c_int,
    xNext: *const fn (?*VtabCursor) callconv(.c) c_int,
    xEof: *const fn (?*VtabCursor) callconv(.c) c_int,
    xColumn: *const fn (?*VtabCursor, ?*sqlite3_context, c_int) callconv(.c) c_int,
    xRowid: *const fn (?*VtabCursor, ?*i64) callconv(.c) c_int,
    xUpdate: *const fn (?*Vtab, c_int, ?[*c]?*sqlite3_value, ?*i64) callconv(.c) c_int,
    xBegin: *const fn (?*Vtab) callconv(.c) c_int,
    xSync: *const fn (?*Vtab) callconv(.c) c_int,
    xCommit: *const fn (?*Vtab) callconv(.c) c_int,
    xRollback: *const fn (?*Vtab) callconv(.c) c_int,
    xFindFunction: *const fn (?*Vtab, c_int, [*c]const u8, ?*?*fn (?*sqlite3_context, c_int, [*c]?*sqlite3_value) callconv(.c) void, ?*?*anyopaque) callconv(.c) c_int,
    xRename: *const fn (?*Vtab, [*c]const u8) callconv(.c) c_int,
    xSavepoint: *const fn (?*Vtab, c_int) callconv(.c) c_int,
    xRelease: *const fn (?*Vtab, c_int) callconv(.c) c_int,
    xRollbackTo: *const fn (?*Vtab, c_int) callconv(.c) c_int,
    xShadowName: *const fn ([*c]const u8) callconv(.c) c_int,
    xIntegrity: *const fn (?*Vtab, [*c]const u8, [*c]const u8, c_int, ?*?[*c]u8) callconv(.c) c_int,
};
