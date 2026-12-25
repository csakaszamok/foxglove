# Changelog

## 0.17.0

### Added
- `-gvisor`: a sandbox in gVisor, which needs no KVM, for amd64 and arm64. As `-kata`, with a DNS sidecar
  (`DNS_SERVER`); each inner container and `docker build` step without a process limit of its own gets 3000, and so do the
  sandbox's own processes, so that a fork bomb does not take gVisor, and the sandbox, down. A runc of its own inside an
  inner container (a `buildx` builder container, Docker-in-Docker, kind, k3s) is not covered. See USAGE.
- `tests/test-gvisor.sh`, `tests/test-gvisor-prepare.sh`, `tests/test-runc-limited.sh` and the `gvisor` workflow.

### Changed
- All variants: sshd takes no RSA key under 2048 bits (`RequiredRSASize 2048`; OpenSSH's own minimum is 1024). Such a
  key in `authorized_keys` no longer signs in: make a new one (ed25519, or RSA of 2048 bits or more).
  `tests/test-sshd-rsa.sh`.
- `-qemu`: no IPv6 in the guest's network (`ipv6=off` in QEMU's user-mode network). The guest is set up with
  IPv4 only, as the sandbox's network is. `tests/test-start-vm.sh`.

Apart from that, the other variants work as in 0.16.0.

## 0.16.0

A sandbox starts faster: on `-sysbox`, SSH and Docker through frps come up about 3 s sooner.

### Changed
- `-dind`, `-sysbox`, `-kata`, `-qemu`: the programs run under s6, not supervisord, which took more than a second before it
  started the first one. The order and the time limits at a stop are the same (dockerd 60 s, the prune 100 s, while
  dockerd still runs), and so are the exit codes, and the programs' lines in `docker logs`. `supervisorctl` is gone: see
  "Verify processes are running" in USAGE. `python3`, which came with supervisor, stays.
- A program that keeps ending at once is tried again for as long as the sandbox runs, with a pause of up to 5 s
  (frpc, while frps is away: 30 s). supervisord gave up after a few tries.
- frpc starts at once, with the sandbox's SSH and Docker: SSH through frps works while the inner Docker is still
  starting. The inner Docker is asked every 0.1 s whether it is up, not every 2 s.
- All variants: only an ed25519 host key is made. RSA and ECDSA keys already in `/etc/ssh/host-keys` are served as before.
- `-sysbox-vm`: `systemd-logind` starts when a program asks for it, not at boot, and three `modprobe@` units that can load
  nothing in a container are masked. Where a user lingers (`loginctl enable-linger`) logind still starts at boot, as their
  services need it. Under load the machine is `running` in about half the time.

### Fixed
- All variants: after a few failed sign-ins sshd locked out the address they came from. Through frps everyone comes from
  127.0.0.1, so a stranger's failures shut out the owner. 127.0.0.1 is now exempt (on `-qemu` also 10.0.2.2, where
  `p9m-vm-exec` comes from).
