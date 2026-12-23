#!/bin/bash
# Integration test: when a foxglove container is stopped, prune-on-stop removes
# the inner Docker's dangling images and build cache (and nothing else), logs
# one [p9m-prune] line, is skipped when SLEEP_PRUNE=off or the inner dockerd is
# not up, and never holds the stop past its time limit.
#
# Runs against the host Docker daemon. Usage:
#   IMAGE=foxglove:prune-test RUN_OPTS=--privileged bash tests/test-prune-on-stop.sh
#   IMAGE=ghcr.io/csakaszamok/foxglove:0.13.2-sysbox RUN_OPTS="--runtime=sysbox-runc" bash tests/test-prune-on-stop.sh
set -u
export MSYS_NO_PATHCONV=1 # Git Bash on Windows: don't rewrite /etc/... args

IMAGE=${IMAGE:?set IMAGE to the foxglove image under test}
RUN_OPTS=${RUN_OPTS:---privileged}
INNER_IMAGE=${INNER_IMAGE:-alpine:latest}

P=fgprune-$$
FOXES=

PASS=0
FAIL=0
pass() { echo "PASS: $1"; PASS=$((PASS+1)); }
fail() { echo "FAIL: $1"; FAIL=$((FAIL+1)); }

cleanup() {
    # shellcheck disable=SC2086
    [ -n "$FOXES" ] && docker rm -fv $FOXES >/dev/null 2>&1
}
trap cleanup EXIT

wait_for() {
    local timeout=$1; shift
    local t=0
    while [ "$t" -lt "$timeout" ]; do
        if "$@"; then return 0; fi
        sleep 1
        t=$((t + 1))
    done
    return 1
}

# new_fox <name> [docker create args...]: create and start a sandbox
new_fox() {
    local name=$P-$1; shift
    FOXES="$FOXES $name"
    # shellcheck disable=SC2086
    docker create --name "$name" $RUN_OPTS \
        -e FRP_SERVER_ADDR=127.0.0.1 -e FRP_SERVER_PORT=7000 \
        -e FRP_TOKEN=test-token -e BASE_DOMAIN=test.local \
        "$@" "$IMAGE" >/dev/null
    local d src
    d=$(mktemp -d)
    echo fgprune > "$d/name"
    src=$d; command -v cygpath >/dev/null && src=$(cygpath -w "$d")
    docker cp "$src/." "$name:/etc/instance" >/dev/null
    if [ -n "${HOLD:-}" ]; then
        mkdir "$d/bin"
        printf '#!/bin/sh\nsleep 20\n' > "$d/bin/cleanup-stale-docker.sh"; chmod 755 "$d/bin/cleanup-stale-docker.sh"
        docker cp "$src/bin/." "$name:/usr/local/bin" >/dev/null
    fi
    rm -rf "$d"
    docker start "$name" >/dev/null
}

inner_up() { docker exec "$1" docker info >/dev/null 2>&1; }

# ready_fox <name>: wait for the inner dockerd and give it the base image
ready_fox() {
    if ! wait_for 90 inner_up "$1"; then
        fail "$1: inner dockerd did not come up"; return 1
    fi
    docker save "$INNER_IMAGE" | docker exec -i "$1" docker load >/dev/null \
        || { fail "$1: could not load $INNER_IMAGE into the inner Docker"; return 1; }
}

# build <fox> <marker> [docker build args...]: build a tiny image in the inner Docker from stdin
build() {
    local fox=$1 marker=$2; shift 2
    printf 'FROM %s
RUN echo %s > /marker
' "$INNER_IMAGE" "$marker" | docker exec -i "$fox" docker build -q "$@" - >/dev/null
}

# untagged <fox> <marker>: build an untagged image (dangling) and print its full id
untagged() {
    printf 'FROM %s
RUN echo %s > /marker
' "$INNER_IMAGE" "$2" | docker exec -i "$1" docker build -q -
}

