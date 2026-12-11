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

## How to run

### Step 1: Confirm kubectl access to the NCH cluster

Run the following command to list available contexts and confirm the NCH cluster context is present:

```bash
kubectl config get-contexts
```

Switch to the NCH cluster context:

```bash
kubectl config use-context <nch-context-name>
```

Replace `<nch-context-name>` with the context name for your NCH cluster, for example `arn:aws:eks:us-west-1:844333597536:cluster/migration-test-821015`.

Expected result: the prompt returns without error and subsequent `kubectl` commands target the NCH cluster.

### Step 2: Verify tunnel pods are running

Confirm that tunnel pods exist in the expected namespace:

```bash
kubectl get pods -n nirmata | grep tunnel
```

Expected result: one or more pods with names starting with `tunnel` are listed with status `Running`. If no pods appear, check the namespace with `kubectl get pods -A | grep tunnel` to find the correct namespace before proceeding.

### Step 3: Make the script executable

Run this once after cloning the repository:

```bash
chmod +x tunnel-disconnect-check.sh
```

### Step 4: Run a manual check

Run the script directly to check the last hour of tunnel logs:

```bash
./tunnel-disconnect-check.sh \
  --context <nch-context-name> \
  --namespace nirmata \
  --since 1h
```

- `--context` is the kubectl context for the NCH cluster where tunnel pods run.
- `--namespace` is the Kubernetes namespace where the tunnel pods are deployed.
- `--since` is the log lookback window.

**No output means the tunnel is healthy.** If issues are found, the script prints a report — see [Reading the output](#reading-the-output).

To check a longer window for historical issues, increase `--since`:

```bash
./tunnel-disconnect-check.sh --context <nch-context-name> --namespace nirmata --since 24h
```

### Step 5: Set up as a cron job

Open the crontab editor on the host where `kubectl` is configured:

```bash
crontab -e
```

Add one of the following entries.

**To append findings to a log file:**

```cron
0 * * * * /full/path/to/tunnel-disconnect-check.sh --context <nch-context-name> --namespace nirmata --since 1h >> /var/log/tunnel-disconnect.log 2>&1
```

**To receive an email when issues are found** (requires a working MTA on the host):

```cron
0 * * * * /full/path/to/tunnel-disconnect-check.sh --context <nch-context-name> --namespace nirmata --since 1h
```

Use the full absolute path to the script. The `--since` value must match the cron interval — `1h` for an hourly job, `30m` for every 30 minutes. A shorter window misses events between runs; a longer window may report the same event twice.

> **Tip:** Verify the cron environment has access to `kubectl` and the correct kubeconfig. Add `KUBECONFIG=/home/<user>/.kube/config` at the top of the crontab if needed.

---

## Reading the output

The script is silent when healthy (exit code 0). When it finds something, it prints a timestamped report with up to two sections.

### Disconnections (confirmed)

These mean the controller already dropped its connection during the lookback window.

```
── DISCONNECTIONS (confirmed) ────────────────────────────
--- Pod: tunnel-0 ---
  [disconnect] controller disconnected 3x
    first: wsstunn.Server: 2026/12/11 09:28:10 ... Publishing client disconnect for client ID=da:26:6e:f3:66:d7
    last : wsstunn.Server: 2026/12/11 09:52:36 ... Publishing client disconnect for client ID=da:26:6e:f3:66:d7
  [gap] controller absent for ~1050s (35 stat ticks at clients=0)
    first: wsstunn.Server: 2026/12/11 09:28:13 ... clients=0 tunnels=0 connections=0 errors=0 ...
  [wss-closed] WebSocket transport closed 3x
    first: wsstunn.Server: 2026/12/11 09:28:10 ... WSS connection ... i/o timeout} closed
```

- `[disconnect]` — the tunnel server confirmed the controller's WebSocket session ended. The count shows how many times it happened; first and last timestamps bound the incident window.
- `[gap]` — the controller was absent for the duration shown. Calculated as the number of 30-second stat ticks where `clients=0`. In the example above, 35 × 30s = 17.5 minutes offline.
- `[wss-closed]` — the underlying WebSocket dropped at the network level. The first log line usually contains the cause, such as `i/o timeout` or `connection reset`.

### Early warnings (pre-disconnect signals)

These mean the tunnel is currently connected but showing signs that often precede a drop.

```
── EARLY WARNINGS (pre-disconnect signals) ───────────────
--- Pod: tunnel-0 ---
  [warn:errors] tunnel error counter reached 24 — TCP connection failures accumulating
    first nonzero: wsstunn.Server: 2026/12/11 09:38:43 ... clients=1 tunnels=1 connections=6 errors=4 ...
  [warn:io-timeout] 3 TCP i/o timeouts on individual connections
    sample: wssconn: 2026/12/11 09:28:10 readPump.go:19: read error: ... i/o timeout
```

- `[warn:errors]` — the cumulative TCP error counter is non-zero. The number shown is the highest value seen across all 30-second stat windows in the lookback period.
- `[warn:no-conns]` — the controller is registered but no active TCP connections exist. The client will recycle itself after `--upstream-connect-fail-timeout`.
- `[warn:write-err]` — individual downstream TCP connections are failing with broken pipe or connection reset errors, while the WebSocket tunnel itself remains up.
- `[warn:no-traffic]` — `txBytes` did not change across three or more consecutive stat windows. The tunnel is connected but no traffic is flowing.
- `[warn:io-timeout]` — TCP-level timeouts on individual connections, not on the WebSocket itself.

---

## Flags reference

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
