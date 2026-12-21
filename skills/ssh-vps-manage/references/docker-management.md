# Docker Management

Manage Docker containers, images, volumes, networks, and Compose stacks using standard Docker CLI commands. No additional dependencies beyond Docker itself.

## When to Use

- Run, stop, restart, remove, or inspect containers
- Build, pull, push, tag, or clean up Docker images
- Work with Docker Compose (multi-service stacks)
- Manage volumes or networks
- Debug a crashing container or analyze logs
- Check Docker disk usage or free up space
- Review or optimize a Dockerfile

## Prerequisites

- Docker Engine installed and running
- User added to the `docker` group (or use `sudo`)
- Docker Compose v2 (included with modern Docker installations)

Quick check:

```bash
docker --version && docker compose version
```

## Install / repair on Debian / Ubuntu

```bash
curl -fsSL https://get.docker.com -o /tmp/get-docker.sh && sh /tmp/get-docker.sh
systemctl enable --now docker
docker --version && docker compose version
```

- 官方脚本会补全缺失依赖、添加 Docker apt 源，重跑也能修复半装状态。
- 检查 daemon：`systemctl is-active docker`；未运行时看 `journalctl -u docker -n 50 --no-pager`。
- 常用快查：`docker ps -a`、`docker logs --tail 60 NAME`、`docker restart NAME`。

## Quick Reference

| Task | Command |
|------|---------|
| Run container (background) | `docker run -d --name NAME IMAGE` |
| Stop + remove | `docker stop NAME && docker rm NAME` |
| View logs (follow) | `docker logs --tail 50 -f NAME` |
| Shell into container | `docker exec -it NAME /bin/sh` |
| List all containers | `docker ps -a` |
| Build image | `docker build -t TAG .` |
| Compose up | `docker compose up -d` |
| Compose down | `docker compose down` |
| Disk usage | `docker system df` |
| Cleanup dangling | `docker image prune && docker container prune` |

## Procedure

### 1. Identify the domain

Figure out which area the request falls into:

- **Container lifecycle** → run, stop, start, restart, rm, pause/unpause
- **Container interaction** → exec, cp, logs, inspect, stats
- **Image management** → build, pull, push, tag, rmi, save/load
- **Docker Compose** → up, down, ps, logs, exec, build, config
- **Volumes & networks** → create, inspect, rm, prune, connect
- **Troubleshooting** → log analysis, exit codes, resource issues

### 2. Container operations

**Run a new container:**

```bash
# Detached service with port mapping
docker run -d --name web -p 8080:80 nginx

# With environment variables
docker run -d -e POSTGRES_PASSWORD=secret -e POSTGRES_DB=mydb --name db postgres:16

# With persistent data (named volume)
docker run -d -v pgdata:/var/lib/postgresql/data --name db postgres:16

# For development (bind mount source code)
docker run -d -v $(pwd)/src:/app/src -p 3000:3000 --name dev my-app

# Interactive debugging (auto-remove on exit)
docker run -it --rm ubuntu:22.04 /bin/bash

# With resource limits and restart policy
docker run -d --memory=512m --cpus=1.5 --restart=unless-stopped --name app my-app
```

Key flags: `-d` detached, `-it` interactive+tty, `--rm` auto-remove, `-p` port (host:container), `-e` env var, `-v` volume, `--name` name, `--restart` restart policy.

**Manage running containers:**

```bash
docker ps                        # running containers
docker ps -a                     # all (including stopped)
docker stop NAME                 # graceful stop
docker start NAME                # start stopped container
docker restart NAME              # stop + start
docker rm NAME                   # remove stopped container
docker rm -f NAME                # force remove running container
docker container prune           # remove ALL stopped containers
```

**Interact with containers:**

```bash
docker exec -it NAME /bin/sh          # shell access (use /bin/bash if available)
docker exec NAME env                   # view environment variables
docker exec -u root NAME apt update    # run as specific user
docker logs --tail 100 -f NAME         # follow last 100 lines
docker logs --since 2h NAME            # logs from last 2 hours
docker cp NAME:/path/file ./local      # copy file from container
docker cp ./file NAME:/path/           # copy file to container
docker inspect NAME                    # full container details (JSON)
docker stats --no-stream               # resource usage snapshot
docker top NAME                        # running processes
```

