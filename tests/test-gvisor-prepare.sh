#!/bin/sh
# Unit tests for gvisor-prepare.sh. Run from the repo root. mount/umount are mocked on PATH.
PASS=0
FAIL=0

pass() { echo "PASS: $1"; PASS=$((PASS+1)); }
fail() { echo "FAIL: $1"; FAIL=$((FAIL+1)); }

TMPDIR=$(mktemp -d)
cleanup() { chmod -R u+rwx "$TMPDIR" 2>/dev/null; rm -rf "$TMPDIR"; }
trap cleanup EXIT

mkdir -p "$TMPDIR/bin"
# mount: log; MOUNT_FIX=1 makes "remount,rw $CGROUP_DIR" succeed by making the dir writable
cat > "$TMPDIR/bin/mount" <<'M'
#!/bin/sh
echo "mount $*" >> "$TMPDIR/calls"
if [ "${MOUNT_FIX:-}" = 1 ] && [ "$*" = "-o remount,rw $CGROUP_DIR" ]; then chmod 755 "$CGROUP_DIR"; fi
exit 0
M
cat > "$TMPDIR/bin/umount" <<'M'
#!/bin/sh
echo "umount $*" >> "$TMPDIR/calls"
exit "${UMOUNT_RC:-0}"
M
chmod +x "$TMPDIR/bin/mount" "$TMPDIR/bin/umount"
export TMPDIR

IS_ROOT=0
[ "$(id -u)" = 0 ] && IS_ROOT=1

# run_gp: fresh calls log; extra env passed by the caller via the environment
run_gp() {
    : > "$TMPDIR/calls"
    PATH="$TMPDIR/bin:$PATH" RESOLV_CONF="$TMPDIR/resolv.conf" CGROUP_DIR="$TMPDIR/cgroup" \
        sh gvisor-prepare.sh 2>"$TMPDIR/stderr" >"$TMPDIR/stdout"
}
# a cgroup tree as gVisor has it: v1, with a pids folder
reset_cgroup() {
    chmod -R u+rwx "$TMPDIR/cgroup" 2>/dev/null; rm -rf "$TMPDIR/cgroup"
    mkdir -p "$TMPDIR/cgroup/pids"; echo max > "$TMPDIR/cgroup/pids/pids.max"
}

