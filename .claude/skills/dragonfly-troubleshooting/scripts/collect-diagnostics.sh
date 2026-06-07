#!/usr/bin/env bash
#
# Copyright 2024 The Dragonfly Authors
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#     http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.
#
# collect-diagnostics.sh
#
# STRICTLY READ-ONLY, environment-adaptive diagnostics collector for Dragonfly
# (Manager / Scheduler / dfdaemon). This script ONLY runs read-only commands:
# version queries, component status, recent logs, redacted config dumps,
# listening-port snapshots, and lightweight connectivity probes.
#
# It NEVER mutates state: no rm, restart, stop, delete, apply, scale, write,
# kill, edit, or any command that changes the running system. Output is written
# to a directory you choose (default: a temp dir) for offline review.

set -euo pipefail

# ---------------------------------------------------------------------------
# Constants (anchored to the Dragonfly fact sheet; confirm against your
# deployment if your ports/paths have been customized).
# ---------------------------------------------------------------------------
readonly SCRIPT_NAME="${0##*/}"

# Default namespace for Kubernetes (helm chart default).
readonly K8S_NAMESPACE="${DRAGONFLY_NAMESPACE:-dragonfly-system}"

# Standard Linux paths (pkg/dfpath).
readonly CONFIG_DIR="/etc/dragonfly"
readonly LOG_DIR="/var/log/dragonfly"

# How many recent log lines to capture per component.
readonly LOG_TAIL="${DRAGONFLY_LOG_TAIL:-200}"

# Ports of interest (Manager 65003 gRPC / 8080 REST / 8000 metrics;
# Scheduler 8002 gRPC / 8000 metrics; dfdaemon 4000-4006).
readonly PORTS_OF_INTEREST="65003 8080 8000 8002 4000 4001 4002 4003 4004 4005 4006"

# dfdaemon control-plane unix socket (download gRPC UDS).
readonly DFDAEMON_SOCK="/var/run/dragonfly/dfdaemon.sock"

# ---------------------------------------------------------------------------
# Globals (set by argument parsing).
# ---------------------------------------------------------------------------
ENV_KIND=""
OUTPUT_DIR=""

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------
log() {
  printf '%s\n' "$*" >&2
}

section() {
  printf '\n===== %s =====\n' "$*"
}

# have <cmd> -- true if command is available.
have() {
  command -v "$1" >/dev/null 2>&1
}

# need <cmd> -- emit a helpful message and return non-zero if missing.
need() {
  if have "$1"; then
    return 0
  fi
  log "  [skip] '$1' not found in PATH; skipping related checks."
  return 1
}

# redact -- mask secret-bearing lines on stdin. Any line matching
# password|secret|token|key|credential (case-insensitive) has its value
# portion replaced with ***REDACTED***. Pure-read; never edits source files.
redact() {
  # Mask "key: value" / "key = value" forms, plus URL userinfo. The 'I'
  # case-insensitive flag is honored by GNU sed (the Linux deployment targets
  # where /etc/dragonfly lives).
  sed -E \
    -e 's/((password|secret|token|key|credential)[^:=]*[[:space:]]*[:=][[:space:]]*).*/\1***REDACTED***/I' \
    -e 's#(://[^:/@]+:)[^@]+@#\1***REDACTED***@#g'
}

