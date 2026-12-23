#!/bin/sh
# Run by s6-svscan, in its scan folder, when the sandbox is stopped (SIGTERM, SIGINT, SIGQUIT). The programs end in this
# order: sshd; frpc and docker-gen; prune-on-stop, which needs dockerd; dockerd, which stops its containers. Each gets
# what its timeout-kill says and is killed after that: 10 + 10 + 100 + 60 = 180 s at most in all.
mkdir ../stopping 2>/dev/null || exit 0 # a second signal
down() {
    for s; do
        # A stop right after the start: s6 may not have come to this one yet, and would start it after us
        i=0
        while ! s6-svok "$s" && [ "$i" -lt 50 ]; do sleep 0.1; i=$((i + 1)); done
        s6-svc -d "$s"
    done
    for s; do s6-svwait -D "$s"; done
}
echo "foxglove: stopping"
down sshd
down frpc docker-gen
down prune-on-stop
down dockerd
exec s6-svscanctl -t .
