#!/bin/sh
# Unit tests for runc-limited. Run from the repo root (needs jq). The real runc is mocked (RUNC): it prints its arguments.
PASS=0
FAIL=0

pass() { echo "PASS: $1"; PASS=$((PASS+1)); }
fail() { echo "FAIL: $1"; FAIL=$((FAIL+1)); }

TMPDIR=$(mktemp -d)
trap 'rm -rf "$TMPDIR"' EXIT

mkdir -p "$TMPDIR/bin" "$TMPDIR/a bundle"
cat > "$TMPDIR/bin/runc" <<'M'
#!/bin/sh
for a in "$@"; do printf '[%s]' "$a"; done
echo
exit "${RUNC_RC:-0}"
M
chmod +x "$TMPDIR/bin/runc"
export RUNC="$TMPDIR/bin/runc"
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
check '{}' run '{"limit":3000}' "run (BuildKit's steps) too"
check '{"pids":{"limit":100}}' run '{"limit":100}' "run: its owner's limit stays"
check '{}' start null "not at start"

# the subcommand is the first word that is no global option and no global option's value
# args <what is in pids after> <name> <arguments...>, run in the bundle's folder
args() {
    want=$1; name=$2; shift 2
    config '{}'; (cd "$b" && sh "$script" "$@" >/dev/null); is "$want" "$name"
}
args '{"limit":3000}' "after all global options" --debug --log /l --log-format json --root /r --criu /c --rootless auto --systemd-cgroup create id
args '{"limit":3000}' "after a global option with =" --root=/r --log=/l run id
# runc takes its long options with one dash too
args '{"limit":3000}' "after global options with one dash" -debug -log /l -log-format json -root /r -criu /c -rootless auto create id
args null "a root folder named create, with one dash" -root create state id
config '{}'; sh "$script" -root /r create -bundle "$b" id >/dev/null; is '{"limit":3000}' "-bundle DIR"
config '{}'; sh "$script" run "-bundle=$b" id >/dev/null; is '{"limit":3000}' "-bundle=DIR"
args null "a container with the id create" start create
args null "a container with the id run" --root /r delete run
args null "a root folder named create" --root create state id
args null "a log file named run" --log run kill id
args null "a command named run in exec" exec id run create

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

# it is installed as "runc", first on the PATH: it must run the real one, never itself
mkdir -p "$TMPDIR/sbin"; cp "$script" "$TMPDIR/sbin/runc"; chmod +x "$TMPDIR/sbin/runc"
got=$(PATH="$TMPDIR/sbin:$TMPDIR/bin:$PATH" timeout 5 runc state id)
[ "$got" = "[state][id]" ] && pass "as runc on the PATH: the real one, once" || fail "as runc on the PATH: the real one, once: $got"
got=$(unset RUNC; PATH="$TMPDIR/bin:$PATH" timeout 5 sh "$script" --version 2>/dev/null)
[ "$got" != "[--version]" ] && pass "without RUNC the real one is not looked up on the PATH" || fail "without RUNC the real one is not looked up on the PATH"
rc=0; got=$(PATH="$TMPDIR/sbin:$PATH" RUNC="$TMPDIR/sbin/runc" timeout 5 runc state id 2>&1) || rc=$?
[ "$rc" = 1 ] && [ "$got" = "runc-limited: $TMPDIR/sbin/runc is this wrapper itself" ] \
    && pass "told to run itself: refuses" || fail "told to run itself: refuses (rc=$rc: $got)"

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
