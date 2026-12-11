# tunnel-disconnect-check

Monitors the Nirmata tunnel server pods for controller disconnection events and early warning signs. Designed to run as a cron job — silent when healthy, prints a summary when issues are detected.

## Background

The Nirmata `nirmata-kube-controller` runs on each managed (downstream) cluster and maintains a persistent WebSocket tunnel to the Nirmata Control Hub (NCH). The tunnel server (`go-tunnel-server`) runs on the NCH cluster and brokers traffic between NCH and the downstream cluster.

The script checks for two classes of problem by reading tunnel server pod logs:

**Confirmed disconnections** — the controller already dropped its connection.

**Early warnings** — signals visible in logs before a disconnect occurs, derived from the internal stats and error tracking in `go-wsstunn`.

## Requirements

- `kubectl` with access to the tunnel server cluster
- `bash` 4+
- A kubeconfig context pointing to the NCH cluster where tunnel pods run

## Usage

```bash
./tunnel-disconnect-check.sh [--since 1h] [--namespace nirmata] [--context <ctx>]
```

| Flag | Default | Description |
|---|---|---|
| `--since` | `1h` | Look back this far in tunnel pod logs. Should match your cron interval |
| `--namespace` | `default` | Kubernetes namespace where the tunnel pods run |
| `--context` | `arn:aws:eks:us-west-1:844333597536:cluster/migration-test-821015` | kubectl context for the NCH cluster |

## What it checks

### Confirmed disconnections

| Check | Log pattern | Meaning |
|---|---|---|
| `[disconnect]` | `Publishing client disconnect for client ID=...` | wsstunn server confirmed the controller's WebSocket session ended |
| `[gap]` | Stats `clients=0 tunnels=0` after a `clients=1` window | Controller was absent; gap × 30s = approximate downtime |
| `[wss-closed]` | `WSS connection ... closed: ... i/o timeout` | WebSocket transport dropped at the network level |

### Early warnings

These do not mean a disconnect has occurred, but indicate degradation that is likely to cause one.

| Check | Log pattern | Why it matters |
|---|---|---|
| `[warn:errors]` | `errors=N` rising in stats line | `TunnelStats.Errors` increments on every failed TCP connection setup. A growing count means connections are failing repeatedly while the tunnel stays up |
| `[warn:no-conns]` | `connections=0` while `clients=1` in stats | The controller is registered but no active TCP connections exist. The client starts a countdown timer (`panicIfNoConnectionsForLong`) and will recycle itself after `--upstream-connect-fail-timeout` |
| `[warn:write-err]` | `broken pipe` / `connection reset` / `Sending error message for connection` | Downstream TCP connections are failing while the WebSocket tunnel itself is still up — often precedes a full drop |
| `[warn:no-traffic]` | `txBytes` unchanged across ≥3 consecutive stat windows | No traffic flowing despite the tunnel being connected. Matches the CS-3929 idle tunnel scenario where the server stopped routing requests to this session |
| `[warn:io-timeout]` | `i/o timeout` on individual connections (not the WSS itself) | TCP-level timeouts on connections before the WebSocket drops |

## Output

**Healthy — no output, exit 0:**
```
(nothing)
```

**Issues found:**
```
[2026-12-11T09:35:00Z] TUNNEL STATUS REPORT (last 1h)
Context   : arn:aws:eks:us-west-1:844333597536:cluster/migration-test-821015
Namespace : nirmata
Pods      : tunnel-0

── DISCONNECTIONS (confirmed) ────────────────────────────
--- Pod: tunnel-0 ---
  [disconnect] controller disconnected 3x
    first: wsstunn.Server: 2026/12/11 09:28:10 server.go:390: Publishing client disconnect for client ID=da:26:6e:f3:66:d7 token=71857935-...
    last : wsstunn.Server: 2026/12/11 09:52:36 server.go:390: Publishing client disconnect for client ID=da:26:6e:f3:66:d7 token=71857935-...
  [gap] controller absent for ~1050s (35 stat ticks at clients=0)
    first: wsstunn.Server: 2026/12/11 09:28:13 server.go:133: clients=0 tunnels=0 connections=0 errors=0 ...
  [wss-closed] WebSocket transport closed 3x
    first: wsstunn.Server: 2026/12/11 09:28:10 wss.go:51: WSS connection ... i/o timeout} closed

── EARLY WARNINGS (pre-disconnect signals) ───────────────
--- Pod: tunnel-0 ---
  [warn:errors] tunnel error counter reached 24 — TCP connection failures accumulating
    first nonzero: wsstunn.Server: 2026/12/11 09:38:43 server.go:133: clients=1 tunnels=1 connections=6 errors=4 ...
  [warn:io-timeout] 3 TCP i/o timeouts on individual connections
    sample: wssconn: 2026/12/11 09:28:10 readPump.go:19: read error: read tcp ...: i/o timeout
```

## Cron setup

### Append to a log file

```cron
0 * * * * /path/to/tunnel-disconnect-check.sh --since 1h --namespace nirmata >> /var/log/tunnel-disconnect.log 2>&1
```

### Email on issues (default cron behaviour)

Cron sends output as email when stdout is non-empty. With a correctly configured MTA:

```cron
0 * * * * /path/to/tunnel-disconnect-check.sh --since 1h --namespace nirmata
```

### Custom context or namespace

```cron
0 * * * * /path/to/tunnel-disconnect-check.sh \
  --since 1h \
  --context arn:aws:eks:us-west-1:123456789:cluster/my-nch \
  --namespace nirmata
```

> **Note:** Match `--since` to your cron interval exactly. If the cron runs every hour, use `--since 1h`. A shorter window misses events; a longer window may double-report across runs.

## Interpreting results

| Finding | Likely cause | Action |
|---|---|---|
| `[disconnect]` + `i/o timeout` | Network interruption between downstream cluster and NCH | Check network path, NACLs, security groups between the kube-controller pod and NCH |
| Multiple disconnects in a short window | Controller pod restarting (OOMKilled, upstream-connect-fail-timeout hit) | `kubectl get events -n nirmata` on downstream cluster |
| Long `[gap]` without a `[disconnect]` line | Tunnel server restarted and lost the client record | Check tunnel pod restarts: `kubectl get pods -n nirmata` on NCH cluster |
| Disconnect immediately followed by reconnect (<60s gap) | Transient network blip | Usually self-healing; monitor for recurrence |
| `[warn:errors]` rising | Downstream kube-apiserver unreachable or overloaded | Check apiserver health on the downstream cluster |
| `[warn:no-conns]` sustained | Idle tunnel (CS-3929) — server not routing to this session | Check if tunnel server was restarted recently; consider reducing `--tunnel-idle-reconnect-timeout` |
| `[warn:write-err]` | Downstream TCP connections being reset by a firewall or proxy | Check for connection-limiting policies between NCH and the downstream cluster |
| `[warn:no-traffic]` | Stale session — tunnel connected but server routing to a different session | Recycle the kube-controller pod to re-establish a fresh session |

## What it does NOT check

- The `nirmata-kube-controller` pod logs on the downstream cluster
- Individual downstream TCP connection teardowns (`Sending disconnect for <uuid>`) — these are normal per-request closures
- The events/metrics WebSocket (`/k8sChangeEvents`, `/k8sClusterEvents`) — separate connections not visible in tunnel server logs