- A stop during the first moments of a start was lost where the sandbox runs without an init (p9m's `-kata`), and Docker
  killed it after the whole grace period.
- `-dind`, `-kata`: a file put in `/tmp` over SSH before the inner Docker had started was hidden once it did.
- `-sysbox-vm`: every machine had the image's machine-id. Each now gets its own at its first start, and a machine made
  by an older image at its next one. Its log so far is kept. The image holds none any more.

### Tests
- `tests/test-services.sh` (each program killed, a stop during the start, dockerd held back, a start after `kill -9`),
  `tests/test-service-finish.sh`, `tests/test-sshd-prepare.sh`, `tests/test-machine-id.sh`. The workflows now also run the SSH, published ports and
  recovery tests, on `-dind` and `-sysbox`, and put what failed in the run's annotations. `tests/test-prune-on-stop.sh`
  passed without testing the prune where its base image was not on the host, as on the runners: it pulls it now.

## 0.15.1

### Fixed
- `-qemu`: loading a large image into the sandbox's Docker could get QEMU killed for memory. The inner disk's data went
  through the host's page cache, which counts in the container's memory limit. QEMU now opens the disk with `cache=none`
  (direct I/O); the guest's flushes reach the disk as before. Where the volume's filesystem refuses direct I/O, and on
  btrfs, it works as before and the log has a `WARNING: no direct I/O` line. `VM_OVERHEAD_MB` stays 320.
- `tests/test-start-vm.sh` (in the `qemu` workflow), and `tests/qemu.sh`: an 800 MB load stays clear of the limit.

The other variants are the same as in 0.15.0.

## 0.15.0

### Added
- `-sysbox`, `-kata`, `-sysbox-vm`: `EGRESS_GATEWAY` (an IPv4 address) sets the default route (`ip route replace default
  via <address>`) when the container starts, before anything else uses the network. p9m puts a sandbox on a network that
  gives it no default route, so everything it sends out goes through its egress gateway at that address. Unset or empty:
  nothing changes, so the images work as before everywhere else. Anything but an IPv4 address, or an `ip` that fails,
  prints `WARNING: no default route: nothing gets out of this sandbox` and the start goes on. `-dind` and `-qemu` do not
  have it.
- `egress-route.sh` and `tests/test-egress-route.sh` (run with the unit tests in the `kata` workflow).

## 0.14.2

### Fixed
- `-dind`, `-sysbox`, `-kata`, `-qemu`: on stop supervisord killed the inner dockerd after 10 s, as long as Docker gives
  a container to stop by default, so a container that needs longer (a database writing its data out) was cut short. It
  now waits up to 60 s. Give the sandbox a stop grace period of 3 minutes, `-qemu` 4 (USAGE).
- `-qemu`: the guest tries for up to 10 s to unmount the inner disk when something still holds it, so that it is not left
  to a journal replay at the next boot.
- `tests/test-dockerd-stop.sh`, and `tests/qemu.sh`: a container that takes 20 s to stop finishes.

## 0.14.1

### Fixed
- `-sysbox-vm`: the machine was `degraded` (`systemctl is-system-running`, `systemctl status`): the kernel's config, debug
  and trace file systems and module loading, which Sysbox gives a system container no access to, failed at every boot.
  The entrypoint masks them for the boot (in `/run`, so machines made before this get it too, and `/etc` is left
  alone); the machine is `running`. `tests/test-vm.sh` checks it.

## 0.14.0

### Added
- `-sysbox-vm`: a Docker-free machine for p9m's `sysbox-vm` runtime: Debian (trixie) with systemd as PID 1, run by
  Sysbox, with `openssh-server`, `sudo`, `curl`, `less`, `nano`, `procps` and `iproute2`. No Docker, supervisor or
  docker-gen.
  - p9m's own parts are in the image under `/p9m` (frpc, the SSH key lookup, two systemd units, an sshd drop-in). On
    every start the entrypoint puts them in place again (units in `/run/systemd/system`, the drop-in as
    `/etc/ssh/sshd_config.d/00-p9m.conf`), then runs `/sbin/init`. So with `/etc` and `/usr` on kept volumes an image
    upgrade still updates them, and `apt` cannot remove them.
  - frpc carries the readiness marker and the machine's SSH, as in the other variants, and takes in the ports the
    owner declares from `/etc/p9m/ports/*.toml` (`includes`); `frpc reload -c /run/p9m/frpc.toml` applies new ones.
  - Run it with `exec` tmpfs on `/run` and `/tmp` (USAGE). Only the folders on volumes are kept; the root stays
    writable, because `--read-only` makes Sysbox leave `/sys/fs/cgroup` read-only and systemd then exits. Sysbox mounts
    its own folder at `/var/lib/docker` (and the like), so what is written there is not kept.
  - `tests/test-vm.sh` and the `sysbox-vm` workflow run it under Sysbox, with an frps: SSH with the key only, a declared
    port registered after `frpc reload`, the disk kept across a new container.

## 0.13.3

### Added
- `curl`, `git`, `jq`, `less`, `ca-certificates` and `ripgrep` (`rg`) in every variant (`-dind`, `-sysbox`, `-kata`,
  and so the `-qemu` guest): a shell or a coding agent in the sandbox had only busybox `wget`, and no `git`.
  `tests/test-tools.sh` checks they are there and run.
- `-sysbox`: `openssh-client` (`ssh`, `scp`), as the other variants have: `git` over SSH needs it.


## 0.13.2

### Added
- When a sandbox stops, its inner Docker removes dangling images (`docker image prune -f`, never `-a`) and build
  cache (`docker builder prune -af`) and nothing else: the program `prune-on-stop` runs under supervisord, within one
  95 s deadline (the prune itself gets at most 90 s, `PRUNE_TIMEOUT`), and logs one line: `[p9m-prune] freed <size>
  (images <size>, build cache <size>)`, or `off`, `skipped: <reason>` (for example `docker not running`) or `failed:
  <reason>`. Past the deadline, or on any error, the stop goes on as before.
- `SLEEP_PRUNE=off` turns it off (unset or anything else means on).
- `-qemu`: the same prune runs inside the guest, then `p9m-vm-stop` runs `fstrim -v /var/lib/docker`, which hands
  the freed blocks back to the sparse `p9m-docker.img` on the host (the log line is `p9m-vm-stop: fstrim: ...`; a
  failure is logged and never stops the shutdown). `start-vm.sh` passes `SLEEP_PRUNE` and `PRUNE_TIMEOUT` into the guest.
- `-qemu`: at the end of the stop `p9m-vm-stop` unmounts the inner `claude_secrets` bind and `/var/lib/docker` (or
  remounts it read-only), so the next start mounts the inner disk without a journal replay.

### Fixed
- `-qemu`: the guest links `/dev/stdout`, `/dev/stderr`, `/dev/stdin` and `/dev/fd`, so the output of supervisord's
  programs (dockerd, frpc, sshd, the prune) reaches the container log, as in the other variants; it was lost before.

### Changed
- A stop can take up to 90 s longer: give `docker stop` `-t 120` (`-t 180` for `-qemu`), or `stop_grace_period: 2m`
  (`3m` for `-qemu`). `p9m-vm-stop` waits up to 150 s for supervisord (it was 20 s), so the guest is not powered
  off in the middle of the prune. With `SLEEP_PRUNE=off` the stop is as fast as before.


## 0.13.1

### Added
- A `-qemu` image (`ghcr.io/csakaszamok/foxglove:<version>-qemu`): the `-kata` image booted as a QEMU/KVM guest inside an
  ordinary container that gets only `--device /dev/kvm` (no `--privileged`, no added capability, Docker's default
  seccomp profile), so a host needs nothing installed beyond KVM; Docker Desktop on Windows (WSL 2) works.
  virtiofsd shares the guest root and the sandbox's volumes (mounted under `/vm/rootfs`) with the Kata runtime's xattr
  map and `--modcaps=-mknod:-setfcap`; networking is QEMU's user mode inside the container's own network namespace, so
  the guest reaches what the container reaches and needs no DNS sidecar. `docker stop` powers the guest off cleanly.
- The inner Docker's data lives on an ext4 disk image, `p9m-docker.img` in the `docker_data` volume (image layers do
  not extract over virtiofs): sparse, `VM_DOCKER_DISK_MB` in size (default 20480), grown on a start where that is
  larger, never shrunk. The inner `claude_secrets` volume stays in the volume's `claude_secrets/` folder, not in the
  disk image.
