#!/usr/bin/env bash
# The scheduler path, end to end: the platform's own service manager gets
# a job, and the job is really there.
#
# macOS gets a launchd daemon, Linux a systemd timer, Windows a scheduled
# task. Each one is installed, looked for by the platform's own tool, and
# removed again.
#
# A machine with no scheduler — a container whose PID 1 is not systemd —
# is not a failure: there the tool has to say so plainly and stop.
#
#   SPINIP=./zig-out/bin/spinip tests/e2e_service.sh

set -u

SPINIP="${SPINIP:-./zig-out/bin/spinip}"
if [ ! -x "$SPINIP" ] && [ -x "$SPINIP.exe" ]; then SPINIP="$SPINIP.exe"; fi
TMP="$(mktemp -d 2>/dev/null || mktemp -d -t spinip)"
trap 'rm -rf "$TMP"' EXIT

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

UNAME="$(uname -s)"
case "$UNAME" in
Darwin) PLATFORM=macos ;;
MINGW* | MSYS* | CYGWIN*) PLATFORM=windows ;;
*) PLATFORM=linux ;;
esac

# Escalate only when the machine allows it without a prompt. A developer
# laptop with a password-protected sudo is skipped, not failed.
ESC=""
if [ "$PLATFORM" != "windows" ]; then
	if [ "$(id -u)" = "0" ]; then
		ESC=""
	elif command -v sudo >/dev/null 2>&1 && sudo -n true 2>/dev/null; then
		ESC="sudo -n"
	else
		printf 'SKIP: no passwordless sudo here\n' >&2
		exit 0
	fi
fi

run() {
	HOME="$TMP/home" $ESC "$SPINIP" "$@" >"$TMP/out" 2>"$TMP/err"
	echo $?
}
mkdir -p "$TMP/home"

# ------------------------------------------------------- no scheduler here

if [ "$PLATFORM" = "linux" ] && [ ! -d /run/systemd/system ]; then
	code="$(run service start)"
	check "$([ "$code" = "1" ] && echo 0 || echo 1)" "service start fails where there is no scheduler (got $code)"
	grep -q "systemd is not running here" "$TMP/err"
	check $? "and says why"
	printf '\n%d passed, %d failed\n' "$pass" "$fail"
	[ "$fail" -eq 0 ]
	exit
fi

# ------------------------------------------------------------- install

code="$(run service start)"
check "$([ "$code" = "0" ] && echo 0 || echo 1)" "service start exits 0"
[ "$code" = "0" ] || sed 's/^/    stderr: /' "$TMP/err" >&2

case "$PLATFORM" in
macos)
	check "$([ -f /Library/LaunchDaemons/com.spinip.spinip.plist ] && echo 0 || echo 1)" "the launchd plist is in place"
	launchctl print system/com.spinip.spinip >/dev/null 2>&1
	check $? "launchd knows the daemon"
	;;
linux)
	systemctl is-enabled spinip.timer >/dev/null 2>&1
	check $? "systemd has the timer enabled"
	systemctl is-active spinip.timer >/dev/null 2>&1
	check $? "and the timer is running"
	;;
windows)
	# MSYS turns a leading slash into a path, so /Query would reach
	# schtasks as a directory name. The doubled slash is the escape.
	schtasks //Query //TN spinip >/dev/null 2>&1
	check $? "the scheduled task is there"
	;;
esac

# The job runs the tool itself, and the tool's own verb.
case "$PLATFORM" in
macos)
	grep -q "<string>apply</string>" /Library/LaunchDaemons/com.spinip.spinip.plist
	check $? "the daemon runs spinip apply"
	;;
linux)
	grep -q "ExecStart=.* apply" /etc/systemd/system/spinip.service
	check $? "the timer runs spinip apply"
	;;
windows)
	# The LIST format pages, and a pipe cannot page: the action line never
	# arrives. The XML format does not page.
	schtasks //Query //TN spinip //XML >"$TMP/task.txt" 2>&1
	grep -qi "apply" "$TMP/task.txt"
	check $? "the task runs spinip apply"
	;;
esac

# --------------------------------------------------------------- remove

code="$(run service stop)"
check "$([ "$code" = "0" ] && echo 0 || echo 1)" "service stop exits 0"
[ "$code" = "0" ] || sed 's/^/    stderr: /' "$TMP/err" >&2

case "$PLATFORM" in
macos)
	check "$([ ! -f /Library/LaunchDaemons/com.spinip.spinip.plist ] && echo 0 || echo 1)" "the plist is gone"
	launchctl print system/com.spinip.spinip >/dev/null 2>&1
	[ $? -ne 0 ]
	check $? "launchd has forgotten the daemon"
	;;
linux)
	systemctl is-enabled spinip.timer >/dev/null 2>&1
	[ $? -ne 0 ]
	check $? "the timer is gone"
	;;
windows)
	schtasks //Query //TN spinip >/dev/null 2>&1
	[ $? -ne 0 ]
	check $? "the scheduled task is gone"
	;;
esac

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
