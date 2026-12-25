#!/bin/sh
# The -qemu image's entrypoint. Starts virtiofsd on /vm/rootfs and boots the sandbox VM with QEMU/KVM; on SIGTERM
# (docker stop) asks the guest to power off, so dockerd stops its containers cleanly.
#
# Environment:
#   FRP_SERVER_ADDR FRP_SERVER_PORT FRP_TOKEN BASE_DOMAIN  passed into the guest, as in the other variants
#   SLEEP_PRUNE PRUNE_TIMEOUT  passed into the guest too: prune-on-stop reads them (SLEEP_PRUNE=off turns the prune off)
#   DNS_SERVER         the guest's resolver (default 10.0.2.3: QEMU's forwarder to the container's own resolver)
#   VM_MEMORY_MB       guest RAM (default: the container's memory limit less VM_OVERHEAD_MB, else 2048)
#   VM_OVERHEAD_MB     what QEMU and virtiofsd need beside the guest (default 320)
#   VM_CPUS            vCPUs (default: the container's CPU quota rounded up, else all)
#   VM_DOCKER_DISK_MB  size of the inner Docker's disk in MiB (default 20480): made at that size on first start,
#                      grown when larger than the disk at a later start, never shrunk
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
disk_mb=${VM_DOCKER_DISK_MB:-20480}
case "$disk_mb" in ''|*[!0-9]*|0*) die "VM_DOCKER_DISK_MB must be a size in MiB, not '$disk_mb'" ;; esac

# --- Paths the guest can write -------------------------------------------------------------------------------------
# Guest root writes all of /vm/rootfs over virtiofs, so anything there may be a symlink it planted to a container file.
# The guest is not running yet (virtiofsd and QEMU start below), so what is checked here stays as checked. No
# directory on the way may be a symlink, and files are replaced (rm, then rename from /run/p9m), never written through
for d in "$ROOTFS/etc" "$ROOTFS/etc/ssh" "$ROOTFS/var" "$ROOTFS/var/lib" "$ROOTFS/var/lib/docker"; do
  [ ! -L "$d" ] && [ -d "$d" ] || die "$d is not a directory (a symbolic link?): refusing to start"
