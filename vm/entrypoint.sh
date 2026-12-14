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
SSHD_DROPIN=${P9M_SSHD_DROPIN:-/etc/ssh/sshd_config.d/00-p9m.conf}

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

# p9m's sshd settings; read first (00-), so they win over the user's own files in sshd_config.d
mkdir -p "$(dirname "$SSHD_DROPIN")"
cp "$P9M_DIR/sshd-p9m.conf" "$SSHD_DROPIN"

# P9M_READ_ONLY_ROOT=1 (p9m sets it): the root is made read-only here, so only the folders on volumes (kept) and the
# tmpfs can be written; a folder made at the root would be lost when the machine is made anew. Not docker --read-only:
# Sysbox then mounts /sys/fs/cgroup read-only too, and systemd cannot start ("Failed to create /init.scope control
# group"). The volumes and tmpfs are mounts of their own and stay writable. If it cannot be done the machine does not
# start, rather than run with a root whose writes are silently lost
if [ "${P9M_READ_ONLY_ROOT:-}" = 1 ]; then
    mount -o remount,bind,ro / \
        || { echo "ERROR: cannot make the root read-only (P9M_READ_ONLY_ROOT=1)" >&2; exit 1; }
fi
exec /sbin/init
