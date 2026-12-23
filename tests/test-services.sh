#!/bin/bash
# Integration test of the programs under s6 (services/):
#   - SSH through frps works while dockerd is held back, and Docker and an app follow
#   - each program, killed with SIGKILL, is started again and the sandbox works as before
#   - a program that fails at once each time is tried again with a growing pause, and the rest works meanwhile
#   - a stop during the start ends the sandbox, soon and with nothing left running
#   - a stop kills a program that does not end by itself, after its timeout-kill
#   - while frps is away frpc is tried less and less often, and is back within 30 s once frps is
#   - after a kill -9 of everything a start brings all of it back
#
# Runs against the host Docker daemon. Usage:
#   IMAGE=foxglove:dind-ci RUN_OPTS=--privileged bash tests/test-services.sh
#   IMAGE=foxglove:sysbox-ci RUN_OPTS=--runtime=sysbox-runc bash tests/test-services.sh
set -u
export MSYS_NO_PATHCONV=1 # Git Bash on Windows: don't rewrite /etc/... args

IMAGE=${IMAGE:?set IMAGE to the foxglove image under test}
RUN_OPTS=${RUN_OPTS:---privileged}
INNER_IMAGE=${INNER_IMAGE:-nginx:alpine}
FRPS_IMAGE=${FRPS_IMAGE:-fatedier/frps:v0.62.1}
P=fgsvc-$$ NET=fgsvc-$$-net FRPS=fgsvc-$$-frps
ALL="dockerd prune-on-stop frpc docker-gen sshd"
PASS=0 FAIL=0
pass() { echo "PASS: $1"; PASS=$((PASS + 1)); }
fail() { echo "FAIL: $1"; FAIL=$((FAIL + 1)); }
W=$(mktemp -d)
trap 'docker rm -fv "$P-main" "$P-held" "$P-bad" "$P-early" "$P-deaf" "$P-away" "$FRPS" "$P-client" >/dev/null 2>&1; docker network rm "$NET" >/dev/null 2>&1; rm -rf "$W"' EXIT
wait_for() { local end=$(($(date +%s) + $1)); shift; until "$@" >/dev/null 2>&1; do [ "$(date +%s)" -ge "$end" ] && return 1; sleep 0.2; done; }
ago() { awk -v a="$1" -v b="$(date +%s.%N)" 'BEGIN { printf "%.1f", b - a }'; }

# new <name> [docker create options]: a sandbox, not started
new() {
    # shellcheck disable=SC2086
    docker create ${2:-} --name "$P-$1" --network "$NET" $RUN_OPTS -e FRP_SERVER_ADDR="$FRPS" -e FRP_SERVER_PORT=7000 \
        -e FRP_TOKEN=t -e BASE_DOMAIN=test.local "$IMAGE" >/dev/null || exit 2
    docker cp "$W/instance/." "$P-$1:/etc/instance" >/dev/null
}
# The client stays, so that a try costs no container start
ssh_frps() { docker exec "$P-client" ssh -i /tmp/key -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o ConnectTimeout=3 "root@$FRPS" "$@"; }
app() { docker exec "$P-client" curl -fsS -m 3 -H "Host: fgsvc-$1.test.local" "http://$FRPS:8080/" | grep -q 'Welcome to nginx'; }
pid_of() { docker exec "$P-main" s6-svstat -o pid "/run/foxglove/services/$1"; }
inner() { docker exec "$P-main" docker "$@"; }
all_up() { # <container>: every program runs, and has for 2 s
    # shellcheck disable=SC2016
    docker exec "$P-$1" sh -c 'cd /run/foxglove/services && for s in '"$ALL"'; do set -- $(s6-svstat -o up,updownfor "$s"); [ "$1" = true ] && [ "$2" -ge 2 ] || exit 1; done'
}

