#!/usr/bin/env bash
# The hosts path, end to end: a real measurement, a real file, a real
# restore.
#
# Safe only where changing the hosts file is reversible and harmless — a CI
# runner, or a container. The file is backed up first and restored on the
# way out, whatever happens.
#
#   SPINIP=./zig-out/bin/spinip tests/e2e_hosts.sh

set -u

SPINIP="${SPINIP:-./zig-out/bin/spinip}"
if [ ! -x "$SPINIP" ] && [ -x "$SPINIP.exe" ]; then SPINIP="$SPINIP.exe"; fi
TMP="$(mktemp -d 2>/dev/null || mktemp -d -t spinip)"

pass=0
fail=0
ok() { pass=$((pass + 1)); }
bad() {
	fail=$((fail + 1))
	printf 'FAIL: %s\n' "$1" >&2
}
check() {
	if [ "$1" = "0" ]; then ok; else bad "$2"; fi
}

# Byte-for-byte equality, with whatever the platform's shell happens to
# have: cmp, then diff, then the sum.
files_equal() {
	if command -v cmp >/dev/null 2>&1; then
		cmp -s "$1" "$2"
	elif command -v diff >/dev/null 2>&1; then
		diff -q "$1" "$2" >/dev/null 2>&1
	else
		[ "$(sha256sum <"$1" | cut -d" " -f1)" = "$(sha256sum <"$2" | cut -d" " -f1)" ]
	fi
}

case "$(uname -s)" in
Darwin) HOSTS=/etc/hosts ;;
MINGW* | MSYS* | CYGWIN*) HOSTS="C:/Windows/System32/drivers/etc/hosts" ;;
*) HOSTS=/etc/hosts ;;
esac

BACKUP="$TMP/hosts.backup"
cp "$HOSTS" "$BACKUP" 2>/dev/null || {
	printf 'SKIP: cannot read %s\n' "$HOSTS" >&2
	exit 0
}
restore() {
	cp "$BACKUP" "$HOSTS" 2>/dev/null || true
	rm -rf "$TMP"
}
trap restore EXIT

# The pinned block, stripped: what the file looks like without spinip's
# lines. Both sides go through the same strip, so the comparison is exact
# even in a CRLF file.
strip_block() {
	awk '
		/^# >>> spinip start >>>/ { skip = 1; next }
		/^# <<< spinip end <<</ { skip = 0; next }
		skip != 1 { print }
	' "$1"
}

# Two static candidates, so the run is short and repeatable: no range
# sampling, no wide SYN burst, just two connects.
cat >"$TMP/spinip.json" <<'JSON'
{"presets": {"cloudflare": ["104.18.42.189", "172.64.50.179"]}}
JSON

run() {
	HOME="$TMP/home" "$SPINIP" "$@" >"$TMP/out" 2>"$TMP/err"
	echo $?
}

mkdir -p "$TMP/home"

# ------------------------------------------------------------------- apply

code="$(run --config "$TMP/spinip.json" apply cloudflare --tsv)"
check "$([ "$code" = "0" ] && echo 0 || echo 1)" "apply exits 0 (got $code)"
[ "$code" = "0" ] || sed 's/^/    stderr: /' "$TMP/err" >&2
# The measurement's own words: a scan that found nothing is a fact about
# the network, and the reader needs to see it.
sed 's/^/    stdout: /' "$TMP/out" >&2
sed 's/^/    stderr: /' "$TMP/err" >&2

grep -q "speed.cloudflare.com" "$HOSTS"
check $? "the pin is in the hosts file"

grep -q "^# >>> spinip start >>>" "$HOSTS"
check $? "the block starts with its marker"

grep -q "^# <<< spinip end <<<" "$HOSTS"
check $? "the block ends with its marker"

# The pin is one of the two addresses we asked for — not something the
# scanner found on its own.
grep -qE "^104\.18\.42\.189|^172\.64\.50\.179" "$HOSTS"
check $? "the pinned address is one of the configured ones"

# Everything outside the block is untouched.
strip_block "$HOSTS" >"$TMP/a"
strip_block "$BACKUP" >"$TMP/b"
files_equal "$TMP/a" "$TMP/b"
check $? "the rest of the hosts file is untouched"

# ------------------------------------------------------------- idempotence

# The second apply measures again, so the note in the pinned line can
# differ — what must not differ is the pin itself, and there must still
# be exactly one block.
first_ip="$(grep -Eo '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+' "$HOSTS" | head -1)"
cp "$HOSTS" "$TMP/before"
code="$(run --config "$TMP/spinip.json" apply cloudflare --tsv)"
check "$([ "$code" = "0" ] && echo 0 || echo 1)" "the second apply exits 0"
second_ip="$(grep -Eo '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+' "$HOSTS" | head -1)"
check "$([ "$first_ip" = "$second_ip" ] && echo 0 || echo 1)" "the second apply pins the same address"
blocks="$(grep -c "^# >>> spinip start >>>" "$HOSTS")"
check "$([ "$blocks" = "1" ] && echo 0 || echo 1)" "there is still exactly one block"

# When the run has nothing new to say, it must not touch the file at all.
if grep -q "unchanged" "$TMP/out"; then
	files_equal "$TMP/before" "$HOSTS"
	check $? "an unchanged run leaves the file byte for byte"
fi

# -------------------------------------------------------------------- host

run host --tsv >/dev/null
grep -q "speed.cloudflare.com" "$TMP/out"
check $? "host lists the pin"

# ------------------------------------------------------------------- clean

code="$(run clean --tsv)"
check "$([ "$code" = "0" ] && echo 0 || echo 1)" "clean exits 0"
grep -q "spinip" "$HOSTS" && bad "the block survived clean" || ok
files_equal "$HOSTS" "$BACKUP"
check $? "the hosts file is byte for byte what it was"

run host --tsv >/dev/null
grep -q "outcome: none" "$TMP/out" || grep -q "outcome: none" "$TMP/out"
check $? "host reports nothing pinned"

# ------------------------------------------------------- the deadline holds

# An address that answers nobody must not hang the scan: every candidate
# is bounded by a deadline, so a black hole costs a deadline, not a scan.
#
# Windows has no timed socket operation in Zig 0.17's Io, so there the
# deadline is the operating system's own (spinip/mneme#17). The check
# runs where the deadline is ours.
case "$(uname -s)" in
MINGW* | MSYS* | CYGWIN*)
	printf 'SKIP: the deadline check needs a timed socket read (mneme#17)\n' >&2
	;;
*)
	cat >"$TMP/dead.json" <<'JSON'
{"presets": {"cloudflare": ["203.0.113.1"]}}
JSON
	started="$(date +%s)"
	run --config "$TMP/dead.json" check cloudflare --tsv >/dev/null 2>&1
	ended="$(date +%s)"
	elapsed=$((ended - started))
	check "$([ "$elapsed" -lt 30 ] && echo 0 || echo 1)" "a dead candidate is bounded by its deadline (${elapsed}s)"
	;;
esac

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
