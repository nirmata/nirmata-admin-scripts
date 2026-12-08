# tunnel-disconnect-check

Monitors the Nirmata tunnel server pods for controller disconnection events. Designed to run as a cron job — silent when healthy, prints a summary when a disconnection is detected.

## Background

The Nirmata `nirmata-kube-controller` runs on each managed (downstream) cluster and maintains a persistent WebSocket tunnel to the Nirmata Control Hub (NCH). The tunnel server (`go-tunnel-server`) runs on the NCH cluster and brokers traffic between NCH and the downstream cluster.

Three types of events in the tunnel server logs indicate a controller dropped its connection:

| Event | Log pattern | Meaning |
|---|---|---|
| Controller disconnect | `Publishing client disconnect for client ID=...` | The wsstunn server confirmed the controller's WebSocket session ended |
| Connection gap | Stats line `clients=0 tunnels=0` after a `clients=1` window | No controller was registered during that interval (~30s per stat tick) |
| WSS transport drop | `WSS connection ... closed: ... i/o timeout` | The underlying WebSocket closed at the network level before a clean disconnect |

## Requirements

- `kubectl` with access to the tunnel server cluster
- `bash` 4+
- A kubeconfig context pointing to the NCH cluster where tunnel pods run

## Usage

```bash
./tunnel-disconnect-check.sh [--since <duration>] [--namespace <ns>] [--context <ctx>]
```

| Flag | Default | Description |
|---|---|---|
| `--since` | `15m` | Look back this far in tunnel pod logs. Should match your cron interval |
| `--namespace` | `default` | Kubernetes namespace where the tunnel pods run |
| `--context` | `arn:aws:eks:us-west-1:844333597536:cluster/migration-test-821015` | kubectl context for the NCH cluster |

## Output

**Healthy — no output, exit 0:**
```
(nothing)
```

**Disconnection detected:**
```
[2026-12-08T06:21:00Z] TUNNEL DISCONNECTION DETECTED (last 15m)
Context   : arn:aws:eks:us-west-1:844333597536:cluster/migration-test-821015
Namespace : default
Pods      : tunnel-0 tunnel-1

  --- Pod: tunnel-1 ---
    [disconnect] controller disconnected 1x in last 15m
      first: wsstunn.Server: 2026/12/08 06:20:51 server.go:331: Publishing client disconnect for client ID=be:a3:14:f6:7e:e7 token=d933e3ec-...
    [gap] clients=0 seen 36x (controller absent for ~1080s)
      first: wsstunn.Server: 2026/12/08 06:20:59 server.go:117: clients=0 tunnels=0 connections=0 errors=0 txBytes=0 rxBytes=0
    [wss] WebSocket connection closed 1x
      first: wsstunn.Server: 2026/12/08 06:20:51 wss.go:50: WSS connection ... i/o timeout} closed
```

The `[gap]` count × 30s gives an approximate duration the controller was absent. In the example above, 36 × 30s = ~18 minutes offline before it reconnected.

## Cron setup

### Append to a log file

```cron
*/15 * * * * /path/to/tunnel-disconnect-check.sh --since 15m >> /var/log/tunnel-disconnect.log 2>&1
```

### Email on disconnection (default cron behaviour)

Cron sends the output as email when stdout is non-empty. With a correctly configured MTA:

```cron
*/15 * * * * /path/to/tunnel-disconnect-check.sh --since 15m
```

### Custom context or namespace

```cron
*/15 * * * * /path/to/tunnel-disconnect-check.sh \
  --since 15m \
  --context arn:aws:eks:us-west-1:123456789:cluster/my-nch \
  --namespace nirmata-tunnel
```

> **Note:** Match `--since` to your cron interval exactly. If the cron runs every 15 minutes, use `--since 15m`. A shorter window misses events; a longer window may double-report across runs.

## What it does NOT check

- The `nirmata-kube-controller` pod logs on the downstream cluster (see `tunnel-health-check.sh` for that)
- Individual downstream TCP connection teardowns (`Sending disconnect for <uuid>`) — these are normal per-request connection closures, not controller-level events
- The events/metrics WebSocket (`/k8sChangeEvents`, `/k8sClusterEvents`) — these use a separate connection and are covered by `tunnel-health-check.sh`

## Interpreting results

| Finding | Likely cause | Action |
|---|---|---|
| `i/o timeout` in WSS closed line | Network interruption between downstream cluster and NCH | Check network path, NACLs, security groups |
| Multiple disconnects in a short window | Controller pod restarting (OOMKilled, `upstream-connect-fail-timeout` hit) | Check controller pod events: `kubectl get events -n nirmata` |
| Long `clients=0` gap without a disconnect line | Tunnel server restarted and lost the client record | Check tunnel pod restarts: `kubectl get pods -n default` |
| Disconnect immediately followed by reconnect (<60s gap) | Transient network blip | Usually self-healing; monitor for recurrence |