echo "==> Image under test: $IMAGE ($RUN_OPTS)"
mkdir -p "$W/instance" "$W/frp"
echo fgsvc > "$W/instance/name"
ssh-keygen -q -t ed25519 -N '' -f "$W/key"
cp "$W/key.pub" "$W/instance/authorized_keys"
docker network create "$NET" >/dev/null
docker create --name "$FRPS" --network "$NET" "$FRPS_IMAGE" -c /etc/frp/frps.toml >/dev/null
printf 'bindPort = 7000\nvhostHTTPPort = 8080\n[auth]\ntoken = "t"\n' > "$W/frp/frps.toml"
docker cp "$W/frp/." "$FRPS:/etc/frp" >/dev/null
docker start "$FRPS" >/dev/null
docker run -d --init --name "$P-client" --network "$NET" --entrypoint sleep "$IMAGE" 1d >/dev/null
docker cp "$W/key" "$P-client:/tmp/key" >/dev/null
docker exec "$P-client" sh -c 'chown root /tmp/key; chmod 600 /tmp/key'

# --- 1. dockerd held back for 15 s: the step before it takes that long
new held
printf '#!/bin/sh\nsleep 15\n' > "$W/held.sh"; chmod 755 "$W/held.sh"
docker cp "$W/held.sh" "$P-held:/usr/local/bin/cleanup-stale-docker.sh" >/dev/null
t=$(date +%s.%N)
docker start "$P-held" >/dev/null
if wait_for 12 ssh_frps true; then echo "MEASURE: SSH through frps $(ago "$t") s after docker start, dockerd held back"
    ssh_frps 'pgrep -x dockerd' >/dev/null && fail "dockerd was not held back: the test shows nothing" || pass "SSH through frps works before dockerd runs"
else fail "no SSH through frps while dockerd is held back"; docker logs --tail 30 "$P-held"; fi
ssh_frps 'echo early > /tmp/early'
wait_for 60 ssh_frps docker info && pass "the inner Docker follows" || fail "the inner Docker did not follow"
[ "$(ssh_frps cat /tmp/early 2>&1)" = early ] && pass "a file put in /tmp before dockerd ran is there" || fail "a file put in /tmp before dockerd ran is gone"
docker rm -fv "$P-held" >/dev/null

# --- 2. a stop during the start, of a new sandbox each time: as PID 1, and with Docker's small init (p9m's sysbox)
for init in "" --init; do for d in 0 0.1 0.2 0.3 0.5 0.8 1.2; do
    new early "$init"
    docker start "$P-early" >/dev/null; sleep "$d"
    t=$(date +%s.%N); docker stop -t 60 "$P-early" >/dev/null; took=$(ago "$t")
    code=$(docker inspect -f '{{.State.ExitCode}}' "$P-early")
    # 143: SIGTERM while the entrypoint still ran; else as after any stop
    case "$code" in 0|143) ok=1 ;; *) ok= ;; esac
    [ -n "$ok" ] && awk -v s="$took" 'BEGIN { exit !(s < 20) }' && pass "a stop $d s after the start ${init:-(no init)}: $took s, exit code $code" \
        || { fail "a stop $d s after the start ${init:-(no init)}: $took s, exit code $code"; docker logs --tail 20 "$P-early"; }
    [ "$init$d" = --init1.2 ] || docker rm -fv "$P-early" >/dev/null
done; done
docker start "$P-early" >/dev/null
wait_for 60 all_up early && wait_for 60 docker exec "$P-early" docker info && pass "after an early stop it starts as usual" || fail "it does not start after an early stop"
docker rm -fv "$P-early" >/dev/null

# --- 3. dockerd that fails at once, every time
new bad
echo '{ "no-such-option": true }' > "$W/daemon.json"
docker cp "$W/daemon.json" "$P-bad:/etc/docker/daemon.json" >/dev/null 2>&1 \
    || { mkdir -p "$W/docker"; cp "$W/daemon.json" "$W/docker/"; docker cp "$W/docker" "$P-bad:/etc/" >/dev/null; }
docker start "$P-bad" >/dev/null
sleep 25
n=$(docker logs "$P-bad" 2>&1 | grep -c 'foxglove: dockerd ended (exit code .*), starting it again')
[ "$n" -ge 3 ] && [ "$n" -le 9 ] && pass "a dockerd that cannot start is tried again, with a pause ($n times in 25 s)" || { fail "dockerd was tried $n times in 25 s"; docker logs --tail 30 "$P-bad"; }
ssh_frps true && pass "SSH works without the inner Docker" || fail "no SSH without the inner Docker"
t=$(date +%s.%N); docker stop -t 60 "$P-bad" >/dev/null; took=$(ago "$t"); code=$(docker inspect -f '{{.State.ExitCode}}' "$P-bad")
[ "$code" = 0 ] && awk -v s="$took" 'BEGIN { exit !(s < 20) }' && pass "and it stops in $took s with exit code 0" || fail "its stop: $took s, exit code $code"
docker rm -fv "$P-bad" >/dev/null

