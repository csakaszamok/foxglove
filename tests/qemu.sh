#!/usr/bin/env bash
# Integration test: the -qemu image on a host with /dev/kvm (GitHub's ubuntu-24.04 runners, or Docker Desktop on
# Windows with WSL 2). frps and the sandbox VM on their own network, the way p9m's runtime compose files wire them,
# without p9m. Prints one MEASURE line per number and one PASS/FAIL line per check.
#
#   IMAGE=foxglove:qemu-ci bash tests/qemu.sh
#
# Makes and removes only its own containers, volumes, network and image (all named fgqemu-*). Needs ports 2022, 65075 and
# 65080 free on 127.0.0.1.
set -u
export MSYS_NO_PATHCONV=1

IMAGE=${IMAGE:?set IMAGE to the foxglove -qemu image under test}
CYCLES=${CYCLES:-3}
P=fgqemu
NAME=$P-sandbox
PASS=0 FAIL=0
pass() { echo "PASS: $1"; PASS=$((PASS + 1)); }
fail() { echo "FAIL: $1"; FAIL=$((FAIL + 1)); }
measure() { echo "MEASURE: $1"; }
now() { date +%s.%N; }
since() { awk -v a="$1" -v b="$(now)" 'BEGIN { printf "%.1f", b - a }'; }

for c in docker curl ssh ssh-keygen awk; do command -v "$c" >/dev/null || { echo "needs $c" >&2; exit 2; }; done
W=
cleanup() {
  docker rm -f "$NAME" "$P-frps" "$P-nokvm" >/dev/null 2>&1
  docker volume rm "$P-docker" "$P-root" "$P-opt" "$P-home" "$P-srv" >/dev/null 2>&1
  docker network rm "$P-net" >/dev/null 2>&1
  docker rmi "$P-big" >/dev/null 2>&1
  # host-keys holds files the guest wrote as root
  [ -z "$W" ] || { docker run --rm -v "$W:/w" alpine:3.22 rm -rf /w/host-keys >/dev/null 2>&1; rm -rf "$W"; }
}
trap cleanup EXIT
cleanup
W=$(mktemp -d)

# A command in the guest, the way p9m runs one
vexec() { docker exec "$NAME" p9m-vm-exec "$@"; }
# A look at the docker_data volume from a throwaway container (debugfs, du and stat come with the image)
img() { docker run --rm --entrypoint sh -v "$P-docker:/x:ro" "$IMAGE" -c "$1"; }

# --- 1. No /dev/kvm: a clear, immediate failure ----------------------------------------------------------------------
t=$(now)
out=$(docker run --rm --name "$P-nokvm" "$IMAGE" 2>&1); rc=$?
measure "no-kvm exit after $(since "$t") s (rc $rc)"
echo "$out" | tail -3
if [ "$rc" -ne 0 ] && echo "$out" | grep -q '/dev/kvm is missing'; then pass "without /dev/kvm it refuses to start"; else fail "without /dev/kvm: rc $rc"; fi

# --- 2. frps and the sandbox's files ---------------------------------------------------------------------------------
docker network create "$P-net" >/dev/null
cat > "$W/frps.toml" <<'EOF'
bindPort = 65000
auth.method = "token"
auth.token = "test-token"
vhostHTTPPort = 65080
webServer.addr = "0.0.0.0"
webServer.port = 65075
webServer.user = "admin"
webServer.password = "test"
EOF
docker run -d --name "$P-frps" --network "$P-net" -v "$W/frps.toml:/etc/frp/frps.toml:ro" \
  -p 127.0.0.1:65075:65075 -p 127.0.0.1:65080:65080 -p 127.0.0.1:2022:22 \
  fatedier/frps:v0.62.1 -c /etc/frp/frps.toml >/dev/null
echo "$NAME" > "$W/name"
ssh-keygen -q -t ed25519 -N '' -f "$W/key"
cp "$W/key.pub" "$W/authorized_keys"
mkdir -p "$W/host-keys"
echo '{}' > "$W/daemon.json"
# frps's API for one proxy (no jq needed): {"name":...,"status":"online",...}
online() { curl -s -m 3 -u admin:test "http://127.0.0.1:65075/api/proxy/$1/$2" | grep -q '"status":"online"'; }
SSHOPTS=(-p 2022 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o ConnectTimeout=5
  -o BatchMode=yes -o IdentitiesOnly=yes -o IdentityAgent=none)
