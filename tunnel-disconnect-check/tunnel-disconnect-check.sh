#!/usr/bin/env bash
# tunnel-disconnect-check.sh
# Checks tunnel server pods for controller disconnection events and early warning signs.
# Designed for cron — silent on healthy, prints findings otherwise.
#
# Usage:  ./tunnel-disconnect-check.sh [--since 1h] [--namespace default] [--context <ctx>]
# Cron:   0 * * * * /path/to/tunnel-disconnect-check.sh --since 1h >> /var/log/tunnel-check.log 2>&1
set -euo pipefail

# ── defaults ───────────────────────────────────────────────────────────────────
SINCE="1h"
NAMESPACE="default"
CONTEXT="arn:aws:eks:us-west-1:844333597536:cluster/migration-test-821015"
POD_PREFIX="tunnel"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --since)     SINCE="$2";     shift 2 ;;
    --namespace) NAMESPACE="$2"; shift 2 ;;
    --context)   CONTEXT="$2";   shift 2 ;;
    *) echo "Unknown option: $1"; exit 1 ;;
  esac
done

KUBECTL="kubectl --context=$CONTEXT -n $NAMESPACE"
TIMESTAMP=$(date -u '+%Y-%m-%dT%H:%M:%SZ')

# ── discover tunnel pods ───────────────────────────────────────────────────────
mapfile -t PODS < <($KUBECTL get pods -o jsonpath='{.items[*].metadata.name}' 2>/dev/null \
  | tr ' ' '\n' | grep "^${POD_PREFIX}" || true)

