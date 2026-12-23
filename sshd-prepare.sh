#!/bin/sh
# Prepare sshd before s6 starts it: make sure there is a host key in
# $SSH_HOST_KEY_DIR (p9m mounts a writable dir there so fingerprints persist;
# without a mount they land in the container's own filesystem).
HOST_KEY_DIR=${SSH_HOST_KEY_DIR:-/etc/ssh/host-keys}
FALLBACK_DIR=${SSH_HOST_KEY_FALLBACK_DIR:-/run/ssh-host-keys}
SSHD_CONFIG=${SSHD_CONFIG:-/etc/ssh/sshd_config}
SSHD=${SSHD:-/usr/sbin/sshd}

mkdir -p "$HOST_KEY_DIR" || exit 1

# Only ed25519 is made: every client of today knows it, and an RSA key took up to seconds
key="$HOST_KEY_DIR/ssh_host_ed25519_key"
if [ ! -s "$key" ]; then
    echo "Generating SSH host key $key"
    rm -f "$key" "$key.pub"
    ssh-keygen -q -t ed25519 -N '' -C '' -f "$key" || exit 1
fi

# Images up to 0.15 made an RSA and an ECDSA key too. Those are served as before: a client may know the sandbox by one
types=
for type in ed25519 rsa ecdsa; do
    [ -s "$HOST_KEY_DIR/ssh_host_${type}_key" ] || continue
    types="$types $type"
    chmod 600 "$HOST_KEY_DIR/ssh_host_${type}_key" 2>/dev/null
done

# sshd refuses a private key it owns that is group/world accessible. Some
# bind mounts (Docker Desktop on Windows) show 0777 and ignore chmod; serve
# a private copy of the same keys from the container filesystem instead.
key_dir=$HOST_KEY_DIR
for type in $types; do
    set -- $(stat -c '%u %a' "$HOST_KEY_DIR/ssh_host_${type}_key")
    if [ "$1" = "$(id -u)" ] && [ $(( 0$2 & 077 )) -ne 0 ]; then
        key_dir=$FALLBACK_DIR
    fi
done
if [ "$key_dir" = "$FALLBACK_DIR" ]; then
    echo "SSH host keys in $HOST_KEY_DIR are not private (mode ignored by mount); using a copy in $FALLBACK_DIR"
    mkdir -p "$FALLBACK_DIR" && chmod 700 "$FALLBACK_DIR" || exit 1
    for type in $types; do
        install -m 600 "$HOST_KEY_DIR/ssh_host_${type}_key" "$FALLBACK_DIR/" || exit 1
    done
fi

# One HostKey line for each key, where the first one stands. The config is the container's own and was edited by the
# starts before this one
lines=
for type in $types; do lines="$lines${lines:+|}HostKey $key_dir/ssh_host_${type}_key"; done
new=$(awk -v lines="$lines" '
    /^HostKey .*\/ssh_host_[a-z0-9]*_key$/ { if (!done) { gsub(/[|]/, "\n", lines); print lines; done = 1 } next }
    { print }' "$SSHD_CONFIG") || exit 1
printf '%s\n' "$new" > "$SSHD_CONFIG" || exit 1

"$SSHD" -t -f "$SSHD_CONFIG"
