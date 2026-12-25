#!/bin/bash
# Integration test: the -gvisor image under gVisor (needs a "gvisor" Docker runtime: runsc with --net-raw
# --allow-packet-socket-write --overlay2=none; see USAGE.md). A compose project with a CoreDNS sidecar at a fixed address
# (Docker's embedded DNS is unreachable from gVisor), frps, and the sandbox, with the settings p9m gives it. Checks that
# the inner dockerd comes up, inner containers and the steps of a build have a process limit, a build and a compose
# project work, inner containers resolve names, what was installed in the sandbox survives docker stop/start, and runaway
# containers and a runaway build step (fork bombs) leave the sandbox running.
#
# Usage:
#   IMAGE=foxglove:gvisor-ci bash tests/test-gvisor.sh
#   QUICK=1 ...   only the start of the inner Docker, the limits, the build, the compose project and the names (arm64 in CI)
set -u
export MSYS_NO_PATHCONV=1

IMAGE=${IMAGE:?set IMAGE to the foxglove -gvisor image under test}
QUICK=${QUICK:-}

PASS=0
FAIL=0
pass() { echo "PASS: $1"; PASS=$((PASS+1)); }
fail() { echo "FAIL: $1"; FAIL=$((FAIL+1)); }

W=$(mktemp -d)
PROJECT=fggvisor$$
SB=$PROJECT-sandbox-1
export COMPOSE_PROJECT_NAME=$PROJECT

cleanup() {
    ( cd "$W" && docker compose down -v >/dev/null 2>&1 )
    rm -rf "$W"
}
trap cleanup EXIT

wait_for() {
    local timeout=$1; shift
    local end=$((SECONDS + timeout))
    while [ "$SECONDS" -lt "$end" ]; do
        if "$@"; then return 0; fi
        sleep 1
    done
    return 1
}

sandbox_log() { docker logs --tail 40 "$SB" 2>&1 | sed 's/^/    /'; }
inner_up() { timeout 20 docker exec "$SB" docker info >/dev/null 2>&1; }
logins() { docker logs "$SB" 2>&1 | grep -c 'login to server success'; }
logged_in_more_than() { [ "$(logins)" -gt "$1" ]; }
state() { docker inspect -f '{{.State.Status}} since {{.State.StartedAt}}, exit {{.State.ExitCode}}, oom {{.State.OOMKilled}}' "$SB" 2>&1; }

printf '.:53 {\n  forward . 127.0.0.11\n  cache 5\n  errors\n}\n' > "$W/Corefile"
printf 'bindPort = 7000\nauth.method = "token"\nauth.token = "t"\n' > "$W/frps.toml"
printf '{"features": {"containerd-snapshotter": false}, "ip6tables": false}\n' > "$W/daemon.json"
echo gvisor > "$W/name"
mkdir "$W/app"
cat > "$W/app/Dockerfile" <<'D'
FROM alpine:3.22
RUN apk add --no-cache busybox-extras && mkdir /w && echo built > /w/index.html
CMD ["busybox-extras", "httpd", "-f", "-h", "/w"]
D
cat > "$W/app/compose.yaml" <<'C'
services:
  web:
    build: .
    ports: ["8080:80"]
C
cat > "$W/compose.yaml" <<YAML
services:
  dns:
    image: coredns/coredns:1.11.3
    command: ["-conf", "/etc/coredns/Corefile"]
    volumes: ["./Corefile:/etc/coredns/Corefile:ro"]
    networks: {default: {ipv4_address: 172.31.0.2}}
  frps:
    image: fatedier/frps:v0.62.1
    command: ["-c", "/etc/frp/frps.toml"]
    volumes: ["./frps.toml:/etc/frp/frps.toml:ro"]
  sandbox:
    image: $IMAGE
    runtime: gvisor
    cap_add: [ALL]
    security_opt: [seccomp=unconfined, apparmor=unconfined, systempaths=unconfined]
    pids_limit: 16384
    mem_limit: 6g
    depends_on: [dns, frps]
    environment:
      DNS_SERVER: 172.31.0.2
      DOCKER_IPTABLES_LEGACY: "1"
      FRP_SERVER_ADDR: frps
      FRP_SERVER_PORT: "7000"
      FRP_TOKEN: t
      BASE_DOMAIN: test.local
    volumes: ["./name:/etc/instance/name:ro", "./daemon.json:/etc/docker/daemon.json:ro", "docker_data:/var/lib/docker"]
networks:
  default:
    # dynamic addresses only in the upper half, so the sidecar's fixed address is never handed out first
    ipam: {config: [{subnet: 172.31.0.0/24, ip_range: 172.31.0.128/25}]}
volumes: {docker_data: {}}
YAML

