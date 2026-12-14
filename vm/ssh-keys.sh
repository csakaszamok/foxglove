#!/bin/sh
# p9m-ssh-keys.service: the machine's SSH host keys in /etc/ssh/host-keys (p9m mounts a folder there, so the
# fingerprints stay the same across new containers)
HOST_KEY_DIR=${SSH_HOST_KEY_DIR:-/etc/ssh/host-keys}
mkdir -p "$HOST_KEY_DIR" || exit 1
for type in ed25519 rsa ecdsa; do
    key="$HOST_KEY_DIR/ssh_host_${type}_key"
    if [ ! -s "$key" ]; then
        echo "Generating SSH host key $key"
        rm -f "$key" "$key.pub"
        ssh-keygen -q -t "$type" -N '' -C '' -f "$key" || exit 1
    fi
    chmod 600 "$key"
done
