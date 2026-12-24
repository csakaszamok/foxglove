# foxglove

Docker image that automatically exposes every inner container's published ports as frp HTTP proxies. No configuration needed — just use `-p` when starting containers inside the environment.

## Variants

| Tag | Base | Isolation | Requirement | Use case |
|-----|------|-----------|-------------|----------|
| `0.17.0-sysbox` | `alpine:3.22` | [Sysbox runtime](https://github.com/nestybox/sysbox) | Sysbox installed on host | **Recommended for production** |
| `0.17.0-dind` | `docker:dind` | Docker-in-Docker | `--privileged` | Development, Windows, or hosts without Sysbox |
| `0.17.0-kata` | `docker:dind` | [Kata Containers](https://katacontainers.io/) guest (own kernel) | KVM and a `kata` runtime in Docker; see USAGE | Hosts that run Kata instead of Sysbox |
| `0.17.0-gvisor` | `docker:dind` | [gVisor](https://gvisor.dev/) (a kernel of its own in user space), amd64 and arm64 | a `gvisor` runtime in Docker, no KVM; see USAGE | Hosts without KVM that run gVisor instead of Sysbox |
| `0.17.0-sysbox-vm` | `debian:trixie-slim` | [Sysbox runtime](https://github.com/nestybox/sysbox), systemd, **no Docker** | Sysbox installed on host | p9m's VM sandboxes (`sysbox-vm` runtime); see USAGE |
| `0.17.0-qemu` | `alpine:3.22` (the `-kata` image as its guest) | QEMU/KVM guest in an unprivileged container | `--device /dev/kvm` only; see USAGE | Hosts with KVM but no Sysbox or Kata, including Docker Desktop on Windows |

**Sysbox is the recommended variant** — it runs without `--privileged`, which is safer for production environments. The `-kata` variant also runs without `--privileged` (in its own VM; needs KVM and Kata), and so does `-gvisor` (needs gVisor, no KVM). Use the `dind` variant on Windows or on Linux hosts where installing Sysbox is not an option.

## Quick Start

1. Create a file with your instance name (identifies this node in subdomains):
   ```sh
   echo "worker01" > ./instance-name
   ```

2. Run the container:

   **Sysbox (recommended):**
   ```sh
   docker run -d --runtime=sysbox-runc \
     -e FRP_SERVER_ADDR=frp.example.com \
     -e FRP_SERVER_PORT=7000 \
     -e FRP_TOKEN=your-secret-token \
     -e BASE_DOMAIN=example.com \
     -v $(pwd)/instance-name:/etc/instance/name:ro \
     ghcr.io/csakaszamok/foxglove:0.17.0-sysbox
   ```

   **DinD (development / Windows):**
   ```sh
   docker run -d --privileged \
     -e FRP_SERVER_ADDR=frp.example.com \
     -e FRP_SERVER_PORT=7000 \
     -e FRP_TOKEN=your-secret-token \
     -e BASE_DOMAIN=example.com \
     -v $(pwd)/instance-name:/etc/instance/name:ro \
     ghcr.io/csakaszamok/foxglove:0.17.0-dind
   ```

3. Start any container inside with a published port:
   ```sh
   docker exec <container> docker run -d -p 8080:80 nginx
   ```

   It becomes accessible immediately at:
   ```
   worker01-nginx-port8080.example.com
   ```

## URL Format

```
{instance-name}-{stack-name}-{container-name}-port{host-port}.{base-domain}
```

| Scenario | Example URL |
|---|---|
| Plain `docker run` | `worker01-nginx-port8080.example.com` |
| Docker Compose stack `myapp` | `worker01-myapp-nginx-port8080.example.com` |

Rules: non-alphanumeric characters in names are replaced with `-`, lowercased.

## Environment Variables

| Variable | Required | Description |
|---|---|---|
| `FRP_SERVER_ADDR` | yes | frp server hostname or IP |
| `FRP_SERVER_PORT` | yes | frp server port (typically `7000`) |
| `FRP_TOKEN` | yes | frp authentication token |
| `BASE_DOMAIN` | yes | base domain for generated subdomains |

## Instance Name File

Mount a plain text file containing the instance identifier as **read-only**:

```sh
-v /path/to/name-file:/etc/instance/name:ro
```

The file should contain a single word, e.g. `worker01`. Read-only prevents the container from modifying its own identity.

## How It Works

These programs run under [s6](https://skarnet.org/software/s6/), which starts one again when it ends (all variants but `-sysbox-vm`, where systemd does):

1. **dockerd** — the inner Docker daemon
2. **frpc** — frp client, connected to your frp server
3. **docker-gen** — watches the Docker socket; whenever a container with published ports starts or stops, regenerates `/etc/frpc/frpc.toml` and hot-reloads frpc via its admin API
4. **sshd** — SSH into the environment, with the keys in `/etc/instance/authorized_keys` only

frpc starts at once with the environment's own SSH and Docker, so SSH through frps works before the inner Docker is up.

Only ports published with `-p` on all interfaces (`-p 8080:80`, `-p 0.0.0.0:8080:80`) are exposed. Ports published on a loopback address (`-p 127.0.0.1:8080:80`, `-p [::1]:8080:80`) stay private to the environment and get no proxy. `EXPOSE`-only ports are ignored.

## Releases

Images are published to `ghcr.io/csakaszamok/foxglove:<version>-dind`, `:<version>-sysbox`, `:<version>-kata`, `:<version>-qemu`, `:<version>-sysbox-vm` and `:<version>-gvisor` (amd64 and arm64) by GitHub Actions ([`.github/workflows/release.yml`](.github/workflows/release.yml)) when a `v<version>` tag is pushed; the tag must match the `VERSION` file. Releases up to 0.8.0 remain at their old places: `ghcr.io/p7y-dev/foxglove` (0.7.0, 0.8.0) and Docker Hub `csakaszamok/foxglove` (older).

## License

[AGPL-3.0](LICENSE) (AGPL-3.0-only), with the additional terms in [NOTICE](NOTICE): a product built on foxglove says so in its docs, is marked as changed, and does not take the names "Purgatorium" or "p9m". Free to use, also commercially; changed it and people use it over the network? Then they get your changed source too. Versions up to 0.12.0 were released under Apache-2.0 and stay so. The third-party software in the images keeps its own license.
