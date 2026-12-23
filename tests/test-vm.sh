#!/bin/bash
# Integration test of the -sysbox-vm image: Debian with systemd as PID 1 and no Docker, the machine of p9m's
# sysbox-vm runtime.
#   - systemd is PID 1, there is no dockerd, p9m's frpc unit and sshd are active
#   - frpc's config has the SSH proxy and the include of p9m's declared ports, and no Docker proxy; a declared port
#     written to the include folder registers with frps after `frpc reload`
#   - /tmp and /run are tmpfs that can run programs (not Docker's noexec default)
#   - root logs in with the p9m-provided key only
#   - what is installed on the disk (/etc, /usr, /var volumes) survives a new container; /var/lib/docker is Sysbox's own
#     folder (not the /var volume), as p9m's docs say: what is written there is not kept
#   - a missing FRP_TOKEN stops the start with a message
#
# Needs sysbox on the host. Usage:
#   IMAGE=ghcr.io/csakaszamok/foxglove:0.14.0-sysbox-vm bash tests/test-vm.sh
set -u
export MSYS_NO_PATHCONV=1

IMAGE=${IMAGE:?set IMAGE to the foxglove image under test}
RUN_OPTS=${RUN_OPTS:---runtime=sysbox-runc}
CLIENT_IMAGE=${CLIENT_IMAGE:-$IMAGE}
FRPS_IMAGE=${FRPS_IMAGE:-fatedier/frps:v0.62.1}
TOKEN=test-token

P=fgvm-$$
NET=$P-net
VM=$P-vm
FRPS=$P-frps
DISK="-v $P-etc:/etc -v $P-usr:/usr -v $P-var:/var"

PASS=0
FAIL=0
pass() { echo "PASS: $1"; PASS=$((PASS+1)); }
fail() { echo "FAIL: $1"; FAIL=$((FAIL+1)); }

WORK=$(mktemp -d)
mkdir -p "$WORK/instance" "$WORK/host-keys" "$WORK/keys" "$WORK/ports" "$WORK/frp"

