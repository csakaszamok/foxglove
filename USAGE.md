# Usage Guide

## Prerequisites

- A running **frp server** (`frps`) accessible from the host
- **Sysbox variant (recommended):** [Sysbox runtime](https://github.com/nestybox/sysbox) installed on the host — no `--privileged` needed, safer for production
- **Kata variant:** a host with KVM and [Kata Containers](https://katacontainers.io/) registered in Docker as the `kata` runtime; no `--privileged`
- **gVisor variant (`-gvisor`):** [gVisor](https://gvisor.dev/) registered in Docker as the `gvisor` runtime; no KVM, no `--privileged`; amd64 and arm64
- **QEMU variant:** only `/dev/kvm` reachable by containers (Linux with KVM, or Docker Desktop on Windows with WSL 2); nothing to install, no `--privileged`, no added capability
- **Sysbox VM variant (`-sysbox-vm`):** Sysbox on the host; a Debian machine with systemd and no Docker, for p9m's `sysbox-vm` runtime (see "Sysbox VM variant" below)
- **DinD variant:** Docker with `--privileged` support — use this on Windows or on hosts where Sysbox is not available; intended for development

---

## 1. Prepare the instance name file

The instance name identifies this node in all generated subdomains. It is mounted read-only so the container cannot modify its own identity.

```sh
echo "worker01" > ./instance-name
```

Use a short, DNS-safe name (alphanumeric and hyphens only).

---

## 2. Run the container

**Sysbox variant (recommended):**
```sh
docker run -d --runtime=sysbox-runc \
  --name foxglove \
  -e FRP_SERVER_ADDR=frp.example.com \
  -e FRP_SERVER_PORT=7000 \
  -e FRP_TOKEN=your-secret-token \
  -e BASE_DOMAIN=example.com \
  -v $(pwd)/instance-name:/etc/instance/name:ro \
  -v foxglove-data:/var/lib/docker \
  ghcr.io/csakaszamok/foxglove:0.17.0-sysbox
```

**DinD variant (development / Windows):**
```sh
docker run -d --privileged \
  --name foxglove \
  -e FRP_SERVER_ADDR=frp.example.com \
  -e FRP_SERVER_PORT=7000 \
  -e FRP_TOKEN=your-secret-token \
  -e BASE_DOMAIN=example.com \
  -v $(pwd)/instance-name:/etc/instance/name:ro \
  -v foxglove-data:/var/lib/docker \
  ghcr.io/csakaszamok/foxglove:0.17.0-dind
```

**Kata variant (Kata Containers guest):**
```sh
docker run -d --runtime kata \
  --cap-add ALL \
  --security-opt seccomp=unconfined \
  --security-opt apparmor=unconfined \
  --security-opt systempaths=unconfined \
  --device-cgroup-rule 'a *:* rwm' \
  --name foxglove \
  -e DNS_SERVER=10.0.0.2 \
  -e FRP_SERVER_ADDR=frp.example.com \
  -e FRP_SERVER_PORT=7000 \
  -e FRP_TOKEN=your-secret-token \
  -e BASE_DOMAIN=example.com \
  -v $(pwd)/instance-name:/etc/instance/name:ro \
  -v foxglove-data:/var/lib/docker \
  ghcr.io/csakaszamok/foxglove:0.17.0-kata
```

`DNS_SERVER` is the IP of a DNS server the guest can reach (for example a CoreDNS container on the same network;
`10.0.0.2` is a placeholder). Docker's embedded DNS (127.0.0.11) is not reachable from a Kata guest. At startup, when
`DNS_SERVER` is set, `kata-prepare.sh` writes it to `/etc/resolv.conf`; it also remounts `/sys` and `/sys/fs/cgroup`
read-write, and if cgroup stays read-only, the container exits with an error. The DNS sidecar must sit at a fixed IP on
a user-defined network; the compose project in `tests/test-kata.sh` is a worked example.

**Host requirements (Kata variant):** Kata 4.3.1 or newer with the Cloud Hypervisor runtime-rs config, where
`virtio_fs_extra_args` includes `"--xattr", "--xattrmap=:map::user.virtiofs.:", "--modcaps=-mknod:-setfcap"` (exactly one
`--modcaps`); host kernel 5.8 or newer; and Docker's data root mounted `nosuid,nodev` (self-bind mounts of
`/var/lib/docker` and `/var/lib/containerd`, not `noexec`). Why: virtiofsd maps guest root to host root, so without
these a sandbox's root can plant device nodes and setuid-root files on host volumes. p9m's install script sets this up.

**gVisor variant (a sandbox in gVisor):**
```sh
docker run -d --runtime gvisor \
  --cap-add ALL \
  --security-opt seccomp=unconfined \
  --security-opt apparmor=unconfined \
  --security-opt systempaths=unconfined \
  --pids-limit 16384 \
  --name foxglove \
  -e DNS_SERVER=10.0.0.2 \
  -e DOCKER_IPTABLES_LEGACY=1 \
  -e FRP_SERVER_ADDR=frp.example.com \
  -e FRP_SERVER_PORT=7000 \
  -e FRP_TOKEN=your-secret-token \
  -e BASE_DOMAIN=example.com \
  -v $(pwd)/instance-name:/etc/instance/name:ro \
  -v $(pwd)/daemon.json:/etc/docker/daemon.json:ro \
  -v foxglove-data:/var/lib/docker \
  ghcr.io/csakaszamok/foxglove:0.17.0-gvisor
```

The inner Docker needs `DOCKER_IPTABLES_LEGACY=1` and this `daemon.json`:

```json
{"features": {"containerd-snapshotter": false}, "ip6tables": false}
```

`DNS_SERVER` is as for the Kata variant: Docker's embedded DNS is not reachable from gVisor either, and
`gvisor-prepare.sh` writes the address to `/etc/resolv.conf`. The compose project in `tests/test-gvisor.sh` is a worked
example.

**Host requirements (gVisor variant):** gVisor `release-20261224.0` (the one tested), registered in Docker's
`daemon.json` as `"gvisor": {"path": "<folder>/runsc", "runtimeArgs": ["--net-raw", "--allow-packet-socket-write",
"--overlay2=none"]}` under `runtimes`. Without `--overlay2=none` what is installed in the sandbox outside its volumes is
lost at a stop.

**Process limits (gVisor variant):** gVisor's kernel, and the whole sandbox with it, dies when the container reaches its
`--pids-limit`, and it counts each cgroup by itself. So inside, each inner container gets a limit of 3000 processes and
threads unless it is given one of its own, and so do the steps of `docker build` (in this image `runc` is a small wrapper,
`runc-limited` in the sources, before the real one on the PATH), and so do the sandbox's own processes (SSH,
`docker exec`, dockerd). `--pids-limit 16384` outside protects the host. This is a safety
net, not a security boundary: three runaway containers at once, or root in the sandbox lifting the limits, can still take
the sandbox down.

**Known limit:** a runc of its own inside an inner container gets no such limit: a `docker buildx create` builder (the
`docker-container` driver), Docker-in-Docker, kind or k3s. gVisor counts each cgroup by itself, so neither the wrapper
nor the outer container's 3000 covers what they start, and a fork bomb there takes the sandbox down at
`--pids-limit 16384`. `docker update --pids-limit -1` on a running container lifts its limit until its next start.

**QEMU variant (the -kata image as a QEMU/KVM guest in an unprivileged container):**
```sh
docker run -d --device /dev/kvm   --memory 2g --cpus 2 --stop-timeout 240   --name foxglove   -e FRP_SERVER_ADDR=frp.example.com   -e FRP_SERVER_PORT=7000   -e FRP_TOKEN=your-secret-token   -e BASE_DOMAIN=example.com   -v $(pwd)/instance-name:/vm/rootfs/etc/instance/name:ro   -v foxglove-data:/vm/rootfs/var/lib/docker   ghcr.io/csakaszamok/foxglove:0.17.0-qemu
```

The container runs QEMU and virtiofsd; the sandbox (dockerd, frpc, sshd) runs in the guest. Everything the other
variants mount at a path goes under `/vm/rootfs` here (`/vm/rootfs/etc/instance/name`, `/vm/rootfs/var/lib/docker`,
`/vm/rootfs/etc/ssh/host-keys`, ...). Without `/dev/kvm` the container exits at once with an error: there is no
software fallback. `--stop-timeout 240` gives the guest time to stop dockerd and its containers on `docker stop`.

- **Memory and CPUs:** the guest gets the container's memory limit less `VM_OVERHEAD_MB` (default 320, for QEMU and
  virtiofsd), and as many vCPUs as the CPU quota rounded up. `docker update` takes effect at the next start.