- `p9m-vm-exec [-t] [-i] [-w DIR] [-e K=V]... -- CMD...` in the `-qemu` image runs a command in the guest (a plain
  `docker exec` lands next to QEMU): ssh through a loopback port with a key made on every start, which the guest's
  sshd accepts only from that port. Exits with the command's code, or 126 while the guest is starting or stopping.
- Guest memory is the container's memory limit less `VM_OVERHEAD_MB` (default 320); vCPUs follow its CPU quota.

## 0.13.0

### Changed (breaking)
- **License: AGPL-3.0-only** from this version, with the additional terms in NOTICE (attribution, marking
  changes, no use of the names "Purgatorium" and "p9m"), the same as Purgatorium (p9m). Versions up to and including
  0.12.0 stay under the Apache License 2.0.

### Added
- A `-kata` image for Kata Containers guests (`ghcr.io/csakaszamok/foxglove:<version>-kata`), built like `-dind` and run
  without `--privileged`: `--runtime kata --cap-add ALL`, seccomp, AppArmor and systempaths unconfined, and
  `--device-cgroup-rule 'a *:* rwm'`. Needs KVM and a `kata` runtime registered in Docker, with host hardening: Kata 4.3.1+ (Cloud Hypervisor runtime-rs)
  with virtiofsd `--modcaps=-mknod:-setfcap` (and `--xattr`, `--xattrmap`), kernel 5.8+, and Docker's data root mounted
  `nosuid,nodev`; otherwise a sandbox's root can plant device nodes and setuid-root files on host volumes (see USAGE).
