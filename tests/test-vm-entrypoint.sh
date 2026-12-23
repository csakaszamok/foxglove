#!/bin/sh
# Unit tests for vm/entrypoint.sh's egress-route hook. Run from the repo root. No sysbox needed: the directories it
# writes to are temporary, and its final `exec /sbin/init` is pointed at a mock in a copy of the script.
PASS=0
FAIL=0

pass() { echo "PASS: $1"; PASS=$((PASS+1)); }
fail() { echo "FAIL: $1"; FAIL=$((FAIL+1)); }

TMPDIR=$(mktemp -d)
trap 'rm -rf "$TMPDIR"' EXIT

mkdir -p "$TMPDIR/p9m/units" "$TMPDIR/etc"
touch "$TMPDIR/p9m/units/p9m-test.service" "$TMPDIR/p9m/sshd-p9m.conf"
printf 'worker01' > "$TMPDIR/etc/name"
printf '#!/bin/sh\ntouch "%s/init-ran"\n' "$TMPDIR" > "$TMPDIR/init"
chmod +x "$TMPDIR/init"
sed "s|exec /sbin/init|exec \"$TMPDIR/init\"|" vm/entrypoint.sh > "$TMPDIR/entrypoint.sh"
grep -q "$TMPDIR/init" "$TMPDIR/entrypoint.sh" || { echo "FAIL: could not point the entrypoint at the mock init"; exit 1; }

# route script: records whether the machine's env file (the first thing the entrypoint writes after the hook) existed
cat > "$TMPDIR/route" <<M
#!/bin/sh
if [ -e "$TMPDIR/run/env" ]; then echo late > "$TMPDIR/route-ran"; else echo early > "$TMPDIR/route-ran"; fi
exit \${ROUTE_RC:-0}
M
chmod +x "$TMPDIR/route"

# run_ep: fresh state; the caller sets EGRESS_ROUTE / ROUTE_RC. Sets rc and out.
run_ep() {
    rm -rf "$TMPDIR/run" "$TMPDIR/route-ran" "$TMPDIR/init-ran"
    out=$(INSTANCE_NAME_FILE="$TMPDIR/etc/name" FRP_TOKEN=t BASE_DOMAIN=x.local P9M_DIR="$TMPDIR/p9m" \
        P9M_RUN_DIR="$TMPDIR/run" P9M_UNIT_DIR="$TMPDIR/units" P9M_SSHD_DROPIN="$TMPDIR/sshd/00-p9m.conf" P9M_LINGER_DIR="$TMPDIR/linger" \
        sh "$TMPDIR/entrypoint.sh" 2>&1)
    rc=$?
}

# Test: the hook runs before anything else, and init still starts
EGRESS_ROUTE="$TMPDIR/route" run_ep
if [ "$rc" = 0 ] && [ "$(cat "$TMPDIR/route-ran")" = early ] && [ -f "$TMPDIR/init-ran" ] \
    && ! echo "$out" | grep -q WARNING; then
    pass "egress-route runs before the machine's files are written; init starts, no warning"
else
    fail "egress-route runs first (rc=$rc ran=$(cat "$TMPDIR/route-ran" 2>/dev/null) out=$out)"
fi

# Test: a failing route script only warns
EGRESS_ROUTE="$TMPDIR/route" ROUTE_RC=1 run_ep
if [ "$rc" = 0 ] && [ -f "$TMPDIR/route-ran" ] && [ -f "$TMPDIR/init-ran" ] \
    && echo "$out" | grep -q "WARNING: no default route: nothing gets out of this sandbox"; then
    pass "egress-route failure prints the warning and the start goes on"
else
    fail "egress-route failure (rc=$rc out=$out)"
fi

# Test: a missing script is skipped, silently
EGRESS_ROUTE="$TMPDIR/no-such-script" run_ep
if [ "$rc" = 0 ] && [ -f "$TMPDIR/init-ran" ] && ! echo "$out" | grep -q WARNING; then
    pass "a missing egress-route script is skipped"
else
    fail "missing egress-route script (rc=$rc out=$out)"
fi

# Test: the default is $P9M_DIR/egress-route.sh
cp "$TMPDIR/route" "$TMPDIR/p9m/egress-route.sh"
(unset EGRESS_ROUTE; run_ep; [ "$rc" = 0 ] && [ -f "$TMPDIR/route-ran" ] && [ -f "$TMPDIR/init-ran" ]) \
    && pass "the default script is \$P9M_DIR/egress-route.sh" \
    || fail "default script path"

# Test: logind stays out of the boot, but not where somebody lingers; and out again once nobody does. The units' folder
# is the same one all along, as if /run had been kept
logind="$TMPDIR/units/multi-user.target.wants/systemd-logind.service"
run_ep; none=$(readlink "$logind")
mkdir "$TMPDIR/linger"; run_ep; empty=$(readlink "$logind")
touch "$TMPDIR/linger/ann"; run_ep; lingers=$(readlink "$logind")
rm "$TMPDIR/linger/ann"; run_ep; again=$(readlink "$logind")
[ "$none $empty $lingers $again" = "/dev/null /dev/null  /dev/null" ] \
    && pass "logind is left out of the boot, but not where somebody lingers" \
    || fail "logind's link: none=$none empty=$empty lingers=$lingers again=$again"

echo "Results: $PASS passed, $FAIL failed"
[ $FAIL -eq 0 ]
