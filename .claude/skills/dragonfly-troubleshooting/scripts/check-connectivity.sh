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
# check-connectivity.sh — STRICTLY READ-ONLY connectivity / health checker for
# Dragonfly components (Manager, Scheduler, dfdaemon).
#
# This script ONLY probes TCP reachability and queries health endpoints. It
# performs NO mutating actions: it never starts/stops/restarts services, never
# edits config, never sends signals, and never writes to any component.
#
# Default endpoints (override via flags or env vars):
#   Manager gRPC      65003  (DefaultGRPCPort)
#   Manager REST/HTTP 8080   (DefaultRESTAddr; health path GET /healthy)
#   Scheduler gRPC    8002   (server.port / advertisePort)
#   dfdaemon proxy    4001   (proxy.server.port)
#
# NOTE: dfdaemon also exposes an HTTP health endpoint on 4003 (GET /healthy) and
# a control-plane gRPC over a Unix socket (/var/run/dragonfly/dfdaemon.sock).
# This checker focuses on the proxy TCP port by default; pass overrides to probe
# other endpoints. Confirm exact ports against your deployment's config, as some
# values (e.g. compose host-port remaps for seed peers) differ from the defaults
# above.

set -euo pipefail

# -----------------------------------------------------------------------------
# Defaults (override via flags or env vars). Anchored to the Dragonfly fact
# sheet; confirm against your own rendered config if customized.
# -----------------------------------------------------------------------------
HOST="${DF_HOST:-127.0.0.1}"

MANAGER_GRPC_HOST="${DF_MANAGER_GRPC_HOST:-${HOST}}"
MANAGER_GRPC_PORT="${DF_MANAGER_GRPC_PORT:-65003}"

MANAGER_REST_HOST="${DF_MANAGER_REST_HOST:-${HOST}}"
MANAGER_REST_PORT="${DF_MANAGER_REST_PORT:-8080}"
MANAGER_REST_HEALTH_PATH="${DF_MANAGER_REST_HEALTH_PATH:-/healthy}"

SCHEDULER_GRPC_HOST="${DF_SCHEDULER_GRPC_HOST:-${HOST}}"
SCHEDULER_GRPC_PORT="${DF_SCHEDULER_GRPC_PORT:-8002}"

DFDAEMON_PROXY_HOST="${DF_DFDAEMON_PROXY_HOST:-${HOST}}"
DFDAEMON_PROXY_PORT="${DF_DFDAEMON_PROXY_PORT:-4001}"

# Connection timeout (seconds) for individual probes.
TIMEOUT="${DF_TIMEOUT:-5}"

# -----------------------------------------------------------------------------
# Counters for the final summary.
# -----------------------------------------------------------------------------
PASS_COUNT=0
FAIL_COUNT=0
SKIP_COUNT=0

usage() {
  cat <<'EOF'
Usage: check-connectivity.sh [OPTIONS]

STRICTLY READ-ONLY connectivity / health checker for Dragonfly components.
Probes TCP reachability and queries health endpoints only. Performs NO
mutating actions whatsoever (no start/stop/restart, no config edits, no
signals). Exit status is non-zero only if one or more probes FAIL.

For each gRPC endpoint it prefers 'grpc_health_probe -addr host:port' when that
binary is available, otherwise falls back to a plain TCP check ('nc -z', or a
bash /dev/tcp fallback). For the REST endpoint it uses 'curl -sf' against the
health path.

Options:
  --host HOST                  Default host for all endpoints (default: 127.0.0.1)

  --manager-grpc-host HOST     Manager gRPC host
  --manager-grpc-port PORT     Manager gRPC port (default: 65003)

  --manager-rest-host HOST     Manager REST/HTTP host
  --manager-rest-port PORT     Manager REST/HTTP port (default: 8080)
  --manager-rest-path PATH     Manager REST health path (default: /healthy)

  --scheduler-grpc-host HOST   Scheduler gRPC host
  --scheduler-grpc-port PORT   Scheduler gRPC port (default: 8002)

  --dfdaemon-proxy-host HOST   dfdaemon proxy host
  --dfdaemon-proxy-port PORT   dfdaemon proxy port (default: 4001)

  --timeout SECONDS            Per-probe connection timeout (default: 5)
  -h, --help                   Show this help and exit

Environment variable overrides (a matching flag takes precedence over its own
env var; a per-endpoint host env var takes precedence over the generic --host):
  DF_HOST
  DF_MANAGER_GRPC_HOST    DF_MANAGER_GRPC_PORT
  DF_MANAGER_REST_HOST    DF_MANAGER_REST_PORT    DF_MANAGER_REST_HEALTH_PATH
  DF_SCHEDULER_GRPC_HOST  DF_SCHEDULER_GRPC_PORT
  DF_DFDAEMON_PROXY_HOST  DF_DFDAEMON_PROXY_PORT
  DF_TIMEOUT

Defaults are anchored to Dragonfly's documented ports (Manager gRPC 65003,
Manager REST 8080, Scheduler gRPC 8002, dfdaemon proxy 4001). Some deployments
differ (e.g. docker-compose remaps seed-peer host ports); confirm against your
rendered config before relying on these values.
EOF
}

