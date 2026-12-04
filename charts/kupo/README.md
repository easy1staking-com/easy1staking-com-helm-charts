# kupo

A Helm chart for [Kupo](https://github.com/CardanoSolutions/kupo), the lightweight chain
indexer for Cardano, as a single-replica StatefulSet with its database on a
`volumeClaimTemplate`.

## What the chart runs

Kupo has two mutually exclusive chain sources. Node mode takes priority and is the default.

- **Node mode** (`ogmios.enabled: false`). Kupo talks to a cardano-node over its node-to-client
  socket, which a `socat` sidecar bridges from TCP (`socat.host` / `socat.port`) to a Unix socket
  inside the pod. Kupo also needs the node's config and genesis files: a `configure` init
  container copies `/opt/cardano/config/<network>/*.json` out of the pinned cardano-node image
  (`cardano.node.image`) into an `emptyDir` mounted at `/config`. Nothing is fetched from the
  network, and the config tracks the image tag you pin.
- **Ogmios mode** (`ogmios.enabled: true`). Kupo reads the chain from an Ogmios instance
  (`ogmios.host` / `ogmios.port`). There is no init container and no sidecar.

Objects rendered for a release whose full name is `<fullname>`:

| Object | Name | When |
|---|---|---|
| StatefulSet | `<fullname>` | always |
| Service (headless, governing) | `<fullname>` | always |
| Service (`NodePort` / `LoadBalancer`) | `<fullname>-ext` | `service.type` is not `ClusterIP` |
| PVC (from the VCT) | `<fullname>-db-<fullname>-0` | always |
| ServiceMonitor | `<fullname>` | `monitoring.enabled` (default on) |
| PrometheusRule | `<fullname>` | `monitoring.enabled` and `monitoring.alerting.enabled` (default off) |

## Values that matter

| Value | Default | Meaning |
|---|---|---|
| `network` | `mainnet` | `mainnet`, `preprod` or `preview`; anything else is refused. Selects the node config and the tip-drift numbers. |
| `ogmios.enabled` | `false` | Ogmios mode instead of node mode. |
| `socat.host`, `socat.port` | | Node mode: where the node's socket is exposed over TCP. |
| `cardano.node.image` | `ghcr.io/intersectmbo/cardano-node:11.1.3` | Node mode: the image the config is copied from. |
| `service.type` | `ClusterIP` | `NodePort` or `LoadBalancer` adds `<fullname>-ext`. |
| `service.nodePort` | `""` | Pins the `-ext` node port (30000-32767); refused with `ClusterIP`. |
| `deferDbIndexes` | `false` | `--defer-db-indexes`. See below. |
| `pruneUtxo` | `false` | `--prune-utxo`. |
| `since` | `origin` | `--since`. |
| `matches` | `[]` | Match patterns; empty means `--match '*'`. |
| `extraEnv` | `[]` | Extra env on the kupo container, e.g. `KUPO_INDEX_*`. |
| `volumeSize` | `20Gi` | Size of the database PVC. The VCT is immutable: size it generously. |

Kupo has no authentication. A `NodePort` is open on every node's interfaces.

## Probes

The chart sets every probe handler itself; an `httpGet`, `exec`, `tcpSocket` or `grpc` key
under any probe is refused. Each probe has an `enabled` switch and its timings as values, and
none renders when `sleep` is set.

- **Startup** (exec, every 10 s, up to 720 failures, i.e. 2 h). Passes as soon as kupo answers
  HTTP on `/health` with **any** status. It deliberately accepts a 503: kupo answers 503 while
  disconnected, and a kupo whose upstream is down at boot would otherwise be restarted once the
  2 h budget ran out, over and over, without that restart fixing anything.
- **Liveness** (exec, every 30 s, 10 failures). Fails only when
  - kupo does not answer HTTP within 5 s, or
  - kupo is connected (`kupo_connection_status` exactly 1) and `kupo_seconds_since_last_block`
    is greater than `livenessProbe.maxSecondsSinceLastBlock` (default 600, must be a positive
    integer).

  A disconnect never restarts kupo: restarting cannot reconnect it to an upstream that is down.
  It makes the pod not-ready and, with alerting on and the default `monitoring.path`, raises
  `KupoDisconnected` instead (see [Monitoring and alerts](#monitoring-and-alerts)). The check
  parses kupo's Prometheus text and **fails open**: a missing metric, or a body or number it
  cannot parse, passes. A change in kupo's `/health` format therefore disables the check rather
  than crash-looping the pod. `livenessProbe.enabled: false` is the quick off.
- **Readiness** (`httpGet /health`). Kupo answers 2xx while connected and 503 while
  disconnected.

## Monitoring and alerts

`monitoring.enabled` (default on) renders a ServiceMonitor labelled
`release: <monitoring.releaseName>` that scrapes `monitoring.path` (default `/metrics`) on port
`http`. Its selector is the selector labels plus `kupo/scrape: "true"`, which only the headless
governing Service carries, so the `-ext` Service is never scraped twice. Needs the
kube-prometheus-stack CRDs.

**Why `/metrics` and not `/health`.** Prometheus drops any scrape that does not answer HTTP 200:
it stores no sample for it, only `up == 0`. Kupo's `/health` answers 503 while disconnected and
202 while syncing, so a ServiceMonitor on `/health` would lose every sample in exactly the states
the alerts exist for: `kupo_connection_status 0` would never be stored and `KupoDisconnected`
could never fire. `/metrics` answers 200 with the same gauges whatever the connection state.

`/metrics` exists in kupo v2.11.0 and later; v2.8.0 has none (it answers 404). For an older
image set `monitoring.path: /health` and know what it loses: no samples while disconnected or
syncing, so `KupoDisconnected` never fires and the other alerts go blind in those states.

`monitoring.alerting.enabled` (default off) adds a PrometheusRule, scoped to this release's
Service and namespace, each alert `for: 5m` at severity `warning`:

| Rule | Fires when |
|---|---|
| `kupo_tip_slot_drift` (record) | `time() - (kupo_most_recent_node_tip - numByronSlots + shelleyFirstSlotTimestamp)` |
| `KupoDisconnected` | `kupo_connection_status == 0` |
| `KupoStalled` | `kupo_seconds_since_last_block > stalledSeconds` (600) |
| `KupoTipDriftAlert` | the node tip lags wall-clock time by more than `tipDriftSeconds` (60) |

The slot-to-time constants come from `network` (mainnet 4492800 / 1596059091, preprod
86400 / 1655769600, preview 0 / 1666656000). A non-empty `monitoring.alerting.tipDrift.*`
overrides them.

## Upgrading from 0.2.0

- **The governing Service becomes headless.** `clusterIP` is immutable, so the apply is
  rejected until the old Service is gone. Delete it once, then sync:
  `kubectl delete service <fullname>`.
- **`service.type: NodePort` / `LoadBalancer` now creates a separate `<fullname>-ext` Service**
  of that type; the governing Service stays headless, because a headless Service cannot be a
  NodePort.
- The `configure` init container no longer uses a git image; the node config now comes from
  `cardano.node.image`. No ConfigMap is rendered any more.
- `deferDbIndexes` now defaults to `false`.

## Migrating from a chart that selected on other labels

The StatefulSet `selector` is immutable. If the chart you are replacing selected the pods on
different labels, the apply is rejected.

1. Delete the StatefulSet once, with a plain delete: `kubectl delete statefulset <fullname>`.
   Do **not** use `--cascade=orphan`: an orphaned old pod keeps holding the name
   `<fullname>-0`, and the new StatefulSet cannot create its own pod until it goes.
2. Sync this chart.

The PVC `<fullname>-db-<fullname>-0` survives the delete, and the new StatefulSet adopts it,
**unless** the old StatefulSet's `persistentVolumeClaimRetentionPolicy` says `Delete` for
`whenDeleted`. Check it before deleting. Keeping the release name keeps the PVC name, so there
is no reindex and no PVC rename.

## The Kupo 2.9 → 2.10+ database migration

Kupo 2.10 and later migrate an older database on first start. The migration is **one-way**: it
adds columns in place, with no reindex, and there is no downgrade. Once a 2.10+ kupo has opened
the database, an older kupo cannot use it. Snapshot the volume first if you may need to roll
back.

## `deferDbIndexes`

`--defer-db-indexes` is for an **initial sync only**: it skips building the database indexes
so a sync from scratch goes faster. Without it, the indexes are built on the first start. Turn
it on for the first sync, then turn it off; the default is `false`.
