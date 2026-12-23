#!/bin/sh
# Wait until the Docker daemon actually answers on its socket. Checking only
# that the socket file exists is not enough: after an abrupt kill (SIGKILL)
# a stale socket is left in the container's writable layer.
SOCKET=${DOCKER_SOCK:-/var/run/docker.sock}
TIMEOUT=${TIMEOUT:-60}
# Short, and asked with curl: `docker version` every 2 s made each start up to 2 s longer
INTERVAL=${INTERVAL:-0.1}

daemon_ready() { curl -fsS -m 5 --unix-socket "$SOCKET" http://localhost/_ping >/dev/null 2>&1; }

echo "Waiting for Docker daemon at $SOCKET..."
end=$(($(date +%s) + TIMEOUT))
while ! daemon_ready; do
    if [ "$(date +%s)" -ge "$end" ]; then
        echo "ERROR: Docker daemon not responding at $SOCKET after ${TIMEOUT}s" >&2
        exit 1
    fi
    sleep "$INTERVAL"
done
echo "Docker daemon ready"
