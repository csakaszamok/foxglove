#!/bin/sh
# Unit tests for service-finish.sh: how long it waits before a program is started again. `sleep` is replaced by one that
# only counts. Run from the repo root, on Linux.
PASS=0
FAIL=0
pass() { echo "PASS: $1"; PASS=$((PASS+1)); }
fail() { echo "FAIL: $1"; FAIL=$((FAIL+1)); }
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
FINISH=$PWD/service-finish.sh
mkdir -p "$T/bin" "$T/run/services/frpc" "$T/run/services/dockerd"
printf '#!/bin/sh\necho >> "%s/slept"\n[ -z "$STOP_NOW" ] || mkdir -p "%s/run/stopping"\n' "$T" "$T" > "$T/bin/sleep"
chmod 755 "$T/bin/sleep"
# ended <program> <seconds it ran>: the pause that follows
ended() {
    read -r now _ < /proc/uptime
    : > "$T/slept"
    (cd "$T/run/services/$1" && echo $((${now%.*} - $2)) > started && PATH=$T/bin:$PATH sh "$FINISH" 1 0 >/dev/null)
    wc -l < "$T/slept" | tr -d ' '
}
pauses() { i=0; out=; while [ $i -lt "$3" ]; do out="$out$(ended "$1" "$2") "; i=$((i+1)); done; echo "$out"; }
is() { [ "$2" = "$3" ] && pass "$1" || fail "$1: $2, not $3"; }

is "dockerd: the pause grows to 5 s" "$(pauses dockerd 0 8)" "0 1 2 3 4 5 5 5 "
is "dockerd: none after a run of 5 s" "$(ended dockerd 5)" 0
is "frpc: the pause grows" "$(pauses frpc 0 5)" "0 1 2 3 4 "
is "frpc: a try that took 10 s to fail is no good run" "$(ended frpc 10)" 5
pauses frpc 0 30 >/dev/null
is "frpc: to 30 s at most" "$(ended frpc 0)" 30
is "frpc: none after a good run" "$(ended frpc 31)" 0
is "frpc: and it grows from the start again" "$(pauses frpc 0 3)" "0 1 2 "
is "a stop ends the pause" "$(STOP_NOW=1; export STOP_NOW; ended frpc 0)" 1
is "no pause during a stop" "$(ended frpc 0)" 0
echo "Results: $PASS passed, $FAIL failed"
[ $FAIL -eq 0 ]