cleanup() {
    docker rm -f "$VM" "$VM-notoken" "$FRPS" >/dev/null 2>&1
    docker volume rm "$P-etc" "$P-usr" "$P-var" >/dev/null 2>&1
    docker network rm "$NET" >/dev/null 2>&1
    rm -rf "$WORK"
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

client() {
    docker run --rm --network "$NET" -v "$WORK/keys:/keys:ro" \
        --entrypoint sh "$CLIENT_IMAGE" -c \
        'mkdir -p /tmp/k && cp /keys/* /tmp/k/ && chmod 600 /tmp/k/* && '"$1"
}

SSH_OPTS="-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o BatchMode=yes -o ConnectTimeout=5 -o LogLevel=ERROR"
ssh_as() {
    local key=$1 host=$2; shift 2
    client "ssh $SSH_OPTS -o IdentitiesOnly=yes -i /tmp/k/$key root@$host '$*'" 2>&1
}

# start_vm <name> [extra docker run args...]: as p9m's runtimes/sysbox-vm.yaml runs it (its tmpfs options too)
start_vm() {
    local name=$1; shift
    # shellcheck disable=SC2086
    docker run -d --name "$name" --network "$NET" $RUN_OPTS \
        --tmpfs /run:mode=755,exec --tmpfs /run/lock --tmpfs /tmp:mode=1777,exec \
        -e FRP_SERVER_ADDR="$FRPS" -e FRP_SERVER_PORT=7000 \
        -v "$WORK/instance/name:/etc/instance/name:ro" \
        -v "$WORK/instance/authorized_keys:/etc/instance/authorized_keys:ro" \
        -v "$WORK/host-keys:/etc/ssh/host-keys" \
        -v "$WORK/ports:/etc/p9m/ports:ro" \
        "$@" "$IMAGE" >/dev/null
}

active() { [ "$(docker exec "$VM" systemctl is-active p9m-frpc ssh 2>/dev/null | tr '\n' ' ')" = "active active " ]; }

echo "==> Image under test: $IMAGE ($RUN_OPTS)"
echo fgvm > "$WORK/instance/name"
ssh-keygen -q -t ed25519 -N '' -C good -f "$WORK/keys/good"
ssh-keygen -q -t ed25519 -N '' -C wrong -f "$WORK/keys/wrong"
cp "$WORK/keys/good.pub" "$WORK/instance/authorized_keys"
: > "$WORK/ports/p9m.toml"

docker network create "$NET" >/dev/null
# frps as p9m runs one beside each sandbox: frpc logs in to it (without one it exits, and its unit keeps restarting)
docker create --name "$FRPS" --network "$NET" "$FRPS_IMAGE" -c /etc/frp/frps.toml >/dev/null
printf 'bindPort = 7000\nvhostHTTPPort = 8080\n[auth]\ntoken = "%s"\n[webServer]\naddr = "0.0.0.0"\nport = 7500\n' "$TOKEN" > "$WORK/frp/frps.toml"
src=$WORK; command -v cygpath >/dev/null && src=$(cygpath -w "$WORK")
docker cp "$src/frp/." "$FRPS:/etc/frp" >/dev/null
docker start "$FRPS" >/dev/null
# shellcheck disable=SC2086
start_vm "$VM" -e FRP_TOKEN=$TOKEN -e BASE_DOMAIN=test.local $DISK

# --- systemd as PID 1, no Docker
if wait_for 60 active; then
    pass "p9m-frpc and ssh active under systemd"
else
    fail "p9m-frpc/ssh not active (got: $(docker exec "$VM" systemctl is-active p9m-frpc ssh 2>&1 | tr '\n' ' '))"
    docker exec "$VM" systemctl --failed 2>&1 | sed 's/^/    /'
    echo "    state: $(docker inspect -f '{{.State.Status}} exit={{.State.ExitCode}} {{.State.Error}}' "$VM" 2>&1)"
    docker logs "$VM" 2>&1 | tail -30 | sed 's/^/    /'
    # Why it did not come up: the same machine (on fresh volumes of its own) with systemd logging to the console
    for d in "$P-diag"; do
        echo "    --- diagnosis:"
        # -t: systemd writes to the console, which reaches docker logs only through a terminal
        # shellcheck disable=SC2086
        docker run -d -t --name "$VM-diag" --network "$NET" $RUN_OPTS \
            --tmpfs /run:mode=755,exec --tmpfs /run/lock --tmpfs /tmp:mode=1777,exec \
            -e SYSTEMD_LOG_TARGET=console -e SYSTEMD_LOG_LEVEL=debug \
            -e FRP_SERVER_ADDR="$FRPS" -e FRP_SERVER_PORT=7000 -e FRP_TOKEN=$TOKEN -e BASE_DOMAIN=test.local \
            -v "$WORK/instance/name:/etc/instance/name:ro" -v "$WORK/instance/authorized_keys:/etc/instance/authorized_keys:ro" \
            -v "$WORK/ports:/etc/p9m/ports:ro" -v "$d-etc:/etc" -v "$d-usr:/usr" -v "$d-var:/var" -v "$d-opt:/opt" \
            -v "$d-root:/root" -v "$d-home:/home" -v "$d-srv:/srv" "$IMAGE" >/dev/null 2>&1 || echo "    docker run failed"
        sleep 20
        echo "    state: $(docker inspect -f '{{.State.Status}} exit={{.State.ExitCode}}' "$VM-diag" 2>&1)"
        docker logs "$VM-diag" 2>&1 | grep -iE "fail|error|denied|cannot|freez|refus|exit|abort" | head -40 | sed 's/^/    /'
        docker exec "$VM-diag" findmnt -no OPTIONS /sys/fs/cgroup 2>&1 | sed 's/^/    cgroup: /'
        docker rm -f "$VM-diag" >/dev/null 2>&1
        for v in etc usr var opt root home srv; do docker volume rm "$d-$v" >/dev/null 2>&1; done
    done
fi
# systemd finished starting with nothing failed: running, not degraded (units Sysbox cannot run are masked)
sys_state() { docker exec "$VM" systemctl is-system-running 2>/dev/null; }
settled() { case "$(sys_state)" in initializing|starting) return 1 ;; esac; }
wait_for 60 settled
if [ "$(sys_state)" = running ]; then
    pass "systemd is running, with no failed unit"
else
    fail "systemd is $(sys_state): $(docker exec "$VM" systemctl --failed --no-legend --plain 2>&1 | awk '{print $1}' | tr '\n' ' ')"