### 3. Image management

```bash
# Build
docker build -t my-app:latest .
docker build -t my-app:prod -f Dockerfile.prod .
docker build --no-cache -t my-app .              # clean rebuild
DOCKER_BUILDKIT=1 docker build -t my-app .       # faster with BuildKit

# Pull and push
docker pull node:20-alpine
docker login ghcr.io
docker tag my-app:latest registry/my-app:v1.0
docker push registry/my-app:v1.0

# Inspect
docker images                          # list local images
docker history IMAGE                   # see layers
docker inspect IMAGE                   # full details

# Cleanup
docker image prune                     # remove dangling (untagged) images
docker image prune -a                  # remove ALL unused images (careful!)
docker image prune -a --filter "until=168h"   # unused images older than 7 days
```

### 4. Docker Compose

```bash
# Start/stop
docker compose up -d                   # start all services detached
docker compose up -d --build           # rebuild images before starting
docker compose down                    # stop and remove containers
docker compose down -v                 # also remove volumes (DESTROYS DATA)

# Monitoring
docker compose ps                      # list services
docker compose logs -f api             # follow logs for specific service
docker compose logs --tail 50          # last 50 lines all services

# Interaction
docker compose exec api /bin/sh        # shell into running service
docker compose run --rm api npm test   # one-off command (new container)
docker compose restart api             # restart specific service

# Validation
docker compose config                  # validate and view resolved config
```

**Minimal compose.yml example:**

```yaml
services:
  api:
    build: .
    ports:
      - "3000:3000"
    environment:
      # Password comes from the POSTGRES_PASSWORD secret, not the URL
      - DATABASE_URL=postgres://mydb_user@db:5432/mydb
    depends_on:
      db:
        condition: service_healthy

  db:
    image: postgres:16-alpine
    environment:
      POSTGRES_USER: user
      POSTGRES_PASSWORD: pass
      POSTGRES_DB: mydb
    volumes:
      - pgdata:/var/lib/postgresql/data
    healthcheck:
      test: ["CMD-SHELL", "pg_isready -U user"]
      interval: 10s
      timeout: 5s
      retries: 5

volumes:
  pgdata:
```

### 5. Volumes and networks

```bash
# Volumes
docker volume ls                       # list volumes
docker volume create mydata            # create named volume
docker volume inspect mydata           # details (mount point, etc.)
docker volume rm mydata                # remove (fails if in use)
docker volume prune                    # remove unused volumes

# Networks
docker network ls                      # list networks
docker network create mynet            # create bridge network
docker network inspect mynet           # details (connected containers)
docker network connect mynet NAME      # attach container to network
docker network disconnect mynet NAME   # detach container
docker network rm mynet                # remove network
docker network prune                   # remove unused networks
```

**Container → container connectivity** (a DB/IDE/worker in one container reaching a
service in another):

```bash
# Which network(s) and IPs each container is on
docker inspect NAME --format '{{range $k,$v := .NetworkSettings.Networks}}{{$k}}={{$v.IPAddress}} {{end}}'

# Can the client resolve the target by container name? (user-defined networks have embedded DNS)
docker exec CLIENT getent hosts TARGET

# Raw TCP check without any client binary in the image
docker exec CLIENT bash -c "timeout 3 bash -c 'echo > /dev/tcp/TARGET/3306' && echo 可达 || echo 不可达"
```

Rules that prevent the whole class of failure:

- **Host `127.0.0.1` means the client container itself.** A target published as
  `-p 127.0.0.1:3306:3306` is reachable from the host loopback only — no other container can
  use it, and `172.17.0.1`/bridge-gateway tricks do not help because the published port was
  never bound there. Give the client the **target's container name** (resolved by Docker DNS on
  a shared user-defined network) or its bridge IP from `docker network inspect`.
- **`docker run --rm IMAGE client 127.0.0.1:PORT` from the host fails for the same reason** —
  the throwaway container has its own loopback. Add `--network host` when you genuinely want
  host-loopback semantics for a one-off probe.
