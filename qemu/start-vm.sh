#!/bin/sh
# SPIKE: the container's entrypoint. Starts virtiofsd on /vm/rootfs and boots the sandbox VM with QEMU/KVM; on
# SIGTERM (docker stop) asks the guest to power off, so dockerd stops its containers cleanly.
#
# Environment:
#   FRP_SERVER_ADDR FRP_SERVER_PORT FRP_TOKEN BASE_DOMAIN  passed into the guest, as in the other runtimes
#   DNS_SERVER        the guest's resolver (default 10.0.2.3: QEMU's forwarder to the container's own resolver)
#   VM_MEMORY_MB      guest RAM (default: the container's memory limit less VM_OVERHEAD_MB, else 2048)
#   VM_OVERHEAD_MB    what QEMU and virtiofsd need beside the guest (default 320)
#   VM_CPUS           vCPUs (default: the container's CPU quota rounded up, else all)
#   VFS_EXTRA_ARGS, VFS_XATTRMAP, VFS_LOG_LEVEL  spike knobs: more virtiofsd arguments, another xattr map, its log level
#   VM_SSH_FORWARD    a 127.0.0.1 port in the container forwarded to the guest's sshd (default off; tests use it)
#   P9M_QEMU_TCG_FOR_TESTS=1  software emulation instead of KVM: tens of times slower, only to try the image on a
#                             machine without KVM. Never set by p9m: without /dev/kvm the container fails
set -eu

ROOTFS=/vm/rootfs
RUN=/run/p9m
die() { echo "p9m-qemu: $*" >&2; exit 1; }
log() { echo "p9m-qemu: $*"; }

# --- KVM, or a clear failure ---------------------------------------------------------------------------------------
# vmx/svm off: the guest gets no nested virtualization of its own
accel="-accel kvm -cpu host,vmx=off,svm=off"
if [ "${P9M_QEMU_TCG_FOR_TESTS:-}" = 1 ]; then
  log "WARNING: P9M_QEMU_TCG_FOR_TESTS=1: software emulation, very slow; for trying the image without KVM only"
  accel="-accel tcg,thread=multi -cpu max,vmx=off,svm=off"
elif [ ! -e /dev/kvm ]; then
  die "/dev/kvm is missing. This runtime needs KVM: run the container with --device /dev/kvm on a host that has it
(Linux with KVM, or Docker Desktop on Windows with WSL 2). There is no software fallback: it would be unusably slow."
elif ! [ -r /dev/kvm ] || ! [ -w /dev/kvm ]; then
  die "/dev/kvm is there but $(id -u):$(id -g) cannot open it (owner group $(stat -c %g /dev/kvm)): add --group-add $(stat -c %g /dev/kvm)"
fi

# --- Size from the container's limits ------------------------------------------------------------------------------
overhead=${VM_OVERHEAD_MB:-320}
mem=${VM_MEMORY_MB:-}
if [ -z "$mem" ]; then
  lim=$(cat /sys/fs/cgroup/memory.max 2>/dev/null || echo max)
  if [ "$lim" != max ]; then mem=$(( lim / 1048576 - overhead )); else mem=2048; fi
fi
[ "$mem" -ge 512 ] || die "guest memory would be ${mem} MB: give the container at least $((512 + overhead)) MB"
cpus=${VM_CPUS:-}
if [ -z "$cpus" ]; then
  read -r q p < /sys/fs/cgroup/cpu.max 2>/dev/null || q=max
  if [ "$q" != max ]; then cpus=$(( (q + p - 1) / p )); else cpus=$(nproc); fi
fi

# --- The guest's environment ---------------------------------------------------------------------------------------
# Written on every start, so a changed token or domain reaches the guest. On the share: guest root can read it, and
# has the same values in its own environment anyway
umask 077
: > "$ROOTFS/etc/p9m-vm.env"
for v in FRP_SERVER_ADDR FRP_SERVER_PORT FRP_TOKEN BASE_DOMAIN; do
  eval "val=\${$v:-}"
  printf "%s='%s'\n" "$v" "$(printf %s "$val" | sed "s/'/'\\\\''/g")" >> "$ROOTFS/etc/p9m-vm.env"
done
printf "DNS_SERVER='%s'\n" "${DNS_SERVER:-10.0.2.3}" >> "$ROOTFS/etc/p9m-vm.env"
umask 022