- **The inner Docker's data** is an ext4 disk image, `p9m-docker.img` in the `/var/lib/docker` volume, made sparse on
  first start at `VM_DOCKER_DISK_MB` (default 20480). Set a larger value and recreate the container to grow it; it is
  never shrunk. The inner `claude_secrets` volume is kept in the volume's `claude_secrets/` folder instead.
  QEMU reads and writes the image with direct I/O (`cache=none`), so that a large image load does not fill the
  container's memory limit with the host's page cache. Where the volume's filesystem refuses direct I/O, and on btrfs,
  it goes through the page cache, a large load may get the VM killed, and the log has a `WARNING: no direct I/O` line:
  keep Docker's data on ext4 or xfs.
- **Commands in the guest:** `docker exec` runs next to QEMU, not in the guest. Use `p9m-vm-exec`, which takes
  `docker exec`'s main options and returns the command's exit code:
  ```sh
  docker exec foxglove p9m-vm-exec -- docker ps
  docker exec -it foxglove p9m-vm-exec -t -i -w /srv -e TERM=xterm -- sh
  ```
  While the guest is starting or stopping it prints `container is not running` and exits 126.
- **Logs:** `docker logs` shows the guest's console (kernel, init, the sandbox's programs).

Or with Docker Compose — copy `docker-compose.example.yml` to `docker-compose.yml` and fill in the values.

