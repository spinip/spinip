#!/usr/bin/env bash
# SQLite's structures are ABI: every offset the extension relies on has to
# match what the C compiler says. The Zig mirror and the C program print
# the same lines; this diffs them.
#
#   bash tools/check_sqlite_abi.sh [path/to/sqlite3ext.h]
set -eu

INCLUDE="${1:-}"
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(dirname "$HERE")"

if [ -n "$INCLUDE" ]; then
  CFLAGS="-I${INCLUDE}"
else
  CFLAGS=""
fi

CC="${CC:-cc}"
"${CC}" ${CFLAGS} -o /tmp/spinip_sqlite_abi_check "${HERE}/sqlite_abi_check.c"
/tmp/spinip_sqlite_abi_check > /tmp/spinip_sqlite_abi_c.txt 2>&1

(cd "${ROOT}" && zig build)
"${ROOT}/zig-out/bin/sqlite-abi-layout" > /tmp/spinip_sqlite_abi_zig.txt 2>&1

if diff -u /tmp/spinip_sqlite_abi_c.txt /tmp/spinip_sqlite_abi_zig.txt; then
  echo "the SQLite ABI matches the C compiler"
else
  echo "FAIL the SQLite ABI does not match" >&2
  exit 1
fi