# --- virtiofsd -----------------------------------------------------------------------------------------------------
mkdir -p "$RUN"
rm -f "$RUN"/*.sock
vfsd=$(command -v virtiofsd || echo /usr/libexec/virtiofsd)
# As the Kata runtime runs it (scripts/install-kata.sh):
#   --xattr --xattrmap  every guest xattr stored as user.virtiofs.*: overlay2 in the guest works on a plain volume,
#                       and the guest never sets trusted.* or security.* xattrs on the host
#   --modcaps           no device nodes and no file capabilities on shared paths
# and for an unprivileged container:
#   --sandbox=chroot    the namespace sandbox needs unshare(), which Docker's seccomp profile refuses without
#                       CAP_SYS_ADMIN; chroot needs only CAP_SYS_CHROOT, in Docker's default set
#   --rlimit-nofile=0   keeps the container's limit (raising it needs CAP_SYS_RESOURCE)
"$vfsd" --socket-path="$RUN/vfs.sock" --shared-dir="$ROOTFS" --sandbox="${VFS_SANDBOX:-chroot}" \
  --xattr --xattrmap="${VFS_XATTRMAP:-:map::user.virtiofs.:}" --modcaps=-mknod:-setfcap \
  --announce-submounts --rlimit-nofile=0 --cache=auto --log-level="${VFS_LOG_LEVEL:-warn}" ${VFS_EXTRA_ARGS:-} &
vfs_pid=$!
i=0
while [ ! -S "$RUN/vfs.sock" ]; do
  kill -0 "$vfs_pid" 2>/dev/null || die "virtiofsd exited before it opened its socket"
  [ "$i" -lt 100 ] || die "virtiofsd opened no socket in 10 s"
  sleep 0.1; i=$((i + 1))
done

# --- QEMU ----------------------------------------------------------------------------------------------------------
# The inner Docker's data on a block device: an ext4 image file in the docker_data volume (VM_DOCKER_DISK=1, the
# default). Over virtiofs, image layers do not extract: chown -h on a symlink fails (see SPIKE-FINDINGS.md)
disk=
if [ "${VM_DOCKER_DISK:-1}" = 1 ]; then
  img="$ROOTFS/var/lib/docker/p9m-docker.img"
  if [ ! -f "$img" ]; then
    log "making the inner Docker's disk: ${VM_DOCKER_DISK_GB:-20} GB, sparse"
    truncate -s "${VM_DOCKER_DISK_GB:-20}G" "$img" && mkfs.ext4 -q -F -m 0 "$img" \
      || { rm -f "$img"; die "could not make $img"; }
  fi
  chown qemu "$img"
  disk="-drive file=$img,if=none,id=dd,format=raw,discard=unmap,detect-zeroes=unmap -device virtio-blk-pci,drive=dd,serial=p9m-docker"
fi

net="user,id=n0"
[ -n "${VM_SSH_FORWARD:-}" ] && net="$net,hostfwd=tcp:127.0.0.1:${VM_SSH_FORWARD}-:22"
log "booting: ${cpus} vCPU, ${mem} MB, $(qemu-system-x86_64 --version | head -1)"
# -sandbox: QEMU's own seccomp filter (no obsolete syscalls, no fork/exec, no resource-control calls)
# -run-with user=qemu: drops root once KVM, the memfd and the sockets are open
# shell word splitting of $accel is intended
# shellcheck disable=SC2086
qemu-system-x86_64 \
  -name p9m-sandbox -nodefaults -no-user-config -display none -vga none \
  -machine q35 $accel -smp "$cpus" -m "${mem}M" \
  -object memory-backend-memfd,id=mem,size="${mem}M",share=on -numa node,memdev=mem \
  -kernel /vm/vmlinuz \
  -append "console=hvc0 root=rootfs rootfstype=virtiofs rw init=/sbin/init panic=1 loglevel=4" \
  -chardev socket,id=vfs,path="$RUN/vfs.sock" \
  -device vhost-user-fs-pci,chardev=vfs,tag=rootfs,queue-size=1024 \
  -netdev "$net" -device virtio-net-pci,netdev=n0,romfile= \
  -device virtio-serial-pci,id=vser \
  -chardev stdio,id=con,signal=off -device virtconsole,chardev=con \
  -chardev socket,id=ctl,path="$RUN/ctl.sock",server=on,wait=off -device virtserialport,chardev=ctl,name=p9m.ctl \
  -device virtio-balloon-pci,free-page-reporting=on \
  -device virtio-rng-pci $disk \
  -qmp unix:"$RUN/qmp.sock",server=on,wait=off \
  -no-reboot \
  -sandbox on,obsolete=deny,spawn=deny,resourcecontrol=deny \
  -run-with user=qemu &
qemu_pid=$!

stopping=0
on_term() {
  stopping=1
  log "stop requested: powering the guest off"
  printf 'poweroff\n' | socat -t 2 - UNIX-CONNECT:"$RUN/ctl.sock" 2>/dev/null || true
}
trap on_term TERM INT

# Without virtiofsd the guest hangs on its root: end QEMU too
(
  while kill -0 "$vfs_pid" 2>/dev/null; do sleep 1; done
  kill -0 "$qemu_pid" 2>/dev/null || exit 0
  log "virtiofsd exited: stopping QEMU"
  printf '{"execute":"qmp_capabilities"}\n{"execute":"quit"}\n' | socat -t 2 - UNIX-CONNECT:"$RUN/qmp.sock" >/dev/null 2>&1 \
    || kill "$qemu_pid" 2>/dev/null
) &

# A trapped signal interrupts wait: wait again until QEMU itself has ended
set +e
while :; do
  wait "$qemu_pid"
  rc=$?
  kill -0 "$qemu_pid" 2>/dev/null || break
done
kill "$vfs_pid" 2>/dev/null
wait "$vfs_pid" 2>/dev/null
log "guest stopped (QEMU exit $rc, stop requested: $stopping)"
exit "$rc"