dangling_ids() { docker exec "$1" docker images -f dangling=true -q --no-trunc 2>/dev/null; }
df_field() { docker exec "$1" docker system df --format "{{.Type}}|{{.$3}}" 2>/dev/null | awk -F'|' -v t="$2" '$1 == t { print $2 }'; }
prune_lines() { docker logs "$1" 2>&1 | grep -c '\[p9m-prune\]'; }

echo "==> Image under test: $IMAGE ($RUN_OPTS)"
docker image inspect "$INNER_IMAGE" >/dev/null 2>&1 || docker pull -q "$INNER_IMAGE" >/dev/null

# ---- 1. default: prune on stop ----
echo "==> stop with SLEEP_PRUNE unset"
FOX=$P-main
new_fox main
if ready_fox "$FOX"; then
    build "$FOX" tagged -t t:1
    dang=$(untagged "$FOX" used)
    docker exec "$FOX" docker run -d --name keep "$dang" sleep 1d >/dev/null
    docker exec "$FOX" docker create --name stopped t:1 >/dev/null
    # a stage nobody tags: leaves build cache behind
    printf 'FROM %s AS junk\nRUN dd if=/dev/zero of=/junk bs=1M count=20\nFROM %s\nRUN true\n' "$INNER_IMAGE" "$INNER_IMAGE" \
        | docker exec -i "$FOX" docker build -q --target junk - >/dev/null
    bc=$(df_field "$FOX" "Build Cache" Size)
    case "$bc" in ''|0B) fail "setup: build cache is empty before the stop ($bc)" ;; *) pass "setup: build cache is $bc before the stop" ;; esac
    # add one more dangling image that nothing uses
    untagged "$FOX" unused1 >/dev/null; untagged "$FOX" unused2 >/dev/null
    extra=$(dangling_ids "$FOX" | grep -vc "^$dang$")
    [ "$extra" -ge 1 ] && pass "setup: $extra unused dangling image(s) exist" || fail "setup: no unused dangling image"

    docker stop -t 120 "$FOX" >/dev/null
    n=$(docker logs "$FOX" 2>&1 | grep -c '^\[p9m-prune\] freed ')
    [ "$n" = 1 ] && pass "log has one [p9m-prune] freed line" || fail "log has $n [p9m-prune] freed lines (want 1)"
    docker logs "$FOX" 2>&1 | grep '\[p9m-prune\]' | sed 's/^/      /'
    docker start "$FOX" >/dev/null
    if wait_for 90 inner_up "$FOX"; then
        docker exec "$FOX" docker image inspect "$dang" >/dev/null 2>&1 \
            && pass "dangling image used by a container is still there" || fail "dangling image used by a container was removed"
        docker exec "$FOX" docker start keep >/dev/null 2>&1 \
            && pass "container 'keep' starts" || fail "container 'keep' does not start"
        docker exec "$FOX" docker image inspect t:1 >/dev/null 2>&1 \
            && pass "tagged image t:1 is still there" || fail "tagged image t:1 was removed"
        docker exec "$FOX" docker inspect stopped >/dev/null 2>&1 \
            && pass "stopped container still exists" || fail "stopped container was removed"
        bc=$(df_field "$FOX" "Build Cache" Size)
        [ "$bc" = 0B ] && pass "build cache is 0B" || fail "build cache is '$bc' (want 0B)"
        others=$(dangling_ids "$FOX" | grep -vc "^$dang$")
        [ "$others" = 0 ] && pass "no other dangling image is left" || fail "$others other dangling image(s) left"
    else
        fail "inner dockerd did not come back after the stop"
    fi
fi