usage() {
  cat <<EOF
${SCRIPT_NAME} -- strictly read-only Dragonfly diagnostics collector

Collects versions, component status, recent logs, REDACTED config files,
listening ports, and connectivity probes for a Dragonfly deployment
(Manager / Scheduler / dfdaemon). It runs ONLY read-only commands and never
restarts, deletes, scales, applies, writes, or otherwise mutates anything.

Usage:
  ${SCRIPT_NAME} [--env kubernetes|systemd|docker] [--output <dir>]
  ${SCRIPT_NAME} -h | --help

Options:
  --env <kind>     Force the environment: kubernetes, systemd, or docker.
                   If omitted, auto-detect by probing for kubectl / systemctl /
                   docker (in that order).
  --output <dir>   Directory to write collected output into.
                   Default: a freshly created temp directory.
  -h, --help       Show this help and exit.

Environment variables:
  DRAGONFLY_NAMESPACE   Kubernetes namespace (default: dragonfly-system).
  DRAGONFLY_LOG_TAIL    Recent log lines per component (default: 200).

Notes:
  - Secrets are masked: any config line matching password|secret|token|key|
    credential (case-insensitive) is redacted before being written.
  - Ports and paths follow Dragonfly defaults; if your deployment customized
    them, confirm against your own configuration.
EOF
}

# ---------------------------------------------------------------------------
# Argument parsing
# ---------------------------------------------------------------------------
parse_args() {
  while [ "$#" -gt 0 ]; do
    case "$1" in
      -h|--help)
        usage
        exit 0
        ;;
      --env)
        [ "$#" -ge 2 ] || { log "error: --env requires an argument"; exit 2; }
        ENV_KIND="$2"
        shift 2
        ;;
      --env=*)
        ENV_KIND="${1#*=}"
        shift
        ;;
      --output)
        [ "$#" -ge 2 ] || { log "error: --output requires an argument"; exit 2; }
        OUTPUT_DIR="$2"
        shift 2
        ;;
      --output=*)
        OUTPUT_DIR="${1#*=}"
        shift
        ;;
      --)
        shift
        break
        ;;
      -*)
        log "error: unknown option '$1' (try --help)"
        exit 2
        ;;
      *)
        log "error: unexpected argument '$1' (try --help)"
        exit 2
        ;;
    esac
  done

  case "${ENV_KIND}" in
    ""|kubernetes|systemd|docker) ;;
    *)
      log "error: --env must be one of kubernetes, systemd, docker (got '${ENV_KIND}')"
      exit 2
      ;;
  esac
}

# ---------------------------------------------------------------------------
# Environment detection
# ---------------------------------------------------------------------------
detect_env() {
  if [ -n "${ENV_KIND}" ]; then
    log "Using forced environment: ${ENV_KIND}"
    return 0
  fi

  if have kubectl && kubectl version --client >/dev/null 2>&1; then
    ENV_KIND="kubernetes"
  elif have systemctl; then
    ENV_KIND="systemd"
  elif have docker; then
    ENV_KIND="docker"
  else
    log "warning: could not auto-detect environment (no kubectl/systemctl/docker)."
    log "         falling back to a generic host collection."
    ENV_KIND="generic"
  fi
  log "Auto-detected environment: ${ENV_KIND}"
}

# ---------------------------------------------------------------------------
# Output capture: run a read-only command, tee to a file under OUTPUT_DIR.
# write_to <relpath> -- <command...>
# ---------------------------------------------------------------------------
write_to() {
  local rel="$1"; shift
  [ "$1" = "--" ] && shift
  local dest="${OUTPUT_DIR}/${rel}"
  mkdir -p "$(dirname "${dest}")"
  {
    printf '$ %s\n' "$*"
    # Run the command so a non-zero exit never aborts the whole collector.
    "$@" 2>&1 || printf '[command exited non-zero: %s]\n' "$?"
  } >>"${dest}"
}

# ---------------------------------------------------------------------------
# Common (host-level) collection -- applies to every environment.
# ---------------------------------------------------------------------------
collect_common() {
  section "Host / tooling versions"
  local f="${OUTPUT_DIR}/00-host.txt"
  {
    printf '$ uname -a\n'; uname -a 2>&1 || true
    printf '\n$ date -u\n'; date -u 2>&1 || true
    printf '\n$ id\n'; id 2>&1 || true
  } >>"${f}"

  local tool
  for tool in kubectl systemctl docker ss netstat nc curl grpc_health_probe \
              dfget dfcache dfctl dfdaemon manager scheduler; do
    if have "${tool}"; then
      printf '\n$ command -v %s\n' "${tool}" >>"${f}"
      command -v "${tool}" >>"${f}" 2>&1 || true
    fi
  done

  # Best-effort version strings for Dragonfly binaries (read-only).
  local bin
  for bin in dfget dfcache dfctl dfdaemon manager scheduler; do
    if have "${bin}"; then
      write_to "00-versions.txt" -- "${bin}" --version
    fi
  done
}

