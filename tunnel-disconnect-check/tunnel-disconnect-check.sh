#!/usr/bin/env bash
# tunnel-disconnect-check.sh
# Checks tunnel server pods for controller disconnection events.
# Designed for cron — silent on healthy, prints findings otherwise.
#
# Usage:  ./tunnel-disconnect-check.sh [--since 15m] [--namespace default] [--context <ctx>]
# Cron:   */15 * * * * /path/to/tunnel-disconnect-check.sh --since 15m >> /var/log/tunnel-check.log 2>&1
set -euo pipefail

# ── defaults ───────────────────────────────────────────────────────────────────
SINCE="15m"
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

# ── per-pod check ──────────────────────────────────────────────────────────────
FINDINGS=()

for POD in "${PODS[@]}"; do
  LOGS=$($KUBECTL logs "$POD" --since="$SINCE" 2>/dev/null || true)
  [[ -z "$LOGS" ]] && continue

  POD_FINDINGS=()

  # 1. Controller-level disconnect: wsstunn confirmed the client session ended
  DISC=$(echo "$LOGS" | grep "Publishing client disconnect" || true)
  if [[ -n "$DISC" ]]; then
    COUNT=$(echo "$DISC" | wc -l | tr -d ' ')
    FIRST=$(echo "$DISC" | head -1)
    LAST=$(echo "$DISC"  | tail -1)
    POD_FINDINGS+=("  [disconnect] controller disconnected ${COUNT}x in last ${SINCE}")
    POD_FINDINGS+=("    first: $FIRST")
    [[ "$COUNT" -gt 1 ]] && POD_FINDINGS+=("    last : $LAST")
  fi

  # 2. clients>0 → clients=0 transition in stats (controller dropped mid-window)
  #    Only flag if the window also contained a clients>0 line (not a permanently-idle pod)
  HAD_CLIENT=$(echo "$LOGS" | grep -E "server\.go:[0-9]+: clients=[1-9]" || true)
  CLIENTS_ZERO=$(echo "$LOGS" | grep -E "server\.go:[0-9]+: clients=0 tunnels=0" || true)
  if [[ -n "$HAD_CLIENT" && -n "$CLIENTS_ZERO" ]]; then
    ZERO_COUNT=$(echo "$CLIENTS_ZERO" | wc -l | tr -d ' ')
    FIRST_ZERO=$(echo "$CLIENTS_ZERO" | head -1)
    POD_FINDINGS+=("  [gap] clients=0 seen ${ZERO_COUNT}x (controller absent for ~$((ZERO_COUNT * 30))s)")
    POD_FINDINGS+=("    first: $FIRST_ZERO")
  fi

  # 3. WSS transport closed on the server side
  WSS_CLOSED=$(echo "$LOGS" | grep -E "WSS connection .* closed" || true)
  if [[ -n "$WSS_CLOSED" ]]; then
    COUNT=$(echo "$WSS_CLOSED" | wc -l | tr -d ' ')
    FIRST=$(echo "$WSS_CLOSED" | head -1)
    POD_FINDINGS+=("  [wss] WebSocket connection closed ${COUNT}x")
    POD_FINDINGS+=("    first: $FIRST")
  fi

  [[ ${#POD_FINDINGS[@]} -eq 0 ]] && continue

  FINDINGS+=("--- Pod: $POD ---")
  FINDINGS+=("${POD_FINDINGS[@]}")
done

# ── output ─────────────────────────────────────────────────────────────────────
if [[ ${#FINDINGS[@]} -eq 0 ]]; then
  # Silent on clean — cron only sends mail when there is output
  exit 0
fi

echo "[$TIMESTAMP] TUNNEL DISCONNECTION DETECTED (last ${SINCE})"
echo "Context   : $CONTEXT"
echo "Namespace : $NAMESPACE"
echo "Pods      : ${PODS[*]}"
echo ""
for line in "${FINDINGS[@]}"; do
  echo "  $line"
done
echo ""
