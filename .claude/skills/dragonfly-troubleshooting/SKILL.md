---
name: dragonfly-troubleshooting
description: >-
  Diagnose Dragonfly CNCF P2P file-distribution problems end to end: dfget/dfcache download failures
  and unexpected back-to-source, dfdaemon HTTP/HTTPS proxy not accelerating image pulls, peers that
  cannot register or connect to the scheduler, scheduler<->manager and scheduler<->Redis-broker
  breakage, preheat and persistent-cache misses, and manager/scheduler/seed-peer/Redis/DB health.
  Reach for this skill whenever someone mentions "dragonfly", "dfget", "dfcache", "dfctl", "dfdaemon",
  "scheduler", "seed peer", "manager console", "back to source", "preheat", "persistent cache", or
  reports "p2p download slow", "p2p download failed", "registry pull not using p2p", "Connect Dfdaemon
  Failed", "peer cannot register", or "preheat returns null". Use it even for vague "Dragonfly is slow
  / broken" reports — it routes the symptom to the right component, port, and playbook entry. Works
  across Kubernetes (helm), systemd/bare-metal, and Docker / docker-compose deployments; default to
  read-only checks first.
license: Apache-2.0
compatibility: >-
  Needs at least one of kubectl (helm), systemctl, or docker/docker-compose on PATH to reach the
  deployment, plus network access to the cluster (gRPC/REST/metrics ports) and read access to
  /etc/dragonfly and /var/log/dragonfly (or their mounts). grpc_health_probe and curl help but are
  optional.
metadata:
  author: Dragonfly Authors
  version: "1.0"
---

# Dragonfly Troubleshooting

