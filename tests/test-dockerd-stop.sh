#!/bin/bash
# Integration test: when a foxglove container is stopped, the inner dockerd gets the time its containers need. One that
# takes 20 s to stop (with a stop timeout that allows it, like a database writing its data out) ends by itself, and
# dockerd is not killed.
#
# Runs against the host Docker daemon. Usage:
#   IMAGE=foxglove:dind-ci RUN_OPTS=--privileged bash tests/test-dockerd-stop.sh
#   IMAGE=foxglove:sysbox-ci RUN_OPTS=--runtime=sysbox-runc bash tests/test-dockerd-stop.sh
set -u
export MSYS_NO_PATHCONV=1 # Git Bash on Windows: don't rewrite /etc/... args

IMAGE=${IMAGE:?set IMAGE to the foxglove image under test}
RUN_OPTS=${RUN_OPTS:---privileged}
INNER_IMAGE=${INNER_IMAGE:-alpine:3.22}
FOX=fgstop-$$
PASS=0 FAIL=0
pass() { echo "PASS: $1"; PASS=$((PASS + 1)); }
fail() { echo "FAIL: $1"; FAIL=$((FAIL + 1)); }
trap 'docker rm -fv "$FOX" >/dev/null 2>&1' EXIT

inner() { docker exec "$FOX" docker "$@"; }
inner_up() { for _ in $(seq 1 90); do inner info >/dev/null 2>&1 && return 0; sleep 1; done; return 1; }

echo "==> Image under test: $IMAGE ($RUN_OPTS)"
docker image inspect "$INNER_IMAGE" >/dev/null 2>&1 || docker pull -q "$INNER_IMAGE" >/dev/null || exit 2
# shellcheck disable=SC2086
docker create --name "$FOX" $RUN_OPTS -e FRP_SERVER_ADDR=127.0.0.1 -e FRP_SERVER_PORT=7000 \
  -e FRP_TOKEN=test-token -e BASE_DOMAIN=test.local "$IMAGE" >/dev/null || exit 2
d=$(mktemp -d)
echo fgstop > "$d/name"
docker cp "$d/." "$FOX:/etc/instance" >/dev/null
rm -rf "$d"
docker start "$FOX" >/dev/null
inner_up || { fail "the inner dockerd did not come up"; docker logs --tail 50 "$FOX"; exit 1; }
docker save "$INNER_IMAGE" | docker exec -i "$FOX" docker load >/dev/null

# slow: 20 s of work after SIGTERM, then a mark. deaf: ignores SIGTERM, so Docker kills it after its default 10 s
inner run -d --name slow --stop-timeout 40 -v slow:/data "$INNER_IMAGE" \
  sh -c 'trap "sleep 20; echo done > /data/mark; exit 0" TERM; echo ready; while :; do sleep 1; done' >/dev/null
inner run -d --name deaf "$INNER_IMAGE" sleep 1d >/dev/null
for _ in $(seq 1 20); do inner logs slow 2>/dev/null | grep -q ready && break; sleep 0.5; done

t=$(date +%s)
docker stop -t 180 "$FOX" >/dev/null
dt=$(($(date +%s) - t))
echo "MEASURE: docker stop took $dt s"
code=$(docker inspect -f '{{.State.ExitCode}}' "$FOX")
[ "$code" = 0 ] && pass "exit code 0" || fail "exit code $code"
log=$(docker logs "$FOX" 2>&1)
echo "$log" | grep -E "foxglove: stopp" | tail -3 | sed 's/^/      /'
echo "$log" | grep -q 'foxglove: stopped: dockerd (exit code 0)' && pass "dockerd stopped by itself" || fail "no 'stopped: dockerd (exit code 0)' in the log"
echo "$log" | grep -q 'stopped: .*(signal 9)' && fail "a program was killed" || pass "no program was killed"
[ "$dt" -lt 60 ] && pass "the stop took less than 60 s" || fail "the stop took $dt s"

docker start "$FOX" >/dev/null
inner_up || { fail "the inner dockerd did not come back"; exit 1; }
[ "$(inner run --rm -v slow:/data "$INNER_IMAGE" cat /data/mark 2>/dev/null)" = done ] \
  && pass "the slow container finished its stop" || fail "the slow container was cut short"
code=$(inner inspect -f '{{.State.ExitCode}}' slow)
[ "$code" = 0 ] && pass "the slow container exited with 0" || fail "the slow container's exit code is $code"

echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
