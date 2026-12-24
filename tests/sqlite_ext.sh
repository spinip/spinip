#!/usr/bin/env bash
# The SQLite extension: the same measurements, reachable from a query.
#
#   bash tests/sqlite_ext.sh [path/to/spinip.so]
#
# The last check measures a real domain, so it needs the network; the rest
# read the cache and the hosts file.
set -u

SO="${1:-./zig-out/spinip.so}"
SQLITE="${SQLITE:-sqlite3}"

pass=0
fail=0

check() {
  local what="$1" got="$2" want="$3"
  if printf '%s' "$got" | grep -qE "$want"; then
    printf 'ok   %s\n' "$what"
    pass=$((pass + 1))
  else
    printf 'FAIL %s\n     got: %s\n' "$what" "$got"
    fail=$((fail + 1))
  fi
}

if [ ! -f "$SO" ]; then
  printf 'FAIL the library is missing: %s\n' "$SO"
  exit 1
fi

query() {
  "$SQLITE" :memory: ".load $SO" "$1" 2>&1
}

check "the extension loads and answers" "$(query "select spinip_version();")" '^spinip [0-9]'
check "the cached ranking comes back as JSON" \
  "$(query "select spinip_cached('cloudflare');")" '"kind":"ranking"'
check "the pins table is queryable" \
  "$(query "create virtual table p using spinip_pins; select count(*) from p;")" '^[0-9]+$'
check "a domain measures through SQL" \
  "$(query "create virtual table e using spinip_edges; select count(*) from e where host='cdn.jsdelivr.net';")" '^[1-9][0-9]*$'
check "the measured rows carry numbers" \
  "$(query "create virtual table e using spinip_edges; select round(max(mbps),2) from e where host='cdn.jsdelivr.net';")" '^[0-9]+\.[0-9]+$'

printf '%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
