#!/bin/sh
# Unit tests for egress-route.sh. Run from the repo root. ip is mocked on PATH and records its arguments.
PASS=0
FAIL=0

pass() { echo "PASS: $1"; PASS=$((PASS+1)); }
fail() { echo "FAIL: $1"; FAIL=$((FAIL+1)); }

TMPDIR=$(mktemp -d)
trap 'rm -rf "$TMPDIR"' EXIT

mkdir -p "$TMPDIR/bin"
cat > "$TMPDIR/bin/ip" <<'M'
#!/bin/sh
echo "$*" >> "$TMPDIR/calls"
exit "${IP_RC:-0}"
M
chmod +x "$TMPDIR/bin/ip"
export TMPDIR

# run_er: fresh calls log; the caller sets EGRESS_GATEWAY / IP_RC in the environment. Sets rc, calls and err.
run_er() {
    : > "$TMPDIR/calls"
    PATH="$TMPDIR/bin:$PATH" sh egress-route.sh 2>"$TMPDIR/stderr" >"$TMPDIR/stdout"
    rc=$?
    calls=$(cat "$TMPDIR/calls")
    err=$(cat "$TMPDIR/stderr")
}

# Test: a valid address sets exactly the default route
EGRESS_GATEWAY=10.213.0.1 run_er
if [ "$rc" = 0 ] && [ "$calls" = "route replace default via 10.213.0.1" ]; then
    pass "sets the default route via EGRESS_GATEWAY"
else
    fail "sets the default route (rc=$rc calls='$calls')"
fi

# Test: unset does nothing
(unset EGRESS_GATEWAY; run_er; [ "$rc" = 0 ] && [ -z "$calls" ]) \
    && pass "unset EGRESS_GATEWAY: ip not called, exit 0" \
    || fail "unset EGRESS_GATEWAY"

# Test: empty does nothing
EGRESS_GATEWAY= run_er
if [ "$rc" = 0 ] && [ -z "$calls" ]; then
    pass "empty EGRESS_GATEWAY: ip not called, exit 0"
else
    fail "empty EGRESS_GATEWAY (rc=$rc calls='$calls')"
fi

# Test: anything but an IPv4 address is refused without calling ip
for bad in '1.1.1.1; reboot' '1.1.1' '1.1.1.1.1' '1.1.1.1.' '.1.1.1.1' '1..1.1' 'a.b.c.d' '1.1.1.1 ' ' 1.1.1.1' '1.1.1.1
2.2.2.2' '::1' '-h'; do
    EGRESS_GATEWAY=$bad run_er
    if [ "$rc" = 1 ] && [ -z "$calls" ] && [ -n "$err" ]; then
        pass "refuses '$(printf %s "$bad" | tr '\n' '|')'"
    else
        fail "refuses '$bad' (rc=$rc calls='$calls' err='$err')"
    fi
done

# Test: ip failing is exit 1 with a message
EGRESS_GATEWAY=10.213.0.1 IP_RC=2 run_er
if [ "$rc" = 1 ] && [ -n "$err" ]; then
    pass "ip failing: exit 1 with a message on stderr"
else
    fail "ip failing (rc=$rc err='$err')"
fi

echo "Results: $PASS passed, $FAIL failed"
[ $FAIL -eq 0 ]
