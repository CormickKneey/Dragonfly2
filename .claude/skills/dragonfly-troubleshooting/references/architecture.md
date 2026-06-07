# Dragonfly Architecture Reference

Dragonfly is a CNCF-graduated P2P file-distribution system whose control plane (Manager, Scheduler)
lives in the Go repo `d7y.io/dragonfly/v2` while the data plane (dfdaemon peer/seed peer and the
dfget/dfcache/dfctl CLIs) lives in the Rust repo `dragonflyoss/client`.

## Components

Ports and binaries (metrics default `:8000` for server components, disabled by default in code). Config
files live in `/etc/dragonfly/` and logs in `/var/log/dragonfly/<binary>/` (see Standard paths):

| Component | Binary / image | gRPC | REST/HTTP | Metrics / health |
|---|---|---|---|---|
| Manager | `manager` / `dragonflyoss/manager` | `:65003` | `:8080` console + REST | metrics `:8000` |
| Scheduler | `scheduler` / `dragonflyoss/scheduler` | `:8002` | — | metrics `:8000` |
| Seed Peer (dfdaemon) | `dfdaemon` / `dragonflyoss/client` | upload `:4000`; UDS | — | `:4002`; health `:4003` |
| Peer (dfdaemon) | `dfdaemon` / `dragonflyoss/client` | upload `:4000`; UDS | proxy `:4001` | `:4002`; health `:4003` |
| Client CLIs | `dfget`, `dfcache`, `dfctl`, `dfstore` | via local dfdaemon UDS | — | — |

Roles:

- Manager: cluster control plane. Stores config in a SQL database, serves the web console and REST API,
  and hands dynconfig to the scheduler and clients.
- Scheduler: builds the peer download graph, schedules pieces, and drives back-to-source. Registers with
  Manager and keeps alive every 5s.
- Seed Peer (dfdaemon with `seedPeer.enable: true`, `type: super`): a persistent first peer that fetches
  from origin and seeds content to ordinary peers.
- Peer (dfdaemon): node agent that downloads/uploads pieces P2P and exposes an HTTP/HTTPS plus
  registry-mirror proxy on `:4001`.
- Client CLIs: thin front ends that talk to the local dfdaemon over the download gRPC UDS
  (`/var/run/dragonfly/dfdaemon.sock`). `dfget` downloads, `dfcache` manages the persistent cache, and
  `dfctl` manages tasks and preheats; `dfctl ... preheat` targets the scheduler gRPC endpoint instead.

Notes on ports:

- The dfdaemon control plane is a Unix domain socket at `/var/run/dragonfly/dfdaemon.sock`; it also
  exposes stats `:4004`, storage TCP `:4005`, and QUIC `:4006`.
- Manager metrics (`:8000`) are separate from the REST/console port (`:8080`). Manager and scheduler
  metrics are `enable: false` by default in code; compose/helm templates turn them on, so a 404 on
  `/metrics` usually means metrics are disabled rather than misrouted.
- In docker-compose the seed-client publishes host ports `4010/4011/4012`, but inside the container
  dfdaemon still listens on `4000/4001/4002`. Probe the in-container ports, not the remapped host ports.
- `dfstore` is listed for completeness; confirm its availability against your client version, since the
  actively documented CLIs are `dfget`, `dfcache`, and `dfctl`.

## Data flow

```text
  Client (dfdaemon/dfget)
        │
        │  announce peer + request scheduling  (gRPC :8002)
        ▼
  Scheduler  ── register + KeepAlive (5s), gRPC :65003 ──►  Manager (console/REST :8080)
        ▲                                                        │
        │  dynconfig poll (refreshInterval 1m)  ◄────────────────┘
        │
  Client ── dynamic config / seed-peer registration ──►  Manager (:65003)
        │
        │  back-to-source on P2P miss / timeout (if enabled)
        ▼
  Seed Peer (dfdaemon, super)  ──►  Origin Server
   serves cached content P2P        (http/https, s3, gs, oss, obs, cos, hdfs, hf, modelscope)
```

- Client to Scheduler: announce peer (default `announceInterval` 300s) and request scheduling; falls
  back to origin on timeout when back-to-source is enabled.
- Scheduler to Manager: `UpdateScheduler` register plus `KeepAlive` every 5s; startup hard-fails if the
  announce fails. Scheduler also polls Manager for dynconfig (default `dynConfig.refreshInterval` 1m).
- Manager to its datastore: writes to a SQL database and Redis (both required by config validation).
- Scheduler to Redis: broker DB 1, backend DB 2.

## Standard paths

| Purpose | Path | Notes |
|---|---|---|
| Config dir | `/etc/dragonfly` | `manager.yaml`, `scheduler.yaml`, `dfdaemon.yaml` |
| Log dir (root) | `/var/log/dragonfly` | per-binary subdirs: `manager`, `scheduler`, `dfdaemon`, `dfget`, `dfcache` |
| Data / storage dir | `/var/lib/dragonfly` | dfdaemon `storage.dir`; scheduler `dataDir` default (see caution) |
| Cache / dynconfig dir | `/var/cache/dragonfly` | `DefaultCacheDir`, created `0700` |
| Plugin dir | `/usr/local/dragonfly/plugins` | server plugins; dfdaemon uses `/var/lib/dragonfly/plugins/dfdaemon/` |

`/var/lib/dragonfly` (data/storage) and `/var/cache/dragonfly` (cache/dynconfig) are distinct purposes;
do not conflate them. On macOS (test only) these live under `~/.dragonfly/{cache,config,logs,plugins}`.

Caution: the scheduler template ships a `server.dataDir` default of `/var/lib/dragonfly`, but the
scheduler `ServerConfig` struct does not expose a matching field in current source. Treat the scheduler
data dir as advisory and confirm it against your version before relying on it.

## External dependencies

- Manager requires a SQL database, one of MySQL, MariaDB, PostgreSQL, or PolarDB (MySQL/MariaDB default
  port 3306 with database `manager`; PostgreSQL default port 5432), and requires Redis.
- Scheduler requires Redis and requires Manager as its announce target.
- dfdaemon (peer and seed peer) requires a Scheduler; uses Manager for dynamic config; relies on a seed
  peer or origin server for back-to-source.

## Health-check and metrics endpoints

gRPC health (`grpc.health.v1`); `grpc_health_probe` is baked into the official images:

```bash
grpc_health_probe -addr=:65003                                   # Manager
grpc_health_probe -addr=:8002                                    # Scheduler
grpc_health_probe -addr=unix:///var/run/dragonfly/dfdaemon.sock  # dfdaemon control plane
```

REST / HTTP health:

```bash
curl -fsS http://<manager>:8080/healthy && echo OK     # Manager REST
curl -fsS http://127.0.0.1:4003/healthy && echo OK     # dfdaemon
```

Prometheus metrics (default `:8000` for Manager and Scheduler, disabled by default in code):

```bash
curl -s http://<manager>:8000/metrics   | head    # Manager
curl -s http://<scheduler>:8000/metrics | head    # Scheduler
curl -s http://127.0.0.1:4002/metrics   | head    # dfdaemon
```

Metrics use namespace `dragonfly` with subsystems `manager` and `scheduler` (for example
`dragonfly_scheduler_traffic{type="backtosource"}` and `dragonfly_scheduler_register_peer_total`).
