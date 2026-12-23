#!/bin/sh
# The everyday tools a user (or Claude Code) expects in a sandbox's shell are on its PATH and run.
#   IMAGE=ghcr.io/csakaszamok/foxglove:0.13.3-dind sh tests/test-tools.sh
set -eu
IMAGE=${IMAGE:?set IMAGE to the foxglove image under test}
echo "==> Tools in $IMAGE"
docker run --rm --entrypoint sh "$IMAGE" -c '
  set -e
  for t in curl wget git jq less rg ssh bash python3; do
    command -v "$t" >/dev/null || { echo "FAIL: $t is missing"; exit 1; }
  done
  curl --version | head -1
  git --version
  jq --version
  rg --version | head -1
  # HTTPS works: the CA bundle is there
  test -s /etc/ssl/certs/ca-certificates.crt || { echo "FAIL: no CA bundle"; exit 1; }
  echo "{\"a\":1}" | jq -e ".a == 1" >/dev/null
'
echo "PASS: tools"
