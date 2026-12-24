// Prints the same lines as tools/sqlite_abi_check.c, from the Zig mirror.
// The two outputs are diffed: an offset that disagrees with the C compiler
// would be a silent memory bug inside the host's SQLite.
const std = @import("std");
const abi = @import("sqlite_abi");

pub fn main() !void {
    const w = std.debug.print;
    w("sizeof sqlite3_module {d}\n", .{@sizeOf(abi.Module)});
    inline for (.{
        "iVersion", "xCreate", "xConnect", "xBestIndex", "xDisconnect", "xDestroy",
        "xOpen", "xClose", "xFilter", "xNext", "xEof", "xColumn", "xRowid", "xUpdate",
        "xBegin", "xSync", "xCommit", "xRollback", "xFindFunction", "xRename",
        "xSavepoint", "xRelease", "xRollbackTo", "xShadowName", "xIntegrity",
    }) |f| w("sqlite3_module.{s} {d}\n", .{ f, @offsetOf(abi.Module, f) });

    w("sizeof sqlite3_index_info {d}\n", .{@sizeOf(abi.IndexInfo)});
    inline for (.{
        "nConstraint", "aConstraint", "nOrderBy", "aOrderBy", "aConstraintUsage",
        "idxNum", "idxStr", "needToFreeIdxStr", "orderByConsumed", "estimatedCost",
        "estimatedRows", "idxFlags", "colUsed",
    }) |f| w("sqlite3_index_info.{s} {d}\n", .{ f, @offsetOf(abi.IndexInfo, f) });

    w("sizeof sqlite3_index_constraint {d}\n", .{@sizeOf(abi.IndexConstraint)});
    inline for (.{ "iColumn", "op", "usable", "iTermOffset" }) |f|
        w("sqlite3_index_constraint.{s} {d}\n", .{ f, @offsetOf(abi.IndexConstraint, f) });

    w("sizeof sqlite3_index_constraint_usage {d}\n", .{@sizeOf(abi.IndexConstraintUsage)});
    inline for (.{ "argvIndex", "omit" }) |f|
        w("sqlite3_index_constraint_usage.{s} {d}\n", .{ f, @offsetOf(abi.IndexConstraintUsage, f) });

    w("sizeof sqlite3_vtab {d}\n", .{@sizeOf(abi.Vtab)});
    inline for (.{ "pModule", "nRef", "zErrMsg" }) |f|
        w("sqlite3_vtab.{s} {d}\n", .{ f, @offsetOf(abi.Vtab, f) });

    w("sizeof sqlite3_vtab_cursor {d}\n", .{@sizeOf(abi.VtabCursor)});
    inline for (.{"pVtab"}) |f|
        w("sqlite3_vtab_cursor.{s} {d}\n", .{ f, @offsetOf(abi.VtabCursor, f) });
}