gssh() { ssh -i "$W/key" "${SSHOPTS[@]}" root@127.0.0.1 "$@"; }
wait_online() { # proxy-type name timeout
  local i=0
  while [ "$i" -lt $(($3 * 2)) ]; do online "$1" "$2" && return 0; sleep 0.5; i=$((i + 1)); done
  return 1
}
wait_guest() { # until ssh through frps, p9m-vm-exec and the inner dockerd answer
  local i
  for i in $(seq 1 30); do gssh true 2>/dev/null && break; sleep 1; done
  for i in $(seq 1 30); do vexec -- true 2>/dev/null && break; sleep 1; done
  for i in $(seq 1 60); do gssh docker info >/dev/null 2>&1 && break; sleep 1; done
}
run_sandbox() { # inner disk size in MiB; only --device /dev/kvm, as a p9m sandbox gets it
  docker run -d --name "$NAME" --network "$P-net" --device /dev/kvm \
    --memory 2g --memory-swap 2g --cpus 2 --pids-limit 4096 --stop-timeout 240 \
    -e FRP_SERVER_ADDR="$P-frps" -e FRP_SERVER_PORT=65000 -e FRP_TOKEN=test-token -e BASE_DOMAIN=lvh.me \
    -e VM_DOCKER_DISK_MB="$1" \
    -v "$W/name:/vm/rootfs/etc/instance/name:ro" \
    -v "$W/authorized_keys:/vm/rootfs/etc/instance/authorized_keys:ro" \
    -v "$W/host-keys:/vm/rootfs/etc/ssh/host-keys" \
    -v "$W/daemon.json:/vm/rootfs/etc/docker/daemon.json:ro" \
    -v "$P-docker:/vm/rootfs/var/lib/docker" \
    -v "$P-root:/vm/rootfs/root" -v "$P-opt:/vm/rootfs/opt" -v "$P-home:/vm/rootfs/home" -v "$P-srv:/vm/rootfs/srv" \
    "$IMAGE" >/dev/null
}

# --- 3. Boot ---------------------------------------------------------------------------------------------------------
t=$(now)
run_sandbox 2048
if wait_online tcp "$NAME.ssh" 180; then
  measure "boot: docker run to frpc's ssh proxy online: $(since "$t") s"
  pass "the VM boots and frpc logs in to frps"
else
  fail "frpc never came online"
  docker logs --tail 150 "$NAME"
  exit 1
fi
read -r du_k len < <(img 'echo $(du -k /x/p9m-docker.img | cut -f1) $(stat -c %s /x/p9m-docker.img)')
measure "inner disk right after first start: length $((${len:-0} / 1048576)) MiB, allocated $((${du_k:-0} / 1024)) MiB"
[ "${len:-}" = $((2048 * 1048576)) ] && [ "${du_k:-0}" -lt $((len / 1024 / 10)) ] \
  && pass "the inner disk is VM_DOCKER_DISK_MB long and sparse" || fail "inner disk: length ${len:-}, du ${du_k:-}k"
docker inspect -f 'privileged={{.HostConfig.Privileged}} cap_add={{.HostConfig.CapAdd}} security_opt={{.HostConfig.SecurityOpt}} devices={{range .HostConfig.Devices}}{{.PathOnHost}} {{end}}' "$NAME"
[ "$(docker inspect -f '{{.HostConfig.Privileged}} {{len .HostConfig.CapAdd}}' "$NAME")" = "false 0" ] \
  && pass "not privileged, no added capabilities" || fail "privileged or capabilities added"
echo "--- container processes"
docker exec "$NAME" ps -o user,pid,args | cut -c1-200
docker exec "$NAME" ps -o user,comm | grep -q '^qemu .*qemu-system' && pass "QEMU runs as the unprivileged user qemu" \
  || fail "QEMU does not run as qemu"
docker exec "$NAME" sh -c 'grep -E "^Cap(Eff|Bnd)" /proc/1/status'
drive=$(docker exec "$NAME" sh -c 'cat /proc/[0-9]*/cmdline 2>/dev/null | tr "\0" "\n"' | grep '^file=.*p9m-docker\.img')
case "$drive" in *,cache=none,*) pass "the inner disk bypasses the host's page cache" ;; *) fail "the inner disk's options: $drive" ;; esac

# --- 4. Through the tunnel: ssh into the guest, Docker in the VM ------------------------------------------------------
wait_guest
if gssh 'echo kernel $(uname -r); grep -E " / | /root | /var/lib/docker " /proc/mounts'; then
  pass "ssh through frps reaches the guest's sshd"
else
  fail "ssh through frps"
fi
gssh 'grep -E " / " /proc/mounts' | grep -q virtiofs && pass "the guest's root is the virtiofs share" || fail "root is not virtiofs"
info=$(gssh "docker info --format '{{.Driver}} cgroup{{.CgroupVersion}} {{.KernelVersion}}'")
echo "inner docker: $info"
case "$info" in overlay2*|overlayfs*) pass "inner dockerd runs with an overlay driver (data on its ext4 disk)" ;; *) fail "inner dockerd: $info" ;; esac
t=$(now); gssh docker pull -q alpine:3.22 >/dev/null && measure "inner docker pull alpine: $(since "$t") s"
t=$(now)
if gssh docker run --rm alpine:3.22 echo hello-from-inner | grep -q hello-from-inner; then
  measure "inner docker run --rm alpine: $(since "$t") s"; pass "docker run in the VM"
