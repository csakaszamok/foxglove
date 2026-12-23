#!/bin/sh
# Unit tests for vm/machine-id.sh, on a folder in place of the machine's root. Run from the repo root, on Linux.
PASS=0
FAIL=0
pass() { echo "PASS: $1"; PASS=$((PASS+1)); }
fail() { echo "FAIL: $1"; FAIL=$((FAIL+1)); }
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
run() { MACHINE_ROOT="$T" IMAGE_MACHINE_IDS=vm/image-machine-ids sh vm/machine-id.sh >/dev/null; }
id() { cat "$T/etc/machine-id"; }
OLD=fb652f7fba7b42ee979eb47ce90b476e # 0.15.0's

mkdir -p "$T/etc" "$T/var/lib/dbus" "$T/var/log/journal/$OLD"
echo $OLD > "$T/etc/machine-id"; echo $OLD > "$T/var/lib/dbus/machine-id"; echo log > "$T/var/log/journal/$OLD/system.journal"
run; rc=$?; new=$(id)
[ "$rc" = 0 ] && [ "$new" != $OLD ] && echo "$new" | grep -qxE '[0-9a-f]{32}' && pass "an image's id is replaced" || fail "an image's id: rc=$rc, $new"
[ "$(readlink "$T/var/lib/dbus/machine-id")" = /etc/machine-id ] && pass "D-Bus reads the same id" || fail "D-Bus's id"
[ -f "$T/var/log/journal/$new/system.journal" ] && [ ! -e "$T/var/log/journal/$OLD" ] && pass "the log so far moves along" || fail "the journal's folder"
run; [ "$(id)" = "$new" ] && pass "and it stays at the next start" || fail "replaced again"
rm -f "$T/etc/machine-id"; : > "$T/etc/machine-id"; run; rc=$?
[ "$rc" = 0 ] && [ ! -s "$T/etc/machine-id" ] && pass "an empty one is left to systemd" || fail "an empty one"
rm -f "$T/etc/machine-id"; run; rc=$?
[ "$rc" = 0 ] && [ ! -e "$T/etc/machine-id" ] && pass "a missing one is left to systemd" || fail "a missing one"
echo "Results: $PASS passed, $FAIL failed"
[ $FAIL -eq 0 ]
