#!/bin/sh
# Unit tests for sshd-prepare.sh: which host keys are made and which are served. Run from the repo root; needs
# ssh-keygen. sshd itself is a mock (tests/test-ssh.sh has the real one).
PASS=0
FAIL=0
pass() { echo "PASS: $1"; PASS=$((PASS+1)); }
fail() { echo "FAIL: $1"; FAIL=$((FAIL+1)); }
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
printf '#!/bin/sh\nexit 0\n' > "$T/sshd"; chmod +x "$T/sshd"
run() { SSH_HOST_KEY_DIR="$T/keys" SSH_HOST_KEY_FALLBACK_DIR="$T/copy" SSHD_CONFIG="$T/config" SSHD="$T/sshd" sh sshd-prepare.sh; }
served() { sed -n 's/^HostKey //p' "$T/config" | tr '\n' ' '; }
E=$T/keys/ssh_host_ed25519_key R=$T/keys/ssh_host_rsa_key C=$T/keys/ssh_host_ecdsa_key

cp sshd_config "$T/config"
run >/dev/null; rc=$?
[ "$rc" = 0 ] && [ "$(ls "$T/keys" | tr '\n' ' ')" = "ssh_host_ed25519_key ssh_host_ed25519_key.pub " ] && [ "$(served)" = "$E " ] \
    && pass "a new sandbox gets an ed25519 key only" || fail "a new sandbox: rc=$rc, $(ls "$T/keys"), $(served)"

before=$(cat "$E")
ssh-keygen -q -t rsa -b 2048 -N '' -f "$R"; ssh-keygen -q -t ecdsa -N '' -f "$C"
run >/dev/null; run >/dev/null
[ "$(served)" = "$E $R $C " ] && [ "$(cat "$E")" = "$before" ] && pass "every key already there is served, also after more starts" || fail "keys already there: $(served)"
[ "$(grep -v '^HostKey' "$T/config")" = "$(grep -v '^HostKey' sshd_config)" ] && pass "the rest of the config is as it was" || fail "the config changed: $(cat "$T/config")"

# rsa only, as a folder p9m or the user may have filled
rm -f "$E" "$E.pub" "$C" "$C.pub"; rsa=$(cat "$R"); : > "$C"
run >/dev/null
[ "$(served)" = "$E $R " ] && [ "$(cat "$R")" = "$rsa" ] && pass "an RSA key alone is kept beside a new ed25519 one; an empty file is no key" || fail "rsa only: $(served)"

# A mount that ignores chmod (a mock): private copies are served
mkdir "$T/bin"; printf '#!/bin/sh\nexit 1\n' > "$T/bin/chmod"; "$(command -v chmod)" 755 "$T/bin/chmod"
"$(command -v chmod)" 644 "$E" "$R"
if [ "$(stat -c %a "$E")" = 644 ]; then
    sed 's/ && chmod 700 "$FALLBACK_DIR"//' sshd-prepare.sh > "$T/prepare.sh"
    PATH="$T/bin:$PATH" SSH_HOST_KEY_DIR="$T/keys" SSH_HOST_KEY_FALLBACK_DIR="$T/copy" SSHD_CONFIG="$T/config" SSHD="$T/sshd" sh "$T/prepare.sh" >/dev/null
    [ "$(served)" = "$T/copy/ssh_host_ed25519_key $T/copy/ssh_host_rsa_key " ] && [ "$(stat -c %a "$T/copy/ssh_host_rsa_key")" = 600 ] \
        && pass "keys on a mount without modes are served from a private copy" || fail "private copy: $(served)"
fi

echo "Results: $PASS passed, $FAIL failed"
[ $FAIL -eq 0 ]