else fail "docker run in the VM"; fi
t=$(now)
if gssh "printf 'FROM alpine:3.22\nRUN apk add --no-cache curl && echo built > /built\n' | docker build -q -t test-built -" >/dev/null; then
  measure "inner docker build (apk add curl): $(since "$t") s"; pass "docker build in the VM (outbound internet, DNS)"
else fail "docker build in the VM"; fi
gssh "docker run --rm alpine:3.22 nslookup $P-frps" >/dev/null 2>&1 \
  && pass "an inner container resolves the sandbox network's names (slirp DNS to Docker's)" \
  || fail "an inner container cannot resolve $P-frps"

# --- 5. An app through frps's vhost, as Traefik reaches it -----------------------------------------------------------
gssh docker run -d --name web -p 8080:80 nginx:alpine >/dev/null
host="$NAME-web-port8080.lvh.me"
if wait_online http "$NAME-web-port8080" 60 && \
   for i in $(seq 1 20); do curl -s -m 3 -H "Host: $host" http://127.0.0.1:65080/ | grep -q 'Welcome to nginx' && break; sleep 1; done && \
   curl -s -m 3 -H "Host: $host" http://127.0.0.1:65080/ | grep -q 'Welcome to nginx'; then
  pass "an inner app answers through frpc's http proxy"
else
  fail "the inner app is not reachable through frps"
fi

# --- 6. Volumes: written in the guest, on the host volume; device nodes ----------------------------------------------
gssh 'echo persisted > /root/marker'
[ "$(docker run --rm -v "$P-root:/x" alpine:3.22 cat /x/marker 2>/dev/null)" = persisted ] \
  && pass "a file the guest writes in /root lands in the sandbox_root volume" || fail "the guest's /root is not the volume"
xa=$(docker run --rm -v "$P-root:/x:ro" alpine:3.22 sh -c 'apk add -q attr >/dev/null 2>&1; getfattr -R -d -m - /x 2>/dev/null | grep -o "^user\.virtiofs\.[a-z.]*" | sort | uniq -c | head')
echo "xattrs on sandbox_root: $xa"
out=$(gssh 'mknod /root/blk b 8 0 2>&1; mknod /tmp/blk b 8 0 && echo tmpfs-ok')
echo "$out"
echo "$out" | grep -q 'Operation not permitted' && echo "$out" | grep -q tmpfs-ok \
  && pass "virtiofsd refuses device nodes on shared paths (guest tmpfs allows them)" || fail "mknod on the share was not refused"

# --- 7. p9m-vm-exec: a command in the guest from docker exec ----------------------------------------------------------
out=$(vexec -- sh -c 'printf "%s|" "$@"' sh 'a b' "c'd" '$x' $'n\nl' '-r')
[ "$out" = $'a b|c\'d|$x|n\nl|-r|' ] && pass "p9m-vm-exec passes every argument through unchanged" \
  || fail "p9m-vm-exec arguments: $(printf %q "$out")"