---

## 3. Start inner containers

Any container started inside with a published port (`-p`) is automatically exposed:

```sh
# Start nginx inside, publish port 8080 → 80
docker exec foxglove docker run -d -p 8080:80 --name web nginx:alpine
```

Within a few seconds it becomes accessible at:

```
worker01-web-port8080.example.com
```

No labels, no extra config.

---

## URL Format

```
{instance-name}-{stack-name}-{container-name}-port{host-port}.{base-domain}
```

| Scenario | Command | URL |
|---|---|---|
| Plain `docker run` | `-p 8080:80 --name web` | `worker01-web-port8080.example.com` |
| Compose stack `myapp`, service `api` | `-p 3000:3000` | `worker01-myapp-api-port3000.example.com` |
| Multiple published ports | `-p 8080:80 -p 8443:443` | `worker01-web-port8080.example.com` + `worker01-web-port8443.example.com` |
| Published on loopback | `-p 127.0.0.1:8080:80` | none — private to the environment |
| `p9m.subdomain` label | `-p 8080:80 -l p9m.subdomain=shop` | `worker01-shop.example.com` (instead of the generated name) |

`p9m.subdomain` replaces the generated name with `{instance-name}-{subdomain}`. No other
label does: `p7y.subdomain` and `frpc.subdomain` (names before 0.9.0) are ignored.

Every port published on all interfaces also gets a **tcp proxy** on frps, on its own
number (`{instance-name}.tcp-{port}`), and the environment's own SSH and Docker get
`{instance-name}.ssh` (22) and `{instance-name}.docker` (2376): anything can reach the
environment through frps alone. Keep frps's own ports (`bindPort`, `vhostHTTPPort`, its
dashboard) away from the ports the apps publish.

