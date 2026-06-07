# Dragonfly Environment Cookbook

Concrete, copy-pasteable commands to inspect a Dragonfly deployment in three common environments.
Open this file when you need to find components, check health, fetch logs, read config, or test ports
and connectivity for a specific deployment variant.

Each section separates READ-ONLY diagnostics (safe during an incident) from MUTATING actions
(restart, scale, delete, config edits, signals) which can change behavior and must be called out as
such. Resource names below (namespace `dragonfly-system`, container names, unit names) are realistic
defaults; anything flagged "confirm" is deployment-specific and you should verify it before relying on
it.

## Table of contents

- [Canonical ports and paths (quick reference)](#canonical-ports-and-paths-quick-reference)
- [Local setup (bring up a stack to test against)](#local-setup-bring-up-a-stack-to-test-against)
- [Kubernetes](#kubernetes)
  - [Find and list components](#k8s-find-and-list-components)
  - [Check status and health](#k8s-check-status-and-health)
  - [Fetch recent logs](#k8s-fetch-recent-logs)
  - [Open a shell and read config](#k8s-open-a-shell-and-read-config)
  - [Check listening ports and connectivity](#k8s-check-listening-ports-and-connectivity)
  - [Mutating actions (avoid during diagnosis)](#k8s-mutating-actions-avoid-during-diagnosis)
- [systemd / bare-metal](#systemd--bare-metal)
  - [Find and list components](#sd-find-and-list-components)
  - [Check status and health](#sd-check-status-and-health)
  - [Fetch recent logs](#sd-fetch-recent-logs)
  - [Read config](#sd-read-config)
  - [Check listening ports and connectivity](#sd-check-listening-ports-and-connectivity)
  - [Mutating actions (avoid during diagnosis)](#sd-mutating-actions-avoid-during-diagnosis)
- [Docker / Compose](#docker--compose)
  - [Find and list components](#dc-find-and-list-components)
  - [Check status and health](#dc-check-status-and-health)
  - [Fetch recent logs](#dc-fetch-recent-logs)
  - [Open a shell and read config](#dc-open-a-shell-and-read-config)
  - [Check listening ports and connectivity](#dc-check-listening-ports-and-connectivity)
  - [Mutating actions (avoid during diagnosis)](#dc-mutating-actions-avoid-during-diagnosis)

## Canonical ports and paths (quick reference)

Use these defaults when probing. Confirm against rendered config; operators can override any of them.

| Component | gRPC | REST / HTTP | Proxy | Metrics | Other |
|---|---|---|---|---|---|
| Manager | 65003 | `:8080` console + REST | — | `:8000` (off by default) | Redis-proxy `:65100` (opt-in) |
| Scheduler | 8002 | — | — | `:8000` (off by default) | advertise port 8002 |
| dfdaemon (peer) | UDS sock; upload 4000 | — | 4001 | 4002 | health 4003, stats 4004, storage 4005/4006 |
| Seed peer | UDS; upload 4000 | — | 4001 | 4002 | storage 4005/4006 |

dfdaemon control-plane UDS path: `/var/run/dragonfly/dfdaemon.sock`.

Manager and scheduler metrics default to `:8000` (separate from REST `:8080`) and are disabled in code by
default; Compose and Helm templates turn them on. A 404 or empty scrape on `:8000` usually means metrics
are disabled, not that the wrong port was used.

Standard Linux paths (from `pkg/dfpath`):

| Purpose | Path |
|---|---|
| Config dir | `/etc/dragonfly` (`manager.yaml`, `scheduler.yaml`, `dfdaemon.yaml`) |
| Log dir | `/var/log/dragonfly` (subdirs `/manager`, `/scheduler`, `/dfdaemon`, `/dfget`, `/dfcache`) |
| Cache dir | `/var/cache/dragonfly` (dynconfig) |
| Data / storage dir | `/var/lib/dragonfly` (dfdaemon `storage.dir`) |

The dfdaemon HTTP health endpoint is `GET /healthy` on port 4003. The Manager REST health endpoint is
`GET /healthy` on port 8080.

## Local setup (bring up a stack to test against)

When you need a real stack to reproduce a symptom or validate a fix (not a production incident), the
fastest path is the repo's Docker Compose stack at `deploy/docker-compose/`. It runs Manager,
Scheduler, a seed peer, a peer client, Redis, and MariaDB on one host. This is a single-host,
non-HA layout meant for testing only.

MUTATING: everything in this section starts containers and writes generated config; only run it on a
host you own, never against a live deployment.

### Bring it up

```bash
cd deploy/docker-compose
# IP must be an address the containers can reach the host services on.
# Linux: `hostname -i` works. macOS (no `hostname -i`): use the docker bridge gateway.
export IP=$(docker network inspect bridge -f '{{range .IPAM.Config}}{{.Gateway}}{{end}}')
./run.sh                       # renders config/*.yaml from template/*, then `docker compose up -d`
docker compose ps             # wait until all six services report (healthy)
```

`run.sh` writes `config/{manager,scheduler,client,seed-client}.yaml` (substituting `__IP__`) and the
mounts land under `deploy/docker-compose/log/<svc>/`. Both dirs are generated; do not commit them.

### Verify the stack with the skill's scripts

Once `docker compose ps` shows all six healthy, confirm reachability and collect a baseline:

```bash
scripts/check-connectivity.sh
scripts/collect-diagnostics.sh --env docker --output /tmp/df-diag
# real proxy path (returns HTTP 200 when P2P proxying works):
curl -s -o /dev/null -w '%{http_code}\n' -x 127.0.0.1:4001 http://example.com/
```

`check-connectivity.sh` should report Manager gRPC `:65003`, Manager REST `:8080`, and Scheduler gRPC
`:8002` reachable. Metrics `:8000` failing is expected (disabled by default in code). If you changed the
client's published ports, pass the matching `--dfdaemon-proxy-port` to the script.

### Tear it down

```bash
cd deploy/docker-compose
docker compose down            # MUTATING: stops and removes the stack
# the generated config/ and log/ dirs remain; delete them if you want a clean tree
```

## Kubernetes

Assumes the official Helm chart (`dragonflyoss/dragonfly`) in namespace `dragonfly-system`. Confirm the
namespace and release name for your deployment; both are configurable.

Typical workloads and labels:

- Manager: `Deployment` (often 3 replicas).
- Scheduler: `StatefulSet` (often 3 replicas).
- Seed client (seed peer): `StatefulSet` with `volumeClaimTemplates`.
- Client (node peer): `DaemonSet`, `hostNetwork: true`, optional `dfinit` init container.

Pod labels are typically `app: <release>-dragonfly` and `component: <manager|scheduler|seed-client|client>`.
Prefer `component=client` to select the node peer. The label `component=dfdaemon` appears only in chart
`NOTES.txt` and may be an alternate or older naming; confirm with `kubectl get pods --show-labels`.

### K8s find and list components

READ-ONLY.

```bash
kubectl get pods -n dragonfly-system -o wide
kubectl get pods -n dragonfly-system --show-labels
kubectl get pods -n dragonfly-system -l component=manager      # or scheduler|seed-client|client
kubectl get daemonset,statefulset,deployment,svc,endpoints -n dragonfly-system
helm list -n dragonfly-system
```

### K8s check status and health

READ-ONLY. `kubectl exec ... grpc_health_probe` is non-mutating; the probe binary ships in official images.

```bash
kubectl describe pod -n dragonfly-system <pod>                 # events, probe failures, restart count
helm get values <release> -n dragonfly-system                 # effective ports and addresses
kubectl exec -n dragonfly-system <manager-pod> \
  -- /bin/grpc_health_probe -addr=:65003
kubectl exec -n dragonfly-system <scheduler-pod> \
  -- /bin/grpc_health_probe -addr=:8002
kubectl exec -n dragonfly-system <client-pod> \
  -- /bin/grpc_health_probe -addr=unix:///var/run/dragonfly/dfdaemon.sock
kubectl exec -n dragonfly-system <client-pod> -- wget -qO- 127.0.0.1:4003/healthy   # dfdaemon HTTP
```

### K8s fetch recent logs

READ-ONLY. `--previous` reads the last terminated container, useful after a crash loop.

```bash
kubectl logs -n dragonfly-system <pod> --tail=200
kubectl logs -n dragonfly-system <pod> --tail=200 --previous       # prior crashed container
kubectl logs -n dragonfly-system -l component=scheduler --tail=100 --prefix
kubectl logs -n dragonfly-system <pod> -f                          # follow (Ctrl-C to stop)
kubectl exec -n dragonfly-system <client-pod> -- sh -c \
  'cat /var/log/dragonfly/dfdaemon/*.log'
```

### K8s open a shell and read config

READ-ONLY (reading rendered config and ConfigMaps does not change state). Config is rendered from a
ConfigMap into `/etc/dragonfly` inside each pod.

```bash
kubectl exec -it -n dragonfly-system <pod> -- /bin/sh           # interactive shell (diagnosis only)
kubectl exec -n dragonfly-system <client-pod> -- cat /etc/dragonfly/dfdaemon.yaml
kubectl exec -n dragonfly-system <manager-pod> -- cat /etc/dragonfly/manager.yaml
kubectl exec -n dragonfly-system <scheduler-pod> -- cat /etc/dragonfly/scheduler.yaml
kubectl get configmap -n dragonfly-system <configmap-name> -o yaml
```

### K8s check listening ports and connectivity

READ-ONLY. `port-forward` is read-only; it opens a local tunnel without mutating the cluster.

```bash
kubectl describe svc -n dragonfly-system <scheduler-svc>        # confirm gRPC 8002 mapping
kubectl get svc -n dragonfly-system -o wide                     # confirm ports for each service
kubectl port-forward -n dragonfly-system svc/<manager-svc> 8080:8080   # then: curl localhost:8080/healthy
kubectl exec -n dragonfly-system <client-pod> -- wget -qO- 127.0.0.1:4003/healthy
# cross-component reachability from inside a client pod:
kubectl exec -n dragonfly-system <client-pod> \
  -- /bin/grpc_health_probe -addr=<scheduler-svc>:8002
kubectl exec -n dragonfly-system <client-pod> \
  -- /bin/grpc_health_probe -addr=<manager-svc>:65003
# metrics (only if metrics.enable: true in values):
kubectl exec -n dragonfly-system <scheduler-pod> -- wget -qO- 127.0.0.1:8000/metrics | head
```

### K8s mutating actions (avoid during diagnosis)

The following CHANGE cluster state. Do not run them while only diagnosing; use them only as deliberate
remediation after you understand the failure.

```bash
kubectl rollout restart -n dragonfly-system deployment/<manager>   # MUTATING: restarts pods
kubectl rollout restart -n dragonfly-system statefulset/<scheduler> # MUTATING
kubectl scale -n dragonfly-system deployment/<manager> --replicas=<n>  # MUTATING
kubectl delete pod -n dragonfly-system <pod>                       # MUTATING: deletes the pod
kubectl edit configmap -n dragonfly-system <configmap-name>        # MUTATING: edits config
helm upgrade <release> dragonflyoss/dragonfly -n dragonfly-system  # MUTATING
helm rollback <release> -n dragonfly-system                        # MUTATING
helm uninstall <release> -n dragonfly-system                       # MUTATING: removes the release
```

## systemd / bare-metal

Server binaries from `make install-*` typically land at `/opt/dragonfly/bin/{manager,scheduler}`; the
client from RPM/DEB installs `/usr/bin/dfdaemon` plus `dfget`, `dfcache`, `dfctl` on `PATH`. Confirm actual
install locations on the host.

Only `dfdaemon.service` is a documented systemd unit (`/lib/systemd/system/dfdaemon.service`, running
`/usr/bin/dfdaemon --config /etc/dragonfly/dfdaemon.yaml --console`). Manager and scheduler unit names
(`manager.service`, `scheduler.service`) are plausible if packaged that way but are unverified: discover
them, do not assume.

### SD find and list components

READ-ONLY.

```bash
systemctl list-units --type=service | grep -Ei 'dfdaemon|scheduler|manager|dragonfly'
systemctl list-unit-files | grep -Ei 'dfdaemon|scheduler|manager|dragonfly'
ls -l /etc/dragonfly/
ps -ef | grep -E 'dfdaemon|scheduler|manager' | grep -v grep
which dfget dfcache dfctl dfdaemon manager scheduler 2>/dev/null
```

### SD check status and health

READ-ONLY. `grpc_health_probe` and `systemctl status` do not change state.

```bash
systemctl status dfdaemon
systemctl is-active dfdaemon
grpc_health_probe -addr=:65003                                  # Manager (confirm unit/host)
grpc_health_probe -addr=:8002                                   # Scheduler
grpc_health_probe -addr=unix:///var/run/dragonfly/dfdaemon.sock # dfdaemon control plane
curl -fsS http://127.0.0.1:4003/healthy && echo OK              # dfdaemon HTTP health
curl -fsS http://127.0.0.1:8080/healthy && echo OK              # Manager REST health
```

### SD fetch recent logs

READ-ONLY. Both journald and the on-disk log files are safe to read.

```bash
journalctl -u dfdaemon -n 200 --no-pager
journalctl -u dfdaemon -n 200 --no-pager --since "1 hour ago"
journalctl -u dfdaemon -f                                       # follow (Ctrl-C to stop)
ls -lt /var/log/dragonfly/dfdaemon/ /var/log/dragonfly/scheduler/ /var/log/dragonfly/manager/
tail -n 200 /var/log/dragonfly/dfdaemon/*.log                   # e.g. core.log
```

### SD read config

READ-ONLY. `systemctl cat` shows the unit plus any drop-ins; reading YAML does not change state.

```bash
cat /etc/dragonfly/manager.yaml
cat /etc/dragonfly/scheduler.yaml
cat /etc/dragonfly/dfdaemon.yaml
systemctl cat dfdaemon                                          # unit definition and drop-ins
```

### SD check listening ports and connectivity

READ-ONLY. `ss` and `curl`/`grpc_health_probe` against running services do not mutate them. A proxy GET
through `:4001` downloads a file but does not change Dragonfly's configuration.

```bash
ss -ltnp | grep -E ':65003|:8080|:8002|:8000|:4000|:4001|:4002|:4003|:4004'
ls -l /var/run/dragonfly/dfdaemon.sock
ss -lx | grep dfdaemon.sock                                     # confirm the UDS is listening
curl http://127.0.0.1:8080/healthy                              # Manager console / REST
curl -s http://127.0.0.1:8000/metrics | head                   # metrics, only if enabled
curl -v -x 127.0.0.1:4001 http://example.com/file.txt -o /tmp/f # proxy path test
```

### SD mutating actions (avoid during diagnosis)

These CHANGE service state or config. Note that `kill -s SIGUSR1 <pid>` toggles the log level; it is
confirmed for the Go server components (manager and scheduler), but whether the Rust dfdaemon honors
SIGUSR1 the same way is unverified, so do not rely on it for dfdaemon.

```bash
systemctl restart dfdaemon          # MUTATING: restarts the daemon
systemctl stop dfdaemon             # MUTATING
systemctl start dfdaemon            # MUTATING
systemctl reload dfdaemon           # MUTATING
systemctl enable dfdaemon           # MUTATING: changes boot behavior
kill -s SIGUSR1 <pid>               # MUTATING: live log-level toggle (Go server confirmed; dfdaemon UNVERIFIED)
# editing /etc/dragonfly/*.yaml      # MUTATING: changes effective config
```

## Docker / Compose

Assumes the repo's `deploy/docker-compose/` stack, brought up with `IP=<host ip> ./run.sh`, which renders
`config/*.yaml` from `template/*.template.yaml` and runs `docker compose up -d`. This is a single-host,
non-HA layout. Run all `docker compose` commands from inside `deploy/docker-compose/`.

Default container names, images, and host:container port mappings:

| container_name | image | host:container ports |
|---|---|---|
| `dragonfly-redis` | redis:6-alpine | 6379:6379 |
| `dragonfly-mysql` | mariadb:10.6 | 3306:3306 |
| `manager` | dragonflyoss/manager:latest | 65003:65003, 8080:8080 |
| `scheduler` | dragonflyoss/scheduler:latest | 8002:8002 |
| `seed-client` | dragonflyoss/client:latest | 4010:4010, 4011:4011, 4012:4012 |
| `client` | dragonflyoss/client:latest | 4000:4000, 4001:4001, 4002:4002 |

The seed-client host ports (4010/4011/4012) are a host-side remap only: inside the seed-client container the
dfdaemon still listens on 4000/4001/4002. Probe 4010/4011/4012 from the host, but probe 4000/4001/4002 when
running commands inside the container. Do not probe 4011/4012 inside the seed-client container.

Mounts: logs at `./log/<svc>:/var/log/dragonfly` (host-readable at
`deploy/docker-compose/log/{manager,scheduler,client,seed-client}/`); config at
`./config/<svc>.yaml:/etc/dragonfly/<...>.yaml:ro`.

### DC find and list components

READ-ONLY. `docker compose config` renders the effective compose file without starting anything.

```bash
docker compose ps                                   # STATUS column shows (healthy)/(unhealthy)
docker compose config                               # rendered ports, volumes, env
docker ps --filter name=manager --filter name=scheduler --filter name=client
```

### DC check status and health

READ-ONLY. The compose healthchecks already run `grpc_health_probe`; inspecting their result or invoking
the probe yourself does not mutate state.

```bash
docker inspect --format '{{.State.Health.Status}}' manager scheduler client seed-client
docker inspect --format '{{json .State.Health}}' client | python3 -m json.tool
docker exec manager   /bin/grpc_health_probe -addr=:65003
docker exec scheduler /bin/grpc_health_probe -addr=:8002
docker exec client    /bin/grpc_health_probe -addr=unix:///var/run/dragonfly/dfdaemon.sock
docker exec client    wget -qO- 127.0.0.1:4003/healthy          # dfdaemon HTTP health
```

Compose healthchecks in this stack: manager probes `:65003`, scheduler `:8002`, client and seed-client the
UDS `unix:///var/run/dragonfly/dfdaemon.sock`, redis `redis-cli -a dragonfly ping`, mysql
`mysqladmin ping -h localhost`.

### DC fetch recent logs

READ-ONLY. Both `docker compose logs` and the host-mounted log files are safe to read.

```bash
docker compose logs --tail=200                      # all services
docker compose logs --tail=200 -f scheduler         # follow one service (Ctrl-C to stop)
tail -n 200 deploy/docker-compose/log/scheduler/*/*.log
tail -n 200 deploy/docker-compose/log/client/*/*.log
```

### DC open a shell and read config

READ-ONLY (reading config inside the container or on the host mount does not change state).

```bash
docker exec -it client /bin/sh                      # interactive shell (diagnosis only)
docker exec client cat /etc/dragonfly/dfdaemon.yaml
cat deploy/docker-compose/config/client.yaml        # same file via host mount
cat deploy/docker-compose/config/manager.yaml
cat deploy/docker-compose/config/scheduler.yaml
```

### DC check listening ports and connectivity

READ-ONLY. `docker port`, `ss`/`netstat`, `curl`, and cross-container `grpc_health_probe` do not mutate
state. The proxy GET through `:4001` downloads a file but changes no configuration.

```bash
docker port manager                                 # confirm published ports
docker exec client ss -ltnp 2>/dev/null || docker exec client netstat -ltn
curl http://127.0.0.1:8080/healthy                  # Manager console / REST (host)
curl -v -x 127.0.0.1:4001 http://example.com/file.txt -o /tmp/f   # peer proxy via host port 4001
curl -s http://127.0.0.1:8000/metrics | head        # NOTE: only if metrics.enable: true
# cross-container reachability from the client container:
docker exec client /bin/grpc_health_probe -addr=scheduler:8002
docker exec client /bin/grpc_health_probe -addr=manager:65003
# backend dependency health:
docker exec dragonfly-redis redis-cli -a dragonfly ping
docker exec dragonfly-mysql mysqladmin ping -h localhost
```

### DC mutating actions (avoid during diagnosis)

These CHANGE container or stack state. `./run.sh` regenerates config and restarts the stack, so treat it
as mutating too.

```bash
docker compose restart <svc>        # MUTATING: restarts a service
docker compose stop <svc>           # MUTATING
docker compose up -d                # MUTATING: (re)creates containers
docker compose down                 # MUTATING: stops and removes the stack
docker rm -f <container>            # MUTATING: removes a container
docker restart <container>          # MUTATING
IP=<host ip> ./run.sh               # MUTATING: regenerates config and restarts the stack
```
