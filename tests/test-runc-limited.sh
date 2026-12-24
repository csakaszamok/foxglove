#!/bin/sh
# Unit tests for runc-limited. Run from the repo root (needs jq). runc is mocked on PATH: it prints its arguments.
PASS=0
FAIL=0

pass() { echo "PASS: $1"; PASS=$((PASS+1)); }
fail() { echo "FAIL: $1"; FAIL=$((FAIL+1)); }

TMPDIR=$(mktemp -d)
trap 'rm -rf "$TMPDIR"' EXIT
unset RUNC

mkdir -p "$TMPDIR/bin" "$TMPDIR/a bundle"
cat > "$TMPDIR/bin/runc" <<'M'
#!/bin/sh
for a in "$@"; do printf '[%s]' "$a"; done
echo
exit "${RUNC_RC:-0}"
M
chmod +x "$TMPDIR/bin/runc"
PATH="$TMPDIR/bin:$PATH"
script=$PWD/runc-limited
b=$TMPDIR/bundle
mkdir -p "$b"

config() { printf '{"linux":{"resources":%s}}' "$1" > "$b/config.json"; }
pids() { jq -c .linux.resources.pids "$b/config.json"; }
is() { got=$(pids); [ "$got" = "$1" ] && pass "$2" || fail "$2: $got"; }
check() { config "$1"; sh "$script" --root /r "$2" --bundle "$b" id >/dev/null; is "$3" "$4"; }
check '{}' create '{"limit":3000}' "no limit: 3000"
check '{"pids":{"limit":-1}}' create '{"limit":3000}' "--pids-limit -1: 3000"
check '{"pids":{"limit":0}}' create '{"limit":3000}' "a limit of 0: 3000"
check '{"pids":{"limit":100}}' create '{"limit":100}' "its owner's limit stays"
check '{"pids":{"limit":9000}}' create '{"limit":9000}' "a higher one of its owner's too"
check '{}' start null "only at create"

# the rest of config.json is kept
printf '{"process":{"args":["a b"]},"linux":{"resources":{"memory":{"limit":5}}}}' > "$b/config.json"
sh "$script" create --bundle "$b" id >/dev/null
got=$(jq -cS . "$b/config.json")
[ "$got" = '{"linux":{"resources":{"memory":{"limit":5},"pids":{"limit":3000}}},"process":{"args":["a b"]}}' ] \
    && pass "the rest of config.json is kept" || fail "the rest of config.json is kept: $got"
left=$(ls "$b")
[ "$left" = config.json ] && pass "no other file left in the bundle" || fail "no other file left in the bundle: $left"

# the ways to name the bundle
config '{}'; sh "$script" create -b "$b" id >/dev/null; is '{"limit":3000}' "-b DIR"
config '{}'; sh "$script" create "--bundle=$b" id >/dev/null; is '{"limit":3000}' "--bundle=DIR"
config '{}'; (cd "$b" && sh "$script" create id >/dev/null); is '{"limit":3000}' "no bundle argument: the current folder"
printf '{}' > "$TMPDIR/a bundle/config.json"
sh "$script" create --bundle "$TMPDIR/a bundle" id >/dev/null
got=$(jq -c .linux.resources.pids "$TMPDIR/a bundle/config.json")
[ "$got" = '{"limit":3000}' ] && pass "a bundle folder with a space" || fail "a bundle folder with a space: $got"

# runc gets the arguments as they are, and its exit code comes back
config '{}'
got=$(sh "$script" --root "/r r" --log-format json create --bundle "$b" --pid-file '/p *' '' id)
want="[--root][/r r][--log-format][json][create][--bundle][$b][--pid-file][/p *][][id]"
[ "$got" = "$want" ] && pass "arguments unchanged" || fail "arguments unchanged: $got"
rc=0; RUNC_RC=7 sh "$script" --root /r state id >/dev/null || rc=$?
[ "$rc" = 7 ] && pass "runc's exit code comes back" || fail "runc's exit code comes back: $rc"

# a config.json that cannot be read: create fails, runc is not asked
failed() {
    rc=0; got=$(sh "$script" create --bundle "$b" id 2>"$TMPDIR/stderr") || rc=$?
    [ "$rc" != 0 ] && [ -z "$got" ] && grep -q 'runc-limited: ' "$TMPDIR/stderr" \
        && pass "$1: create fails" || fail "$1: create fails (rc=$rc, runc: $got, stderr: $(cat "$TMPDIR/stderr"))"
}
printf 'not json' > "$b/config.json"; failed "a broken config.json"
[ "$(cat "$b/config.json")" = 'not json' ] && pass "the broken config.json is left as it is" || fail "the broken config.json is left as it is"
: > "$b/config.json"; failed "an empty config.json"
rm -f "$b/config.json"; failed "no config.json"

echo "Results: $PASS passed, $FAIL failed"
[ $FAIL -eq 0 ]