( cd "$W" && docker compose up -d ) || { fail "compose up"; exit 1; }

# 1. inner dockerd
if wait_for 120 inner_up; then pass "inner dockerd answers docker info"; else
    fail "inner dockerd did not come up within 120s ($(state))"
    sandbox_log
    echo "$PASS passed, $FAIL failed"; exit 1
fi

# 2. process limits, as a container and a build step see their own cgroup. The one with a limit of its own shows that
# what is read is the container's group, not the sandbox's own. That one has 3000 too, so it is 2999 while these are read:
# a build step that saw it would show (arm64 has no bomb in a build step to tell the two apart)
LIMIT=/sys/fs/cgroup/pids/pids.max
docker exec "$SB" sh -c "echo 2999 > $LIMIT && [ \$(cat $LIMIT) = 2999 ]" || fail "could not set the sandbox's own limit to 2999"
got=$(docker exec "$SB" docker run --rm alpine:3.22 cat "$LIMIT" 2>&1 | tail -1)
if [ "$got" = 3000 ]; then pass "a container's process limit is 3000"; else fail "a container's limit: '$got'"; fi
got=$(docker exec "$SB" docker run --rm --pids-limit 100 alpine:3.22 cat "$LIMIT" 2>&1 | tail -1)
if [ "$got" = 100 ]; then pass "a container keeps a limit of its own"; else fail "a container with --pids-limit 100: '$got'"; fi
# build <name> <Dockerfile line...>: docker build in the sandbox, from a folder of its own with these lines
build() {
    local name=$1; shift
    printf '%s\n' 'FROM alpine:3.22' "$@" | docker exec -i "$SB" sh -c "mkdir -p /srv/$name && cat > /srv/$name/Dockerfile" || return 1
    timeout 600 docker exec "$SB" docker build --no-cache --progress=plain "/srv/$name" 2>&1
}
if out=$(build limit "RUN cat $LIMIT && [ \"\$(cat $LIMIT)\" = 3000 ]"); then pass "a RUN step's process limit is 3000"; else
    fail "a RUN step's limit: $(echo "$out" | tail -8)"
fi
docker exec "$SB" sh -c "echo 3000 > $LIMIT" || fail "could not set the sandbox's own limit back to 3000"

# 3. a build, and a compose project with a published port
# through exec, not docker cp: gVisor need not see what is written into its root file system from outside
tar -C "$W/app" -c . | docker exec -i "$SB" sh -c 'mkdir -p /srv/app && tar -x -C /srv/app' || fail "could not put the project into the sandbox"
if out=$(docker exec -w /srv/app "$SB" timeout 600 docker compose build 2>&1); then pass "a build in the sandbox"; else
    fail "docker compose build: $(echo "$out" | tail -5)"
fi
if out=$(docker exec -w /srv/app "$SB" docker compose up -d 2>&1) \
    && wait_for 60 sh -c "[ \"\$(docker exec $SB curl -fsS -m 5 http://127.0.0.1:8080/ 2>/dev/null)\" = built ]"; then
    pass "a compose project answers on its published port"
else
    fail "compose project: $(echo "$out" | tail -5)"
fi

# 4. names: of the sandbox's network and of the compose project, from inner containers
out=$(docker exec "$SB" docker run --rm alpine:3.22 nslookup frps 2>&1)
if echo "$out" | awk '/^Name:/ {f=1} f && /^Address/ {print $NF; exit}' | grep -qE '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$'; then
    pass "inner container resolves the outer name frps"
else
    fail "inner nslookup frps: $out"