# --- 3b. a program that ignores SIGTERM: killed after its timeout-kill (sshd's: 10 s), and the stop goes on
new deaf
printf '#!/bin/sh\ntrap "" TERM\necho deaf runs\nwhile :; do sleep 1; done\n' > "$W/deaf.sh"; chmod 755 "$W/deaf.sh"
docker cp "$W/deaf.sh" "$P-deaf:/etc/foxglove/services/sshd/run" >/dev/null
docker start "$P-deaf" >/dev/null
wait_for 60 docker exec "$P-deaf" docker info
docker logs "$P-deaf" 2>&1 | grep -q 'deaf runs' || fail "the deaf program does not run: the test shows nothing"
t=$(date +%s.%N); docker stop -t 90 "$P-deaf" >/dev/null; took=$(ago "$t"); code=$(docker inspect -f '{{.State.ExitCode}}' "$P-deaf")
log=$(docker logs "$P-deaf" 2>&1)
if echo "$log" | grep -q 'foxglove: stopped: sshd (signal 9)' && echo "$log" | grep -q 'foxglove: stopped: dockerd (exit code 0)' \
    && [ "$code" = 0 ] && awk -v s="$took" 'BEGIN { exit !(s >= 10 && s < 40) }'; then pass "a program that ignores SIGTERM is killed after 10 s, the rest ends by itself ($took s)"
else fail "a program that ignores SIGTERM: $took s, exit code $code"; echo "$log" | tail -20; fi
docker rm -fv "$P-deaf" >/dev/null

# --- 3c. frps away at the start
docker stop -t 5 "$FRPS" >/dev/null
new away
docker start "$P-away" >/dev/null
sleep 45
n=$(docker logs "$P-away" 2>&1 | grep -c 'foxglove: frpc ended')
[ "$n" -ge 3 ] && [ "$n" -le 11 ] && pass "without frps frpc is tried less and less often ($n times in 45 s)" || { fail "without frps frpc was tried $n times in 45 s"; docker logs --tail 30 "$P-away"; }
docker start "$FRPS" >/dev/null; t=$(date +%s.%N)
wait_for 32 ssh_frps true && pass "it is back $(ago "$t") s after frps is" || { fail "not back 32 s after frps"; docker logs --tail 30 "$P-away"; }
docker rm -fv "$P-away" >/dev/null

# --- 4. each program killed in turn
new main
docker start "$P-main" >/dev/null
wait_for 60 inner info || { fail "the inner Docker did not come up"; docker logs --tail 40 "$P-main"; exit 1; }
docker image inspect "$INNER_IMAGE" >/dev/null 2>&1 || docker pull -q "$INNER_IMAGE" >/dev/null
docker save "$INNER_IMAGE" | docker exec -i "$P-main" docker load >/dev/null
inner run -d --restart always --name web -p 8081:80 "$INNER_IMAGE" >/dev/null
wait_for 30 app web-port8081 && pass "an app answers through frps" || fail "the app does not answer"
for s in $ALL; do
    wait_for 20 all_up main
    old=$(pid_of "$s")
    # In the docker:dind images dockerd runs below docker-init: it is dockerd that is killed
    if [ "$s" = dockerd ]; then docker exec "$P-main" pkill -9 -x dockerd; else docker exec "$P-main" kill -9 "$old"; fi
    t=$(date +%s.%N)
    if wait_for 30 all_up main && new_pid=$(pid_of "$s") && [ "$new_pid" != "$old" ] && wait_for 30 inner info && wait_for 30 ssh_frps true && wait_for 30 app web-port8081; then
        pass "$s killed: started again, SSH, Docker and the app work ($(ago "$t") s)"
    else fail "$s killed: pid $old, then $(pid_of "$s")"; docker logs --tail 40 "$P-main"; fi
    docker logs "$P-main" 2>&1 | grep -q "foxglove: $s ended" && pass "$s: its end is in the log" || fail "$s: nothing in the log"
