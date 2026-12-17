#!/bin/sh
# Sets the sandbox's default route from EGRESS_GATEWAY (an IPv4 address): p9m puts a sandbox on a network that gives it
# no default route, so everything it sends out goes through the egress gateway at that address. Unset or empty: nothing
# to do. Not an IPv4 address, or ip fails: a message on stderr and exit 1 (the caller decides what that means).
GW=${EGRESS_GATEWAY:-}
[ -z "$GW" ] && exit 0

# Four numbers with dots between, as ^[0-9]+(\.[0-9]+){3}$; checked without grep, which works a line at a time
valid=no
case "$GW" in
    *[!0-9.]*|*.) ;;
    *)
        IFS=.
        # shellcheck disable=SC2086
        set -- $GW
        unset IFS
        if [ $# -eq 4 ] && [ -n "$1" ] && [ -n "$2" ] && [ -n "$3" ] && [ -n "$4" ]; then valid=yes; fi
        ;;
esac
if [ "$valid" != yes ]; then
    echo "ERROR: EGRESS_GATEWAY is not an IPv4 address" >&2
    exit 1
fi

if ! ip route replace default via "$GW"; then
    echo "ERROR: could not set the default route via $GW" >&2
    exit 1
fi
