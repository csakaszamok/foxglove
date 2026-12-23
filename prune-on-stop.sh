#!/bin/sh
# Program under s6 that sleeps until it is stopped (SIGTERM), and then, while
# the inner dockerd is still running (service-stop.sh stops dockerd last), removes the
# inner Docker's dangling images and build cache so a sleeping sandbox keeps
# less disk. Nothing else is removed. Any failure only logs; the stop goes on.
#
#   SLEEP_PRUNE=off   do nothing but log it
#
# Log line (one per stop): [p9m-prune] freed <human> (images <human>, build cache <human>)
#                          [p9m-prune] off | skipped: <reason> | failed: <reason>

# First thing: a TERM that arrives while the script is still starting up is
# remembered and handled once everything below is defined.
early=
trap 'early=1' TERM INT

# The whole TERM path (docker info, df, prune, df) must end before s6 would
# SIGKILL it (services/prune-on-stop/timeout-kill, 100 s). The prune gets what is left of this.
TOTAL_BUDGET=95
PRUNE_TIMEOUT=${PRUNE_TIMEOUT:-90}
DF_TIMEOUT=5

log() { echo "[p9m-prune] $*"; }

# df_bytes <rows> <type>: the Reclaimable size of one `docker system df` row, in bytes
df_bytes() {
    printf '%s\n' "$1" | awk -F'|' -v t="$2" '
        $1 == t {
            split($2, f, " ")                      # "9.8GB (100%)" -> "9.8GB"
            s = f[1]
            if (match(s, /[A-Za-z]+$/)) { u = substr(s, RSTART); n = substr(s, 1, RSTART - 1) } else { u = "B"; n = s }
            m = 1
            if (u == "kB" || u == "KB") m = 1000
            else if (u == "MB") m = 1000 * 1000
            else if (u == "GB") m = 1000 * 1000 * 1000
            else if (u == "TB") m = 1000 * 1000 * 1000 * 1000
            else if (u == "PB") m = 1000 * 1000 * 1000 * 1000 * 1000
            printf "%.0f\n", n * m
            found = 1
        }
        END { if (!found) print 0 }'
}

# human <bytes>: print like `docker system df` (decimal units, 4 significant digits)
human() {
    awk -v b="$1" 'BEGIN {
        if (b < 0) b = 0
        split("B kB MB GB TB PB", u, " ")
        i = 1
        while (i < 6 && sprintf("%.4g", b) + 0 >= 1000) { b /= 1000; i++ }
        if (i == 1) printf "%dB\n", b; else printf "%.4g%s\n", b, u[i]
    }'
}

prune() {
    if [ "${SLEEP_PRUNE:-}" = off ]; then
        log off
        return 0
    fi
    if ! timeout 3 docker info >/dev/null 2>&1; then
        log "skipped: docker not running"
        return 0
    fi

    start=$(date +%s)
    before=$(timeout "$DF_TIMEOUT" docker system df --format '{{.Type}}|{{.Reclaimable}}' 2>/dev/null) \
        || { log "failed: docker system df"; return 0; }

    # what is left of the budget, minus the time reserved for the last df
    left=$((TOTAL_BUDGET - ($(date +%s) - start) - 3 - DF_TIMEOUT - DF_TIMEOUT))
    [ "$left" -gt "$PRUNE_TIMEOUT" ] && left=$PRUNE_TIMEOUT
    if [ "$left" -lt 1 ]; then
        log "failed: no time left"
        return 0
    fi

    timeout "$left" sh -c 'docker image prune -f && docker builder prune -af' >/dev/null 2>&1
    rc=$?
    if [ "$rc" -eq 124 ] || [ "$rc" -eq 143 ]; then
        log "failed: timed out after ${left}s"
        return 0
    elif [ "$rc" -ne 0 ]; then
        log "failed: prune exited with status $rc"
        return 0
    fi

    after=$(timeout "$DF_TIMEOUT" docker system df --format '{{.Type}}|{{.Reclaimable}}' 2>/dev/null) \
        || { log "failed: docker system df"; return 0; }

    img=$(( $(df_bytes "$before" Images) - $(df_bytes "$after" Images) ))
    bc=$(( $(df_bytes "$before" "Build Cache") - $(df_bytes "$after" "Build Cache") ))
    [ "$img" -lt 0 ] && img=0
    [ "$bc" -lt 0 ] && bc=0
    log "freed $(human $((img + bc))) (images $(human "$img"), build cache $(human "$bc"))"
}

on_term() {
    [ -n "${sleeper:-}" ] && kill "$sleeper" 2>/dev/null
    prune
    exit 0
}
trap on_term TERM INT
[ -n "$early" ] && on_term

# `wait` returns as soon as a trapped signal arrives; a foreground sleep would not
while :; do
    sleep 3600 &
    sleeper=$!
    wait "$sleeper"
done