# Test: dns written
reset_cgroup
rc=0; DNS_SERVER=10.0.0.3 run_gp || rc=$?
if [ "$rc" = 0 ] && [ "$(cat "$TMPDIR/resolv.conf" 2>/dev/null)" = "nameserver 10.0.0.3
options ndots:0" ] && grep -qxF "umount $TMPDIR/resolv.conf" "$TMPDIR/calls"; then
    pass "dns written"
else
    fail "dns written (rc=$rc, resolv: $(cat "$TMPDIR/resolv.conf" 2>&1), calls: $(cat "$TMPDIR/calls"))"
fi

# Test: dns unset leaves resolv.conf
reset_cgroup
printf 'nameserver 1.2.3.4\n' > "$TMPDIR/resolv.conf"
rc=0; (unset DNS_SERVER; run_gp) || rc=$?
if [ "$rc" = 0 ] && [ "$(cat "$TMPDIR/resolv.conf")" = "nameserver 1.2.3.4" ] && ! grep -q '^umount' "$TMPDIR/calls"; then
    pass "dns unset leaves resolv.conf"
else
    fail "dns unset leaves resolv.conf (rc=$rc, calls: $(cat "$TMPDIR/calls"))"
fi

# Test: warning when resolv.conf uses Docker's embedded DNS and DNS_SERVER is unset
reset_cgroup
printf 'nameserver 127.0.0.11\n' > "$TMPDIR/resolv.conf"
rc=0; (unset DNS_SERVER; run_gp) || rc=$?
if [ "$rc" = 0 ] && grep -q 'warning.*127.0.0.11.*DNS_SERVER' "$TMPDIR/stderr" && [ "$(cat "$TMPDIR/resolv.conf")" = "nameserver 127.0.0.11" ]; then
    pass "embedded DNS warning"
else
    fail "embedded DNS warning (rc=$rc, stderr: $(cat "$TMPDIR/stderr"))"
fi

# Test: umount failure tolerated
reset_cgroup
rm -f "$TMPDIR/resolv.conf"
rc=0; UMOUNT_RC=1 DNS_SERVER=10.0.0.3 run_gp || rc=$?
if [ "$rc" = 0 ] && [ "$(sed -n 1p "$TMPDIR/resolv.conf")" = "nameserver 10.0.0.3" ]; then
    pass "umount failure tolerated"
else
    fail "umount failure tolerated (rc=$rc)"
fi

# Test: the sandbox's own processes get a limit, and a writable cgroup tree is not remounted
reset_cgroup
rc=0; run_gp || rc=$?
if [ "$rc" = 0 ] && [ "$(cat "$TMPDIR/cgroup/pids/pids.max")" = 3000 ] && ! grep -qF "$TMPDIR/cgroup" "$TMPDIR/calls" \
    && [ "$(ls -A "$TMPDIR/cgroup")" = pids ]; then
    pass "process limit of 3000"
else
    fail "process limit of 3000 (rc=$rc, pids.max: $(cat "$TMPDIR/cgroup/pids/pids.max"), calls: $(cat "$TMPDIR/calls"))"
fi

# Test: no pids folder (not gVisor): exit 1, naming the runtime
reset_cgroup; rm -rf "$TMPDIR/cgroup/pids"
rc=0; run_gp || rc=$?
if [ "$rc" = 1 ] && grep -qF -- '--runtime gvisor' "$TMPDIR/stderr"; then
    pass "no pids folder: exit 1"
else
    fail "no pids folder: exit 1 (rc=$rc, stderr: $(cat "$TMPDIR/stderr"))"
fi

if [ "$IS_ROOT" = 1 ]; then
    echo "SKIP: cgroup read-only then fixed (root ignores chmod 555)"
    echo "SKIP: cgroup stays read-only: exit 1 (root ignores chmod 555)"
    echo "SKIP: pids.max cannot be written: exit 1 (root ignores chmod 444)"
else
    # Test: cgroup read-only then fixed
    reset_cgroup; chmod 555 "$TMPDIR/cgroup"
    rc=0; MOUNT_FIX=1 run_gp || rc=$?
    if [ "$rc" = 0 ] && grep -qF -- "-o remount,rw $TMPDIR/cgroup" "$TMPDIR/calls" && [ "$(cat "$TMPDIR/cgroup/pids/pids.max")" = 3000 ]; then
        pass "cgroup read-only then fixed"
    else
        fail "cgroup read-only then fixed (rc=$rc, calls: $(cat "$TMPDIR/calls"))"
    fi

    # Test: cgroup stays read-only: exit 1
    reset_cgroup; chmod 555 "$TMPDIR/cgroup"
    rc=0; run_gp || rc=$?
    if [ "$rc" = 1 ] && grep -qF "/sys/fs/cgroup is not writable ($TMPDIR/cgroup)" "$TMPDIR/stderr"; then
        pass "cgroup stays read-only: exit 1"
    else
        fail "cgroup stays read-only: exit 1 (rc=$rc, stderr: $(cat "$TMPDIR/stderr"))"
    fi

    # Test: the limit cannot be written: exit 1, not a sandbox without one
    reset_cgroup; chmod 444 "$TMPDIR/cgroup/pids/pids.max"
    rc=0; run_gp || rc=$?
    if [ "$rc" = 1 ] && grep -qF "gvisor-prepare: could not set the process limit" "$TMPDIR/stderr"; then
        pass "pids.max cannot be written: exit 1"
    else
        fail "pids.max cannot be written: exit 1 (rc=$rc, stderr: $(cat "$TMPDIR/stderr"))"
    fi
fi

echo "Results: $PASS passed, $FAIL failed"
[ $FAIL -eq 0 ]