**Name sanitization rules:**
- Non-alphanumeric characters → `-`
- Lowercased
- Stack name from `com.docker.compose.project` label (Compose sets this automatically)

---

## Environment Variables

| Variable | Required | Example | Description |
|---|---|---|---|
| `FRP_SERVER_ADDR` | yes | `frp.example.com` | frp server hostname or IP |
| `FRP_SERVER_PORT` | yes | `7000` | frp server port |
| `FRP_TOKEN` | yes | `s3cr3t` | frp authentication token |
| `BASE_DOMAIN` | yes | `example.com` | base domain for generated subdomains |
| `VM_OVERHEAD_MB` | no (QEMU) | `320` | memory kept for QEMU and virtiofsd; the guest gets the rest of the container's limit |
| `VM_DOCKER_DISK_MB` | no (QEMU) | `20480` | size of the inner Docker's disk in MiB; grown on a start where larger, never shrunk |
| `SLEEP_PRUNE` | no | `off` | `off` skips the prune on stop; unset or anything else removes the inner Docker's dangling images and build cache when the sandbox stops (a `[p9m-prune]` line in the container log) |
| `PRUNE_TIMEOUT` | no | `90` | most seconds the prune may take (the whole stop path has a 95 s deadline) |
| `EGRESS_GATEWAY` | no (`-sysbox`, `-kata`, `-gvisor`, `-sysbox-vm`) | `10.213.0.1` | IPv4 address of the egress gateway: the entrypoint sets the default route `via` it, before anything else uses the network (p9m puts a sandbox on a network that has none). Unset or empty: nothing is done. Not an IPv4 address, or the route cannot be set: a `WARNING: no default route` line and the start goes on, with nothing getting out |

---

## Stopping a sandbox

On stop the inner Docker's dangling images and build cache are removed (images in use and tagged images stay), which
can take up to 90 s. Then the inner dockerd stops its containers, each with its own stop timeout (Docker's default is
10 s; `stop_grace_period` in a compose file), for up to 60 s in all. So give `docker stop` a longer grace period:
`-t 180` (`stop_grace_period: 3m`), and `-t 240` (`4m`) for the `-qemu` variant, which also runs `fstrim` on its disk.
Set `SLEEP_PRUNE=off` to skip the prune.

---

## SSH

sshd takes only the keys in `/etc/instance/authorized_keys`, for root; an RSA key among them must have 2048 bits or more
(`RequiredRSASize`). Its host key is in `/etc/ssh/host-keys` (mount a
folder there to keep it across new containers): an ed25519 key is made if there is none, and every RSA or ECDSA key
already there (images up to 0.15 made them) is served too.

Whoever comes through frps comes from 127.0.0.1 as sshd sees it, so sshd's lockout of an address after failed sign-ins
(`PerSourcePenalties`) skips 127.0.0.1: one stranger's failures would shut out the owner. A guesser is still slowed: no
password is ever taken, a connection gets 6 tries (`MaxAuthTries`), and of the connections not signed in yet new ones
are dropped at random from 10 and all from 100 (`MaxStartups`). On `-sysbox-vm` that also holds for a `Match` block of
your own with `PasswordAuthentication yes`: whoever guesses that password meets no lockout.

---

## Instance Name File

| Path inside container | `/etc/instance/name` |
|---|---|
| Mount flag | `:ro` (read-only) |
| Content | Single word, e.g. `worker01` |

```sh
echo "worker01" > /opt/foxglove/instance-name
-v /opt/foxglove/instance-name:/etc/instance/name:ro
```

---

## Using Docker Compose inside the container

```sh
docker cp myapp/ foxglove:/myapp
docker exec foxglove sh -c "cd /myapp && docker compose up -d"
```

If the stack directory is `myapp` and the service is `web` with `-p 5000:5000`:

```
worker01-myapp-web-port5000.example.com
```

---

## Troubleshooting