fi
out=$(docker exec -w /srv/app "$SB" docker compose run --rm --no-deps web wget -qO- -T 10 http://web/ 2>&1)
if echo "$out" | grep -qx built; then pass "a service of the compose project is found by its name"; else fail "http://web/ from the project: $out"; fi
if wait_for 60 logged_in_more_than 0; then pass "frpc logged in to frps by name"; else
    fail "no 'login to server success' within 60s"
    sandbox_log
fi

if [ -n "$QUICK" ]; then
    echo "$PASS passed, $FAIL failed"
    [ "$FAIL" -eq 0 ]; exit
fi

# 5. the sandbox's own files survive a stop and a start (runsc --overlay2=none)
# a package the image does not have, with a command busybox does not have either
PKG=htop
if docker exec "$SB" sh -c "apk info -e $PKG || command -v $PKG" >/dev/null 2>&1; then
    fail "$PKG is there before the install, so its check shows nothing: take another package"
fi
docker exec "$SB" sh -c 'echo kept > /usr/local/marker' || fail "could not write the marker"
docker exec "$SB" apk add --no-cache -q "$PKG" || fail "could not install $PKG"
before=$(logins)
docker stop -t 60 "$SB" >/dev/null && docker start "$SB" >/dev/null
if wait_for 120 inner_up; then pass "after restart: inner dockerd answers docker info"; else
    fail "after restart: inner dockerd did not come up within 120s ($(state))"
    sandbox_log
fi
got=$(docker exec "$SB" cat /usr/local/marker 2>&1)
if [ "$got" = kept ]; then pass "after restart: a file in /usr/local is there"; else fail "after restart: /usr/local/marker: $got"; fi
if docker exec "$SB" sh -c "apk info -e $PKG && $PKG --version" >/dev/null 2>&1; then pass "after restart: the installed package is there"; else fail "after restart: the installed package is gone"; fi
if wait_for 60 logged_in_more_than "$before"; then pass "after restart: frpc logged in to frps again"; else
    fail "after restart: no new 'login to server success' within 60s"
    sandbox_log
fi

# 6. fork bombs. 6 shells ask for 1000 processes each; where the limit is hit, the shell that asks for one more ends with
# "can't fork", and the processes it has stay until their sleep ends
# bomb_of <seconds>
bomb_of() { echo 'n=0; while [ $n -lt 6 ]; do sh -c "i=0; while [ \$i -lt 1000 ]; do sleep '"$1"' & i=\$((i+1)); done; wait" & n=$((n+1)); done; exec sleep '"$1"; }
BOMB=$(bomb_of 120)
started=$(docker inspect -f '{{.State.StartedAt}}' "$SB")
still_running() { [ "$(docker inspect -f '{{.State.Running}} {{.State.StartedAt}}' "$SB")" = "true $started" ]; }
# pids <container> <pids file>: of an inner container's cgroup, read in the sandbox's own group, which is not full
pids() {
    local id
    id=$(timeout 30 docker exec "$SB" docker inspect -f '{{.Id}}' "$1") || return 1
    timeout 30 docker exec "$SB" sh -c "cat \"\$(find /sys/fs/cgroup/pids -type d -name '$id')/$2\"" 2>/dev/null
}
both_full() {
    local c n
    for c in bomb1 bomb2; do
        n=$(pids "$c" pids.current) || return 1
        [ "${n:-0}" -ge 2500 ] || return 1
    done
}

for c in bomb1 bomb2; do
    docker exec "$SB" docker run -d --name "$c" alpine:3.22 sh -c "$BOMB" >/dev/null || fail "could not start $c"
done
if wait_for 90 both_full; then pass "two inner containers filled their process limit at once"; else
    fail "the two bombs did not reach their limit (bomb1: $(pids bomb1 pids.current), bomb2: $(pids bomb2 pids.current); $(state))"
fi
got="$(pids bomb1 pids.max) $(pids bomb2 pids.max)"
if [ "$got" = "3000 3000" ]; then pass "each has a limit of 3000"; else fail "limits of the two: '$got'"; fi
sleep 10
if still_running && inner_up; then pass "the sandbox runs on, with its Docker"; else
    fail "two bombs: $(state)"
    sandbox_log
fi
timeout 120 docker exec "$SB" docker rm -f bomb1 bomb2 >/dev/null 2>&1 || fail "could not remove the bombs"

# a RUN step: when its main shell ends, its processes end with it
docker exec "$SB" mkdir -p /srv/bomb && bomb_of 30 | docker exec -i "$SB" sh -c 'cat > /srv/bomb/bomb.sh' \
    || fail "could not put the bomb into the sandbox"
out=$(build bomb 'COPY bomb.sh /' 'RUN sh /bomb.sh')
if echo "$out" | grep -q "can't fork"; then pass "a bomb in a build step hits the step's limit"; else
    fail "a bomb in a build step hit no limit: $(echo "$out" | tail -8)"
fi
if still_running && wait_for 120 inner_up; then pass "the sandbox answers after the build"; else
    fail "bomb in a build step: $(state)"
    sandbox_log
fi

# from an exec: the sandbox's own group is full now, so nothing more can be started in it until the sleeps end
timeout 300 docker exec "$SB" sh -c "$BOMB" > "$W/bomb.log" 2>&1 &
bomb=$!
if wait_for 90 grep -q "can't fork" "$W/bomb.log"; then pass "a bomb from an exec hits the sandbox's own limit"; else
    fail "a bomb from an exec hit no limit: $(tail -3 "$W/bomb.log")"
fi
sleep 10
if still_running; then pass "the sandbox runs on"; else
    fail "bomb from an exec: $(state)"
    sandbox_log
fi
wait "$bomb"
if wait_for 180 inner_up && still_running; then pass "afterwards the inner Docker answers"; else
    fail "after the bomb from an exec: no inner Docker ($(state))"
    sandbox_log
fi

echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