fi
echo "MEASURE: $(docker exec "$VM" systemd-analyze time 2>&1 | head -1)"
# logind is not part of the boot, and there when asked for
[ "$(docker exec "$VM" systemctl is-active systemd-logind)" = inactive ] && pass "logind is not started at boot" || fail "logind is $(docker exec "$VM" systemctl is-active systemd-logind)"
out=$(docker exec "$VM" sh -c 'loginctl list-sessions --no-legend; echo rc=$?; systemctl is-active systemd-logind; systemctl is-system-running' 2>&1 | tail -3 | tr '\n' ' ')
[ "$out" = "rc=0 active running " ] && pass "logind starts when it is asked for" || fail "logind on demand: $out"

# --- a machine-id of its own, not the image's, the same one systemd, D-Bus and the journal use
image_id=$(docker run --rm --runtime runc --entrypoint cat "$IMAGE" /etc/machine-id)
own_id=$(docker exec "$VM" cat /etc/machine-id)
[ -z "$image_id" ] && pass "the image holds no machine-id" || fail "the image's machine-id: $image_id"
docker exec "$VM" test -e /run/systemd/first-boot && fail "systemd takes a new machine's start for a first boot" || pass "no first boot to systemd: the units stay as the image has them"
if [ -n "$own_id" ] && [ "$own_id" != "$image_id" ] && [ "$(docker exec "$VM" cat /var/lib/dbus/machine-id)" = "$own_id" ] \
    && [ "$(docker exec "$VM" journalctl -b -n1 -o json --output-fields=_MACHINE_ID | grep -o '"_MACHINE_ID":"[0-9a-f]*"' | cut -d'"' -f4)" = "$own_id" ]; then
    pass "the machine has a machine-id of its own"
else
    fail "machine-id: image $image_id, machine $own_id"
fi
[ "$(docker exec "$VM" ps -p 1 -o comm= | tr -d ' ')" = systemd ] && pass "PID 1 is systemd" || fail "PID 1 is $(docker exec "$VM" ps -p 1 -o comm=)"
docker exec "$VM" sh -c 'command -v dockerd' >/dev/null 2>&1 && fail "dockerd is in the image" || pass "no dockerd"

# --- frpc's config
toml=$(docker exec "$VM" cat /run/p9m/frpc.toml 2>&1)
if echo "$toml" | grep -qF 'includes = ["/etc/p9m/ports/*.toml"]' && echo "$toml" | grep -qF 'name = "fgvm.ssh"' \
    && ! echo "$toml" | grep -qF '.docker'; then
    pass "frpc config: SSH proxy and declared ports, no Docker proxy"
else
    fail "frpc config (got: $toml)"
fi
docker exec "$VM" test -f /etc/ssh/sshd_config.d/00-p9m.conf && pass "p9m's sshd drop-in in place" || fail "no /etc/ssh/sshd_config.d/00-p9m.conf"

# --- a declared port registers with frps after a reload (p9m writes ports/p9m.toml, then runs frpc reload)
proxies() { docker exec "$VM" curl -s -m 5 "http://$FRPS:7500/api/proxy/http"; }
registered() { proxies | grep -q '"name":"fgvm-web"'; }
printf '[[proxies]]\nname = "fgvm-web"\ntype = "http"\nlocalIP = "127.0.0.1"\nlocalPort = 8080\ncustomDomains = ["fgvm-web.test.local"]\n' > "$WORK/ports/p9m.toml"
if docker exec "$VM" /p9m/bin/frpc reload -c /run/p9m/frpc.toml >/dev/null 2>&1 && wait_for 20 registered; then
    pass "a declared port registers with frps after frpc reload"
else
    fail "declared port not registered after reload (frps has: $(proxies | head -c 300))"
fi

# --- /tmp and /run run programs (Docker's tmpfs default is noexec)
for m in /tmp /run; do
    opts=$(docker exec "$VM" findmnt -no OPTIONS "$m" 2>&1)
    case ",$opts," in *,noexec,*) fail "$m is noexec ($opts)" ;; *) pass "$m can run programs ($opts)" ;; esac
done
docker exec "$VM" sh -c 'printf "#!/bin/sh\necho ran\n" > /tmp/p9m-x && chmod +x /tmp/p9m-x && /tmp/p9m-x' | grep -qx ran \
    && pass "a program in /tmp runs" || fail "a program in /tmp does not run"