- `kata-prepare.sh`, run by the entrypoint before supervisord when present: writes `/etc/resolv.conf` from `DNS_SERVER` when set
  (`nameserver` plus `options ndots:0`; Docker's embedded DNS at 127.0.0.11 is unreachable from a Kata guest, so set
  `DNS_SERVER` to the IP of a DNS container on the same network) and remounts `/sys` and `/sys/fs/cgroup` read-write.
  If cgroup cannot be made writable, startup fails (exit 1) instead of running a dockerd that cannot start containers.
  `KATA_PREPARE` overrides the script's path.

## 0.12.0

### Security
- The `-sysbox` image is built on Alpine 3.22: runc 1.3, containerd 2.1 and Docker 28. On Alpine 3.21 it had runc
  1.2.2 (CVE-2025-31133, CVE-2025-52565, CVE-2025-52881: a container in the sandbox could break out into the
  sandbox), containerd 2.0.0 (CVE-2024-40635) and Docker 27, which gets no more fixes. OpenSSH 10.0.
- The `-dind` image stays on `docker:dind` (Docker 29, runc 1.5): rebuilt, nothing else changes. Not pinned to an older
  Docker: Docker 29 keeps images in containerd's store, which an older dockerd would not see in a sandbox made before.

## 0.11.0

### Added
- frpc registers tcp proxies besides the http ones: `<instance>.ssh` (port 22) and
  `<instance>.docker` (2376, dockerd's TLS) to the same port on frps, and
  `<instance>.tcp-<port>` for every port published on all interfaces, on its own
  number. With them everything into the sandbox can go through its tunnel, so the
  sandbox container needs no network shared with anything else. frps's own ports
  must then be out of the way of the published ones (Purgatorium uses 65000,
  65080 and 65075; `FRP_SERVER_PORT` names the first).

## 0.10.0

### Added
- The `-sysbox` image has `docker compose` and `docker buildx`, as `-dind` does: a stack
  can be brought up inside the sandbox (`docker compose up`), with `build:` too.

## 0.9.0

### Changed (breaking)
- Only the `p9m.subdomain` label names a container's proxy `<instance>-<subdomain>`;
  `p7y.subdomain` and `frpc.subdomain` are ignored (the container gets its generated name).
- foxglove is now the sandbox image of Purgatorium (p9m): images move to
  `ghcr.io/csakaszamok/foxglove:<version>-dind` / `-sysbox`. 0.7.0 and 0.8.0 stay at
  `ghcr.io/p7y-dev/foxglove`.

## 0.8.0

### Added
- `p7y.subdomain` label: names a container's proxy `<instance>-<subdomain>`, like
  `frpc.subdomain`, which keeps working as its older name. When a container has
  both, `p7y.subdomain` wins.

## 0.7.0

### Changed (breaking)
- Ports an inner container publishes on a loopback address (`-p 127.0.0.1:5678:5678`,
  `127.x.x.x`, `[::1]`) no longer get an frp proxy: they are private to the sandbox.
  Only ports published on all interfaces (`-p 5678:5678`, Docker's `HostIP` `""`,
  `0.0.0.0` or `::`) are exposed, with the same proxy names as before.
  A container whose ports are all on loopback gets no proxy, also with an
  `frpc.subdomain` label. Stacks that relied on `127.0.0.1:` links must publish
  on all interfaces instead.
- Images move to `ghcr.io/p7y-dev/foxglove:<version>-dind` / `-sysbox`, built by
  GitHub Actions on a `v*` tag. The old `csakaszamok/foxglove` images stay on
  Docker Hub; `upload-docker.sh` is deprecated.
- Licensed under Apache-2.0, with a NOTICE file; the names "Purgatory" and
  "p7y" are not licensed for use as the name of another product.

### Added
- Readiness marker proxy `<instance>.ready` (type `stcp`, random secret, not
  reachable). It is registered as soon as docker-gen's generated config is
  applied, also when no port is exposed, so a healthcheck can use
  `wget -qO- http://<frps>:7500/api/proxy/stcp | grep -q online` instead of
  waiting for an HTTP proxy that may never come.

### Known limitation
- docker-gen reports only the first host binding of each container port. A
  container port published both on loopback and on all interfaces
  (`-p 127.0.0.1:5680:80 -p 5681:80`) may get no proxy for the all-interface
  binding. Publish each container port one way only.

## 0.6.0

### Added
- Key-only root SSH: `sshd` on port 22, keys from `/etc/instance/authorized_keys`
  (re-read on every login), host keys persisted in `/etc/ssh/host-keys`.