# ---------------------------------------------------------------------------
# Listening ports (read-only).
# ---------------------------------------------------------------------------
collect_ports() {
  section "Listening ports"
  if have ss; then
    write_to "10-ports.txt" -- ss -ltnp
  elif have netstat; then
    write_to "10-ports.txt" -- netstat -ltn
  else
    log "  [skip] neither 'ss' nor 'netstat' available; cannot list ports."
    return 0
  fi

  # Note which Dragonfly ports appear to be listening (informational only).
  local pf="${OUTPUT_DIR}/10-ports-of-interest.txt"
  {
    printf 'Dragonfly ports of interest: %s\n\n' "${PORTS_OF_INTEREST}"
    local p
    for p in ${PORTS_OF_INTEREST}; do
      if have ss; then
        if ss -ltn 2>/dev/null | grep -Eq "[:.]${p}([^0-9]|$)"; then
          printf '  -> :%s appears LISTENING\n\n' "${p}"
        else
          printf '  -> :%s not seen\n\n' "${p}"
        fi
      elif have netstat; then
        if netstat -ltn 2>/dev/null | grep -Eq "[:.]${p}([^0-9]|$)"; then
          printf '  -> :%s appears LISTENING\n\n' "${p}"
        else
          printf '  -> :%s not seen\n\n' "${p}"
        fi
      fi
    done
  } >>"${pf}" 2>&1 || true

  # dfdaemon control-plane unix socket presence (read-only).
  if [ -S "${DFDAEMON_SOCK}" ]; then
    printf 'dfdaemon UDS present: %s\n' "${DFDAEMON_SOCK}" >>"${pf}"
  else
    printf 'dfdaemon UDS not found at: %s\n' "${DFDAEMON_SOCK}" >>"${pf}"
  fi
}

# ---------------------------------------------------------------------------
# Connectivity probes (read-only: nc -z / curl -sf to health endpoints).
# These do not send mutating requests.
# ---------------------------------------------------------------------------
probe_tcp() {
  # probe_tcp <host> <port> <label>
  local host="$1" port="$2" label="$3"
  local pf="${OUTPUT_DIR}/30-connectivity.txt"
  if have nc; then
    if nc -z -w 3 "${host}" "${port}" >/dev/null 2>&1; then
      printf '  [ok]   TCP %s:%s reachable (%s)\n' "${host}" "${port}" "${label}" >>"${pf}"
    else
      printf '  [fail] TCP %s:%s NOT reachable (%s)\n' "${host}" "${port}" "${label}" >>"${pf}"
    fi
  fi
}

probe_http() {
  # probe_http <url> <label>
  local url="$1" label="$2"
  local pf="${OUTPUT_DIR}/30-connectivity.txt"
  if have curl; then
    if curl -sf -m 5 -o /dev/null "${url}" >/dev/null 2>&1; then
      printf '  [ok]   HTTP %s reachable (%s)\n' "${url}" "${label}" >>"${pf}"
    else
      printf '  [fail] HTTP %s NOT reachable / non-2xx (%s)\n' "${url}" "${label}" >>"${pf}"
    fi
  fi
}