Use this skill to diagnose and triage Dragonfly P2P distribution failures methodically instead of
guessing. Dragonfly spans two repos and several components, so the same user-visible symptom ("slow
pull") can originate in the client proxy, the scheduler, the manager, Redis, or the origin. The goal
here is to localize the failure to one component and layer, gather read-only evidence, then match a
playbook entry before changing anything.

## When to use this skill

Reach for it when you see any of these:

- A download is slow, fails, or silently goes "back to source" instead of using peers.
- `dfget` / `dfcache` / `dfctl` print `Connect Dfdaemon Failed!`, `Validating Failed!`, or
  `Downloading Failed!`.
- Container image pulls (`crictl`/`nerdctl`/`docker`) are not accelerated by the dfdaemon proxy.
- Peers loop on `announce host to <ip>:8002` and never register with the scheduler.
- The scheduler cannot reach the manager or the Redis broker, or is missing from the console.
- Preheat jobs return null/error, or persistent-cache `export`/`stat` report NotFound.
- The manager web console (`:8080`) is blank, or DB/Redis errors appear at startup.

Prefer read-only checks during diagnosis. Mutating actions (restart, scale, config edits,
`kill -SIGUSR1`, `helm upgrade`) are flagged `[M]` in the playbook — propose them, do not run them
blindly.

## Diagnostic workflow

Follow these five steps in order. Each step narrows scope so the fix is targeted, not speculative.

1. Triage the symptom. Capture the exact error string, which CLI/component emitted it, and what the
   user expected. Distinguish "failed" from "slow" from "wrong path" (e.g. back-to-source) — they
   route differently.
2. Identify the component and layer. Map the symptom to manager, scheduler, peer/seed dfdaemon,
   Redis, or DB, and to a layer (config, network/port, dependency, data). Use the quick map below and
   `references/architecture.md` for the data flow.
3. Gather evidence (read-only). Run the diagnostics scripts (see below), then health-probe the
   suspected component, read its logs under `/var/log/dragonfly/<binary>/`, and confirm its config in
   `/etc/dragonfly/<component>.yaml`. Check metrics on `:8000` (server) or `:4002` (dfdaemon).
4. Match a playbook entry. Take the symptom plus evidence into `references/playbook.md` and find the
   closest section (§1–§10). Confirm the listed causes against your evidence before acting.
5. Remediate or escalate. Apply the playbook fix in the deployment-appropriate way
   (`references/environments.md`), re-probe to confirm, and if it persists or matches a low-confidence
   item, escalate with the reporting checklist below.

## Symptom -> where to look

Use this table to jump straight to a component and a playbook section. Open
`references/playbook.md` for the full cause/check/fix detail.

| Symptom | Likely component | Playbook |
|---|---|---|
| Download slow / unexpected back-to-source | peer dfdaemon + scheduler | §1 |
| Origin hammered by many simultaneous fetches | scheduler + clients | §2 |
| Peer never registers; `announce host` loop | peer dfdaemon + scheduler | §3 |
| Scheduler can't reach manager / Redis broker AUTH error | scheduler + manager + Redis | §4 |
| Image pull not accelerated; proxy passthrough | peer dfdaemon proxy | §5 |
| Preheat returns null/error | manager + scheduler + seed peer | §6 |
| `dfcache` NotFound / low cache hit rate | scheduler persistent-cache + dfdaemon | §7 |
| Manager console blank / DB / Redis errors | manager + DB + Redis | §8 |
| Any CLI: `Connect Dfdaemon Failed!` | local dfdaemon (UDS) | §9 |
| Caching stalls; aggressive GC | peer dfdaemon disk/GC | §10 |

## Component and port quick map

One-line reference; see `references/architecture.md` for the full table, paths, and data flow.

- Manager: gRPC `:65003`, REST/console `:8080`, metrics `:8000` (off by default in code).
- Scheduler: gRPC + advertise `:8002`, metrics `:8000` (off by default in code).
- Peer / seed dfdaemon: control plane over UDS `/var/run/dragonfly/dfdaemon.sock`, upload gRPC `:4000`,
  HTTP/HTTPS proxy `:4001`, metrics `:4002`, health `:4003` (`GET /healthy`).
- Dependencies: manager needs a SQL DB (MySQL/MariaDB `:3306` or PostgreSQL `:5432`) and Redis
  (`:6379`); scheduler needs Redis (broker DB 1 / backend DB 2) and the manager.

Note: in docker-compose the seed-client republishes host ports as `4010/4011/4012`, but inside the
container it still listens on `4000/4001/4002` — probe the in-container ports.

## Gather diagnostics

Two read-only helper scripts live under `scripts/`. Run the relevant one first; they auto-detect
Kubernetes, systemd, or Docker and only read (no restarts, no edits).

```bash
scripts/collect-diagnostics.sh    # inventory: pods/units/containers, versions, rendered config,
                                  # recent logs, listening ports, health-probe results
scripts/check-connectivity.sh     # reachability: gRPC health on :65003/:8002, Manager REST /healthy
                                  # on :8080, and the dfdaemon proxy on :4001 (override hosts/ports via flags)
```

`collect-diagnostics.sh` gives you the lay of the land (what is running, on which ports, and what the
logs say). `check-connectivity.sh` tells you which hops in `client -> scheduler -> manager` are
actually reachable (Manager gRPC/REST, Scheduler gRPC, and the dfdaemon proxy). If a script cannot
find a tool (e.g. no `grpc_health_probe`), it reports that and continues. Treat their output as
evidence for step 3, not as a fix.

## Reference files

Open these as needed; they hold the detail kept out of this entry point.

- `references/architecture.md` — components, ports, paths, data flow, and dependencies. Open it in
  step 2 to confirm which component owns a symptom and what it depends on.
- `references/commands.md` — full dfget/dfcache/dfctl/dfdaemon flags, error strings, proxy rules, and
  metric names. Open it to build a reproduction command or decode an error/metric.
- `references/environments.md` — Kubernetes, systemd, and Docker recipes for listing, health, logs,
  config, and connectivity, with the mutating actions to avoid. Open it in steps 3 and 5 to translate
  a check or fix to the actual deployment.
- `references/playbook.md` — the symptom-by-symptom failure playbook (§1–§10) with causes, checks,
  and `[M]`-flagged fixes. Open it in step 4 for every diagnosis.

## Escalation and issue reporting

If the playbook fix does not resolve it, or the symptom matches a low-confidence item flagged in the
references (verify before asserting), escalate. When filing a GitHub issue
(`dragonflyoss/dragonfly` for manager/scheduler, `dragonflyoss/client` for dfdaemon/CLIs), attach:

- Component versions: image tags or `dfget --version` / `dfdaemon --version` for client, plus
  manager/scheduler image tags, and the helm chart version if applicable.
- Deployment type: Kubernetes (helm) / systemd / docker-compose, plus OS/arch.
- The exact error string and the CLI/component that produced it.
- Relevant logs from `/var/log/dragonfly/<binary>/` (use `-l debug` / `--console` to reproduce at
  debug level), trimmed to the failure window.
- The effective config: redacted `/etc/dragonfly/<component>.yaml` (or `helm get values` /
  `docker compose config`), with secrets removed.
- Health-probe and metrics output from the diagnostics scripts (which hops failed; relevant
  `dragonfly_scheduler_*` counters).
- Minimal reproduction steps, ideally a single `dfget`/`dfctl task preheat` command.

Redact passwords, tokens, JWT keys, and registry credentials before sharing anything.
