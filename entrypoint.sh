#!/bin/sh
set -e
# As PID 1 without an init (p9m's -kata, -gvisor) this shell would never see a stop: the kernel drops a signal PID 1 has no
# handler for. s6-svscan sets its own at the end
trap 'exit 143' TERM INT

INSTANCE_NAME_FILE=${INSTANCE_NAME_FILE:-/etc/instance/name}
FRPC_CONFIG_DIR=${FRPC_CONFIG_DIR:-/etc/frpc}
FRP_SERVER_ADDR=${FRP_SERVER_ADDR:-frps}
FRP_SERVER_PORT=${FRP_SERVER_PORT:-7000}
# docker-gen renders frpc.tmpl from the environment, so the defaults must be exported
export FRP_SERVER_ADDR FRP_SERVER_PORT

# Default route via the egress gateway (EGRESS_GATEWAY), before anything uses the network. Not fatal: without a route
# nothing gets out, which is the safe side, and the sandbox can still be reached. The script is only in the images that
# p9m puts on a network without a default route (-sysbox, -kata, -gvisor): -dind and -qemu skip it.
EGRESS_ROUTE="${EGRESS_ROUTE:-/usr/local/bin/egress-route.sh}"
if [ -x "$EGRESS_ROUTE" ]; then
    "$EGRESS_ROUTE" || echo "WARNING: no default route: nothing gets out of this sandbox" >&2
fi

# Validate instance name file
if [ ! -f "$INSTANCE_NAME_FILE" ]; then
    echo "ERROR: Instance name file not found at $INSTANCE_NAME_FILE" >&2
    echo "Mount it with: -v /path/to/name-file:$INSTANCE_NAME_FILE:ro" >&2
    exit 1
fi

INSTANCE_NAME=$(tr -d '[:space:]' < "$INSTANCE_NAME_FILE")
if [ -z "$INSTANCE_NAME" ]; then
    echo "ERROR: Instance name file at $INSTANCE_NAME_FILE is empty" >&2
    exit 1
fi
export INSTANCE_NAME

# Validate required env vars
for var in FRP_TOKEN BASE_DOMAIN; do
    eval val=\$$var
    if [ -z "$val" ]; then
        echo "ERROR: Required environment variable $var is not set" >&2
        exit 1
    fi
done

# Random per-start secret for frpc.tmpl's readiness marker (an stcp proxy
# nobody should ever connect to)
FRPC_READY_SECRET=$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')
export FRPC_READY_SECRET

# The first frpc.toml: the sandbox's own SSH and Docker, so that frpc starts at once and SSH works while dockerd is
# still coming up. The two proxies are the same as in frpc.tmpl, which docker-gen renders once Docker answers: frpc
# keeps a proxy that did not change over that reload. The readiness marker is only in frpc.tmpl
mkdir -p "$FRPC_CONFIG_DIR"
cat > "$FRPC_CONFIG_DIR/frpc.toml" <<EOF
serverAddr = "${FRP_SERVER_ADDR}"
serverPort = ${FRP_SERVER_PORT}

auth.method = "token"
auth.token = "${FRP_TOKEN}"

webServer.addr = "127.0.0.1"
webServer.port = 7400

[[proxies]]
name = "${INSTANCE_NAME}.ssh"
type = "tcp"
localIP = "127.0.0.1"
localPort = 22
remotePort = 22

[[proxies]]
name = "${INSTANCE_NAME}.docker"
type = "tcp"
localIP = "127.0.0.1"
localPort = 2376
remotePort = 2376
EOF

# Prepare sshd host keys. Never fatal: the sandbox must come up regardless.
if [ -x /usr/local/bin/sshd-prepare.sh ]; then
    /usr/local/bin/sshd-prepare.sh || echo "WARNING: sshd preparation failed" >&2
fi


# Kata guest preparation (DNS, /sys, cgroups). Fatal: a half-prepared guest must not start.
KATA_PREPARE="${KATA_PREPARE:-/usr/local/bin/kata-prepare.sh}"
if [ -x "$KATA_PREPARE" ]; then "$KATA_PREPARE"; fi

# The same for a gVisor sandbox (-gvisor): DNS, cgroups, the process limit of the sandbox's own processes. Fatal
GVISOR_PREPARE="${GVISOR_PREPARE:-/usr/local/bin/gvisor-prepare.sh}"
if [ -x "$GVISOR_PREPARE" ]; then "$GVISOR_PREPARE"; fi

# docker:dind's own start puts a tmpfs on /tmp unless one is there. By then SSH works, and what a user had put in /tmp
# would be hidden under it: so it is mounted here, before the programs start
if [ -x /usr/local/bin/dockerd-entrypoint.sh ] && ! mountpoint -q /tmp; then
    mount -t tmpfs none /tmp || echo "WARNING: no tmpfs on /tmp" >&2
fi

# The programs run under s6 (services/<name>/run), which starts one again when it ends. s6 keeps its state in the same
# folders: they are made anew here, so nothing of an earlier run counts (a kill -9, a power cut). Links, because /run may
# be mounted noexec. pid: for whoever has to stop this from outside (-qemu's guest)
SERVICES_DIR=${FOXGLOVE_SERVICES_DIR:-/etc/foxglove/services}
RUN_DIR=${FOXGLOVE_RUN_DIR:-/run/foxglove}
rm -rf "$RUN_DIR"
mkdir -p "$RUN_DIR/services/.s6-svscan"
for dir in "$SERVICES_DIR"/*/; do
    name=$(basename "$dir")
    mkdir "$RUN_DIR/services/$name"
    ln -s "$SERVICES_DIR/$name/run" "$SERVICES_DIR/$name/timeout-kill" "$RUN_DIR/services/$name/"
    ln -s /usr/local/bin/service-finish.sh "$RUN_DIR/services/$name/finish"
    # finish may pause for 30 s; s6 would end it after 5
    echo 40000 > "$RUN_DIR/services/$name/timeout-finish"
done
for signal in SIGTERM SIGINT SIGQUIT; do
    ln -s /usr/local/bin/service-stop.sh "$RUN_DIR/services/.s6-svscan/$signal"
done
echo $$ > "$RUN_DIR/pid"

exec s6-svscan "$RUN_DIR/services" < /dev/null
