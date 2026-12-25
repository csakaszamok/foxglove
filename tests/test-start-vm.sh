#!/bin/sh
# Unit tests for qemu/start-vm.sh: how QEMU gets the inner disk and its network. Run from the repo root. No KVM
# and no root needed: a copy of the script works in a temporary directory, with QEMU, virtiofsd and the disk tools
# mocked on PATH.
PASS=0
FAIL=0

pass() { echo "PASS: $1"; PASS=$((PASS+1)); }
fail() { echo "FAIL: $1"; FAIL=$((FAIL+1)); }

T=$(mktemp -d) || exit 1
trap 'rm -rf "${T:?}"' EXIT
export T
IMG="$T/rootfs/var/lib/docker/p9m-docker.img"

# The mock virtiofsd makes a plain file where the real one opens a socket
sed -e "s|^ROOTFS=.*|ROOTFS=$T/rootfs|" -e "s|^RUN=.*|RUN=$T/run|" -e 's|\[ ! -S |[ ! -e |' qemu/start-vm.sh > "$T/start-vm.sh"
grep -q "^ROOTFS=$T/rootfs" "$T/start-vm.sh" && grep -q "^RUN=$T/run" "$T/start-vm.sh" \
    || { echo "FAIL: could not point start-vm.sh at $T"; exit 1; }

mkdir "$T/bin"
mock() { { echo '#!/bin/sh'; cat; } > "$T/bin/$1"; chmod +x "$T/bin/$1"; }
mock su-exec <<'M'
echo "$1" > "$T/ran-as"; shift; exec "$@"
M
mock chown </dev/null
mock mkfs.ext4 </dev/null
mock dumpe2fs <<'M'
echo "Block count: 256"; echo "Block size: 4096"
M
mock ssh-keygen <<'M'
while [ $# -gt 1 ]; do [ "$1" = -f ] && f=$2; shift; done
echo key > "$f"; echo pub > "$f.pub"
M
mock virtiofsd <<'M'
for a; do case "$a" in --socket-path=*) : > "${a#*=}" ;; esac; done
exec sleep 20
M
mock qemu-system-x86_64 <<'M'
[ "$1" = --version ] && { echo "QEMU mock"; exit 0; }
printf '%s\n' "$@" > "$T/qemu-args"
M
mock dd <<'M'
echo "$*" > "$T/dd-args"
[ -z "$DD_FAIL" ] || { echo "dd: can't open the disk: Invalid argument" >&2; exit 1; }
M
REAL_STAT=$(command -v stat); export REAL_STAT
mock stat <<'M'
[ "$1" = -f ] && { echo "${FS_TYPE:-ef53}"; exit 0; }
exec "$REAL_STAT" "$@"
M

# run_vm: one start on the disk as it is; $1: make dd fail, $2: the filesystem's type. Sets rc, out and drive.
run_vm() {
    rm -rf "${T:?}/run"
    rm -f "${T:?}/qemu-args" "${T:?}/dd-args" "${T:?}/ran-as"
    mkdir -p "$T/rootfs/etc/ssh" "$T/rootfs/var/lib/docker"
    out=$(PATH="$T/bin:$PATH" DD_FAIL="$1" FS_TYPE="$2" P9M_QEMU_TCG_FOR_TESTS=1 VM_MEMORY_MB=1024 \
        VM_CPUS=1 VM_DOCKER_DISK_MB=1 sh "$T/start-vm.sh" 2>&1)
    rc=$?
    drive=$(grep '^file=' "$T/qemu-args" 2>/dev/null)
}
want() { echo "file=$IMG,if=none,id=dd,format=raw,cache=$1,discard=unmap,detect-zeroes=unmap"; }
warnings() { echo "$out" | grep -c 'WARNING: no direct I/O'; }

# Test: first start, the disk is made and then probed
run_vm '' ''
if [ "$rc" = 0 ] && [ "$drive" = "$(want none)" ] && [ "$(warnings)" = 0 ]; then
    pass "a new disk gets cache=none, no warning"
else
    fail "new disk (rc=$rc drive=$drive out=$out)"
fi
if [ "$(cat "$T/dd-args")" = "if=$IMG of=/dev/null bs=4096 count=1 iflag=direct" ] && [ "$(cat "$T/ran-as")" = qemu ]; then
    pass "the probe only reads the disk, as qemu"
else
    fail "probe (dd $(cat "$T/dd-args") as $(cat "$T/ran-as"))"
fi

# Test: the guest's network has no IPv6, and only the way in for p9m-vm-exec
netdev=$(grep '^user,' "$T/qemu-args")
if [ "$netdev" = "user,id=n0,ipv6=off,hostfwd=tcp:127.0.0.1:2222-:22" ]; then
    pass "the guest's network: no IPv6, its sshd on the container's loopback"
else
    fail "network (netdev=$netdev)"
fi

# Test: an existing disk is used as it is
printf data | dd of="$IMG" conv=notrunc 2>/dev/null
before=$(cksum < "$IMG")
run_vm '' ''
if [ "$rc" = 0 ] && [ "$drive" = "$(want none)" ] && [ "$(cksum < "$IMG")" = "$before" ]; then
    pass "an existing disk gets cache=none and is unchanged"
else
    fail "existing disk (rc=$rc drive=$drive out=$out)"
fi

# Test: O_DIRECT refused
run_vm 1 ''
if [ "$rc" = 0 ] && [ "$drive" = "$(want writeback)" ] && [ "$(warnings)" = 1 ] \
    && echo "$out" | grep -q 'WARNING: no direct I/O.*Invalid argument.*ext4 or xfs'; then
    pass "without O_DIRECT: cache=writeback, one line that says why"
else
    fail "without O_DIRECT (rc=$rc drive=$drive out=$out)"
fi

# Test: btrfs takes O_DIRECT, but is not given it
run_vm '' 9123683e
if [ "$rc" = 0 ] && [ "$drive" = "$(want writeback)" ] && echo "$out" | grep -q 'WARNING: no direct I/O.*btrfs'; then
    pass "btrfs: cache=writeback, with the warning"
else
    fail "btrfs (rc=$rc drive=$drive out=$out)"
fi

# Test: a link the guest planted is refused before the probe
rm -f "${IMG:?}"
echo secret > "$T/secret"
ln -s "$T/secret" "$IMG"
if [ -L "$IMG" ]; then
    run_vm '' ''
    if [ "$rc" = 1 ] && [ ! -e "$T/dd-args" ] && [ ! -e "$T/qemu-args" ] && echo "$out" | grep -q 'not a regular file'; then
        pass "a symlink at the disk's path: no probe, no start"
    else
        fail "symlink (rc=$rc out=$out)"
    fi
else
    echo "SKIP: no symbolic links here"
fi

echo "Results: $PASS passed, $FAIL failed"
[ $FAIL -eq 0 ]