- Container names survive recreation, bridge IPs do not — prefer the name in anything the user
  will keep (a DB-IDE connection, an app config).
- Keep the published port loopback-only (`127.0.0.1:HOSTPORT:CONTAINERPORT`) and put the real
  access control in front of the client (reverse proxy + auth), not in the DB port.

**Leftover `<project>_default` network after a compose project is removed.** `docker rm` deletes
containers only; compose-created networks stay, and other stacks commonly join them as
`external`. Then `docker network rm` fails with `has active endpoints`, and the next `up` of the
referencing stack fails because an external network is missing. Clean up in this order, and never
delete a network that a live compose file still expects:

```bash
docker network inspect <proj>_default --format '{{len .Containers}} containers'  # who is attached
cp /opt/other/docker-compose.yml /opt/other/docker-compose.yml.bak
grep -n 'external' -A2 /opt/other/docker-compose.yml        # external: true = a reference, not owned
# remove that entry from services.<svc>.networks AND the matching networks: block
docker compose -f /opt/other/docker-compose.yml config -q   # must pass before touching the network
docker network disconnect <proj>_default <container>
docker network rm <proj>_default
```

A network the same compose file *defines* (no `external: true`) is owned by it — `docker compose
down` removes it, so do not hand-edit that one.

### 6. Disk usage and cleanup

Always start with a diagnostic before cleaning:

```bash
# Check what's using space
docker system df                       # summary
docker system df -v                    # detailed breakdown

# Targeted cleanup (safe)
docker container prune                 # stopped containers
docker image prune                     # dangling images
docker volume prune                    # unused volumes
docker network prune                   # unused networks

# Aggressive cleanup (confirm with user first!)
docker system prune                    # containers + images + networks
docker system prune -a                 # also unused images
docker system prune -a --volumes       # EVERYTHING — named volumes too
```

**Warning:** Never run `docker system prune -a --volumes` without confirming with the user. This removes named volumes with potentially important data.

## Read an image's facts before recommending or adopting it

Variant tags (`:slim`, `:latest`, `-cuda`) change **what is installed**, not just the size, and the registry knows the answer without a pull. `docker manifest inspect` prints a multi-arch blob that is unreadable in practice; use `scripts/image-facts.py` (anonymous pull token → image index → platform manifest → config blob) to get the three facts that change a deployment decision:

```bash
python3 scripts/image-facts.py ghcr.io/vectorize-io/hindsight:1.2.1-slim
# compressed: 524 MB (20 layers) | exposed: 8888/tcp, 9999/tcp
```

- **Compressed size** — settles "is this variant actually lighter" without pulling either image.
- **ExposedPorts** — tells you whether the variant still ships the second service (a web UI, a control plane) or is API-only.
- **Baked ENV** — shows the defaults the container starts with, including `ENABLE_*` switches that decide whether a published port ever listens.

Then read the Dockerfile the tag is built from before promising a feature works in that image. Build args (`INCLUDE_LOCAL_MODELS=true/false`) and package extras decide which runtimes exist; a variant that omits one fails at **startup**, not at config time — so a config that validates on paper proves nothing. Verify by starting the container, not by reading the docs table.

### Host-fit pre-flight (before answering "can this run here")

Registry facts and the vendor's RAM table answer a different question than "will it run on this box". Probe the host in one batch, then map the image's stated requirements onto what it returns:

```bash
uname -m; nproc; free -h                  # arch + cores + real headroom (not total)
df -h / /var/lib/docker                   # full ~9 GB vs slim ~0.5 GB matters only when free is tight
docker version --format '{{.Server.Version}}'
ss -ltnp | grep -E ':(8888|9999)\b'       # every port the tag exposes
```

