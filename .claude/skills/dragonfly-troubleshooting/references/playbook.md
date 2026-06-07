# Dragonfly Diagnostic Playbook

This is the symptom-driven core of the skill. Each entry maps an observed
symptom to ranked causes, exact read-only checks, and remediation steps.
Mutating actions are marked `[M]` — never run them during diagnosis without
confirming you understand the blast radius.

Conventions used throughout:

- Default ports: Manager gRPC `65003`, REST/console `:8080`, metrics `:8000`;
  Scheduler gRPC `8002`, metrics `:8000`; dfdaemon proxy `4001`, metrics
  `4002`, health `4003`, upload gRPC `4000`, control-plane UDS at
  `/var/run/dragonfly/dfdaemon.sock`.
- Default paths: config `/etc/dragonfly`, logs `/var/log/dragonfly`, cache
  `/var/cache/dragonfly`, data/storage `/var/lib/dragonfly`.
- Replace `<scheduler>`, `<manager>`, `<host>`, `<ID>`, etc. with real values.
- Items flagged "confirm against your version" are version-sensitive in the
  fact sheet — verify before acting.

## Table of contents

- [1. P2P download fails, slow, or falls back to source](#1-p2p-download-fails-slow-or-falls-back-to-source)
- [2. Back-to-source storm overloading the origin](#2-back-to-source-storm-overloading-the-origin)
- [3. Peer cannot register or connect to the scheduler](#3-peer-cannot-register-or-connect-to-the-scheduler)
- [4. Scheduler cannot reach the manager (or Redis broker)](#4-scheduler-cannot-reach-the-manager-or-redis-broker)
- [5. dfdaemon proxy not accelerating (regex / TLS / CA)](#5-dfdaemon-proxy-not-accelerating-regex--tls--ca)
- [6. Preheat job fails](#6-preheat-job-fails)
- [7. Persistent cache miss / low hit rate (dfcache)](#7-persistent-cache-miss--low-hit-rate-dfcache)
- [8. Manager console blank or Redis/DB connectivity](#8-manager-console-blank-or-redisdb-connectivity)
- [9. Client/CLI cannot connect to dfdaemon](#9-clientcli-cannot-connect-to-dfdaemon)
- [10. Disk full / GC stalls caching](#10-disk-full--gc-stalls-caching)

## 1. P2P download fails, slow, or falls back to source

### Symptoms (P2P download)

- `dfget` or the proxy is much slower than a direct pull from the origin.
- dfdaemon logs mention `back-to-source` / `backtosource`, or a stream error
  like `TokioStreamElapsed(Elapsed(()))`.
- Traffic bypasses peers and goes straight to the origin even though P2P is
  configured.

### Likely causes (P2P download)

1. The peer cannot reach the scheduler within the schedule timeout (default
   `scheduler.scheduleTimeout` `3h`), but a stream error short-circuits the
   wait and the client backs to source early.
2. Only one peer is warmed, or no seed peer holds the data, so there is no
   remote peer to serve pieces — the first puller always goes to source.
3. Stale or wrong scheduler IPs are cached on the client (from dynconfig), so
   scheduling never lands on a healthy scheduler.
4. Cache-hit-but-slow: the data is served from a peer but a disk or rate limit
   bottlenecks it — this is a throughput problem, not a routing problem.

### Checks (P2P download)

Why: first confirm whether the client even talked to a scheduler, then whether
the scheduler steered it to a peer versus the origin.

```bash
grep -iE "back-to-source|schedule|scheduler" \
  /var/log/dragonfly/dfdaemon/*.log
grpc_health_probe -addr=<scheduler>:8002        # scheduler gRPC reachable?
```

Why: the scheduler metrics tell you the ratio of origin pulls to peer pulls.
A high `backtosource` share means peers were not used. Metrics default to
`:8000` and are disabled by default in code, so a 404 means metrics are off,
not that traffic is zero.

```bash
curl -s http://<scheduler>:8000/metrics | grep -E \
  'dragonfly_scheduler_traffic|download_peer_back_to_source_started_total'
curl -s http://<scheduler>:8000/metrics | grep -E \
  'register_peer_total|register_peer_failure_total'
```

Why: if routing is fine, the limiter and piece-concurrency settings explain a
slow-but-working transfer. There is no `--rate-limit` flag on `dfget`; limits
live only in `dfdaemon.yaml`.

```bash
grep -niE 'rateLimit|concurrentPieceCount|pieceTimeout' \
  /etc/dragonfly/dfdaemon.yaml
```

### Remediation (P2P download)

- `[M]` Preheat to seed at least one peer before fan-out (see section 6).
- `[M]` Raise `scheduler.scheduleTimeout` and/or `download.pieceTimeout` in the
  relevant config if the timeout is firing prematurely.
- `[M]` Pin `host.schedulerClusterID` (default `1`) so the peer joins the right
  cluster.
- `[M]` Raise `download.concurrentPieceCount` (source shows default `10`; some
  deployments use `16` — confirm against your version) and/or
  `download.rateLimit` / `upload.rateLimit` for throughput.
- Ensure the storage dir (`/var/lib/dragonfly`) is on a fast disk.

## 2. Back-to-source storm overloading the origin

### Symptoms (back-to-source storm)

- Distributing one large file to many nodes triggers a flood of simultaneous
  origin fetches, spiking origin CPU/bandwidth.

### Likely causes (back-to-source storm)

1. `scheduler.backToSourceCount` (default `200`) is too high; it caps the
   concurrent back-to-source peers per task, so a high value lets many nodes
   hit the origin at once.
2. Clients proactively back to source on scheduler timeout, independent of
   scheduler policy — so even a low scheduler cap will not stop client-driven
   origin pulls.
3. The wrong key is being tuned. The effective client control is
   `proxy.disableBackToSource` (YAML field `disable_back_to_source`), not
   `scheduler.enableBackToSource`. The exact YAML path has drifted across
   versions (also seen as `schedule.disableAutoBackSource`) — confirm against
   your exact client version before editing.

### Checks (back-to-source storm)

Why: read the configured cap, then correlate the rate of back-to-source starts
with origin request rate to confirm the storm is Dragonfly-driven.

```bash
grep -niE 'backToSourceCount' /etc/dragonfly/scheduler.yaml
curl -s http://<scheduler>:8000/metrics | grep -E \
  'download_peer_back_to_source_started_total'
grep -iE 'back-to-source' /var/log/dragonfly/scheduler/*.log
```

### Remediation (back-to-source storm)

- `[M]` Lower `scheduler.backToSourceCount` to apply back-pressure (fewer peers
  allowed to fetch origin concurrently).
- `[M]` Set the client back-to-source disable key
  (`proxy.disableBackToSource: true`, field `disable_back_to_source`) or run
  `dfget --disable-back-to-source` — confirm the exact key for your version.
- `[M]` Enable at least one seed peer so the origin is read once, then peers
  serve each other.
- Note: per the fact sheet, no single config fully disables scheduler-policy
  back-to-source (low-confidence, may differ in newer releases). Combine a low
  `backToSourceCount` with the client disable key.

## 3. Peer cannot register or connect to the scheduler

### Symptoms (peer registration)

- dfdaemon loops on `announce host to <ip>:8002` and never registers.
- Logs show `resolve addresses error seed peer not found`.
- The console lists peers but the task list stays empty.

### Likely causes (peer registration)

1. Scheduler gRPC `:8002` is unreachable (firewall, NetworkPolicy, or an
   unhealthy scheduler).
2. Wrong `server.advertiseIP` / `server.advertisePort` (default `8002`) so
   peers receive an unroutable address.
3. `host.schedulerClusterID` mismatch (default `1`) — the peer announces to a
   cluster it is not a member of.
4. Version skew — upgrade scheduler and manager before the client.
5. Stale scheduler IPs from cached dynconfig (refreshed every
   `dynConfig.refreshInterval`, default `1m`).

### Checks (peer registration)

Why: prove reachability first, then read both sides of the announce/register
exchange to see where it breaks.

```bash
grpc_health_probe -addr=<scheduler>:8002
grep -iE 'announce host|register|resolve addresses' \
  /var/log/dragonfly/dfdaemon/*.log
grep -iE 'register|RegisterPeerTask|host' \
  /var/log/dragonfly/scheduler/*.log
```

Why: registration failure metrics confirm the scheduler is rejecting peers;
comparing versions catches skew that logs may not name directly.

```bash
curl -s http://<scheduler>:8000/metrics | grep -E \
  'register_peer_total|register_peer_failure_total'
dfget --version          # compare against scheduler/manager image tags
```

### Remediation (peer registration)

- `[M]` Set a routable `server.advertiseIP` in `scheduler.yaml`.
- `[M]` Align `host.schedulerClusterID` on the client with the scheduler's
  cluster.
- `[M]` Upgrade scheduler and manager to a version greater than or equal to the
  client.
- `[M]` Delete stale schedulers in the console, or lower
  `dynConfig.refreshInterval` so cached IPs refresh sooner.

## 4. Scheduler cannot reach the manager (or Redis broker)

### Symptoms (scheduler to manager)

- Scheduler fails to start or announce; it is not visible in the console.
- Logs show a broker error like
  `Broker failed with error: ERR AUTH ... called without any password
  configured`.

### Likely causes (scheduler to manager)

1. `manager.addr` is wrong or unreachable. It must be `http://<manager>:65003`;
   the scheduler sends `UpdateScheduler` plus `KeepAlive` every `5s` and
   hard-fails startup if the announce fails.
2. Redis broker/backend auth or mode mismatch. Scheduler uses broker DB `1`
   and backend DB `2`. A Sentinel setup with the password set on the master but
   not the sentinel causes the AUTH failure above. Redis Cluster mode has
   historically broken client/seed paths — prefer Sentinel.
3. Manager is down or its database is not migrated (see section 8).

### Checks (scheduler to manager)

Why: confirm the manager endpoint is alive, then read the scheduler log for the
specific manager/redis/broker error, then test Redis directly.

```bash
grpc_health_probe -addr=<manager>:65003
grep -niE 'manager|announce|keepalive|broker|redis' \
  /var/log/dragonfly/scheduler/*.log
redis-cli -h <host> -p 6379 -a <pwd> ping
```

Why: for Sentinel, verify the sentinel can resolve the master and that the
scheduler config points at the right addresses and credentials.

```bash
redis-cli -h <sentinel> -p 26379 \
  sentinel get-master-addr-by-name <name>
grep -niE 'manager:|addr:|redis|password|masterName' \
  /etc/dragonfly/scheduler.yaml
```

### Remediation (scheduler to manager)

- `[M]` Fix `manager.addr` to `http://<manager>:65003`.
- `[M]` Align the Sentinel server and sentinel passwords, and use Sentinel
  rather than Cluster mode.
- `[M]` If Redis is external, set its address explicitly in the helm values.

## 5. dfdaemon proxy not accelerating (regex / TLS / CA)

### Symptoms (proxy acceleration)

- `crictl` / `nerdctl` pull logs show
  `proxy HTTPS request directly to remote server` (no P2P), or
  `failed to serve connection ...: invalid HTTP method parsed`.
- The storage dir stays empty after a pull.

### Likely causes (proxy acceleration)

1. The runtime sends raw HTTPS/CONNECT the proxy cannot parse. It should be
   configured as an HTTP registry mirror pointing at `:4001`, not as a raw
   HTTPS endpoint (or the client version has a parsing bug).
2. `proxy.rules[].regex` does not match the URL, so the request passes through
   to the origin directly. This is the most common "not accelerating" cause.
   The per-rule default regex is `.*`, but `proxy.rules` itself defaults to
   unset — whether an unset rule means full bypass or an implicit `.*` match is
   low-confidence; confirm against your version.
3. `registryMirror.addr` or the `X-Dragonfly-Registry` header points at the
   wrong upstream.
4. A self-signed registry cert is untrusted (needs `registryMirror.cert`), or
   the proxy MITM CA is not trusted (`proxy.server.caCert` / `caKey` plus
   OS trust). With empty `caCert`/`caKey` the proxy self-signs and the client
   must use `--insecure`.
5. Leftover injected proxy config remains after an uninstall.

### Checks (proxy acceleration)

Why: the log lines name the exact failure mode; an empty data dir confirms
nothing was cached; the isolation test separates a daemon problem from a
proxy/regex problem.

```bash
pat='failed to serve connection|invalid HTTP method'
pat="$pat|proxy HTTPS request directly|registry_mirror"
pat="$pat|x-dragonfly-registry"
grep -iE "$pat" /var/log/dragonfly/dfdaemon/*.log
ls -la /var/lib/dragonfly/                 # empty after pull = not cached
```

Why: if `dfget` works but the proxy does not, the daemon and P2P path are
healthy and the fault is in the proxy/regex/mirror layer. The response headers
prove whether traffic was intercepted.

```bash
dfget --header='Authorization: Basic <auth>' \
  https://<reg>/v2/<repo>/manifests/<tag> -O /tmp/m
curl -v -x 127.0.0.1:4001 http://example.com/file.txt -o /tmp/f \
  2>&1 | grep -i x-dragonfly
```

Why: presence of any `X-Dragonfly-*` header (e.g. `X-Dragonfly-Task-ID`) means
the request went through P2P. None means the URL matched no rule and was passed
through. Forcing P2P isolates the regex as the culprit.

```bash
curl -v -x 127.0.0.1:4001 -H 'X-Dragonfly-Use-P2P: true' \
  http://example.com/file.txt -o /tmp/f 2>&1 | grep -i x-dragonfly
```

### Remediation (proxy acceleration)

- `[M]` Use the latest Rust client image (fixes parsing bugs).
- `[M]` Add a matching `proxy.rules` regex (plus `useTLS` / `redirect` as
  needed) and configure the runtime as an HTTP mirror to `:4001`.
- `[M]` Set `registryMirror.cert` for a self-signed registry, or
  `proxy.server.caCert` / `caKey` plus OS trust for transparent HTTPS MITM.
- `[M]` Remove leftover injected proxy config on uninstall.

## 6. Preheat job fails

### Symptoms (preheat)

- Preheat returns null or an error. Logs show `x509: certificate signed by
  unknown authority`, `unauthorized`,
  `rpc error: code = Unimplemented desc = unknown service
  dfdaemon.v2.DfdaemonUpload`, `oss need object_storage parameter`, or
  `error decoding response body`.

### Likely causes (preheat)

1. The origin TLS cert is not trusted by the manager/scheduler. Note the
   historical `AutoIssueCert` bug that surfaces when `caCert` is set.
2. Missing registry auth — `--username` / `--password` not supplied.
3. Version skew — a seed peer too old to expose `DfdaemonUpload` produces the
   `Unimplemented` error.
4. Object-storage or HDFS params are not forwarded by the scheduler's
   `PreheatFile` path.
5. Multi-arch or large image index versus manifest decode errors.
6. Preheat "succeeds" but the cache is empty because the seed never actually
   held the data.

### Checks (preheat)

Why: the log greps map each error string to a cause; reproducing with `dfctl`
gives a controlled, repeatable failure; the `curl` from the manager proves
TLS/auth to the registry; the seed data dir confirms whether anything cached.

```bash
grep -iE 'preheat|x509|unauthorized|Unimplemented|object_storage|decoding response' \
  /var/log/dragonfly/manager/*.log /var/log/dragonfly/scheduler/*.log
dfctl task preheat oci://docker.io/library/nginx:latest \
  --scheduler-endpoint http://<scheduler>:8002 \
  --username <U> --password <P>
curl -v https://<registry>/v2/             # run from the manager pod/host
ls -la /var/lib/dragonfly/                 # on the seed peer
```

### Remediation (preheat)

- `[M]` Trust the registry CA on both manager and scheduler (beware the
  `AutoIssueCert` interaction when `caCert` is set).
- `[M]` Supply `--username` / `--password` for registry auth.
- `[M]` Upgrade the seed dfdaemon to fix `Unimplemented DfdaemonUpload`.
- `[M]` Pass `object_storage` / `hdfs` params with the fixed version.

## 7. Persistent cache miss / low hit rate (dfcache)

### Symptoms (persistent cache)

- `dfcache export` or `dfcache stat` reports NotFound.
- `dfcache import` fails with `status: NotFound, message: "persistent cache
  peer {xxxx} not found"`.
- Hit rate is poor even for repeated content.

### Likely causes (persistent cache)

1. Persistent-cache peer Redis keys expire too fast. The fact sheet flags a
   suspected Lua `ARGV` mis-order bug producing a tiny TTL (low-confidence;
   confirm against your scheduler version).
2. Cross-disk import — the root dir is on a different mount than the source, so
   the hardlink/copy path misbehaves.
3. Replica count or TTL set too low.
4. Task-ID instability: the same content produces different IDs (e.g. Nydus, or
   a `dfget`-versus-proxy mismatch), so lookups miss.
5. Persistent pieces were not fully downloaded.

### Checks (persistent cache)

Why: list and stat the task first; the single Redis TTL probe is the
smoking-gun for the suspected bug (a single-digit TTL is abnormal); logs and
metrics confirm whether announce/stat operations are failing.

```bash
dfctl persistent-cache-task ls
dfcache stat <ID>
key="scheduler:scheduler-clusters:1:persistent-cache-hosts:{<host>}"
key="$key:persistent-cache-peers-for-persistent-cache-task"
redis-cli TTL "$key"
```

Why: a single-digit TTL above points at the expiry bug; the metrics show
whether peers are announcing and being found.

```bash
grep -iE 'persistent.?cache|not found|NotFound' \
  /var/log/dragonfly/scheduler/*.log /var/log/dragonfly/dfdaemon/*.log
curl -s http://<scheduler>:8000/metrics | grep -E \
  'announce_persistent_cache_peer_total|stat_persistent_cache_peer_total'
```

### Remediation (persistent cache)

- `[M]` Upgrade the scheduler past the Lua TTL fix (confirm the fix is in your
  target version, since the root cause is low-confidence).
- `[M]` Re-import with more replicas and a longer TTL, e.g.
  `dfcache import --persistent-replica-count 3 --ttl 2h <PATH>` (TTL must be
  within `[1m, 7d]`).
- `[M]` Stabilize task IDs: use `--content-for-calculating-task-id`, or proxy
  `enableTaskIDBasedBlobDigest` plus `rules[].filteredQueryParams`.
- Keep the root dir on the same disk as the content.

## 8. Manager console blank or Redis/DB connectivity

### Symptoms (manager console / DB)

- The console at `:8080` is blank, or the manager will not start.
- Logs show `redis requires parameter addrs`, `type "longtext" does not
  exist`, `column "proxy_port" ... contains null values`, or `cache miss
  because of cache: key is missing`.

### Likely causes (manager console / DB)

1. The console is version-bound to the manager image — an old image renders a
   blank console and cannot be pinned independently.
2. DB migration failures on upgrade. With Postgres, GORM may emit MySQL-only
   `longtext` or `NOT NULL` additions on populated tables; auto-migrate runs
   when `database.<driver>.migrate: true`.
3. Redis misconfig — `redis requires parameter addrs` means
   `database.redis.addrs` is empty (legacy `host`/`port` are deprecated).
4. `cache miss because of cache` is a benign warning.
5. An ingress/TLS layer in front of the console is misrouting `:8080`.

### Checks (manager console / DB)

Why: probe the gRPC port to confirm the process is up, then test the REST/static
path separately from the API path (a blank page with a healthy API points at
the console-version issue), then read migration/redis log lines.

```bash
grpc_health_probe -addr=<manager>:65003
curl -v http://<manager>:8080/                 # static console
curl -v http://<manager>:8080/healthy && echo OK
grep -niE 'migrat|longtext|proxy_port|SQLSTATE|redis|addrs|cache miss|console' \
  /var/log/dragonfly/manager/*.log
```

Why: confirm the backing stores are reachable and the schema exists; check the
running image tag to catch a stale console.

```bash
redis-cli -h <host> -p 6379 -a <pwd> ping
mysql -h <host> -P 3306 -u <user> -p          # database name: manager
kubectl get deploy -n dragonfly-system -o jsonpath='{..image}'
```

For Postgres, connect with `psql -h <host> -p 5432 -U <user> -d manager`.

### Remediation (manager console / DB)

- `[M]` Upgrade the manager image and chart together (fixes the blank console).
- `[M]` For Postgres migration failures, upgrade to a fixed release or migrate
  manually; back up the DB before setting `migrate: true`.
- `[M]` Set `database.redis.addrs: ["host:6379"]` (plus `masterName`,
  `sentinelUsername`, `sentinelPassword` for Sentinel).
- `[M]` Verify the ingress host and TLS routes target port `8080`.

## 9. Client/CLI cannot connect to dfdaemon

### Symptoms (CLI to dfdaemon)

- Any CLI (`dfget` / `dfcache` / `dfctl`) prints `Connect Dfdaemon Failed!`
  with `please check the unix socket <path>` and exits `1`.

### Likely causes (CLI to dfdaemon)

1. The dfdaemon is not running.
2. Wrong `-e` / `--endpoint`, or a custom `download.server.socketPath` the CLI
   was not told about.
3. Socket permissions block the CLI.

### Checks (CLI to dfdaemon)

Why: confirm the socket exists and is being listened on, health-probe the
control plane, then confirm the daemon process/container is up.

```bash
ls -l /var/run/dragonfly/dfdaemon.sock
ss -lx | grep dfdaemon.sock
grpc_health_probe -addr=unix:///var/run/dragonfly/dfdaemon.sock
systemctl status dfdaemon          # or: docker compose ps
```

### Remediation (CLI to dfdaemon)

- `[M]` Start the dfdaemon.
- Pass the correct endpoint, e.g. `-e /custom/path/dfdaemon.sock`, if a custom
  `download.server.socketPath` is configured.

## 10. Disk full / GC stalls caching

### Symptoms (disk / GC)

- New caching stalls; GC churns; old tasks are evicted aggressively.

### Likely causes (disk / GC)

1. dfdaemon `gc.policy.diskHighThresholdPercent` (default `90`) is reached, so
   GC kicks in and caching may stall until usage drops below
   `diskLowThresholdPercent` (default `70`).
2. Task TTL (default `720h`) combined with high churn evicts data sooner than
   expected.

### Checks (disk / GC)

Why: confirm the storage mount is actually full, inspect what is stored, then
read the GC log lines to confirm the threshold trigger.

```bash
df -h /var/lib/dragonfly
ls -la /var/lib/dragonfly/
grep -iE 'gc|disk|threshold|evict' /var/log/dragonfly/dfdaemon/*.log
```

### Remediation (disk / GC)

- `[M]` Free disk space, or move `storage.dir` to a larger volume.
- `[M]` Tune the GC thresholds (`diskHighThresholdPercent` /
  `diskLowThresholdPercent`) and `gc.policy.taskTTL`.