collect_connectivity_local() {
  section "Connectivity probes (localhost)"
  local pf="${OUTPUT_DIR}/30-connectivity.txt"
  {
    printf 'Read-only probes (nc -z / curl -sf). No mutating requests.\n\n'
  } >>"${pf}"

  if ! have nc && ! have curl; then
    log "  [skip] neither 'nc' nor 'curl' available; skipping connectivity probes."
    return 0
  fi

  # gRPC/REST/metrics TCP reachability on localhost.
  probe_tcp 127.0.0.1 65003 "manager gRPC"
  probe_tcp 127.0.0.1 8080  "manager REST/console"
  probe_tcp 127.0.0.1 8000  "manager/scheduler metrics"
  probe_tcp 127.0.0.1 8002  "scheduler gRPC"
  probe_tcp 127.0.0.1 4001  "dfdaemon proxy"
  probe_tcp 127.0.0.1 4002  "dfdaemon metrics"
  probe_tcp 127.0.0.1 4003  "dfdaemon health"

  # HTTP health endpoints (GET only; read-only).
  probe_http "http://127.0.0.1:8080/healthy" "manager REST /healthy"
  probe_http "http://127.0.0.1:4003/healthy" "dfdaemon /healthy"
  probe_http "http://127.0.0.1:8000/metrics" "manager/scheduler /metrics"
  probe_http "http://127.0.0.1:4002/metrics" "dfdaemon /metrics"

  # gRPC health probes if the tool is present (read-only).
  if have grpc_health_probe; then
    write_to "30-connectivity.txt" -- grpc_health_probe -addr=:65003
    write_to "30-connectivity.txt" -- grpc_health_probe -addr=:8002
    if [ -S "${DFDAEMON_SOCK}" ]; then
      write_to "30-connectivity.txt" -- grpc_health_probe -addr="unix://${DFDAEMON_SOCK}"
    fi
  fi
}

