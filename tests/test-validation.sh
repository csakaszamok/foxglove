#!/bin/sh
PASS=0
FAIL=0

pass() { echo "PASS: $1"; PASS=$((PASS+1)); }
fail() { echo "FAIL: $1"; FAIL=$((FAIL+1)); }

TMPDIR=$(mktemp -d)
trap "rm -rf $TMPDIR" EXIT

# Mock s6-svscan so entrypoint can complete without it
mkdir -p "$TMPDIR/bin"
printf '#!/bin/sh\nexit 0\n' > "$TMPDIR/bin/s6-svscan"
chmod +x "$TMPDIR/bin/s6-svscan"

run_ep() {
    # FRPC_CONFIG_DIR overrides where entrypoint writes frpc.toml
    PATH="$TMPDIR/bin:$PATH" FRPC_CONFIG_DIR="$TMPDIR/frpc" FOXGLOVE_RUN_DIR="$TMPDIR/run" \
        FOXGLOVE_SERVICES_DIR="$PWD/services" sh entrypoint.sh 2>&1
}

# Test: fails when instance name file missing
result=$(INSTANCE_NAME_FILE=/tmp/no-such-file-xyz \
    FRP_SERVER_ADDR=a FRP_SERVER_PORT=7000 FRP_TOKEN=t BASE_DOMAIN=x.local \
    run_ep || true)
if echo "$result" | grep -qi "instance"; then
    pass "detects missing instance name file"
else
    fail "detects missing instance name file (got: $result)"
fi

# Test: fails when instance name file is empty
printf '' > "$TMPDIR/name-empty"
result=$(INSTANCE_NAME_FILE="$TMPDIR/name-empty" \
    FRP_SERVER_ADDR=a FRP_SERVER_PORT=7000 FRP_TOKEN=t BASE_DOMAIN=x.local \
    run_ep || true)
if echo "$result" | grep -qi "empty\|instance"; then
    pass "detects empty instance name file"
else
    fail "detects empty instance name file (got: $result)"
fi

printf 'worker01' > "$TMPDIR/name"

# Test: fails when BASE_DOMAIN is missing
result=$(INSTANCE_NAME_FILE="$TMPDIR/name" \
    FRP_SERVER_ADDR=a FRP_SERVER_PORT=7000 FRP_TOKEN=t \
    run_ep || true)
if echo "$result" | grep -q "BASE_DOMAIN"; then
    pass "detects missing BASE_DOMAIN"
else
    fail "detects missing BASE_DOMAIN (got: $result)"
fi

# Test: succeeds with all required config present and writes frpc.toml
mkdir -p "$TMPDIR/frpc"
result=$(INSTANCE_NAME_FILE="$TMPDIR/name" \
    FRP_SERVER_ADDR=frp.example.com FRP_SERVER_PORT=7000 FRP_TOKEN=secret BASE_DOMAIN=my.local \
    run_ep)
if [ -f "$TMPDIR/frpc/frpc.toml" ] && grep -q "frp.example.com" "$TMPDIR/frpc/frpc.toml"; then
    pass "writes frpc.toml with server address when all config present"
else
    fail "writes frpc.toml when all config present (got: $result)"
fi

# Test: the first frpc.toml has the sandbox's SSH and Docker exactly as frpc.tmpl does (else docker-gen's reload would
# close them for a moment), and not the readiness marker
own() { awk -v RS= '/name = "[^"]*[.](ssh|docker)"/ && /^\[\[proxies\]\]/'; }
from_tmpl=$(sed '/^#/d; s/{{ \$instanceName }}/worker01/' frpc.tmpl | own)
if [ -n "$from_tmpl" ] && [ "$(own < "$TMPDIR/frpc/frpc.toml")" = "$from_tmpl" ] && ! grep -q '[.]ready"' "$TMPDIR/frpc/frpc.toml"; then
    pass "the first frpc.toml has frpc.tmpl's SSH and Docker proxies, without the readiness marker"
else
    fail "the first frpc.toml: $(cat "$TMPDIR/frpc/frpc.toml") / frpc.tmpl: $from_tmpl"
fi

# Test: FRP_SERVER_ADDR/PORT defaults are exported (docker-gen renders frpc.tmpl from env)
printf '#!/bin/sh\nenv > "%s"\n' "$TMPDIR/env" > "$TMPDIR/bin/s6-svscan"
result=$(unset FRP_SERVER_ADDR FRP_SERVER_PORT; INSTANCE_NAME_FILE="$TMPDIR/name" \
    FRP_TOKEN=secret BASE_DOMAIN=my.local \
    run_ep)
if grep -q '^FRP_SERVER_ADDR=frps$' "$TMPDIR/env" && grep -q '^FRP_SERVER_PORT=7000$' "$TMPDIR/env"; then
    pass "exports FRP_SERVER_ADDR/FRP_SERVER_PORT defaults to s6"