# --- root SSH with the p9m key only
out=$(ssh_as good "$VM" 'echo user=$(id -un)')
[ "$out" = "user=root" ] && pass "root login with the authorized key" || fail "root login with key (got: $out)"
out=$(ssh_as wrong "$VM" true)
echo "$out" | grep -q 'Permission denied' && pass "wrong key refused" || fail "wrong key refused (got: $out)"
out=$(client "ssh $SSH_OPTS -o PubkeyAuthentication=no -o PreferredAuthentications=password,keyboard-interactive root@$VM true" 2>&1)
echo "$out" | grep -q 'Permission denied (publickey)' && pass "password login not offered" || fail "password login (got: $out)"

# --- failed sign-ins through the tunnel come from 127.0.0.1: they lock nobody out
# tar, not docker cp: that fails in a running sandbox with mounts
tar -C "$WORK/keys" -c . | docker exec -i "$VM" sh -c 'mkdir -p /root/k && tar -x -C /root/k'
out=$(docker exec "$VM" sh -c 'chown -R root /root/k; chmod 700 /root/k; chmod 600 /root/k/*; O="-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o BatchMode=yes -o LogLevel=ERROR -o IdentitiesOnly=yes"
    for i in 1 2 3 4 5 6 7 8 9 10 11 12; do ssh $O -i /root/k/wrong root@127.0.0.1 true >/dev/null 2>&1; done; ssh $O -i /root/k/good root@127.0.0.1 echo ok; rm -r /root/k' 2>&1)
[ "$out" = ok ] && pass "12 failed sign-ins from 127.0.0.1 do not lock it out" || fail "after failed sign-ins from 127.0.0.1 (got: $out)"

# --- the host keys: ed25519 only when new; those of an older image are served from the next start on
keys_served() { client "ssh-keyscan $VM 2>/dev/null" | awk '!/^#/ {print $2}' | sort | tr '\n' ' '; }
out=$(keys_served)
[ "$out" = "ssh-ed25519 " ] && pass "only an ed25519 host key is made" || fail "host keys of a new machine: $out"
docker exec "$VM" sh -c 'cd /etc/ssh/host-keys && ssh-keygen -q -t rsa -N "" -f ssh_host_rsa_key && ssh-keygen -q -t ecdsa -N "" -f ssh_host_ecdsa_key'

# --- the disk survives a new container
# /var/lib/docker: Sysbox mounts a folder of its own there (for a Docker inside), over the /var volume. p9m documents
# that it is not kept; fail if that changes, so the docs are corrected
src=$(docker exec "$VM" findmnt -no SOURCE /var/lib/docker 2>&1)
case "$src" in *sysbox*) pass "/var/lib/docker is Sysbox's own folder, as documented ($src)" ;; *) fail "/var/lib/docker is not Sysbox's folder any more (got: $src): correct p9m's docs" ;; esac
docker exec "$VM" sh -c 'echo kept > /etc/p9m-test && mkdir -p /var/lib/docker && echo kept > /var/lib/docker/p9m-test && apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq hello >/dev/null' \
    || fail "apt-get install hello"
docker rm -f "$VM" >/dev/null
# shellcheck disable=SC2086
start_vm "$VM" -e FRP_TOKEN=$TOKEN -e BASE_DOMAIN=test.local $DISK
wait_for 60 active || fail "not active after re-creation"
out=$(keys_served)
[ "$(docker exec "$VM" cat /etc/machine-id)" = "$own_id" ] && pass "a new container keeps the machine-id" || fail "the machine-id changed"
[ "$out" = "ecdsa-sha2-nistp256 ssh-ed25519 ssh-rsa " ] && pass "host keys of an older image are all served" || fail "host keys of an older image: $out"
[ "$(docker exec "$VM" cat /var/lib/docker/p9m-test 2>&1)" = kept ] && fail "/var/lib/docker was kept: correct p9m's docs" \
    || pass "/var/lib/docker is not kept across re-creation, as documented"
if [ "$(docker exec "$VM" cat /etc/p9m-test 2>&1)" = kept ] && docker exec "$VM" hello >/dev/null 2>&1; then
    pass "/etc and an installed package survive a new container"
else
    fail "disk not kept across re-creation"
fi

