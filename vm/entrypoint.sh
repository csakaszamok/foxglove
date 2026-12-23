#!/bin/sh
# Start of the sysbox-vm machine. Checks what p9m mounts and passes, puts p9m's own systemd units and sshd drop-in in
# place from the image, then hands PID 1 to systemd. /etc and /usr are the user's (volumes seeded once), so p9m's
# files are written again on every start: an image upgrade updates them, and the user cannot lose them with apt.
set -e

INSTANCE_NAME_FILE=${INSTANCE_NAME_FILE:-/etc/instance/name}
FRP_SERVER_ADDR=${FRP_SERVER_ADDR:-frps}
FRP_SERVER_PORT=${FRP_SERVER_PORT:-7000}
P9M_DIR=${P9M_DIR:-/p9m}
P9M_RUN_DIR=${P9M_RUN_DIR:-/run/p9m}
UNIT_DIR=${P9M_UNIT_DIR:-/run/systemd/system}
HOST_KEY_DIR=${SSH_HOST_KEY_DIR:-/etc/ssh/host-keys}
LINGER_DIR=${P9M_LINGER_DIR:-/var/lib/systemd/linger}
SSHD_DROPIN=${P9M_SSHD_DROPIN:-/etc/ssh/sshd_config.d/00-p9m.conf}

# Default route via the egress gateway (EGRESS_GATEWAY), before anything uses the network. Not fatal: without a route
# nothing gets out, which is the safe side, and the machine can still be reached.
EGRESS_ROUTE=${EGRESS_ROUTE:-$P9M_DIR/egress-route.sh}
if [ -x "$EGRESS_ROUTE" ]; then
    "$EGRESS_ROUTE" || echo "WARNING: no default route: nothing gets out of this sandbox" >&2
fi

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

for var in FRP_TOKEN BASE_DOMAIN; do
    eval val=\$$var
    if [ -z "$val" ]; then
        echo "ERROR: Required environment variable $var is not set" >&2
        exit 1
    fi
done

# Random per-start secret for frpc's readiness marker (an stcp proxy nobody should ever connect to)
FRPC_READY_SECRET=$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')

# systemd starts units with an empty environment: theirs comes from this file (frpc's token is in it)
mkdir -p "$P9M_RUN_DIR"
umask 077
cat > "$P9M_RUN_DIR/env" <<ENV
INSTANCE_NAME=$INSTANCE_NAME
FRP_SERVER_ADDR=$FRP_SERVER_ADDR
FRP_SERVER_PORT=$FRP_SERVER_PORT
FRP_TOKEN=$FRP_TOKEN
BASE_DOMAIN=$BASE_DOMAIN
FRPC_READY_SECRET=$FRPC_READY_SECRET
ENV
umask 022

# p9m's units as runtime units (/run): fresh from the image on every start, never on the user's disk
mkdir -p "$UNIT_DIR/multi-user.target.wants"
for unit in "$P9M_DIR"/units/*.service; do
    base=$(basename "$unit")
    cp "$unit" "$UNIT_DIR/$base"
    ln -sf "../$base" "$UNIT_DIR/multi-user.target.wants/$base"
done

# What a system container cannot do, masked for this boot (in /run, as the units above: a machine made before this gets
# it too, and the user's /etc is left alone). Sysbox gives it no kernel modules or kernel debug, config and trace file
# systems; their units fail, and systemd would say the machine is degraded
for unit in sys-kernel-config.mount sys-kernel-debug.mount sys-kernel-tracing.mount systemd-modules-load.service; do
    ln -sf /dev/null "$UNIT_DIR/$unit"
done

# Not needed to start, and slow under load: logind waits for D-Bus and three modprobe units that can load nothing here.
# It stays out of the boot (a link to /dev/null in .wants takes only that link away) and D-Bus starts it when a program
# asks for it (loginctl, or a login where libpam-systemd is installed). Not where somebody lingers (loginctl
# enable-linger): logind is what starts their services at boot, and nothing would ask for it
if [ -z "$(ls -A "$LINGER_DIR" 2>/dev/null)" ]; then
    ln -sf /dev/null "$UNIT_DIR/multi-user.target.wants/systemd-logind.service"
else
    rm -f "$UNIT_DIR/multi-user.target.wants/systemd-logind.service"
fi
for module in drm efi_pstore fuse; do
    ln -sf /dev/null "$UNIT_DIR/modprobe@$module.service"
done

# A machine-id of its own. Not fatal: the machine works with the image's
if [ -x "$P9M_DIR/machine-id.sh" ]; then
    "$P9M_DIR/machine-id.sh" || echo "WARNING: this machine still has the image's machine-id" >&2
fi

# p9m's sshd settings; read first (00-), so they win over the user's own files in sshd_config.d
mkdir -p "$(dirname "$SSHD_DROPIN")"
cp "$P9M_DIR/sshd-p9m.conf" "$SSHD_DROPIN"
for type in rsa ecdsa; do
    [ -s "$HOST_KEY_DIR/ssh_host_${type}_key" ] || sed -i "/^HostKey .*_${type}_key\$/d" "$SSHD_DROPIN"
done

exec /sbin/init