vexec -- sh -c 'exit 7'; rc=$?
[ "$rc" = 7 ] && pass "p9m-vm-exec exits with the command's code" || fail "p9m-vm-exec exit code: $rc, not 7"
out=$(vexec -w /srv -- pwd)
[ "$out" = /srv ] && pass "p9m-vm-exec -w sets the working directory" || fail "p9m-vm-exec -w: $out"
out=$(vexec -e A=1 -- sh -c 'echo $A')
[ "$out" = 1 ] && pass "p9m-vm-exec -e sets the environment" || fail "p9m-vm-exec -e: $out"
out=$(printf data | docker exec -i "$NAME" p9m-vm-exec -i -- cat)
[ "$out" = data ] && pass "p9m-vm-exec -i passes stdin" || fail "p9m-vm-exec -i: $out"
out=$(printf data | docker exec -i "$NAME" p9m-vm-exec -- cat; echo "rc=$?")
[ "$out" = rc=0 ] && pass "without -i the command gets no stdin" || fail "without -i: $out"
out=$(vexec -t -- tty | tr -d '\r')
case "$out" in /dev/pts/*) pass "p9m-vm-exec -t gives the command a terminal ($out)" ;; *) fail "p9m-vm-exec -t: $out" ;; esac

# --- 8. The exec key: only from the container, never usable from the guest -------------------------------------------
mode=$(docker exec "$NAME" stat -c %a /run/p9m/exec-key 2>&1)
[ "$mode" = 600 ] && pass "/run/p9m/exec-key is mode 600" || fail "/run/p9m/exec-key mode: $mode"
vexec -- true && ! vexec -- test -e /run/p9m/exec-key \
  && pass "the private exec key is not in the guest" || fail "the private exec key is in the guest, or exec fails"
out=$(vexec -- grep -rl p9m-exec.pub /etc/ssh)
[ "$out" = /etc/ssh/sshd_config.d/p9m-exec.conf ] && vexec -- awk '
    /^Match Address 10\.0\.2\.2$/ { m = 1; next } /^Match/ { m = 0 }
    /AuthorizedKeysFile \/etc\/ssh\/p9m-exec\.pub/ { if (m) ok = 1; else bad = 1 }
    END { exit !(ok && !bad) }' /etc/ssh/sshd_config.d/p9m-exec.conf \
  && pass "only the sshd Match Address 10.0.2.2 block names the exec key" || fail "the exec key is named in: $out"
cfg() { vexec -- sshd -T -C "addr=$1,user=root,host=x,laddr=10.0.2.15,lport=22" | tr A-Z a-z | grep -E '^authorizedkeys(file|command) ' | sort | tr '\n' ' '; }
out=$(vexec -- sshd -T -C addr=127.0.0.1,user=root,host=x,laddr=10.0.2.15,lport=22 | grep -i '^persourcepenaltyexemptlist ' | cut -d' ' -f2)
[ "$out" = 127.0.0.1,10.0.2.2 ] && pass "sshd locks out neither the tunnel nor p9m-vm-exec" || fail "exempt from sshd's lockout: $out"
# the guest reads the -kata image's sshd_config (tests/test-sshd-rsa.sh is for the others)
out=$(vexec -- sshd -T | grep -i '^requiredrsasize ' | cut -d' ' -f2)
[ "$out" = 2048 ] && pass "the guest's sshd takes no RSA key under 2048 bits" || fail "RequiredRSASize in the guest: $out"
fwd=$(cfg 10.0.2.2) loc=$(cfg 127.0.0.1)
echo "sshd from 10.0.2.2: $fwd"; echo "sshd from 127.0.0.1: $loc"
case "$fwd" in "authorizedkeyscommand none authorizedkeysfile /etc/ssh/p9m-exec.pub ") pass "sshd takes only the exec key from 10.0.2.2" ;;
  *) fail "sshd from 10.0.2.2: $fwd" ;; esac
case "$loc" in *p9m-exec*) fail "sshd from 127.0.0.1 names the exec key: $loc" ;;
  *"authorizedkeyscommand /usr/local/bin/ssh-authorized-keys "*) pass "sshd from elsewhere keeps the instance's authorized_keys only" ;; *) fail "sshd from 127.0.0.1: $loc" ;; esac
docker exec "$NAME" cat /run/p9m/exec-key > "$W/exec-key"; chmod 600 "$W/exec-key"
[ -s "$W/exec-key" ] && ! ssh -i "$W/exec-key" "${SSHOPTS[@]}" root@127.0.0.1 true 2>/dev/null \
  && pass "the exec key does not log in through frps (a guest-local source)" || fail "the exec key logs in through frps"
docker cp "$W/key" "$NAME:/tmp/instance-key" >/dev/null
docker exec "$NAME" sh -c 'chmod 600 /tmp/instance-key; ssh -F /dev/null -i /tmp/instance-key -o IdentitiesOnly=yes \
  -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -p 2222 root@127.0.0.1 true' 2>/dev/null \
  && fail "the instance key logs in through the exec port" || pass "the instance key does not log in through the exec port"
docker exec "$NAME" rm -f /tmp/instance-key

# --- 9. Secrets: the claude_secrets volume lives in docker_data's folder, not on the inner disk ----------------------
vexec -- sh -c 'mkdir -p /var/lib/docker/volumes/claude_secrets/_data && echo s3cret > /var/lib/docker/volumes/claude_secrets/_data/k && sync'
[ "$(img 'cat /x/claude_secrets/_data/k' 2>/dev/null)" = s3cret ] \
  && pass "a secret written in the guest lands in docker_data's claude_secrets folder" || fail "the secret is not in docker_data/claude_secrets"

# --- 10. Memory ------------------------------------------------------------------------------------------------------
sleep 20
measure "container memory (docker stats, guest RAM touched + QEMU + virtiofsd): $(docker stats --no-stream --format '{{.MemUsage}}' "$NAME")"
measure "guest free -m: $(gssh free -m | awk '/Mem:/ { print "total " $2 " used " $3 " buff/cache " $6 }')"
measure "processes in the container: $(docker exec "$NAME" ps -o rss,comm | awk 'NR > 1 { printf "%s=%d MB ", $2, $1 / 1024 }')"

# --- 11. Sleep and wake: docker stop powers the guest off, docker start boots it again -------------------------------
for c in $(seq 1 "$CYCLES"); do
  t=$(now)
  docker stop -t 180 "$NAME" >/dev/null
  stop=$(since "$t")
  code=$(docker inspect -f '{{.State.ExitCode}}' "$NAME")
  measure "cycle $c: docker stop took $stop s (exit $code)"
  docker logs --tail 30 "$NAME" 2>&1 | grep -E 'poweroff requested|p9m-vm-stop|guest stopped' | tail -3
  [ "$code" = 0 ] && docker logs --tail 40 "$NAME" 2>&1 | grep -q 'poweroff requested' \
    && pass "cycle $c: graceful power-off on docker stop" || fail "cycle $c: no graceful power-off (exit $code)"
  if [ "$c" = 1 ]; then
    # The disk is unmounted cleanly now: what debugfs reads is all there is
    ls=$(img 'debugfs -c -R "ls -p /volumes" /x/p9m-docker.img 2>/dev/null; echo ---;
              debugfs -c -R "ls -p /volumes/claude_secrets" /x/p9m-docker.img 2>/dev/null' \
         | awk -F/ '/^---/ { print "---"; next } NF > 6 { print $6 }' | tr '\n' ' ')
    echo "inner disk: /volumes and /volumes/claude_secrets: $ls"
    case "$ls" in *claude_secrets*"--- . .. ") pass "the secret is not on the inner disk (an empty mount point there)" ;;
      *) fail "inner disk's /volumes/claude_secrets: $ls" ;; esac
  fi
  t=$(now)
  docker start "$NAME" >/dev/null
  if [ "$c" = 1 ]; then
    # From docker start until the guest's sshd answers: every attempt fails the same way, quickly. Polled every
    # 0.2 s, so the attempts while slirp accepts but the guest does not answer yet (reset, or no banner) are included
    msg='p9m-vm-exec: container is not running (the VM is starting or stopping)'
    n=0 slow=0 max=0 bad= up=
    end=$(( $(date +%s) + 180 ))
    while [ "$(date +%s)" -lt "$end" ]; do
      te=$(now); out=$(vexec -- true 2>&1); rc=$?; took=$(since "$te")
      [ "$rc" = 0 ] && { up=1; break; }
      n=$((n + 1))
      max=$(awk -v a="$max" -v b="$took" 'BEGIN { print (b > a ? b : a) }')
      awk -v s="$took" 'BEGIN { exit !(s >= 1) }' && slow=$((slow + 1))
      if [ "$rc" != 126 ] || [ "$out" != "$msg" ] || ! awk -v s="$took" 'BEGIN { exit !(s < 5) }'; then
        bad="$bad [rc $rc after $took s: $out]"
      fi
      sleep 0.2
    done
    measure "p9m-vm-exec from docker start: $n failed attempts before success, slowest $max s, $slow took 1 s or more"
    [ "$n" -gt 0 ] && [ -z "$bad" ] \
      && pass "p9m-vm-exec before the guest is up: every attempt exit 126, 'container is not running', under 5 s" \
      || fail "p9m-vm-exec before the guest is up ($n attempts):$bad"
    [ -n "$up" ] && pass "p9m-vm-exec works once the guest is up" || fail "p9m-vm-exec never succeeded after docker start"
  fi
  if wait_online tcp "$NAME.ssh" 180; then
    measure "cycle $c: wake (docker start to frpc online): $(since "$t") s"
  else
    fail "cycle $c: frpc not back"; docker logs --tail 100 "$NAME"; break
  fi
  wait_guest
  st=$(gssh 'cat /root/marker /var/lib/docker/volumes/claude_secrets/_data/k; docker image inspect -f ok test-built; docker ps -a --format "{{.Names}}"' 2>&1 | tr '\n' ' ')
  echo "after wake: $st"
  case "$st" in persisted*s3cret*ok*web*) pass "cycle $c: files, secrets, images and containers survive" ;; *) fail "cycle $c: lost state: $st" ;; esac
done

# --- 12. Paths the guest can write: start-vm.sh never writes through a guest-planted symlink -------------------------
vol() { docker run --rm --entrypoint sh -v "$P-docker:/x" "$IMAGE" -c "$1"; }
csum() { # md5 of the container's own start-vm.sh and /etc/passwd (docker cp works on a stopped container too)
  local f
  for f in /usr/local/bin/start-vm.sh /etc/passwd; do
    docker cp "$NAME:$f" "$W/csum" && md5sum < "$W/csum" | cut -c1-32
  done | tr '\n' ' '
}
wait_exit() { # container stopped by itself within $1 s
  local i
  for i in $(seq 1 "$1"); do [ "$(docker inspect -f '{{.State.Running}}' "$NAME")" = false ] && return 0; sleep 1; done
  return 1
}
orig=$(csum)
vexec -- sh -c 'ln -sfn /usr/local/bin/start-vm.sh /etc/p9m-vm.env && ln -sfn /etc/passwd /etc/ssh/p9m-exec.pub'
docker stop -t 180 "$NAME" >/dev/null
docker start "$NAME" >/dev/null
if wait_online tcp "$NAME.ssh" 180; then
  wait_guest
  types=$(vexec -- stat -c %F /etc/p9m-vm.env /etc/ssh/p9m-exec.pub | tr '\n' ' ')
  now_sum=$(csum)
  echo "after restart: $types; container files: $orig -> $now_sum"
  [ "$now_sum" = "$orig" ] && [ "$types" = "regular file regular file " ] && vexec -- true \
    && pass "symlinks the guest planted at p9m-vm.env and p9m-exec.pub are replaced, not written through" \
    || fail "guest symlinks: types $types, container files $orig -> $now_sum"
else
  fail "no boot after the guest planted symlinks"; docker logs --tail 60 "$NAME"
fi

docker stop -t 180 "$NAME" >/dev/null
vol 'mv /x/p9m-docker.img /x/p9m-docker.img.real && ln -s /usr/local/bin/start-vm.sh /x/p9m-docker.img'
docker start "$NAME" >/dev/null
wait_exit 30
out=$(docker logs --tail 5 "$NAME" 2>&1)
echo "$out" | tail -2
now_sum=$(csum)
[ "$(docker inspect -f '{{.State.Running}} {{.State.ExitCode}}' "$NAME")" = "false 1" ] \
  && echo "$out" | grep -q 'p9m-docker.img is not a regular file' && [ "$now_sum" = "$orig" ] \
  && pass "a symlink at p9m-docker.img: start refuses with a clear message and follows nothing" \
  || fail "symlink at p9m-docker.img: $(docker inspect -f '{{.State.Status}} {{.State.ExitCode}}' "$NAME"), files $orig -> $now_sum"
vol 'rm /x/p9m-docker.img && mv /x/p9m-docker.img.real /x/p9m-docker.img'

# --- 13. A setup error in the guest powers the VM off instead of running a sandbox without its secrets folder -------
vol 'mv /x/claude_secrets /x/claude_secrets.real && touch /x/claude_secrets'
since=$(date -u +%Y-%m-%dT%H:%M:%SZ)
docker start "$NAME" >/dev/null
if wait_exit 120; then
  out=$(docker logs --since "$since" "$NAME" 2>&1)
  echo "$out" | grep -E 'FATAL|setup failed'
  echo "$out" | grep -q "p9m-vm-setup: FATAL: could not hold docker_data's claude_secrets folder" \
    && echo "$out" | grep -q 'p9m-vm-run: setup failed' && ! echo "$out" | grep -q 'Waiting for Docker daemon' \
    && pass "without docker_data's claude_secrets folder the guest logs FATAL and powers off" \
    || fail "secrets folder setup failure: $(echo "$out" | tail -8 | tr -d "\r" | tr "\n" "|")"
else
  fail "the guest kept running without docker_data's claude_secrets folder"; docker stop -t 180 "$NAME" >/dev/null
fi
vol 'rm /x/claude_secrets && mv /x/claude_secrets.real /x/claude_secrets'
docker start "$NAME" >/dev/null
wait_online tcp "$NAME.ssh" 180 && wait_guest || { fail "no boot after the secrets folder was restored"; docker logs --tail 60 "$NAME"; }

# --- 14. Disk growth: a larger VM_DOCKER_DISK_MB on a recreated container grows the inner disk ----------------------
df_mb() { vexec -- df -m /var/lib/docker | awk 'NR == 2 { print $2 }'; }
before=$(df_mb)
sum=$(vexec -- sh -c 'head -c 100000000 /dev/urandom > /var/lib/docker/growth-test && sync && md5sum /var/lib/docker/growth-test' | awk '{ print $1 }')
docker stop -t 180 "$NAME" >/dev/null && docker rm "$NAME" >/dev/null
t=$(now)
run_sandbox 4096
if wait_online tcp "$NAME.ssh" 180; then
  measure "boot after growing the disk to 4096 MiB: $(since "$t") s"
  wait_guest
  after=$(df_mb)
  sum2=$(vexec -- md5sum /var/lib/docker/growth-test | awk '{ print $1 }')
  measure "inner disk: df -m total $before MiB at 2048, $after MiB at 4096"
  docker logs "$NAME" 2>&1 | grep -E '^p9m-qemu: .*(disk|filesystem)' | tail -3
  [ -n "$after" ] && [ "$after" -ge 3700 ] && [ "$after" -le 4096 ] && [ -n "$sum" ] && [ "$sum" = "$sum2" ] \
    && pass "the inner disk grew to about 4 GB and the file on it is intact" \
    || fail "disk growth: df $before -> $after MiB, md5 $sum -> $sum2"
else
  fail "no boot after growing the disk"; docker logs --tail 100 "$NAME"
fi

# --- 15. An interrupted grow (file longer than its filesystem) is finished at the next start -----------------------
docker stop -t 180 "$NAME" >/dev/null
vol 'truncate -s 5120M /x/p9m-docker.img'
docker start "$NAME" >/dev/null
if wait_online tcp "$NAME.ssh" 180; then
  wait_guest
  after5=$(df_mb)
  sum3=$(vexec -- md5sum /var/lib/docker/growth-test | awk '{ print $1 }')
  measure "inner disk: df -m total $after5 MiB after the file was made 5120 MiB without a resize"
  docker logs --tail 60 "$NAME" 2>&1 | grep -E '^p9m-qemu: .*(disk|filesystem)' | tail -3
  [ -n "$after5" ] && [ "$after5" -ge 4800 ] && [ "$after5" -le 5120 ] && [ -n "$sum" ] && [ "$sum" = "$sum3" ] \
    && pass "a filesystem smaller than its file grows to the file's length at start" \
    || fail "interrupted grow: df $after5 MiB, md5 $sum -> $sum3"
else
  fail "no boot after an interrupted grow"; docker logs --tail 100 "$NAME"
fi

# --- 16. A large image load stays clear of the container's memory limit ----------------------------------------------
# Random data, so that all of it reaches the disk; streamed in the way p9m does it. Through the page cache the limit was
# hit about once per MB loaded
events() { docker exec "$NAME" awk -v k="$1" '$1 == k { print $2 }' /sys/fs/cgroup/memory.events; }
if printf 'FROM alpine:3.22\nRUN head -c 800000000 /dev/urandom > /blob\n' | docker build -q -t "$P-big" - >/dev/null; then
  started=$(docker inspect -f '{{.State.StartedAt}}' "$NAME")
  max0=$(events max)
  t=$(now)
  docker save "$P-big" | timeout 180 docker exec -i "$NAME" p9m-vm-exec -i -- docker load; rc=$?
  measure "docker load of 800 MB: $(since "$t") s (exit $rc)"
  max1=$(events max) kills=$(events oom_kill)
  peak=$(docker exec "$NAME" cat /sys/fs/cgroup/memory.peak 2>/dev/null)
  measure "memory during the load: limit hit $((${max1:-0} - ${max0:-0})) times, oom_kill ${kills:-?}, peak $((${peak:-0} / 1048576)) MiB of 2048"
  [ "$rc" = 0 ] && vexec -- docker image inspect "$P-big" >/dev/null 2>&1 \
    && pass "a large image loads" || fail "docker load of a large image: exit $rc"
  [ "$kills" = 0 ] && [ "$(docker inspect -f '{{.State.OOMKilled}} {{.State.StartedAt}}' "$NAME")" = "false $started" ] \
    && pass "nothing was killed for memory" || fail "killed for memory: oom_kill ${kills:-?}, $(docker inspect -f '{{json .State}}' "$NAME")"
  [ -n "$max0" ] && [ -n "$max1" ] && [ $((max1 - max0)) -le 100 ] \
    && pass "the load hardly ever hits the memory limit" || fail "the load hit the memory limit: max ${max0:-?} -> ${max1:-?}"
  vexec -- docker rmi "$P-big" >/dev/null 2>&1
else
  fail "could not build the image to load"
fi

# --- 17. Sleep prunes in the guest and fstrim shrinks the disk image; the disk mounts clean at the next boot ---------
# A dangling image a container uses (must stay), an unused one and a build cache stage (must go), 100 MB of random
# data each so that the host file's allocation visibly drops
if gssh true 2>/dev/null; then
  mk() { # untagged build of 100 MB of random data: prints the image id
    gssh "printf 'FROM alpine:3.22\nRUN head -c 100000000 /dev/urandom > /blob && echo $1 > /marker\n' | docker build -q -" | tail -1
  }
  dang=$(mk used)
  gssh "docker run -d --name keep $dang sleep 1d" >/dev/null
  mk unused >/dev/null
  gssh "printf 'FROM alpine:3.22 AS junk\nRUN head -c 100000000 /dev/urandom > /junk\nFROM alpine:3.22\nRUN true\n' | docker build -q --target junk -" >/dev/null
  # 20 s of work after SIGTERM, as a database may need: longer than Docker's default of 10 s
  gssh "docker run -d --name slow --stop-timeout 40 -v slow:/data alpine:3.22 sh -c 'trap \"sleep 20; echo done > /data/mark; exit 0\" TERM; while :; do sleep 1; done'" >/dev/null
  gssh sync
  sleep 2
  du_before=$(img 'du -k /x/p9m-docker.img | cut -f1')
  measure "sleep prune: p9m-docker.img allocated $((${du_before:-0} / 1024)) MiB before the stop"
  ts=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  t=$(now)
  docker stop -t 180 "$NAME" >/dev/null
  measure "sleep prune: docker stop took $(since "$t") s"
  log=$(docker logs --since "$ts" "$NAME" 2>&1 | tr -d '\r')
  echo "$log" | grep -E '\[p9m-prune\]|p9m-vm-stop' | sed 's/^/      /'
  echo "$log" | grep -E "foxglove: stopp" | tail -4 | sed 's/^/      /'
  echo "$log" | grep -q 'foxglove: stopped: dockerd (exit code 0)' && pass "dockerd stopped by itself" || fail "no 'stopped: dockerd (exit code 0)' in the log"
  freed=$(echo "$log" | sed -n 's/^.*\[p9m-prune\] freed \([0-9.]*\)\([kKMG]*B\).*$/\1 \2/p' | tail -1)
  [ -n "$freed" ] && pass "the stop logs [p9m-prune] freed ${freed}" || fail "no [p9m-prune] freed line"
  echo "$log" | grep -q 'p9m-vm-stop: fstrim: .*trimmed' && pass "the stop logs p9m-vm-stop: fstrim: ... trimmed" || fail "no p9m-vm-stop: fstrim: ... trimmed line"
  echo "$log" | grep -q 'p9m-vm-stop: unmounted /var/lib/docker$' && pass "the guest unmounted the inner disk" || fail "the guest did not log unmounting /var/lib/docker"
  du_after=$(img 'du -k /x/p9m-docker.img | cut -f1')
  freed_k=$(echo "$freed" | awk '{ u = $2; m = (u == "GB" ? 1048576 : u == "MB" ? 1024 : (u == "kB" || u == "KB") ? 1 : 1 / 1024); printf "%.0f", $1 * m }')
  measure "sleep prune: p9m-docker.img allocated $((${du_after:-0} / 1024)) MiB after the stop, freed ${freed_k:-0} KiB"
  [ -n "$du_before" ] && [ -n "$du_after" ] && [ "${freed_k:-0}" -gt 0 ] && [ $((du_before - du_after)) -ge $((freed_k / 2)) ] \
    && pass "fstrim returned at least half of what the prune freed to the host ($((du_before - du_after)) KiB of ${freed_k})" \
    || fail "disk image allocation $du_before -> $du_after KiB, prune freed ${freed_k:-?} KiB"
  # unmounted by the guest: a read-only check finds nothing to fix
  feat=$(img 'dumpe2fs -h /x/p9m-docker.img 2>/dev/null | grep -i "^Filesystem features"')
  case "$feat" in *needs_recovery*) fail "the stopped inner disk needs recovery: $feat" ;; *features*) pass "the stopped inner disk has no needs_recovery flag" ;; *) fail "no superblock features read" ;; esac
  fsck=$(img 'e2fsck -fn /x/p9m-docker.img 2>&1'); rc=$?
  echo "$fsck" | tail -2
  [ "$rc" = 0 ] && pass "e2fsck: the inner disk is clean after the stop" || fail "e2fsck after the stop: $rc"
  docker start "$NAME" >/dev/null
  if wait_online tcp "$NAME.ssh" 180; then
    wait_guest
    if gssh 'dmesg | grep -E "EXT4-fs.*recovery complete"' >/dev/null 2>&1; then fail "the guest replayed the journal at boot"
    else pass "the guest mounted the inner disk without a journal replay"; fi
    gssh "docker image inspect $dang >/dev/null && docker start keep >/dev/null && docker inspect -f '{{.State.Running}}' keep" 2>&1 | grep -q true \
      && pass "the dangling image the container uses is there, the container starts" || fail "the used dangling image is gone"
    [ "$(gssh 'docker run --rm -v slow:/data alpine:3.22 cat /data/mark' 2>/dev/null)" = done ] \
      && pass "the slow container finished its stop" || fail "the slow container was cut short"
    gssh 'docker image inspect test-built >/dev/null' && pass "the tagged image is still there" || fail "the tagged image was removed"
  else
    fail "no boot after the sleep prune"; docker logs --tail 100 "$NAME"
  fi
else
  fail "the guest is not reachable for the sleep prune test"
fi

echo "--- last container log lines"
docker logs --tail 40 "$NAME" 2>&1
echo
echo "passed $PASS, failed $FAIL"
[ "$FAIL" -eq 0 ]
