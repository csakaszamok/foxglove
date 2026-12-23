#!/bin/sh
# Gives the machine a machine-id of its own, before systemd reads it: /etc comes from the image, and its machine-id
# with it, the same in every machine. One that is not an image's is the machine's own and stays; an empty or missing one
# systemd fills in itself.
ROOT=${MACHINE_ROOT:-}
IMAGE_IDS=${IMAGE_MACHINE_IDS:-/p9m/image-machine-ids}
file=$ROOT/etc/machine-id
old=$(cat "$file" 2>/dev/null)
[ -n "$old" ] && grep -qxF -e "$old" "$IMAGE_IDS" || exit 0

new=$(tr -d '-' < /proc/sys/kernel/random/uuid)
[ "${#new}" = 32 ] || exit 1
echo "$new" > "$file.p9m" && chmod 444 "$file.p9m" && mv -f "$file.p9m" "$file" || exit 1
# D-Bus's copy, as Debian has it on an installed machine
if [ "$(cat "$ROOT/var/lib/dbus/machine-id" 2>/dev/null)" = "$old" ]; then
    ln -sf /etc/machine-id "$ROOT/var/lib/dbus/machine-id"
fi
# journalctl shows the folder of the machine's id only: the log so far moves along
if [ -d "$ROOT/var/log/journal/$old" ]; then mv "$ROOT/var/log/journal/$old" "$ROOT/var/log/journal/$new"; fi
echo "machine-id: $new, in place of the image's"