- **Pick the host port from `ss`, not from the docs.** On a long-lived host the image's default port is often already owned by an unrelated stack (Jupyter habitually holds 8888). Decide the mapping — usually `-p 127.0.0.1:18888:8888` — before writing the run command, and keep it loopback-only until a proxy fronts it.
- **A `slim`/`minimal` tag is a promise to supply what was removed.** Convert the tag into a checklist of external services, then verify each against the host. Whether slim is usable is decided by the host's providers, never by image size.
- **An exported key is not a working credential.** Probe with the cheapest real call (`curl` one short embedding or chat completion) before planning around it — a 401 turns "just configure it" into a dead end, and finding it after the pull wastes the pull.
- **An OpenAI-compatible gateway is not automatically an embedding/rerank provider.** `curl -s /v1/models | jq -r '.data[].id'` and look for `embed|rerank`; chat-only routers expose neither and their model list is short enough to read outright.
- **Separate hard dependencies from ones with a fallback.** Read the provider list for that stage before declaring a variant unusable: a stage with a no-model option (a pure algorithm such as rank fusion) lets the container start degraded; a stage with no such option is mandatory and must be supplied before first start. State which case you are in rather than a bare yes/no.

## Pitfalls

| Problem | Cause | Fix |
|---------|-------|-----|
| Container exits immediately | Main process finished or crashed | Check `docker logs NAME`, try `docker run -it --entrypoint /bin/sh IMAGE` |
| "port is already allocated" | Another process using that port | Check `ss -ltnp` **before** choosing the mapping — the image's default port is frequently taken; then `docker ps` / `lsof -i :PORT` to identify the squatter and remap to a free host port |
| "no space left on device" | Docker disk full | `docker system df` then targeted prune |
| Can't connect to container | App binds to 127.0.0.1 inside container | App must bind to `0.0.0.0`, check `-p` mapping |
| Permission denied on volume | UID/GID mismatch host vs container | Use `--user $(id -u):$(id -g)` or fix permissions |
| Compose services can't reach each other | Wrong network or service name | Services use service name as hostname, check `docker compose config` |
| `docker network rm` says "has active endpoints" after the project's containers are gone | another compose stack joins that network as `external` | strip the `external` reference from that stack's compose, `docker compose config -q`, then `disconnect` + `network rm` |
| Container can't reach another container's published port | Client used `127.0.0.1` (its own loopback), or the port is published to host `127.0.0.1` only | Use the target's container name / bridge IP; verify with `docker exec CLIENT getent hosts TARGET` |
| DB client in a container fails auth against MySQL 8.4+ | `mysql_native_password` was removed; only `caching_sha2_password` remains | Upgrade the client driver, or connect with a client that supports it — do not try to downgrade the plugin |
| Build cache not working | Layer order wrong in Dockerfile | Put rarely-changing layers first (deps before source code) |
| Image too large | No multi-stage build, no .dockerignore | Use multi-stage builds, add `.dockerignore` |
| Image starts then dies with an import/module error for a runtime you configured | The variant/tag was built without that extra (`INCLUDE_LOCAL_MODELS=false`, no `local-onnx`, etc.) | Check the build args and the image's config blob first (`scripts/image-facts.py`); use the variant that installs the runtime or build a custom image — do not debug it as a config problem |

## Verification

After any Docker operation, verify the result:

- **Container started?** → `docker ps` (check status is "Up")
- **Logs clean?** → `docker logs --tail 20 NAME` (no errors)
- **Port accessible?** → `curl -s http://localhost:PORT` or `docker port NAME`
- **Image built?** → `docker images | grep TAG`
- **Compose stack healthy?** → `docker compose ps` (all services "running" or "healthy")
- **Disk freed?** → `docker system df` (compare before/after)

## Dockerfile Optimization Tips

When reviewing or creating a Dockerfile, suggest these improvements:

1. **Multi-stage builds** — separate build environment from runtime to reduce final image size
2. **Layer ordering** — put dependencies before source code so changes don't invalidate cached layers
3. **Combine RUN commands** — fewer layers, smaller image
4. **Use .dockerignore** — exclude `node_modules`, `.git`, `__pycache__`, etc.
5. **Pin base image versions** — `node:20-alpine` not `node:latest`
6. **Run as non-root** — add `USER` instruction for security
7. **Use slim/alpine bases** — `python:3.12-slim` not `python:3.12`