# -----------------------------------------------------------------------------
# Output helpers.
# -----------------------------------------------------------------------------
pass() {
  PASS_COUNT=$((PASS_COUNT + 1))
  printf 'PASS  %s\n' "$1"
}

fail() {
  FAIL_COUNT=$((FAIL_COUNT + 1))
  printf 'FAIL  %s\n' "$1"
}

skip() {
  SKIP_COUNT=$((SKIP_COUNT + 1))
  printf 'SKIP  %s\n' "$1"
}

have() {
  command -v "$1" >/dev/null 2>&1
}

# -----------------------------------------------------------------------------
# TCP reachability check. Tries, in order: nc -z, timeout + bash /dev/tcp, then
# a bare bash /dev/tcp fallback. Returns 0 if the port is reachable, non-zero
# otherwise. Read-only: opens and immediately closes a connection without
# sending any payload.
# -----------------------------------------------------------------------------
tcp_check() {
  local host="$1" port="$2"

  if have nc; then
    # -z: scan without sending data; -w: timeout. Portable across BSD/GNU nc.
    if nc -z -w "${TIMEOUT}" "${host}" "${port}" >/dev/null 2>&1; then
      return 0
    fi
    return 1
  fi

  # Bash builtin /dev/tcp fallback (no external tool, still read-only). Prefer
  # wrapping in 'timeout' when available so an unresponsive host cannot block
  # indefinitely. The subshell/child closes fd 3 automatically on exit.
  if have timeout; then
    if timeout "${TIMEOUT}" bash -c "exec 3<>/dev/tcp/${host}/${port}" 2>/dev/null; then
      return 0
    fi
    return 1
  fi

  if (exec 3<>"/dev/tcp/${host}/${port}") 2>/dev/null; then
    return 0
  fi
  return 1
}

# -----------------------------------------------------------------------------
# gRPC health check for a TCP host:port. Prefers grpc_health_probe; otherwise
# falls back to a plain TCP reachability check (which only confirms the port is
# open, not that the gRPC health service reports SERVING).
# -----------------------------------------------------------------------------
check_grpc() {
  local label="$1" host="$2" port="$3"
  local target="${host}:${port}"

  if have grpc_health_probe; then
    if grpc_health_probe -addr="${target}" -connect-timeout "${TIMEOUT}s" >/dev/null 2>&1; then
      pass "${label} gRPC health (grpc_health_probe ${target}) SERVING"
    else
      fail "${label} gRPC health (grpc_health_probe ${target}) not SERVING / unreachable"
    fi
    return
  fi

  # Fallback: TCP reachability only.
  if tcp_check "${host}" "${port}"; then
    pass "${label} gRPC TCP reachable (${target}) [grpc_health_probe absent; TCP-only]"
  else
    fail "${label} gRPC TCP unreachable (${target})"
  fi
}

# -----------------------------------------------------------------------------
# Plain TCP reachability check (no health semantics). Used for the proxy port.
# -----------------------------------------------------------------------------
check_tcp() {
  local label="$1" host="$2" port="$3"
  local target="${host}:${port}"

  if tcp_check "${host}" "${port}"; then
    pass "${label} TCP reachable (${target})"
  else
    fail "${label} TCP unreachable (${target})"
  fi
}

# -----------------------------------------------------------------------------
# REST/HTTP health check via curl -sf against the health path.
# -----------------------------------------------------------------------------
check_rest() {
  local label="$1" host="$2" port="$3" path="$4"

  if ! have curl; then
    skip "${label} REST health (curl not found; install curl to probe http://${host}:${port}${path})"
    return
  fi

  local url="http://${host}:${port}${path}"
  if curl -sf --max-time "${TIMEOUT}" -o /dev/null "${url}" >/dev/null 2>&1; then
    pass "${label} REST health (${url})"
  else
    fail "${label} REST health (${url}) failed / unreachable"
  fi
}