else
    fail "exports FRP_SERVER_ADDR/FRP_SERVER_PORT defaults (env: $(grep FRP_ "$TMPDIR/env"))"
fi

# Test: kata-prepare runs before s6 and its failure stops startup
printf '#!/bin/sh\ntouch "%s/s6-ran"\n' "$TMPDIR" > "$TMPDIR/bin/s6-svscan"
printf '#!/bin/sh\ntouch "%s/kata-ran"\nexit 0\n' "$TMPDIR" > "$TMPDIR/kata-ok"
printf '#!/bin/sh\ntouch "%s/kata-ran"\nexit 1\n' "$TMPDIR" > "$TMPDIR/kata-bad"
chmod +x "$TMPDIR/kata-ok" "$TMPDIR/kata-bad"
rm -f "$TMPDIR/s6-ran" "$TMPDIR/kata-ran"
KATA_PREPARE="$TMPDIR/kata-ok" INSTANCE_NAME_FILE="$TMPDIR/name" \
    FRP_TOKEN=secret BASE_DOMAIN=my.local run_ep >/dev/null
ok_rc=$?
ok_ran=no; [ -f "$TMPDIR/s6-ran" ] && [ -f "$TMPDIR/kata-ran" ] && ok_ran=yes
rm -f "$TMPDIR/s6-ran" "$TMPDIR/kata-ran"
KATA_PREPARE="$TMPDIR/kata-bad" INSTANCE_NAME_FILE="$TMPDIR/name" \
    FRP_TOKEN=secret BASE_DOMAIN=my.local run_ep >/dev/null
bad_rc=$?
if [ $ok_rc -eq 0 ] && [ "$ok_ran" = yes ] && [ $bad_rc -ne 0 ] \
    && [ -f "$TMPDIR/kata-ran" ] && [ ! -f "$TMPDIR/s6-ran" ]; then
    pass "kata-prepare runs before s6 and its failure stops startup"
else
    fail "kata-prepare hook (ok_rc=$ok_rc ok_ran=$ok_ran bad_rc=$bad_rc)"
fi

# Test: egress-route runs before s6, its failure only warns, and a missing script is skipped
printf '#!/bin/sh\ntouch "%s/s6-ran"\n' "$TMPDIR" > "$TMPDIR/bin/s6-svscan"
printf '#!/bin/sh\ntouch "%s/route-ran"\nexit 1\n' "$TMPDIR" > "$TMPDIR/route-bad"
chmod +x "$TMPDIR/route-bad"
rm -f "$TMPDIR/s6-ran" "$TMPDIR/route-ran"
out=$(EGRESS_ROUTE="$TMPDIR/route-bad" INSTANCE_NAME_FILE="$TMPDIR/name" \
    FRP_TOKEN=secret BASE_DOMAIN=my.local run_ep)
bad_rc=$?
bad_ran=no; [ -f "$TMPDIR/route-ran" ] && [ -f "$TMPDIR/s6-ran" ] && bad_ran=yes
rm -f "$TMPDIR/s6-ran"
EGRESS_ROUTE="$TMPDIR/no-such-script" INSTANCE_NAME_FILE="$TMPDIR/name" \
    FRP_TOKEN=secret BASE_DOMAIN=my.local run_ep >/dev/null
missing_rc=$?
if [ $bad_rc -eq 0 ] && [ "$bad_ran" = yes ] && [ $missing_rc -eq 0 ] && [ -f "$TMPDIR/s6-ran" ] \
    && echo "$out" | grep -q "WARNING: no default route: nothing gets out of this sandbox"; then
    pass "egress-route failure only warns; a missing script is skipped"
else
    fail "egress-route hook (bad_rc=$bad_rc bad_ran=$bad_ran missing_rc=$missing_rc out=$out)"
fi

# Test: every start makes the folders of s6 anew, one for each program
mkdir -p "$TMPDIR/run/services/old" "$TMPDIR/run/stopping"
INSTANCE_NAME_FILE="$TMPDIR/name" FRP_TOKEN=secret BASE_DOMAIN=my.local run_ep >/dev/null
got=$(ls "$TMPDIR/run/services" | tr '\n' ' ')
if [ "$got" = "docker-gen dockerd frpc prune-on-stop sshd " ] && [ ! -e "$TMPDIR/run/stopping" ] \
    && [ -f "$TMPDIR/run/services/dockerd/run" ] && [ "$(cat "$TMPDIR/run/services/dockerd/timeout-kill")" = 60000 ] \
    && [ -s "$TMPDIR/run/pid" ]; then
    pass "the folders of s6 are made anew at every start"
else
    fail "the folders of s6 (got: $got)"
fi

echo "Results: $PASS passed, $FAIL failed"
[ $FAIL -eq 0 ]