**Container starts but URL not accessible:**
- Check frp server is running and reachable
- Check `FRP_TOKEN` matches the server config
- Read the log, frpc's lines are in it: `docker logs foxglove`

**URL not generated after starting inner container:**
- Verify the inner container was started with `-p` (published port, not just `EXPOSE`) on all interfaces — a port published on `127.0.0.1` gets no proxy
- Read the log, docker-gen's lines are in it: `docker logs foxglove`
- Check generated config: `docker exec foxglove cat /etc/frpc/frpc.toml`

**Entrypoint fails on start:**
- Missing instance name file → mount `/etc/instance/name:ro`
- Missing env var → check all four required vars are set

**Verify processes are running:**
```sh
docker exec foxglove sh -c 'cd /run/foxglove/services && for s in *; do echo "$s: $(s6-svstat "$s")"; done'
```
Expected output:
```
docker-gen: up (pid ...) ... seconds
dockerd: up (pid ...) ... seconds
frpc: up (pid ...) ... seconds
prune-on-stop: up (pid ...) ... seconds
sshd: up (pid ...) ... seconds
```
A program that ends is started again; the log has a `foxglove: <name> ended (...), starting it again` line. One that
ends at once each time waits longer before each new try, up to 5 s (frpc: 30 s). To restart one yourself:
`docker exec foxglove s6-svc -r /run/foxglove/services/frpc`.

---

## Sysbox VM variant

`-sysbox-vm` is not a Docker host: it is a Debian machine with systemd as PID 1, for p9m's `sysbox-vm` runtime. It
needs Sysbox, and tmpfs on `/run`, `/run/lock` and `/tmp` (with `exec`: Docker's tmpfs default is `noexec`). Only the folders
on volumes are kept when the container is made anew; the root stays writable (`--read-only` stops systemd under Sysbox,
which then leaves `/sys/fs/cgroup` read-only too):

```bash
docker run -d --runtime=sysbox-runc \
  --tmpfs /run:mode=755,exec --tmpfs /run/lock --tmpfs /tmp:mode=1777,exec \
  -e FRP_SERVER_ADDR=frps.example.com -e FRP_TOKEN=secret -e BASE_DOMAIN=example.com \
  -v ./instance-name:/etc/instance/name:ro \
  -v ./authorized_keys:/etc/instance/authorized_keys:ro \
  -v ./host-keys:/etc/ssh/host-keys \
  -v ./ports:/etc/p9m/ports:ro \
  -v vm_etc:/etc -v vm_usr:/usr -v vm_var:/var -v vm_opt:/opt -v vm_root:/root -v vm_home:/home -v vm_srv:/srv \
  ghcr.io/csakaszamok/foxglove:0.17.0-sysbox-vm
```

- frpc publishes the readiness marker and the machine's SSH (`<name>.ssh`, port 22), and every frpc proxy file in
  `/etc/p9m/ports/*.toml`. After changing those files, run `/p9m/bin/frpc reload -c /run/p9m/frpc.toml` in the
  machine.
- Root logs in with the keys in `/etc/instance/authorized_keys` only. p9m's sshd settings are
  `/etc/ssh/sshd_config.d/00-p9m.conf`, written again on every start: put your own in another file there.
- Volumes on `/etc`, `/usr` and `/var` keep what is installed across new containers. The machine's own updates
  (`apt upgrade`) are then the user's job, as on any VM; an image upgrade updates only p9m's parts under `/p9m`.
- Each machine gets a machine-id of its own at its first start and keeps it (`/etc/machine-id`). A machine made from
  0.14.0 to 0.15.1 still has its image's, the same in all of them: it gets its own at its next start.
- `systemd-logind` is not started at boot; D-Bus starts it when a program asks for it. Where a user
  lingers (`loginctl enable-linger`) it does start at boot, and their services with it. To have it from the boot on always:
  `mkdir -p /etc/systemd/system/multi-user.target.wants && ln -s /usr/lib/systemd/system/systemd-logind.service
  /etc/systemd/system/multi-user.target.wants/`.