done
mkdir -p "$RUN"
rm -f "$RUN"/*.sock "$RUN"/exec-key* "$RUN"/new.*
put() { # put SRC DST MODE: SRC (in /run/p9m) replaces DST
  chmod "$3" "$1"
  rm -f "$2" 2>/dev/null || true
  { [ ! -e "$2" ] && [ ! -L "$2" ]; } || die "cannot replace $2 (a directory?): refusing to start"
  mv "$1" "$2" || die "cannot write $2"
}

# --- The guest's environment ---------------------------------------------------------------------------------------
# Written on every start, so a changed token or domain reaches the guest. On the share: guest root can read it, and
# has the same values in its own environment anyway
umask 077
for v in FRP_SERVER_ADDR FRP_SERVER_PORT FRP_TOKEN BASE_DOMAIN SLEEP_PRUNE PRUNE_TIMEOUT; do
  eval "val=\${$v:-}"
  printf "%s='%s'\n" "$v" "$(printf %s "$val" | sed "s/'/'\\''/g")"
done > "$RUN/new.env"
printf "DNS_SERVER='%s'\n" "${DNS_SERVER:-10.0.2.3}" >> "$RUN/new.env"
put "$RUN/new.env" "$ROOTFS/etc/p9m-vm.env" 600

# --- The exec key (p9m-vm-exec) ------------------------------------------------------------------------------------
# Fresh on every start. The private half stays in the container's /run/p9m, which the guest cannot see. The guest's
# sshd takes the public half only from 10.0.2.2, where the hostfwd connections come from (sshd_config.d/p9m-exec.conf)
ssh-keygen -q -t ed25519 -N '' -C p9m-vm-exec -f "$RUN/exec-key"
umask 022
put "$RUN/exec-key.pub" "$ROOTFS/etc/ssh/p9m-exec.pub" 644

# --- The inner Docker's disk ---------------------------------------------------------------------------------------
# An ext4 image file in the docker_data volume, attached as virtio-blk. Over virtiofs, image layers do not extract
# (chown -h on a symlink fails), so the inner Docker's data cannot live on the share itself. The guest can write the
# file (it is in a guest-writable volume): never follow it as a link, and read or repair its filesystem only as qemu
img="$ROOTFS/var/lib/docker/p9m-docker.img"
want=$(( disk_mb * 1048576 ))
asqemu() { su-exec qemu "$@"; }
if [ -L "$img" ] || { [ -e "$img" ] && [ ! -f "$img" ]; }; then
  die "$img is not a regular file (a symbolic link?): refusing to start"
elif [ ! -e "$img" ]; then
  log "making the inner Docker's disk: $disk_mb MiB, sparse"
  truncate -s "$want" "$img" \
    && chown -h qemu "$img" \
    && asqemu mkfs.ext4 -q -F -m 0 -E lazy_itable_init=1,lazy_journal_init=1 "$img" \
    || { rm -f "$img"; die "could not make $img"; }
else
  chown -h qemu "$img"
  have=$(stat -c %s "$img")
  if [ "$want" -gt "$have" ]; then
    log "growing the inner Docker's disk: $((have / 1048576)) MiB to $disk_mb MiB"
    truncate -s "$want" "$img" || die "could not grow $img"
    have=$want
  elif [ "$want" -lt "$have" ]; then
    log "VM_DOCKER_DISK_MB=$disk_mb is below the inner Docker's disk ($((have / 1048576)) MiB): it is never shrunk"
  fi
  # The filesystem grows to the file's length whenever it is smaller: also after a grow that was interrupted
  fs=$(asqemu dumpe2fs -h "$img" 2>/dev/null | awk -F: '/^Block count/ { c = $2 } /^Block size/ { s = $2 } END { printf "%.0f", c * s }')
  [ "$fs" -gt 0 ] || die "$img holds no ext4 filesystem dumpe2fs can read"
  if [ "$fs" -lt "$have" ]; then
    log "growing the inner Docker's filesystem: $((fs / 1048576)) MiB to $((have / 1048576)) MiB"
    # e2fsck exits 1 when it fixed something; 4 and above mean errors it left
    out=$(asqemu e2fsck -fy "$img" 2>&1) || [ $? -lt 4 ] || die "e2fsck found errors it could not fix in $img: $out"
    out=$(asqemu resize2fs "$img" 2>&1) || die "resize2fs failed on $img: $out"
  fi
fi

# cache=none: through the host's page cache, a large image load fills the container's memory limit, and QEMU is killed.
# QEMU does not start with it where the filesystem refuses O_DIRECT, so read one block that way first (4096: the
# largest alignment QEMU itself tries). $img is a regular file here (checked above), and no guest runs to swap it.
# Not on btrfs: the guest may change a page while it is being written, and older kernels then store a wrong checksum
disk_cache=none
if [ "$(stat -f -c %t "$img")" = 9123683e ]; then
  disk_cache=writeback why="btrfs"
elif ! why=$(asqemu dd if="$img" of=/dev/null bs=4096 count=1 iflag=direct 2>&1); then
  disk_cache=writeback
fi
[ "$disk_cache" = none ] || log "WARNING: no direct I/O for the inner Docker's disk ($(echo "$why" | head -n 1)): \
its data goes through the host's page cache, which counts in this container's memory, so loading a large image may get \
the VM killed. Keep Docker's data on ext4 or xfs to avoid it"

# --- virtiofsd -----------------------------------------------------------------------------------------------------
vfsd=$(command -v virtiofsd || echo /usr/libexec/virtiofsd)
# As the Kata runtime runs it:
#   --xattr --xattrmap  every guest xattr stored as user.virtiofs.*: the guest never sets trusted.* or security.*
#                       xattrs on the host
#   --modcaps           no device nodes and no file capabilities on shared paths
# and for an unprivileged container:
#   --sandbox=chroot    the namespace sandbox needs unshare(), which Docker's seccomp profile refuses without
#                       CAP_SYS_ADMIN; chroot needs only CAP_SYS_CHROOT, in Docker's default set
#   --rlimit-nofile=0   keeps the container's limit (raising it needs CAP_SYS_RESOURCE)
"$vfsd" --socket-path="$RUN/vfs.sock" --shared-dir="$ROOTFS" --sandbox=chroot \
  --xattr --xattrmap=:map::user.virtiofs.: --modcaps=-mknod:-setfcap \
  --announce-submounts --rlimit-nofile=0 --cache=auto --log-level=warn &
vfs_pid=$!
i=0
while [ ! -S "$RUN/vfs.sock" ]; do
  kill -0 "$vfs_pid" 2>/dev/null || die "virtiofsd exited before it opened its socket"
  [ "$i" -lt 100 ] || die "virtiofsd opened no socket in 10 s"
  sleep 0.1; i=$((i + 1))
done

# --- QEMU ----------------------------------------------------------------------------------------------------------
log "booting: ${cpus} vCPU, ${mem} MB, $(qemu-system-x86_64 --version | head -1)"
# ipv6=off: no IPv6 in the sandbox's network; p9m-vm-setup sets the guest up with IPv4 only
# hostfwd: the guest's sshd on 127.0.0.1:2222 in the container, for p9m-vm-exec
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
  -netdev user,id=n0,ipv6=off,hostfwd=tcp:127.0.0.1:2222-:22 -device virtio-net-pci,netdev=n0,romfile= \
  -device virtio-serial-pci,id=vser \
  -chardev stdio,id=con,signal=off -device virtconsole,chardev=con \
  -chardev socket,id=ctl,path="$RUN/ctl.sock",server=on,wait=off -device virtserialport,chardev=ctl,name=p9m.ctl \
  -device virtio-balloon-pci,free-page-reporting=on \
  -device virtio-rng-pci \
  -drive file="$img",if=none,id=dd,format=raw,cache="$disk_cache",discard=unmap,detect-zeroes=unmap \
  -device virtio-blk-pci,drive=dd,serial=p9m-docker \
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