done
# dockerd killed while a container of the sandbox has a dockerd of its own: that one is not taken for the sandbox's
wait_for 20 all_up main
inner run -d --name dind --entrypoint sh "$INNER_IMAGE" -c 'printf "#!/bin/sh\nwhile :; do sleep 1; done\n" > /tmp/dockerd; chmod +x /tmp/dockerd; exec /tmp/dockerd' >/dev/null
two() { [ "$(docker exec "$P-main" pgrep -x dockerd | wc -l)" = 2 ]; }
wait_for 10 two || fail "no second dockerd to be seen: the test shows nothing"
theirs=$(inner inspect -f '{{.State.Pid}}' dind)
mine=$(docker exec "$P-main" pgrep -x dockerd | grep -vx "$theirs")
n=$(docker logs "$P-main" 2>&1 | grep -c 'a dockerd without its parent')
docker exec "$P-main" sh -c "kill -9 $mine; sleep 0.2; kill -0 $theirs" || fail "the container's dockerd went with the sandbox's: the test shows nothing"
if wait_for 30 all_up main && wait_for 30 inner info && [ "$(docker logs "$P-main" 2>&1 | grep -c 'a dockerd without its parent')" = "$n" ]; then
    pass "a dockerd in a container is not taken for the sandbox's own"
else fail "a dockerd in a container is taken for the sandbox's own"; docker logs --tail 30 "$P-main"; fi
inner rm -f dind >/dev/null

# docker-init alone killed, where dockerd runs below it: its dockerd lives on, and must be gone before the next one starts
old=$(pid_of dockerd); orphan=$(docker exec "$P-main" pgrep -x dockerd)
if [ "$old" = "$orphan" ]; then echo "      no docker-init above dockerd in this image"
else
    wait_for 20 all_up main
    docker exec "$P-main" kill -9 "$old"
    if wait_for 90 docker exec "$P-main" sh -c "! kill -0 $orphan" && wait_for 60 all_up main && wait_for 30 inner info \
        && [ "$(docker exec "$P-main" pgrep -x dockerd | wc -l)" = 1 ] && wait_for 30 app web-port8081; then
        pass "docker-init killed: its dockerd ends first, then one new one runs"
    else fail "docker-init killed: dockerd was $orphan, now $(docker exec "$P-main" pgrep -x dockerd | tr '\n' ' ')"; docker logs --tail 40 "$P-main"; fi
fi
inner run -d --name web2 -p 8082:80 "$INNER_IMAGE" >/dev/null
wait_for 30 app web2-port8082 && pass "a new app gets its address after all that" || fail "a new app got no address"

# --- 5. everything killed at once, and started again; nothing of the old run counts
docker kill -s KILL "$P-main" >/dev/null
[ "$(docker inspect -f '{{.State.ExitCode}}' "$P-main")" = 137 ] && pass "exit code 137 after kill -9" || fail "the exit code after kill -9"
docker start "$P-main" >/dev/null
wait_for 60 all_up main && wait_for 60 inner info && wait_for 30 ssh_frps true && wait_for 60 app web-port8081 \
    && pass "after a kill -9 of everything a start brings it all back" || { fail "not back after a kill -9 of everything"; docker logs --tail 40 "$P-main"; }

# --- 6. an ordinary stop: in this order, by themselves, exit code 0
since=$(date -u +%Y-%m-%dT%H:%M:%SZ); t=$(date +%s.%N)
docker stop -t 120 "$P-main" >/dev/null; echo "MEASURE: an ordinary stop took $(ago "$t") s"
code=$(docker inspect -f '{{.State.ExitCode}}' "$P-main")
order=$(docker logs --since "$since" "$P-main" 2>&1 | sed -n 's/^foxglove: stopped: \([a-z-]*\).*/\1/p' | tr '\n' ' ')
case "$order" in "sshd frpc docker-gen prune-on-stop dockerd "|"sshd docker-gen frpc prune-on-stop dockerd ") pass "stopped in order: $order" ;; *) fail "the order of the stop: $order" ;; esac
[ "$code" = 0 ] && pass "exit code 0" || fail "exit code $code"

echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