# --- a machine made by an older image: it gets an id of its own at its first start on this one, then keeps it
OLD_IMAGE=${OLD_IMAGE:-ghcr.io/csakaszamok/foxglove:0.15.0-sysbox-vm}
docker rm -f "$VM" >/dev/null
docker volume rm "$P-etc" "$P-usr" "$P-var" >/dev/null
docker pull -q "$OLD_IMAGE" >/dev/null
new=$IMAGE; IMAGE=$OLD_IMAGE
# shellcheck disable=SC2086
start_vm "$VM" -e FRP_TOKEN=$TOKEN -e BASE_DOMAIN=test.local $DISK
wait_for 60 active || fail "the older image's machine is not active"
old_id=$(docker exec "$VM" cat /etc/machine-id)
docker exec "$VM" sh -c 'mkdir -p /var/log/journal; logger -t p9mtest from-before; journalctl --flush; journalctl --sync'
docker stop -t 60 "$VM" >/dev/null; docker rm -f "$VM" >/dev/null
IMAGE=$new
# shellcheck disable=SC2086
start_vm "$VM" -e FRP_TOKEN=$TOKEN -e BASE_DOMAIN=test.local $DISK
wait_for 60 active || fail "the older machine is not active on this image"
wait_for 60 settled
now_id=$(docker exec "$VM" cat /etc/machine-id)
[ -n "$now_id" ] && [ "$now_id" != "$old_id" ] && [ "$(sys_state)" = running ] && pass "a machine of 0.15.0 gets a machine-id of its own, and runs" || fail "a machine of 0.15.0: $old_id, then $now_id, $(sys_state) $(docker exec "$VM" systemctl --failed --no-legend --plain 2>&1 | tr '\n' ' ')"
docker exec "$VM" journalctl -t p9mtest --no-pager 2>&1 | grep -q from-before && pass "its log from before is still shown" || fail "its log from before is not shown"
[ "$(docker exec "$VM" systemctl is-active systemd-logind)" = inactive ] && pass "logind is not started at its boot either" || fail "logind is started at boot in a machine of 0.15.0"
docker restart -t 60 "$VM" >/dev/null; wait_for 60 active
[ "$(docker exec "$VM" cat /etc/machine-id)" = "$now_id" ] && pass "and keeps it" || fail "the machine-id changed at a restart"

# --- somebody who lingers: their services run after a boot, which needs logind; without them it stays out again
docker exec "$VM" sh -ec 'apt-get update -qq; DEBIAN_FRONTEND=noninteractive apt-get install -y -qq libpam-systemd dbus-user-session >/dev/null
    useradd -m ann; d=/home/ann/.config/systemd/user; mkdir -p $d/default.target.wants
    printf "[Service]\nExecStart=/bin/sleep infinity\n[Install]\nWantedBy=default.target\n" > $d/anns.service
    ln -s ../anns.service $d/default.target.wants/anns.service; chown -R ann: /home/ann; loginctl enable-linger ann' || fail "a user who lingers could not be made"
anns() { docker exec "$VM" pgrep -u ann -x sleep >/dev/null; }
docker restart -t 60 "$VM" >/dev/null; wait_for 60 active; wait_for 60 settled
wait_for 30 anns && pass "the service of a user who lingers runs after a start" || { fail "the service of a user who lingers does not run"; docker exec "$VM" sh -c 'systemctl status systemd-logind "user@*" --no-pager | tail -30'; }
[ "$(sys_state)" = running ] && pass "and no unit failed" || fail "with a user who lingers systemd is $(sys_state): $(docker exec "$VM" systemctl --failed --no-legend --plain | tr '\n' ' ')"
docker exec "$VM" loginctl disable-linger ann
docker restart -t 60 "$VM" >/dev/null; wait_for 60 active; wait_for 60 settled
[ "$(docker exec "$VM" systemctl is-active systemd-logind)" = inactive ] && ! anns && pass "once nobody lingers logind is out of the start again" || fail "nobody lingers any more: logind is $(docker exec "$VM" systemctl is-active systemd-logind)"

# --- no FRP_TOKEN: the start stops with a message
docker run --name "$VM-notoken" $RUN_OPTS --tmpfs /run -e BASE_DOMAIN=test.local \
    -v "$WORK/instance/name:/etc/instance/name:ro" "$IMAGE" >"$WORK/notoken.log" 2>&1
code=$?
if [ "$code" -ne 0 ] && grep -q 'FRP_TOKEN is not set' "$WORK/notoken.log"; then
    pass "missing FRP_TOKEN stops the start"
else
    fail "missing FRP_TOKEN (exit $code: $(cat "$WORK/notoken.log"))"
fi

echo "Results: $PASS passed, $FAIL failed"
[ $FAIL -eq 0 ]