# ---- 2. SLEEP_PRUNE=off ----
echo "==> stop with SLEEP_PRUNE=off"
FOX=$P-off
new_fox off -e SLEEP_PRUNE=off
if ready_fox "$FOX"; then
    dang=$(untagged "$FOX" offcase)
    t0=$(date +%s)
    docker stop -t 120 "$FOX" >/dev/null
    dt=$(( $(date +%s) - t0 ))
    [ "$dt" -lt 15 ] && pass "SLEEP_PRUNE=off: stop took ${dt}s (< 15s)" || fail "SLEEP_PRUNE=off: stop took ${dt}s (want < 15s)"
    docker logs "$FOX" 2>&1 | grep -q '^\[p9m-prune\] off$' \
        && pass "SLEEP_PRUNE=off: log has [p9m-prune] off" || fail "SLEEP_PRUNE=off: no [p9m-prune] off line"
    docker start "$FOX" >/dev/null
    if wait_for 90 inner_up "$FOX"; then
        dangling_ids "$FOX" | grep -q "^$dang$" \
            && pass "SLEEP_PRUNE=off: dangling image is still there" || fail "SLEEP_PRUNE=off: dangling image was removed"
    else
        fail "SLEEP_PRUNE=off: inner dockerd did not come back"
    fi
fi

# ---- 3. stopped before dockerd answers ----
echo "==> stop right after start"
# dockerd is held back: the step before it takes 20 s
FOX=$P-boot
HOLD=1 new_fox boot
if ! wait_for 10 docker exec "$FOX" sh -c 'ps | grep -q "[p]rune-on-stop"'; then
    fail "boot stop: the prune-on-stop process never appeared"
else
    t0=$(date +%s)
    docker stop -t 120 "$FOX" >/dev/null
    dt=$(( $(date +%s) - t0 ))
    docker logs "$FOX" 2>&1 | grep -q '^\[p9m-prune\] skipped: docker not running$' \
        && pass "boot stop: log has skipped: docker not running" || fail "boot stop: no skipped: docker not running line"
    [ "$dt" -lt 15 ] && pass "boot stop: stop took ${dt}s (< 15s)" || fail "boot stop: stop took ${dt}s (want < 15s)"
fi

# ---- 4. stop during a running docker build ----
echo "==> stop while a docker build runs"
FOX=$P-build
new_fox build
if ready_fox "$FOX"; then
    docker exec -d "$FOX" sh -c "printf 'FROM $INNER_IMAGE\nRUN sleep 300\n' | docker build -t slow - >/dev/null 2>&1"
    if wait_for 60 docker exec "$FOX" sh -c 'ps | grep -q "[s]leep 300"'; then
        t0=$(date +%s)
        docker stop -t 120 "$FOX" >/dev/null
        dt=$(( $(date +%s) - t0 ))
        [ "$dt" -lt 120 ] && pass "build stop: stop took ${dt}s (< 120s)" || fail "build stop: stop took ${dt}s (want < 120s)"
        [ "$(prune_lines "$FOX")" -ge 1 ] && pass "build stop: log has a [p9m-prune] line" || fail "build stop: no [p9m-prune] line"
        docker logs "$FOX" 2>&1 | grep '\[p9m-prune\]' | sed 's/^/      /'
    else
        fail "build stop: the slow build did not start"
    fi
fi

# ---- 5. the prune runs out of time ----
echo "==> stop with a prune that times out"
FOX=$P-slow
new_fox slow -e PRUNE_TIMEOUT=1
if ready_fox "$FOX"; then
    # make `docker image prune` slow, so that the 1 s limit is hit for sure
    docker exec "$FOX" sh -c 'b=$(command -v docker); mv "$b" "$b.real"
        printf "#!/bin/sh\n[ \"\$1 \$2\" = \"image prune\" ] && sleep 30\nexec %s.real \"\$@\"\n" "$b" > "$b"
        chmod +x "$b"'
    t0=$(date +%s)
    docker stop -t 120 "$FOX" >/dev/null
    dt=$(( $(date +%s) - t0 ))
    docker logs "$FOX" 2>&1 | grep -q '^\[p9m-prune\] failed: timed out' \
        && pass "timeout: log has [p9m-prune] failed: timed out" || fail "timeout: no [p9m-prune] failed: timed out line"
    docker logs "$FOX" 2>&1 | grep '\[p9m-prune\]' | sed 's/^/      /'
    [ "$dt" -lt 60 ] && pass "timeout: stop went on, took ${dt}s" || fail "timeout: stop took ${dt}s"
fi

echo "Results: $PASS passed, $FAIL failed"
[ $FAIL -eq 0 ]
