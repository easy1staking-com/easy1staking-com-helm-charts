# ogmios

A Helm chart for [Ogmios](https://ogmios.dev), the WebSocket/JSON bridge to a Cardano node's
local (node-to-client) protocols. Image: `cardanosolutions/ogmios`, default tag `v7.0.0` (the
chart's `appVersion`).

## What it runs

One Deployment with two containers:

- **ogmios**, listening on `service.port` (1337), the port named `http`. It serves the
  WebSocket API, `/health` and `/metrics` on that one port.
- **socat-socket-server**, an `alpine/socat` sidecar. Ogmios needs the node's n2c Unix socket;
  the sidecar creates it at `nodeSocketPath` on a shared `emptyDir` and forwards every
  connection over TCP to `socat.host:socat.port`, a node that exposes its socket over TCP. The
  node therefore does not have to share a volume or a pod with Ogmios.

A Service exposes the `http` port. With `monitoring.enabled` (the default) a ServiceMonitor
scrapes it, and with `monitoring.alerting.enabled` a PrometheusRule alerts on it.

## Values that matter

| Value | Default | Meaning |
|---|---|---|
| `network` | `mainnet` | `mainnet`, `preprod` or `preview`; anything else, empty included, is refused. Picks `/config/<network>/cardano-node/config.json` from the image and the tip-drift numbers of the alerts. |
| `nodeConfigPath` | `""` | A non-empty path overrides the network-derived config path. |
| `socat.host` / `socat.port` | `""` / `0` | The node's n2c socket, exposed over TCP. Required in practice. |
| `logLevel` | `info` | Ogmios' `--log-level`. |
| `extraParams.enabled` | `false` | Adds `--include-transaction-cbor --metadata-detailed-schema`. |
| `extraEnv` | `[]` | Extra env entries, appended to the ogmios container. |
| `service.type` | `ClusterIP` | `ClusterIP`, `NodePort` or `LoadBalancer`; anything else is refused. |
| `service.nodePort` | `""` | Pins the node port (30000-32767) for `NodePort` and `LoadBalancer`; refused with `ClusterIP`. Empty lets Kubernetes pick. |
| `fullnameOverride` | `""` | The Deployment and Service name. See Migrating. |
| `startupProbe` / `livenessProbe` / `readinessProbe` | enabled | `enabled` plus timings. |
| `livenessProbe.maxTipAgeSeconds` | `600` | See Probes. |
| `monitoring.enabled` | `true` | ServiceMonitor, labelled `release: <monitoring.releaseName>`. |
| `monitoring.alerting.enabled` | `false` | PrometheusRule. |

Ogmios has no authentication. A `NodePort` or `LoadBalancer` Service opens the full API,
transaction submission included, to anything that can reach it; `ClusterIP` is the default for
that reason.

The presets `values-mainnet.yaml`, `values-preprod.yaml` and `values-preview.yaml` set only
`network`. Setting `network` inline is equivalent; nothing else differs per network.

## Probes

The chart sets every probe handler. An `httpGet`, `exec`, `tcpSocket` or `grpc` key under any of
the three probes is refused at render time; only `enabled` and the timings are values.

What the probes are built on: **Ogmios v7 answers `/health` with HTTP 500 while it is
disconnected from its node**, and the JSON body still carries `connectionStatus`. busybox `wget`
prints no body on a non-2xx status, so the exec probes speak raw HTTP/1.0 through `nc` and read
the response whatever its status.

- **startupProbe** (exec, 60 x 10s) passes as soon as Ogmios answers HTTP at all, on any status.
  A 500 means Ogmios is up and waiting for its node; the startup probe only asks whether the
  process is serving, so a node that is still down does not stop Ogmios from starting.
- **livenessProbe** (exec, every 30s, 10 failures) fails when:
  - nothing answers on `127.0.0.1:<service.port>/health`;
  - `connectionStatus` is `"disconnected"`;
  - `lastTipUpdate` is `null`;
  - `lastTipUpdate` is older than `livenessProbe.maxTipAgeSeconds` (default 600).

  Everything else **fails open**: a missing field, a body that is not the expected JSON, a
  timestamp `date` refuses, or a non-2xx status with a body it does not recognise all pass. The
  probe parses the `/health` JSON, so a format change in a later Ogmios disables it rather than
  restarting a healthy pod. `livenessProbe.enabled: false` is the quick off.

  `maxTipAgeSeconds` must be a positive integer; anything else is refused at render time.

  A disconnect restarts Ogmios. That is deliberate: while the node is down the restart is
  harmless and repeats about every five minutes until the node returns.
- **readinessProbe** is an `httpGet` on `/health`: ready while Ogmios answers 2xx/3xx, so a
  disconnected Ogmios (500) is taken out of the Service endpoints.

## Monitoring and alerts

- **ServiceMonitor** (`monitoring.enabled`, on by default): scrapes `/metrics` on the port named
  `http`, in the release namespace, selecting the Service by its selector labels plus
  `ogmios/scrape: "true"`, a label only the Service carries. It needs the kube-prometheus-stack
  CRDs; set `monitoring.enabled: false` on a cluster without them.
- **PrometheusRule** (`monitoring.alerting.enabled`, off by default). Every expression is scoped
  to `service="<fullname>",namespace="<release namespace>"`, so several releases do not alert on
  each other's series. Both alerts are `for: 5m`, `severity: warning`.
  - `OgmiosDisconnected`: `ogmios_connected == 0`.
  - `OgmiosTipDriftAlert`: the tip lags wall-clock time by more than
    `monitoring.alerting.tipDriftSeconds` (60). The tip's time is computed from
    `ogmios_tip_slot` with per-network numbers (`numByronSlots`, `shelleyFirstSlotTimestamp`)
    derived from `network`; a non-empty `monitoring.alerting.tipDrift.*` value overrides them.
  - A recording rule `ogmios_tip_slot_drift` carries the same drift in seconds.

## Migrating

From this chart's 0.0.1 releases, or from a local ogmios chart:

- **Names.** Without an override, the Deployment and Service are named `<release>` when the
  release name contains `ogmios`, otherwise `<release>-ogmios`. To keep an existing name such as
  `ogmios-<name>-ogmios`, set `fullnameOverride: ogmios-<name>-ogmios`.
- **Selector.** The Deployment selector is `app.kubernetes.io/name` plus
  `app.kubernetes.io/instance`. A Deployment's selector is immutable, so when the existing one
  differs, delete the Deployment once (`kubectl delete deployment <name>`), then sync. Ogmios
  holds no state, so the only cost is a short gap in service.
- **Port name.** The Service and container port is named `http`. Update any ServiceMonitor,
  Ingress or consumer that referred to the port by another name (the old ServiceMonitor named
  port `"1337"`, which never matched anything).
- **sanchonet** is no longer a preset: the v7 image ships no sanchonet config, and
  `network: sanchonet` is refused. Point `nodeConfigPath` at a mounted config if you need it.
- **Presets** set only `network`; the old presets' NodePort pins are gone, and the default
  Service is `ClusterIP`.
- **`logLevel`** now defaults to `info` (it was `Debug`).
- **`monitoring.enabled`** now defaults to `true`: install the kube-prometheus-stack CRDs or
  turn it off.
- The old `livenessProbe.httpGet` / `readinessProbe.httpGet` values are refused; delete them
  from your values.
