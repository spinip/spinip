#!/usr/bin/env bash
# The CLI's contract: what each command exits with, and what it prints.
#
# Offline by design. Nothing here touches the network, so a failure means
# the CLI changed its mind — not that the network blinked. Runs the same on
# macOS, Linux and Windows (Git Bash on the runner).
#
#   SPINIP=./zig-out/bin/spinip tests/cli_contract.sh

set -u

SPINIP="${SPINIP:-./zig-out/bin/spinip}"
# On Windows the built binary carries an extension the script never names.
if [ ! -x "$SPINIP" ] && [ -x "$SPINIP.exe" ]; then SPINIP="$SPINIP.exe"; fi
TMP="$(mktemp -d 2>/dev/null || mktemp -d -t spinip)"
trap 'rm -rf "$TMP"' EXIT
OUT="$TMP/out"
ERR="$TMP/err"

pass=0
fail=0

ok() { pass=$((pass + 1)); }
bad() {
	fail=$((fail + 1))
	printf 'FAIL: %s\n' "$1" >&2
}

# A run with an empty cache and a home of its own, so nothing leaks in
# from the machine it runs on.
run() {
	HOME="$TMP/home" "$SPINIP" "$@" >"$OUT" 2>"$ERR"
	echo $?
}

expect_exit() {
	local want="$1" name="$2"
	shift 2
	local got
	got="$(run "$@")"
	if [ "$got" != "$want" ]; then
		bad "$name: exit $got, wanted $want"
		sed 's/^/    stderr: /' "$ERR" >&2
		return 1
	fi
	ok
	return 0
}

expect_stdout() {
	local needle="$1" name="$2"
	if ! grep -qF -- "$needle" "$OUT"; then
		bad "$name: stdout has no '$needle'"
		sed 's/^/    stdout: /' "$OUT" >&2
		return 1
	fi
	ok
	return 0
}

expect_stderr() {
	local needle="$1" name="$2"
	if ! grep -qF -- "$needle" "$ERR"; then
		bad "$name: stderr has no '$needle'"
		sed 's/^/    stderr: /' "$ERR" >&2
		return 1
	fi
	ok
	return 0
}

expect_no_stdout() {
	local needle="$1" name="$2"
	if grep -qF -- "$needle" "$OUT"; then
		bad "$name: stdout should not have '$needle'"
		return 1
	fi
	ok
	return 0
}

mkdir -p "$TMP/home"

# --------------------------------------------------------------- version

expect_exit 0 "--version exits 0" --version
expect_stdout "spinip " "--version names the tool"
expect_stdout "$( "$SPINIP" --version | cut -d' ' -f2 | cut -d. -f1 )" "--version carries a number"

expect_exit 0 "--help exits 0" --help
expect_stdout "Usage:" "--help shows the usage"
expect_stdout "spinip apply" "--help lists apply"
expect_stdout "spinip speedtest" "--help lists speedtest"
expect_stdout "spinip domains" "--help lists domains"
expect_stdout "What \`spinip apply\` accelerates by default" "--help says what the default accelerates"

# ------------------------------------------------------------ usage errors
# Every usage error is exit 2 and says why on stderr. stdout stays empty:
# a machine reader must never find an error message where data belongs.

expect_exit 2 "an unknown option is rejected" --nope
expect_stderr "unknown option" "an unknown option says so"
expect_no_stdout "spinip" "an unknown option prints nothing on stdout"

expect_exit 2 "two output flags are rejected" --tsv --json info
expect_stderr "conflicts" "two output flags say so"

expect_exit 2 "an unknown preset is rejected" check nonsense
expect_stderr "is neither a preset" "an unknown preset says so"
# The list in that message is built from the code, so it cannot fall behind
# what is accepted: the aliases and the groups are in it.
expect_stderr "gh |" "the preset list names the aliases"
expect_stderr "cdn | code | cloud" "the preset list names the groups"
expect_stderr "spinip test nonsense" "the refusal says how to measure a site instead"
# `hf` is the short name for huggingface.co, in the built-in site library.
expect_exit 0 "the site library lists hf" site
expect_stdout "hf " "the site library has an hf entry"

