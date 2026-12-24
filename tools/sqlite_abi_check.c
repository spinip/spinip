/* The layout of SQLite's virtual-table structures is part of the ABI: the
** offsets have to match what the host's SQLite expects, byte for byte.
**
** This prints every offset the extension relies on; the Zig mirror in
** src/sqlite_abi.zig prints the same lines, and `make`-style check compares
** the two. Build:
**
**   cc -I<sqlite-include> -o /tmp/sqlite_abi_check tools/sqlite_abi_check.c
*/
#include <stdio.h>
#include <stddef.h>
#include "sqlite3.h"
#include "sqlite3ext.h"

/* stderr, like Zig's debug print — the two are diffed line by line. */
#define OFF(t, f) fprintf(stderr, "%s.%s %zu\n", #t, #f, offsetof(struct t, f))

int main(void) {
  fprintf(stderr, "sizeof sqlite3_module %zu\n", sizeof(struct sqlite3_module));
  OFF(sqlite3_module, iVersion);
  OFF(sqlite3_module, xCreate);
  OFF(sqlite3_module, xConnect);
  OFF(sqlite3_module, xBestIndex);
  OFF(sqlite3_module, xDisconnect);
  OFF(sqlite3_module, xDestroy);
  OFF(sqlite3_module, xOpen);
  OFF(sqlite3_module, xClose);
  OFF(sqlite3_module, xFilter);
  OFF(sqlite3_module, xNext);
  OFF(sqlite3_module, xEof);
  OFF(sqlite3_module, xColumn);
  OFF(sqlite3_module, xRowid);
  OFF(sqlite3_module, xUpdate);
  OFF(sqlite3_module, xBegin);
  OFF(sqlite3_module, xSync);
  OFF(sqlite3_module, xCommit);
  OFF(sqlite3_module, xRollback);
  OFF(sqlite3_module, xFindFunction);
  OFF(sqlite3_module, xRename);
  OFF(sqlite3_module, xSavepoint);
  OFF(sqlite3_module, xRelease);
  OFF(sqlite3_module, xRollbackTo);
  OFF(sqlite3_module, xShadowName);
  OFF(sqlite3_module, xIntegrity);

  fprintf(stderr, "sizeof sqlite3_index_info %zu\n", sizeof(struct sqlite3_index_info));
  OFF(sqlite3_index_info, nConstraint);
  OFF(sqlite3_index_info, aConstraint);
  OFF(sqlite3_index_info, nOrderBy);
  OFF(sqlite3_index_info, aOrderBy);
  OFF(sqlite3_index_info, aConstraintUsage);
  OFF(sqlite3_index_info, idxNum);
  OFF(sqlite3_index_info, idxStr);
  OFF(sqlite3_index_info, needToFreeIdxStr);
  OFF(sqlite3_index_info, orderByConsumed);
  OFF(sqlite3_index_info, estimatedCost);
  OFF(sqlite3_index_info, estimatedRows);
  OFF(sqlite3_index_info, idxFlags);
  OFF(sqlite3_index_info, colUsed);

  fprintf(stderr, "sizeof sqlite3_index_constraint %zu\n", sizeof(struct sqlite3_index_constraint));
  OFF(sqlite3_index_constraint, iColumn);
  OFF(sqlite3_index_constraint, op);
  OFF(sqlite3_index_constraint, usable);
  OFF(sqlite3_index_constraint, iTermOffset);

  fprintf(stderr, "sizeof sqlite3_index_constraint_usage %zu\n", sizeof(struct sqlite3_index_constraint_usage));
  OFF(sqlite3_index_constraint_usage, argvIndex);
  OFF(sqlite3_index_constraint_usage, omit);

  fprintf(stderr, "sizeof sqlite3_vtab %zu\n", sizeof(struct sqlite3_vtab));
  OFF(sqlite3_vtab, pModule);
  OFF(sqlite3_vtab, nRef);
  OFF(sqlite3_vtab, zErrMsg);

  fprintf(stderr, "sizeof sqlite3_vtab_cursor %zu\n", sizeof(struct sqlite3_vtab_cursor));
  OFF(sqlite3_vtab_cursor, pVtab);
  return 0;
}
