#!/bin/sh
# p9m-ssh-keys.service: the machine's SSH host key in /etc/ssh/host-keys (p9m mounts a folder there, so the
# fingerprint stays the same across new containers). Only ed25519 is made; the RSA and ECDSA keys that images up to
# 0.15 made too are served as before
HOST_KEY_DIR=${SSH_HOST_KEY_DIR:-/etc/ssh/host-keys}
mkdir -p "$HOST_KEY_DIR" || exit 1
key="$HOST_KEY_DIR/ssh_host_ed25519_key"
if [ ! -s "$key" ]; then
    echo "Generating SSH host key $key"
    rm -f "$key" "$key.pub"
    ssh-keygen -q -t ed25519 -N '' -C '' -f "$key" || exit 1
fi
for key in "$HOST_KEY_DIR"/ssh_host_*_key; do chmod 600 "$key"; done
