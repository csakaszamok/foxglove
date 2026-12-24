#!/bin/sh
# The image's sshd takes no RSA key under 2048 bits (RequiredRSASize): with a 1024-bit and a 2048-bit key in
# authorized_keys, only the second signs in. Needs no privileges: sshd runs alone in a throw-away container, with the
# image's own config, and the client signs in from inside it (127.0.0.1, which no lockout counts).
#
#   IMAGE=ghcr.io/csakaszamok/foxglove:0.17.0-dind sh tests/test-sshd-rsa.sh
set -eu
IMAGE=${IMAGE:?set IMAGE to the foxglove image under test}
echo "==> RSA key sizes, $IMAGE"
docker run --rm -i --entrypoint sh "$IMAGE" -s <<'IN'
mkdir -p /run/sshd /etc/instance /etc/ssh/host-keys /tmp/k
# -sysbox-vm: its entrypoint puts p9m's settings in place
[ ! -f /p9m/sshd-p9m.conf ] || cp /p9m/sshd-p9m.conf /etc/ssh/sshd_config.d/00-p9m.conf
ssh-keygen -q -t ed25519 -N '' -f /etc/ssh/host-keys/ssh_host_ed25519_key
for bits in 1024 2048; do ssh-keygen -q -t rsa -b "$bits" -N '' -f "/tmp/k/$bits" || exit 1; done
cat /tmp/k/*.pub > /etc/instance/authorized_keys
/usr/sbin/sshd -E /tmp/sshd.log || { echo "FAIL: sshd did not start"; exit 1; }

# The client is told to offer a 1024-bit key, so a refusal of it is the server's
sign_in() {
    ssh -F /dev/null -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o BatchMode=yes -o IdentitiesOnly=yes \
        -o ConnectTimeout=5 -o LogLevel=ERROR -o RequiredRSASize=1024 -i "/tmp/k/$1" root@127.0.0.1 echo in 2>&1
}
i=0; while [ "$i" -lt 30 ] && ! grep -q 'Server listening' /tmp/sshd.log 2>/dev/null; do sleep .2; i=$((i + 1)); done

rc=0
out=$(sign_in 2048) || true
if [ "$out" = in ]; then echo "PASS: a 2048-bit RSA key signs in"; else echo "FAIL: a 2048-bit RSA key: $out"; rc=1; fi
out=$(sign_in 1024) || true
if echo "$out" | grep -q 'Permission denied' && grep -q 'refusing RSA key: Invalid key length' /tmp/sshd.log; then
    echo "PASS: sshd refuses a 1024-bit RSA key"
else
    echo "FAIL: a 1024-bit RSA key: $out"; grep -i 'rsa\|accepted' /tmp/sshd.log; rc=1
fi
exit $rc
IN