# ---------------------------------------------------------------------------
# Config files (printed with secrets REDACTED). Read-only.
# ---------------------------------------------------------------------------
collect_configs_host() {
  section "Config files (REDACTED)"
  local cf="${OUTPUT_DIR}/20-config"
  if [ -d "${CONFIG_DIR}" ]; then
    mkdir -p "${cf}"
    local y
    # Only iterate real yaml files; guard against no-match globbing.
    shopt -s nullglob 2>/dev/null || true
    for y in "${CONFIG_DIR}"/*.yaml "${CONFIG_DIR}"/*.yml; do
      [ -f "${y}" ] || continue
      local base; base="$(basename "${y}")"
      {
        printf '# source: %s (secrets redacted)\n' "${y}"
        redact <"${y}"
      } >"${cf}/${base}" 2>&1 || true
    done
    shopt -u nullglob 2>/dev/null || true
    log "  Wrote redacted configs from ${CONFIG_DIR} to ${cf}/"
  else
    log "  [skip] ${CONFIG_DIR} not present on this host."
  fi
}

# ---------------------------------------------------------------------------
# Kubernetes collection
# ---------------------------------------------------------------------------
collect_kubernetes() {
  section "Kubernetes (namespace: ${K8S_NAMESPACE})"
  need kubectl || { log "  kubectl required for --env kubernetes; skipping."; return 0; }

  local ns="${K8S_NAMESPACE}"

  # Versions / cluster basics.
  write_to "k8s/00-version.txt"   -- kubectl version
  write_to "k8s/01-workloads.txt" -- kubectl get deploy,statefulset,daemonset,svc,endpoints -n "${ns}" -o wide
  write_to "k8s/02-pods.txt"      -- kubectl get pods -n "${ns}" -o wide

  if have helm; then
    write_to "k8s/03-helm.txt" -- helm list -n "${ns}"
  else
    log "  [skip] 'helm' not found; skipping release listing."
  fi

  # Per-pod describe + logs + config, by component.
  local component pods pod
  for component in manager scheduler seed-client client; do
    pods="$(kubectl get pods -n "${ns}" -l "component=${component}" \
              -o jsonpath='{.items[*].metadata.name}' 2>/dev/null || true)"
    [ -n "${pods}" ] || { log "  [info] no pods for component=${component}"; continue; }

    for pod in ${pods}; do
      write_to "k8s/${component}/${pod}/describe.txt" -- \
        kubectl describe pod -n "${ns}" "${pod}"
      write_to "k8s/${component}/${pod}/logs.txt" -- \
        kubectl logs -n "${ns}" "${pod}" --tail="${LOG_TAIL}" --all-containers
      # Previous container logs (if a restart occurred) -- read-only.
      write_to "k8s/${component}/${pod}/logs-previous.txt" -- \
        kubectl logs -n "${ns}" "${pod}" --tail="${LOG_TAIL}" --all-containers --previous

      # Redacted rendered config from inside the pod (cat is read-only).
      local conf
      case "${component}" in
        manager)   conf="manager.yaml" ;;
        scheduler) conf="scheduler.yaml" ;;
        *)         conf="dfdaemon.yaml" ;;
      esac
      local dest="${OUTPUT_DIR}/k8s/${component}/${pod}/config-${conf}"
      mkdir -p "$(dirname "${dest}")"
      {
        printf '# source: pod %s:%s/%s (secrets redacted)\n' "${pod}" "${CONFIG_DIR}" "${conf}"
        kubectl exec -n "${ns}" "${pod}" -- cat "${CONFIG_DIR}/${conf}" 2>/dev/null | redact \
          || printf '[could not read %s/%s in pod %s]\n' "${CONFIG_DIR}" "${conf}" "${pod}"
      } >"${dest}" 2>&1 || true

      # In-pod listening ports (read-only; tool may be absent in image).
      write_to "k8s/${component}/${pod}/ports.txt" -- \
        kubectl exec -n "${ns}" "${pod}" -- sh -c 'command -v ss >/dev/null 2>&1 && ss -ltn || (command -v netstat >/dev/null 2>&1 && netstat -ltn || echo "no ss/netstat in container")'
    done
  done

  log "  Kubernetes collection complete. NOTE: not running any port-forward,"
  log "  delete, scale, rollout, or helm upgrade (read-only only)."
}

# ---------------------------------------------------------------------------
# systemd / bare-metal collection
# ---------------------------------------------------------------------------
collect_systemd() {
  section "systemd / bare-metal"
  need systemctl || { log "  systemctl required for --env systemd; skipping unit checks."; }

  if have systemctl; then
    # Discover units rather than assuming names (only dfdaemon.service is
    # documented; manager/scheduler unit names are unverified -- discover them).
    write_to "systemd/00-units.txt" -- \
      systemctl list-units --type=service --all
    write_to "systemd/01-unit-files.txt" -- \
      systemctl list-unit-files

    # Status for any unit matching dragonfly components (read-only).
    local units unit
    units="$(systemctl list-units --type=service --all --no-legend 2>/dev/null \
               | awk '{print $1}' \
               | grep -Ei 'dfdaemon|scheduler|manager|dragonfly' || true)"
    if [ -n "${units}" ]; then
      for unit in ${units}; do
        write_to "systemd/status-${unit}.txt" -- systemctl status "${unit}" --no-pager
        write_to "systemd/cat-${unit}.txt"    -- systemctl cat "${unit}"
        # Recent journal lines for the unit (read-only, no follow).
        if have journalctl; then
          write_to "systemd/journal-${unit}.txt" -- \
            journalctl -u "${unit}" --no-pager -n "${LOG_TAIL}"
        fi
      done
    else
      log "  [info] no dragonfly-related systemd units discovered."
    fi
  fi

  # Process list (read-only) as a fallback discovery aid.
  if have ps; then
    write_to "systemd/10-processes.txt" -- \
      sh -c "ps -ef | grep -E 'dfdaemon|scheduler|manager' | grep -v grep || true"
  fi

  # On-disk logs (read-only tail of recent files).
  local sub
  for sub in dfdaemon scheduler manager dfget dfcache; do
    local d="${LOG_DIR}/${sub}"
    if [ -d "${d}" ]; then
      local lf
      shopt -s nullglob 2>/dev/null || true
      for lf in "${d}"/*.log; do
        [ -f "${lf}" ] || continue
        write_to "systemd/logs/${sub}/$(basename "${lf}")" -- \
          tail -n "${LOG_TAIL}" "${lf}"
      done
      shopt -u nullglob 2>/dev/null || true
    fi
  done

  # Redacted host config + ports + connectivity.
  collect_configs_host
  collect_ports
  collect_connectivity_local
}

# ---------------------------------------------------------------------------
# Docker / docker-compose collection
# ---------------------------------------------------------------------------
docker_compose_cmd() {
  # Echo the working compose invocation, or empty if none.
  if docker compose version >/dev/null 2>&1; then
    printf 'docker compose'
  elif have docker-compose; then
    printf 'docker-compose'
  else
    printf ''
  fi
}

collect_docker() {
  section "Docker / docker-compose"
  need docker || { log "  docker required for --env docker; skipping."; return 0; }

  write_to "docker/00-version.txt" -- docker version
  write_to "docker/01-ps.txt"      -- docker ps

  local dc; dc="$(docker_compose_cmd)"
  if [ -n "${dc}" ]; then
    # shellcheck disable=SC2086
    write_to "docker/02-compose-ps.txt"     -- ${dc} ps
    # shellcheck disable=SC2086
    write_to "docker/03-compose-config.txt" -- ${dc} config
  else
    log "  [info] docker compose / docker-compose not available; using docker ps only."
  fi

  # Known Dragonfly container names from the compose deployment.
  local containers c
  containers="manager scheduler client seed-client dragonfly-redis dragonfly-mysql"
  for c in ${containers}; do
    if docker inspect "${c}" >/dev/null 2>&1; then
      write_to "docker/${c}/inspect-health.txt" -- \
        docker inspect --format '{{json .State.Health}}' "${c}"
      write_to "docker/${c}/logs.txt" -- \
        docker logs --tail "${LOG_TAIL}" "${c}"
      write_to "docker/${c}/port.txt" -- \
        docker port "${c}"

      # In-container listening ports (read-only; tool may be absent).
      write_to "docker/${c}/ports.txt" -- \
        docker exec "${c}" sh -c 'command -v ss >/dev/null 2>&1 && ss -ltn || (command -v netstat >/dev/null 2>&1 && netstat -ltn || echo "no ss/netstat in container")'

      # Redacted in-container config (cat is read-only).
      local conf
      case "${c}" in
        manager)            conf="manager.yaml" ;;
        scheduler)          conf="scheduler.yaml" ;;
        client|seed-client) conf="dfdaemon.yaml" ;;
        *)                  conf="" ;;
      esac
      if [ -n "${conf}" ]; then
        local dest="${OUTPUT_DIR}/docker/${c}/config-${conf}"
        mkdir -p "$(dirname "${dest}")"
        {
          printf '# source: container %s:%s/%s (secrets redacted)\n' "${c}" "${CONFIG_DIR}" "${conf}"
          docker exec "${c}" cat "${CONFIG_DIR}/${conf}" 2>/dev/null | redact \
            || printf '[could not read %s/%s in container %s]\n' "${CONFIG_DIR}" "${conf}" "${c}"
        } >"${dest}" 2>&1 || true
      fi
    fi
  done

  # If host-mounted compose logs/config exist nearby, capture redacted copies.
  if [ -d "deploy/docker-compose/config" ]; then
    local y
    shopt -s nullglob 2>/dev/null || true
    for y in deploy/docker-compose/config/*.yaml; do
      [ -f "${y}" ] || continue
      local dest
      dest="${OUTPUT_DIR}/docker/host-config/$(basename "${y}")"
      mkdir -p "$(dirname "${dest}")"
      {
        printf '# source: %s (secrets redacted)\n' "${y}"
        redact <"${y}"
      } >"${dest}" 2>&1 || true
    done
    shopt -u nullglob 2>/dev/null || true
  fi

  log "  Docker collection complete. NOTE: not running up/down/restart/stop/rm"
  log "  or ./run.sh (read-only only)."
}

# ---------------------------------------------------------------------------
# Generic fallback (no orchestrator detected).
# ---------------------------------------------------------------------------
collect_generic() {
  section "Generic host collection"
  log "  No orchestrator detected; collecting host-level configs, ports, logs."
  collect_configs_host
  collect_ports
  collect_connectivity_local

  # On-disk logs if present.
  local sub
  for sub in dfdaemon scheduler manager dfget dfcache; do
    local d="${LOG_DIR}/${sub}"
    if [ -d "${d}" ]; then
      local lf
      shopt -s nullglob 2>/dev/null || true
      for lf in "${d}"/*.log; do
        [ -f "${lf}" ] || continue
        write_to "generic/logs/${sub}/$(basename "${lf}")" -- \
          tail -n "${LOG_TAIL}" "${lf}"
      done
      shopt -u nullglob 2>/dev/null || true
    fi
  done
}

# ---------------------------------------------------------------------------
# Summary
# ---------------------------------------------------------------------------
print_summary() {
  section "Summary"
  local summary="${OUTPUT_DIR}/SUMMARY.txt"
  {
    printf 'Dragonfly diagnostics (READ-ONLY collection)\n'
    printf 'Generated: %s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null || date)"
    printf 'Environment: %s\n' "${ENV_KIND}"
    printf 'Output dir: %s\n' "${OUTPUT_DIR}"
    printf '\nCollected (read-only): versions, component status, recent logs\n'
    printf '(tail=%s), REDACTED config files, listening ports, connectivity\n' "${LOG_TAIL}"
    printf 'probes (nc -z / curl -sf / grpc_health_probe).\n'
    printf '\nNo mutating commands were run (no rm/restart/delete/apply/scale/\n'
    printf 'write/kill/edit). Review the files below offline.\n\n'
    printf 'Files:\n'
  } >"${summary}"

  if have find; then
    find "${OUTPUT_DIR}" -type f 2>/dev/null | LC_ALL=C sort >>"${summary}" || true
  else
    ls -R "${OUTPUT_DIR}" >>"${summary}" 2>&1 || true
  fi

  # Echo summary to the user.
  cat "${summary}" 2>/dev/null || true
  log ""
  log "Diagnostics written to: ${OUTPUT_DIR}"
  log "Start by reading: ${summary}"
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------
main() {
  parse_args "$@"
  detect_env

  if [ -z "${OUTPUT_DIR}" ]; then
    OUTPUT_DIR="$(mktemp -d "${TMPDIR:-/tmp}/dragonfly-diag.XXXXXX")"
  else
    mkdir -p "${OUTPUT_DIR}"
  fi
  # Normalize to an absolute path where possible (read-only).
  if ( cd "${OUTPUT_DIR}" 2>/dev/null ); then
    OUTPUT_DIR="$( cd "${OUTPUT_DIR}" && pwd )"
  fi

  log "Dragonfly read-only diagnostics starting."
  log "Environment: ${ENV_KIND}"
  log "Output dir:  ${OUTPUT_DIR}"

  collect_common

  case "${ENV_KIND}" in
    kubernetes)
      collect_kubernetes
      # Host-level extras are not meaningful from a kubectl client box, but
      # ports/connectivity on localhost are harmless and read-only.
      collect_ports
      collect_connectivity_local
      ;;
    systemd)
      collect_systemd
      ;;
    docker)
      collect_docker
      # Host ports/connectivity (single-host compose deployments).
      collect_ports
      collect_connectivity_local
      ;;
    generic|*)
      collect_generic
      ;;
  esac

  print_summary
}

main "$@"