if [[ ${#PODS[@]} -eq 0 ]]; then
  echo "[$TIMESTAMP] ERROR: no pods matching '${POD_PREFIX}*' in namespace '$NAMESPACE'"
  exit 1
fi

# ── helpers ────────────────────────────────────────────────────────────────────

# Extract the last value of a named field from a stats line
# e.g. stat_field "errors" "clients=1 tunnels=1 connections=5 errors=3 ..."  → "3"
stat_field() {
  echo "$2" | sed "s/.*${1}=\([0-9]*\).*/\1/"
}

# Return the max numeric value across all lines of input
max_of() {
  echo "$1" | tr ' ' '\n' | sort -n | tail -1
}

# ── per-pod check ──────────────────────────────────────────────────────────────
DISC_FINDINGS=()   # confirmed disconnections
WARN_FINDINGS=()   # early warning signs

for POD in "${PODS[@]}"; do
  LOGS=$($KUBECTL logs "$POD" --since="$SINCE" 2>/dev/null || true)
  [[ -z "$LOGS" ]] && continue

  # Pull all server stats lines once — used by several checks below
  ALL_STATS=$(echo "$LOGS" | grep -E "server\.go:[0-9]+: clients=" || true)
  STATS_WITH_CLIENT=$(echo "$ALL_STATS" | grep -E "clients=[1-9]" || true)

  # ════════════════════════════════════════════════════════════════════════════
  # SECTION 1 — CONFIRMED DISCONNECTIONS
  # ════════════════════════════════════════════════════════════════════════════

  POD_DISC=()

  # 1a. wsstunn confirmed the controller's WebSocket session ended
  DISC=$(echo "$LOGS" | grep "Publishing client disconnect" || true)
  if [[ -n "$DISC" ]]; then
    COUNT=$(echo "$DISC" | wc -l | tr -d ' ')
    POD_DISC+=("  [disconnect] controller disconnected ${COUNT}x")
    POD_DISC+=("    first: $(echo "$DISC" | head -1)")
    [[ "$COUNT" -gt 1 ]] && POD_DISC+=("    last : $(echo "$DISC" | tail -1)")
  fi

  # 1b. clients>0 → clients=0 transition (controller dropped mid-window)
  CLIENTS_ZERO=$(echo "$ALL_STATS" | grep -E "clients=0 tunnels=0" || true)
  if [[ -n "$STATS_WITH_CLIENT" && -n "$CLIENTS_ZERO" ]]; then
    ZERO_COUNT=$(echo "$CLIENTS_ZERO" | wc -l | tr -d ' ')
    POD_DISC+=("  [gap] controller absent for ~$((ZERO_COUNT * 30))s (${ZERO_COUNT} stat ticks at clients=0)")
    POD_DISC+=("    first: $(echo "$CLIENTS_ZERO" | head -1)")
  fi

  # 1c. WSS transport closed (i/o timeout, connection reset, etc.)
  WSS_CLOSED=$(echo "$LOGS" | grep -E "WSS connection .* closed" || true)
  if [[ -n "$WSS_CLOSED" ]]; then
    COUNT=$(echo "$WSS_CLOSED" | wc -l | tr -d ' ')
    POD_DISC+=("  [wss-closed] WebSocket transport closed ${COUNT}x")
    POD_DISC+=("    first: $(echo "$WSS_CLOSED" | head -1)")
  fi

  if [[ ${#POD_DISC[@]} -gt 0 ]]; then
    DISC_FINDINGS+=("--- Pod: $POD ---")
    DISC_FINDINGS+=("${POD_DISC[@]}")
  fi

  # ════════════════════════════════════════════════════════════════════════════
  # SECTION 2 — EARLY WARNING SIGNS
  # ════════════════════════════════════════════════════════════════════════════
  # These do not indicate a disconnect has occurred, but suggest degradation
  # that could lead to one. Source: go-wsstunn server/client stats + error paths.
  # ════════════════════════════════════════════════════════════════════════════

  POD_WARN=()

  # 2a. Rising errors counter across stat windows
  #     TunnelStats.Errors increments on every failed TCP connection setup
  #     (server/server.go). A non-zero and increasing errors value means
  #     connections are being attempted but failing repeatedly.
  if [[ -n "$STATS_WITH_CLIENT" ]]; then
    ERROR_VALS=$(echo "$STATS_WITH_CLIENT" | sed 's/.*errors=\([0-9]*\).*/\1/')
    MAX_ERR=$(max_of "$ERROR_VALS")
    if [[ -n "$MAX_ERR" && "$MAX_ERR" -gt 0 ]]; then
      FIRST_NONZERO=$(echo "$STATS_WITH_CLIENT" | grep -v "errors=0" | head -1 || true)
      POD_WARN+=("  [warn:errors] tunnel error counter reached ${MAX_ERR} — TCP connection failures accumulating")
      POD_WARN+=("    first nonzero: $FIRST_NONZERO")
    fi
  fi

  # 2b. connections=0 while clients=1 (no active TCP conns but controller still registered)
  #     The client's panicIfNoConnectionsForLong() starts a timer when connections=0;
  #     it will panic after upstream-connect-fail-timeout. This is the warning window.
  #     Only flag if we haven't already flagged a full disconnect gap above.
  CONN_ZERO_WITH_CLIENT=$(echo "$STATS_WITH_CLIENT" | grep -E "connections=0" || true)
  if [[ -n "$CONN_ZERO_WITH_CLIENT" && -z "$CLIENTS_ZERO" ]]; then
    COUNT=$(echo "$CONN_ZERO_WITH_CLIENT" | wc -l | tr -d ' ')
    POD_WARN+=("  [warn:no-conns] connections=0 while client registered (${COUNT} stat ticks, ~$((COUNT * 30))s)")
    POD_WARN+=("    first: $(echo "$CONN_ZERO_WITH_CLIENT" | head -1)")
  fi

  # 2c. Broken pipe / write errors on individual TCP connections
  #     These appear before a full WSS drop — the downstream connections start
  #     failing while the WebSocket tunnel itself is still up.
  BROKEN_PIPE=$(echo "$LOGS" | grep -E "broken pipe|write: connection reset|Sending error message for connection" || true)
  if [[ -n "$BROKEN_PIPE" ]]; then
    COUNT=$(echo "$BROKEN_PIPE" | wc -l | tr -d ' ')
    POD_WARN+=("  [warn:write-err] ${COUNT} TCP write errors (broken pipe / connection reset)")
    POD_WARN+=("    sample: $(echo "$BROKEN_PIPE" | head -1)")
  fi

  # 2d. Flat traffic — txBytes not changing across consecutive stat windows
  #     Matches the idle tunnel scenario (CS-3929): tunnel appears connected but
  #     the server stopped routing requests to this session.
  if [[ -n "$STATS_WITH_CLIENT" ]]; then
    TX_VALS=$(echo "$STATS_WITH_CLIENT" | sed 's/.*txBytes=\([0-9]*\).*/\1/' | sort -un)
    TX_UNIQUE=$(echo "$TX_VALS" | wc -l | tr -d ' ')
    STAT_LINES=$(echo "$STATS_WITH_CLIENT" | wc -l | tr -d ' ')
    # Flag only if we have enough stat windows (≥3) and tx didn't change at all
    if [[ "$STAT_LINES" -ge 3 && "$TX_UNIQUE" -eq 1 ]]; then
      POD_WARN+=("  [warn:no-traffic] txBytes unchanged across ${STAT_LINES} stat windows (~$((STAT_LINES * 30))s) — tunnel may be idle/stale")
      POD_WARN+=("    stats: $(echo "$STATS_WITH_CLIENT" | head -1)")
    fi
  fi

  # 2e. I/O timeout on individual TCP connections (before WSS itself drops)
  IO_TIMEOUT=$(echo "$LOGS" | grep -E "i/o timeout" | grep -v "WSS connection" || true)
  if [[ -n "$IO_TIMEOUT" ]]; then
    COUNT=$(echo "$IO_TIMEOUT" | wc -l | tr -d ' ')
    POD_WARN+=("  [warn:io-timeout] ${COUNT} TCP i/o timeouts on individual connections")
    POD_WARN+=("    sample: $(echo "$IO_TIMEOUT" | head -1)")
  fi

  if [[ ${#POD_WARN[@]} -gt 0 ]]; then
    WARN_FINDINGS+=("--- Pod: $POD ---")
    WARN_FINDINGS+=("${POD_WARN[@]}")
  fi
done

# ── output ─────────────────────────────────────────────────────────────────────
if [[ ${#DISC_FINDINGS[@]} -eq 0 && ${#WARN_FINDINGS[@]} -eq 0 ]]; then
  exit 0
fi

echo "[$TIMESTAMP] TUNNEL STATUS REPORT (last ${SINCE})"
echo "Context   : $CONTEXT"
echo "Namespace : $NAMESPACE"
echo "Pods      : ${PODS[*]}"
echo ""

if [[ ${#DISC_FINDINGS[@]} -gt 0 ]]; then
  echo "── DISCONNECTIONS (confirmed) ────────────────────────────"
  for line in "${DISC_FINDINGS[@]}"; do echo "$line"; done
  echo ""
fi

if [[ ${#WARN_FINDINGS[@]} -gt 0 ]]; then
  echo "── EARLY WARNINGS (pre-disconnect signals) ───────────────"
  for line in "${WARN_FINDINGS[@]}"; do echo "$line"; done
  echo ""
fi
