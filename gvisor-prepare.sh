#!/bin/sh
# Prepare a gVisor sandbox: run before entrypoint.sh starts the programs.
#
# - Docker's embedded DNS (127.0.0.11) is unreachable from gVisor, so when DNS_SERVER is set (a DNS sidecar at a fixed
#   address) resolv.conf is rewritten to use it.
# - The inner dockerd needs a writable cgroup tree. It is gVisor's own, so remounting does not touch the host.
# - The sandbox's own processes (SSH, execs, dockerd) get a limit of 3000, so that a fork bomb among them does not take
#   down gVisor's kernel. It holds for this group only: the inner containers get theirs from runc-limited.
#
# Environment: DNS_SERVER (optional), RESOLV_CONF, CGROUP_DIR (the last two default to the real paths, tests override
# them). Exits 1 when the limit cannot be set. Stdout: one "gvisor-prepare:" line per action.
set -e

RESOLV_CONF=${RESOLV_CONF:-/etc/resolv.conf}
CGROUP_DIR=${CGROUP_DIR:-/sys/fs/cgroup}

if [ -n "${DNS_SERVER:-}" ]; then
    umount "$RESOLV_CONF" 2>/dev/null || true
    printf 'nameserver %s\noptions ndots:0\n' "$DNS_SERVER" > "$RESOLV_CONF"
    echo "gvisor-prepare: resolv.conf uses $DNS_SERVER"
elif grep -q '127\.0\.0\.11' "$RESOLV_CONF" 2>/dev/null; then
    echo "gvisor-prepare: warning: $RESOLV_CONF uses Docker's embedded DNS (127.0.0.11), unreachable from gVisor; set DNS_SERVER to a DNS sidecar" >&2
fi

# gVisor has cgroup v1 only, one folder per controller
if [ ! -d "$CGROUP_DIR/pids" ]; then
    echo "gvisor-prepare: no pids cgroup ($CGROUP_DIR/pids): this is not gVisor; run the image with --runtime gvisor and the documented flags (see USAGE.md)" >&2
    exit 1
fi

cgroup_writable() {
    if mkdir "$CGROUP_DIR/.gvisor-w" 2>/dev/null; then
        rmdir "$CGROUP_DIR/.gvisor-w"
        return 0
    fi
    return 1
}

if ! cgroup_writable; then
    if mount -o remount,rw "$CGROUP_DIR" && cgroup_writable; then
        echo "gvisor-prepare: remounted $CGROUP_DIR read-write"
    else
        echo "gvisor-prepare: /sys/fs/cgroup is not writable ($CGROUP_DIR); run the image with --runtime gvisor and the documented flags (see USAGE.md)" >&2
        exit 1
    fi
fi

if ! echo 3000 > "$CGROUP_DIR/pids/pids.max"; then
    echo "gvisor-prepare: could not set the process limit ($CGROUP_DIR/pids/pids.max)" >&2
    exit 1
fi
echo "gvisor-prepare: at most 3000 processes beside the inner containers"