# -----------------------------------------------------------------------------
# Argument parsing. Flags override env-var/default values.
# -----------------------------------------------------------------------------
parse_args() {
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --host)
        [ "$#" -ge 2 ] || { echo "error: $1 requires a value" >&2; exit 2; }
        HOST="$2"
        # Re-apply the new default host to any endpoint host that has not been
        # explicitly overridden via its own per-endpoint env var. A per-endpoint
        # env var therefore still wins over --host.
        MANAGER_GRPC_HOST="${DF_MANAGER_GRPC_HOST:-${HOST}}"
        MANAGER_REST_HOST="${DF_MANAGER_REST_HOST:-${HOST}}"
        SCHEDULER_GRPC_HOST="${DF_SCHEDULER_GRPC_HOST:-${HOST}}"
        DFDAEMON_PROXY_HOST="${DF_DFDAEMON_PROXY_HOST:-${HOST}}"
        shift 2
        ;;
      --manager-grpc-host)
        [ "$#" -ge 2 ] || { echo "error: $1 requires a value" >&2; exit 2; }
        MANAGER_GRPC_HOST="$2"; shift 2 ;;
      --manager-grpc-port)
        [ "$#" -ge 2 ] || { echo "error: $1 requires a value" >&2; exit 2; }
        MANAGER_GRPC_PORT="$2"; shift 2 ;;
      --manager-rest-host)
        [ "$#" -ge 2 ] || { echo "error: $1 requires a value" >&2; exit 2; }
        MANAGER_REST_HOST="$2"; shift 2 ;;
      --manager-rest-port)
        [ "$#" -ge 2 ] || { echo "error: $1 requires a value" >&2; exit 2; }
        MANAGER_REST_PORT="$2"; shift 2 ;;
      --manager-rest-path)
        [ "$#" -ge 2 ] || { echo "error: $1 requires a value" >&2; exit 2; }
        MANAGER_REST_HEALTH_PATH="$2"; shift 2 ;;
      --scheduler-grpc-host)
        [ "$#" -ge 2 ] || { echo "error: $1 requires a value" >&2; exit 2; }
        SCHEDULER_GRPC_HOST="$2"; shift 2 ;;
      --scheduler-grpc-port)
        [ "$#" -ge 2 ] || { echo "error: $1 requires a value" >&2; exit 2; }
        SCHEDULER_GRPC_PORT="$2"; shift 2 ;;
      --dfdaemon-proxy-host)
        [ "$#" -ge 2 ] || { echo "error: $1 requires a value" >&2; exit 2; }
        DFDAEMON_PROXY_HOST="$2"; shift 2 ;;
      --dfdaemon-proxy-port)
        [ "$#" -ge 2 ] || { echo "error: $1 requires a value" >&2; exit 2; }
        DFDAEMON_PROXY_PORT="$2"; shift 2 ;;
      --timeout)
        [ "$#" -ge 2 ] || { echo "error: $1 requires a value" >&2; exit 2; }
        TIMEOUT="$2"; shift 2 ;;
      -h|--help)
        usage; exit 0 ;;
      --)
        shift; break ;;
      -*)
        echo "error: unknown option: $1" >&2
        echo "try 'check-connectivity.sh --help'" >&2
        exit 2 ;;
      *)
        echo "error: unexpected argument: $1" >&2
        echo "try 'check-connectivity.sh --help'" >&2
        exit 2 ;;
    esac
  done
}

# -----------------------------------------------------------------------------
# Main.
# -----------------------------------------------------------------------------
main() {
  parse_args "$@"

  echo "Dragonfly connectivity check (READ-ONLY; no mutating actions)"
  echo "Timeout per probe: ${TIMEOUT}s"

  if have grpc_health_probe; then
    echo "gRPC method: grpc_health_probe (preferred)"
  elif have nc; then
    echo "gRPC method: TCP fallback via nc (grpc_health_probe not found)"
  else
    echo "gRPC method: TCP fallback via bash /dev/tcp (grpc_health_probe and nc not found)"
  fi
  echo

  check_grpc "Manager"   "${MANAGER_GRPC_HOST}"   "${MANAGER_GRPC_PORT}"
  check_rest "Manager"   "${MANAGER_REST_HOST}"   "${MANAGER_REST_PORT}"   "${MANAGER_REST_HEALTH_PATH}"
  check_grpc "Scheduler" "${SCHEDULER_GRPC_HOST}" "${SCHEDULER_GRPC_PORT}"
  check_tcp  "dfdaemon proxy" "${DFDAEMON_PROXY_HOST}" "${DFDAEMON_PROXY_PORT}"

  echo
  echo "Summary: ${PASS_COUNT} passed, ${FAIL_COUNT} failed, ${SKIP_COUNT} skipped"

  if [ "${FAIL_COUNT}" -gt 0 ]; then
    exit 1
  fi
  exit 0
}

main "$@"