expect_exit 2 "an unknown service command is rejected" service explode
expect_stderr "unknown service command" "an unknown service command says so"

expect_exit 2 "test without a domain is rejected" test
expect_stderr "needs at least one domain" "test without a domain says so"

expect_exit 2 "apply with an unknown name is refused" apply nonsense
expect_stderr "neither a preset" "apply with an unknown name says so"

expect_exit 1 "install without a plan says so" install
expect_stderr "there is no plan" "install without a plan says what to do"

expect_exit 0 "domains exits 0" domains
expect_stdout "cloudflare" "the table names a provider"
expect_stdout "6572 names" "the table says how many names it holds"

expect_exit 2 "--prefer without a domain is rejected" --prefer cloudflare info
expect_stderr "--prefer applies to domain tests" "--prefer without a domain says so"

expect_exit 2 "a non-numeric --concurrency is rejected" --concurrency abc info
expect_stderr "expects a number" "a non-numeric --concurrency says so"

expect_exit 2 "--config without a value is rejected" --config
expect_stderr "missing value" "--config without a value says so"

# --------------------------------------------------------------- the verbs

expect_exit 0 "info exits 0" info
expect_stdout "preset" "info prints the table header"
expect_stdout "no-data" "info says when there is no cached scan"

expect_exit 0 "info --json exits 0" info --json
expect_stdout '"kind":"ranking"' "info --json tags its sections"
expect_stdout '"preset":"cloudflare"' "info --json names the presets"

expect_exit 0 "info --yml exits 0" info --yml
expect_stdout "kind: ranking" "info --yml tags its sections"

expect_exit 0 "site exits 0" site
expect_stdout "cdn.jsdelivr.net" "site lists the library"

expect_exit 0 "host exits 0" host
expect_stdout "phase: host" "host reports its phase"

# A bare run is info: no verb at all still prints the table.
HOME="$TMP/home" "$SPINIP" >"$OUT" 2>"$ERR"
if [ $? -eq 0 ]; then ok; else bad "a bare run exits 0"; fi
expect_stdout "preset" "a bare run prints the table header"

# `clean` touches the real hosts file, so it is not part of this suite:
# the end-to-end suite owns the hosts file, on a machine where that is
# safe to change.

# A named preset is read as a plain argument.
expect_exit 0 "a preset as a plain argument" info cloudflare
expect_stdout "cloudflare" "the named preset is in the output"

# --------------------------------------------------------------- the config

cat >"$TMP/spinip.json" <<'JSON'
{"presets": {"cloudflare": ["104.18.42.189", "172.64.50.179"]}}
JSON

expect_exit 0 "a valid config is accepted" --config "$TMP/spinip.json" info cloudflare
expect_stdout "cloudflare" "the config's preset is in the output"

expect_exit 2 "a missing config is rejected" --config "$TMP/no-such-file.json" info
expect_stderr "failed" "a missing config says so"

printf 'not json at all' >"$TMP/bad.json"
expect_exit 2 "a malformed config is rejected" --config "$TMP/bad.json" info
expect_stderr "failed" "a malformed config says so"

printf '{"presets": {"cloudflare": ["not.an.ip"]}}' >"$TMP/badip.json"
expect_exit 2 "a bad address in a config is rejected" --config "$TMP/badip.json" info

# A config can name a preset the binary never heard of — but only with a
# host to probe with.
cat >"$TMP/newpreset.json" <<'JSON'
{"presets": {"mycdn": {"host": "my.cdn.example", "ips": ["203.0.113.7"]}}}
JSON
expect_exit 0 "a config can introduce a preset" --config "$TMP/newpreset.json" info mycdn
expect_stdout "mycdn" "the new preset is in the output"

printf '{"presets": {"mycdn": ["203.0.113.7"]}}' >"$TMP/nohost.json"
expect_exit 2 "a new preset without a host is rejected" --config "$TMP/nohost.json" info

# ------------------------------------------------------------------ report

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
