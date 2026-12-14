#!/bin/sh
# frpc's config for the sysbox-vm machine (p9m-frpc.service, from /run/p9m/env): the sandbox's frps, the readiness
# marker and the machine's SSH, as in frpc.tmpl, without Docker. The ports the owner declares come from p9m as frpc
# proxy files in /etc/p9m/ports (mounted read-only), taken in through includes; p9m reloads frpc when they change.
set -e
OUT=${FRPC_CONFIG:-/run/p9m/frpc.toml}
PORTS_DIR=${P9M_PORTS_DIR:-/etc/p9m/ports}

umask 077
cat > "$OUT.tmp" <<EOF2
serverAddr = "${FRP_SERVER_ADDR}"
serverPort = ${FRP_SERVER_PORT}
includes = ["${PORTS_DIR}/*.toml"]

auth.method = "token"
auth.token = "${FRP_TOKEN}"

webServer.addr = "127.0.0.1"
webServer.port = 7400

# Readiness marker: stcp with a per-start random secret, so it is never reachable and never listed among the
# HTTP proxies
[[proxies]]
name = "${INSTANCE_NAME}.ready"
type = "stcp"
secretKey = "${FRPC_READY_SECRET}"
localIP = "127.0.0.1"
localPort = 1

# The machine's SSH for Purgatorium, which reaches it on frps
[[proxies]]
name = "${INSTANCE_NAME}.ssh"
type = "tcp"
localIP = "127.0.0.1"
localPort = 22
remotePort = 22
EOF2
mv "$OUT.tmp" "$OUT"
