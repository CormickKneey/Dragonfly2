# Dragonfly Command Reference (Diagnosis)

Read-only and diagnostic command reference for Dragonfly troubleshooting. Open this file when you need exact
client CLI syntax, key flags, server-side version/health checks, or metrics-scrape commands.

Every command here is oriented toward diagnosis. Mutating actions (writes, restarts, config edits) are called out
explicitly and should be avoided while diagnosing unless the user asks for a fix.

## Table of Contents

- [Conventions](#conventions)
- [Log Locations and the --console Flag](#log-locations-and-the---console-flag)
- [dfget](#dfget)
- [dfcache](#dfcache)
- [dfctl](#dfctl)
- [dfdaemon](#dfdaemon)
- [Server-Side Commands (Manager and Scheduler)](#server-side-commands-manager-and-scheduler)
- [Health Probes (grpc_health_probe)](#health-probes-grpc_health_probe)
- [Metrics](#metrics)

## Conventions

The four client CLIs (`dfget`, `dfcache`, `dfctl task ls`/`rm`, plus `dfctl` listing commands) talk to the local
`dfdaemon` over the download gRPC Unix Domain Socket (UDS). The default endpoint is
`/var/run/dragonfly/dfdaemon.sock`. The daemon must be running; the CLIs health-check it first. A missing or
unhealthy socket yields `Connect Dfdaemon Failed!` plus `exit 1`. The exception is `dfctl task preheat`, which
talks to the scheduler gRPC endpoint instead.

Shared flags on all four CLIs:

| Flag | Purpose | Default |
|---|---|---|
| `-e, --endpoint <PATH>` | dfdaemon download UDS | `/var/run/dragonfly/dfdaemon.sock` |
| `-l, --log-level <LEVEL>` | `trace`, `debug`, `info`, `warn`, `error` | `info` |
| `--console` | tee logs to stdout/terminal | `false` (CLIs) |
| `-V, --version` | print version | — |

## Log Locations and the --console Flag

Linux log root is `/var/log/dragonfly`, with per-binary subdirectories: `/dfdaemon`, `/dfget`, `/dfcache`,
`/scheduler`, `/manager`. On macOS (test only) logs live under `~/.dragonfly/logs`.

The `--console` flag (or `console: true` in config) tees logs to stdout. Note the defaults differ: `dfdaemon`
defaults `--console` to `true`, while the CLIs default it to `false`. For interactive diagnosis, add `--console -l
debug` to a CLI so you see structured output directly in the terminal instead of digging through log files.

```bash
# Inspect rotated log files (read-only)
ls -lt /var/log/dragonfly/dfdaemon/
tail -n 200 /var/log/dragonfly/dfdaemon/*.log
grep -iE "back-to-source|schedule|scheduler" /var/log/dragonfly/dfdaemon/*.log
```

A live log-level toggle exists via `kill -s SIGUSR1 <pid>`, but this is MUTATING and confirmed only for the Go
server components (manager/scheduler). Whether the Rust `dfdaemon` honors `SIGUSR1` the same way is unverified —
confirm against your exact client version before relying on it, and prefer `--console -l debug` for diagnosis.

## dfget

Purpose: download (and upload) files over the Dragonfly P2P network via the local dfdaemon. Supports many origin
schemes: `http/https`, `s3://`, `gs://`, `abs://`, `oss://`, `obs://`, `cos://`, `hdfs://`, `hf://`,
`modelscope://` (and `.../datasets/...` variants).

Subcommands: none. `dfget` takes a single positional `<URL>`; the canonical form is `dfget -O <OUTPUT> <URL>`.

Key flags:

| Flag | Purpose | Default |
|---|---|---|
| `-O, --output <PATH>` | output path | required |
| `--transfer-from-dfdaemon` | true streams content over UDS to `-O`; false downloads then hardlink/copy | `false` |
| `--overwrite` | overwrite existing output (else error); excl. with `--force-hard-link=true` | `false` |
| `--force-hard-link` | output must hardlink or fail (no copy fallback) | `false` |
| `--content-for-calculating-task-id <STR>` | derive task ID from this string instead of URL | unset |
| `-r, --recursive` | whole-directory recursive download | `false` |
| `--timeout <DUR>` | per-file timeout | `2h` |
| `--digest <algo:hex>` | integrity verify: `sha256` / `sha512` / `crc32` | unset |
| `--piece-length <SIZE>` | human-readable, must be >= 4mib; different value yields different task | auto |
| `--header <K: V>` | request header (repeatable) | none |
| `--include-files <GLOB>` | recursive filter (no `..`, `.`, leading `/`) | none |
| `--disable-back-to-source` | no origin fallback on P2P failure (env `DFGET_DISABLE_BACK_TO_SOURCE`) | `false` |
| `--max-files <N>` | recursive cap; exceeding yields `MaxDownloadFilesExceeded` | `100` |
| `--max-concurrent-requests <N>` | recursive concurrency | `5` |

Object-storage and auth flags also have env equivalents, for example `--storage-access-key-id`
(`DFGET_STORAGE_ACCESS_KEY_ID`), `--storage-access-key-secret`, `--storage-endpoint`, `--storage-region`,
`--storage-insecure-skip-verify`; plus provider-specific `--hf-token`/`--hf-revision` and
`--ms-token`/`--ms-revision`.

Note: there is no `--rate-limit` or bandwidth flag on `dfget`. Bandwidth limiting lives in `dfdaemon.yaml`
(`download.rateLimit` / `upload.rateLimit`), not on the CLI.

Troubleshooting examples:

```bash
# Stream content over the UDS (useful inside containers) and force debug output to the terminal
dfget --transfer-from-dfdaemon --console -l debug https://<host>/<path> -O /tmp/file.txt

# Isolate proxy-vs-daemon: hit a registry manifest directly through dfget (not the proxy)
dfget --header='Authorization: Basic <auth>' \
  https://<registry>/v2/<repo>/manifests/<tag> -O /tmp/manifest

# Verify integrity end-to-end to rule out corruption on the P2P path
dfget https://<host>/file -O /tmp/file --digest sha256:<hex>
```

Common exit strings (all `exit 1`): `Validating Failed!` (bad args: output exists without `--overwrite`, output
not a dir for a directory URL, piece < 4mib, bad glob); `Connect Dfdaemon Failed!` (check the dfdaemon unix
socket path); `Downloading Failed!` with `Bad Status Code:` (origin/back-to-source error).

## dfcache

Purpose: import, export, and stat files in the Dragonfly persistent P2P cache. The default task ID is the SHA256
of the file content.

Subcommands in current source: `import`, `export`, `stat`. An older `delete` subcommand is not present in the
current `dfcache` source — treat it as removed and confirm against your client version; persistent-cache deletion
may instead be via `dfctl persistent-cache-task rm` (existence of `rm` is unverified).

Key flags by subcommand:

- `import`: `--persistent-replica-count <N>` (default 2), `--ttl <DUR>` (default `1h`, min `1m`, max `7d`),
  `--content-for-calculating-task-id <KEY>` (skip SHA256 for large files), `--piece-length` (>= 4mib),
  `--application`, `--tag`, `--timeout` (`30m`).
- `export`: `<ID>` plus `-O/--output` (required), `--transfer-from-dfdaemon`, `--overwrite` (excl. with
  `--force-hard-link=true`), `--force-hard-link`, `--digest <algo:hex>`, `--timeout` (`2h`).
- `stat`: `<ID>` only (plus the shared `-e` / `-l` / `--console`).

Troubleshooting examples:

```bash
# Check whether a task is actually present in the persistent cache (read-only)
dfcache stat <ID>

# Export over the UDS (containers) so the daemon streams content to the output path
dfcache export --transfer-from-dfdaemon <ID> -O /tmp/file.txt

# Reproduce an import with debug output, a stable task ID, and explicit TTL/replicas
dfcache import --console -l debug --content-for-calculating-task-id <KEY> \
  --persistent-replica-count 3 --ttl 2h <PATH>
```

Common failures: `exit 1`; `NotFound` (`persistent cache peer {xxxx} not found`) on import/lookup; TTL outside
`[1m, 7d]`; piece length below 4mib.

## dfctl

Purpose: manage local-storage tasks and trigger preheats. Command groups: `task`, `persistent-task`,
`persistent-cache-task`.

Subcommands:

- `dfctl task ls` — list local tasks (read-only, via UDS).
- `dfctl task rm <ID>` — delete a local task (MUTATING; avoid during diagnosis).
- `dfctl task preheat <URL>` — trigger a preheat via the scheduler gRPC endpoint.
- `dfctl persistent-task ls` — list persistent tasks (docs show only `ls`).
- `dfctl persistent-cache-task ls` — list persistent-cache tasks (docs show only `ls`).

Whether `rm` or other subcommands exist for `persistent-task` / `persistent-cache-task` is unverified — confirm
against your client version before assuming.

Key flags:

- `task ls` / `task rm`: `-e/--endpoint` (UDS; override if you set a custom `download.server.socketPath`),
  `-l/--log-level`, `--console`.
- `task preheat`: positional URL (`oci://` images or `http(s)://` files); `--scheduler-endpoint` (required, gRPC,
  for example `http://127.0.0.1:8002`, env `DFCTL_TASK_PREHEAT_SCHEDULER_ENDPOINT`); `--username` / `--password`
  (registry auth); `--scope` (`all_seed_peers` default, `single_seed_peer`, `all_peers`); `--ip` (explicit peer
  IPs, highest priority); `--count` (1-200); `--percentage`; `--platform` (for example `linux/amd64`);
  `--piece-length`; `--tag` / `--application`; `--enable-task-id-based-blob-digest` (default true).

Troubleshooting examples:

```bash
# List what the local daemon currently holds (confirm a task actually landed)
dfctl task ls

# Reproduce a preheat against the scheduler with registry auth to surface the real error
dfctl task preheat oci://docker.io/library/nginx:latest \
  --scheduler-endpoint http://scheduler-service:8002 --username <U> --password <P>

# Inspect the persistent-cache task list when hit rate is low
dfctl persistent-cache-task ls
```

## dfdaemon

Purpose: the P2P peer/seed-peer daemon and HTTP/HTTPS proxy. It hosts the download control plane (UDS), upload
gRPC (4000), proxy (4001), metrics (4002), health (4003), stats (4004), and storage ports (tcp 4005 / quic 4006).

Subcommands: none in the diagnostic path; `dfdaemon` runs as a long-lived service. For diagnosis you generally
read its config, logs, and health/metrics endpoints rather than invoke it directly. Starting or restarting it is
MUTATING.

Key CLI flags:

| Flag | Purpose | Default |
|---|---|---|
| `-c, --config <PATH>` | config file | `/etc/dragonfly/dfdaemon.yaml` |
| `-l, --log-level <LEVEL>` | log level | `info` |
| `--log-dir <PATH>` | log directory | `/var/log/dragonfly/dfdaemon/` |
| `--log-max-files <N>` | rotated log files to keep | `6` |
| `--console` | tee logs to stdout | `true` |
| `-V, --version` | print version | — |

Proxy behavior to keep in mind while diagnosing "proxy not accelerating": each `proxy.rules[]` entry has a
`regex` (default `.*`), `useTLS` (default false), and `redirect`. A URL that does not match any rule is passed
through to origin (the number one cause of no acceleration). The header `X-Dragonfly-Use-P2P: true` forces P2P
regardless of regex — a useful read-only test. The registry mirror defaults to `proxy.registryMirror.addr =
https://index.docker.io`, and `X-Dragonfly-Registry` overrides the upstream per request.

Troubleshooting examples:

```bash
# Confirm the proxy is listening and that intercepted traffic carries X-Dragonfly-* headers
ss -ltnp | grep 4001
curl -v -x 127.0.0.1:4001 http://example.com/file.txt -o /tmp/f 2>&1 | grep -i x-dragonfly

# Force P2P to prove a regex rule (not P2P itself) is the problem
curl -v -x 127.0.0.1:4001 -H 'X-Dragonfly-Use-P2P: true' \
  http://example.com/file.txt -o /tmp/f 2>&1 | grep -i x-dragonfly

# Read the effective config and recent logs (read-only)
cat /etc/dragonfly/dfdaemon.yaml
tail -n 200 /var/log/dragonfly/dfdaemon/*.log
```

Response headers on intercepted traffic indicate P2P involvement: `X-Dragonfly-Task-ID` (present means it went
through P2P), `X-Dragonfly-Server-IP` (which peer served), and `X-Dragonfly-Error-Type`
(`backend` / `proxy` / `dfdaemon`). No `X-Dragonfly-*` headers means the URL did not match any rule (passthrough).

## Server-Side Commands (Manager and Scheduler)

The Manager and Scheduler are the Go server components. Binaries install to `/opt/dragonfly/bin/{manager,scheduler}`
on bare metal, or run as `dragonflyoss/manager` / `dragonflyoss/scheduler` containers. Config files are
`/etc/dragonfly/manager.yaml` and `/etc/dragonfly/scheduler.yaml`.

Use the built-in `version` and `--help` subcommands to pin versions (version skew is a frequent root cause) and to
discover available flags without changing anything. These are read-only.

```bash
# Print version to check for skew between manager, scheduler, and client
manager version
scheduler version

# Discover flags and config options without mutating anything
manager --help
scheduler --help
```

In Kubernetes or Docker, run the same commands inside the pod/container (read-only):

```bash
kubectl exec -n dragonfly-system <manager-pod>   -- manager version
kubectl exec -n dragonfly-system <scheduler-pod> -- scheduler version
docker exec manager   manager --help
docker exec scheduler scheduler --help
```

The bare-metal systemd unit for the daemon is `dfdaemon.service`. Manager/scheduler unit names are not documented
and may not exist as units — discover them rather than assume:

```bash
systemctl list-units --type=service | grep -Ei 'dfdaemon|scheduler|manager|dragonfly'
journalctl -u dfdaemon -n 200 --no-pager
ls -lt /var/log/dragonfly/{manager,scheduler}/
```

## Health Probes (grpc_health_probe)

`grpc_health_probe` is baked into the official images and implements the standard `grpc.health.v1` service. Use it
to confirm a component's gRPC endpoint is up. These probes are read-only.

```bash
grpc_health_probe -addr=:65003                                   # Manager gRPC
grpc_health_probe -addr=:8002                                    # Scheduler gRPC
grpc_health_probe -addr=unix:///var/run/dragonfly/dfdaemon.sock  # dfdaemon control plane
```

Run them inside the relevant pod or container when probing from outside is not possible:

```bash
kubectl exec -n dragonfly-system <manager-pod>   -- /bin/grpc_health_probe -addr=:65003
kubectl exec -n dragonfly-system <scheduler-pod> -- /bin/grpc_health_probe -addr=:8002
docker exec client /bin/grpc_health_probe -addr=unix:///var/run/dragonfly/dfdaemon.sock

# Cross-container reachability (does the client actually reach the scheduler/manager?)
docker exec client /bin/grpc_health_probe -addr=scheduler:8002
docker exec client /bin/grpc_health_probe -addr=manager:65003
```

REST/HTTP health endpoints (also read-only):

```bash
curl -fsS http://<manager>:8080/healthy && echo OK   # Manager REST health
curl -fsS http://127.0.0.1:4003/healthy && echo OK   # dfdaemon HTTP health
```

## Metrics

Manager and scheduler Prometheus metrics default to `:8000` at path `/metrics` — separate from the manager REST
port `:8080`. They are disabled by default in code (`Enable: false`); the docker-compose and Helm templates set
`metrics.enable: true`. So a 404 or empty scrape almost always means metrics are disabled, not that the component
is broken. The dfdaemon exposes metrics on `:4002`.

```bash
curl -s http://<manager>:8000/metrics   | head    # Manager metrics
curl -s http://<scheduler>:8000/metrics | head    # Scheduler metrics
curl -s http://127.0.0.1:4002/metrics   | head    # dfdaemon metrics
```

The metric namespace is `dragonfly`, with subsystems `manager` and `scheduler`. Useful scheduler metrics (prefix
`dragonfly_scheduler_`) for download/back-to-source diagnosis:

- `traffic{type="backtosource"}` vs `traffic{type="remotepeer"}` — how much was served by origin vs peers.
- `download_peer_back_to_source_started_total` (and the `_started_failure_total` / `_finished_failure_total`
  variants) — back-to-source volume and failures.
- `register_peer_total` / `register_peer_failure_total` — peer registration success vs failure.
- `announce_persistent_cache_peer_total` / `stat_persistent_cache_peer_total` (with `_failure_total` variants) —
  persistent-cache health.
