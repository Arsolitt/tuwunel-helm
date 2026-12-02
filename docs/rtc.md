# Matrix RTC with LiveKit (Element Call)

> Turn on Matrix RTC in the chart: the objects `rtc.enabled` deploys, the two network modes for media, and the values that wire Element Call to LiveKit.

## Table of Contents

- [What the RTC option deploys](#what-the-rtc-option-deploys)
- [Prerequisites](#prerequisites)
- [Quick start (default `hostNetwork` mode)](#quick-start-default-hostnetwork-mode)
- [`pod` network mode](#pod-network-mode)
- [What the chart derives](#what-the-chart-derives)
- [Native token minting (`rtc.native.enabled`)](#native-token-minting-rtcnativeenabled)
- [RTC ingress and Gateway routes](#rtc-ingress-and-gateway-routes)
- [TURN](#turn)
- [Values reference](#values-reference)
- [Troubleshooting](#troubleshooting)

---

## What the RTC option deploys

`rtc.enabled: true` adds a MatrixRTC focus next to the homeserver: the LiveKit SFU carries media, and `lk-jwt-service` mints LiveKit access tokens and serves the HTTP endpoints clients call. `rtc.native.enabled: true` replaces that service with tuwunel's own MSC4195 token endpoint: the homeserver mints the tokens, no JWT workload is deployed, and the RTC host routes only to LiveKit ([Native token minting](#native-token-minting-rtcnativeenabled)). Every template under `rtc/` is gated by `rtc.enabled`, and the values schema requires `rtc.domain` whenever it is true, as a non-empty bare lowercase DNS name: the domain is what `LIVEKIT_URL` / `[global.livekit]`, the RTC route host and the homeserver's discovery record are built from, and the chart adds the `https://`/`wss://` part itself ([Prerequisites](#2-rtcdomain-and-dns)).

Throughout this page `<fullname>` is `fullnameOverride` when set, otherwise the release name if it contains `tuwunel`, otherwise `<release>-tuwunel`. A release named `matrix` therefore renders `matrix-tuwunel-jwt`, `matrix-tuwunel-livekit`, and so on.

With `rtc.enabled: true`, `rtc.native.enabled` false, and neither ingress nor Gateway API enabled, the chart renders exactly five RTC objects:

| Kind | Name | What it is |
|---|---|---|
| Deployment | `<fullname>-jwt` | `lk-jwt-service`: token minting, `/get_token` and friends (not rendered with `rtc.native.enabled`) |
| Service | `<fullname>-jwt` | `ClusterIP`, port `8080` (`http`) — the only JWT backend (not rendered with `rtc.native.enabled`) |
| Deployment | `<fullname>-livekit` | LiveKit SFU; mounts the config rendered by an init container |
| Service | `<fullname>-livekit` | `http` `7880/TCP` and `rtc-tcp` `7881/TCP` (plus `rtc-udp` in `pod` mode) |
| ConfigMap | `<fullname>-livekit` | the `livekit.yaml` template (`/tmp/config/livekit.yaml` after `envsubst`) |

Optional objects, each behind its own switch:

| Switch | Kind | Name |
|---|---|---|
| `rtc.ingress.enabled` | Ingress | `<fullname>-rtc` |
| `rtc.gateway.enabled` | HTTPRoute | `<fullname>-rtc` |
| `rtc.livekit.gateway.udpRoute` | UDPRoute | `<fullname>-livekit-udp` |
| `rtc.livekit.gateway.tcpRoute` | TCPRoute | `<fullname>-livekit-tcp` |

Every object carries `app.kubernetes.io/component` — `rtc-jwt`, `rtc-livekit` or `rtc-ingress` — which is the label the chart README's troubleshooting selectors key on. (`app.kubernetes.io/name=tuwunel` matches the RTC pods too, so a guessed selector returns an empty list that looks like "nothing was deployed".)

Image pins, all with `pullPolicy: IfNotPresent`:

| Component | Image | Default tag |
|---|---|---|
| JWT service (only without `rtc.native.enabled`) | `ghcr.io/element-hq/lk-jwt-service` | `0.10.0` |
| LiveKit server | `livekit/livekit-server` | `v1.13.7` |
| Config processor (init container) | `initContainer.image`, default `dibi/envsubst` | `1` |

The RTC Deployments are hardcoded to `replicas: 1` (only LiveKit's exists with native minting); LiveKit uses `strategy: Recreate` (it has to replace a `hostNetwork` pod), so every `livekit.yaml` change restarts it with a gap in service — a `LiveKit` config change rolls the pod through the `checksum/livekit-config` annotation, so time those like any restart ([Day-2 operations](./operations.md)).

### What the chart changes on the homeserver side

What the chart writes depends on the token source. Without native minting it is one key: when `rtc.enabled` is true and `rtc.domain` is set, the chart injects `config.global.well_known.livekit_url = https://<rtc.domain>` into the rendered `config.toml` ([Configuring the server](./configuration.md)). With `rtc.native.enabled` it injects `[global.livekit]` (`url = "wss://<rtc.domain>"`, `api_key = "${LIVEKIT_KEY}"`, `api_secret = "${LIVEKIT_SECRET}"`) and one `[[global.well_known.rtc_transports]]` entry (`type = "livekit"`, the same `wss://` URL), and no `livekit_url`. Your own values win: the non-native `livekit_url` injection is skipped when `livekit_url` or `rtc_transports` already exists, and each native key is only added when absent - a `livekit_url` you set in native mode is left as it is. Nothing else is written to the homeserver config.

> **Note:** the injection never touches `well_known.client`, so an RTC-enabled install still needs its own `.well-known/matrix/client` setup — that belongs to the homeserver's exposure, not to LiveKit ([Exposing the homeserver with Ingress](./ingress.md)).

## Prerequisites

### 1. A LiveKit key/secret

The chart wires everything else itself and only needs the API credentials. Generate a 20-hex-character key and a 64-hex-character secret and store them in one Secret:

```console
$ LIVEKIT_KEY=$(openssl rand -hex 10)
$ LIVEKIT_SECRET=$(openssl rand -hex 32)
$ kubectl create secret generic livekit-secrets \
    --from-literal=LIVEKIT_KEY=$LIVEKIT_KEY \
    --from-literal=LIVEKIT_SECRET=$LIVEKIT_SECRET
```

Both workloads reference it through `envFromSecret`, whose format is `secret-name/key-name`:

```yaml
rtc:
  jwt:
    envFromSecret:
      LIVEKIT_KEY: livekit-secrets/LIVEKIT_KEY
      LIVEKIT_SECRET: livekit-secrets/LIVEKIT_SECRET
  livekit:
    envFromSecret:
      LIVEKIT_KEY: livekit-secrets/LIVEKIT_KEY
      LIVEKIT_SECRET: livekit-secrets/LIVEKIT_SECRET
```

The secret name is yours to choose, but there is only **one resolved credential map** for the
LiveKit side and the native path. `tuwunel.livekitSecret` resolves it once:

- `rtc.livekit.envFromSecret` is the base map; the LiveKit init container substitutes
  `LIVEKIT_KEY`/`LIVEKIT_SECRET` into `livekit.yaml` (`keys`, `webhook.api_key`) from it.
- `rtc.native.envFromSecret` wins when `rtc.native.enabled` is true and it is set; otherwise the
  resolved map falls back to `rtc.livekit.envFromSecret`. That fallback is what keeps a native
  release on one value during the cutover.
- If both maps are set they must be equal. Two different maps fail the render, because the token
  issuer and the media server would disagree:

  ```text
  rtc.native.envFromSecret ({"LIVEKIT_KEY":"livekit-native/LIVEKIT_KEY"}) and rtc.livekit.envFromSecret ({"LIVEKIT_KEY":"livekit-media/LIVEKIT_KEY"}) disagree: both RTC pods read one credential map, so set the same LIVEKIT_KEY/LIVEKIT_SECRET in both or in the one that is enabled
  ```

- With `rtc.enabled` true the resolved map has to contain both `LIVEKIT_KEY` and `LIVEKIT_SECRET`; a
  missing pair fails the render instead of letting `envsubst` write empty placeholders. Without
  native minting the message names `rtc.livekit.envFromSecret`; with it, `rtc.native.enabled`.

The JWT Deployment does **not** inherit that map. `rtc.jwt.envFromSecret` is its own setting: when it
is set it must equal the resolved LiveKit map, and when it is empty the key pair has to come from
`rtc.jwt.env` or `rtc.jwt.envRaw` (both `LIVEKIT_KEY` and `LIVEKIT_SECRET`), or the render fails. The
JWT service signs with the key LiveKit validates, so a different secret or key name would make every
issued token invalid ([Secrets and hardening](./security.md)). With `rtc.native.enabled` there is no
JWT workload: the pair is set on the tuwunel init container and substituted into `config.toml`.

`imagePullSecrets` reaches both RTC Deployments as well as the StatefulSet and the `helm test` pod,
so a private-registry install needs no extra wiring for the RTC images.

### 2. `rtc.domain` and DNS

`rtc.domain` is the host clients reach the focus on, and it is not the homeserver host. It has to be a bare lowercase DNS name: the chart writes it verbatim into the RTC Ingress rule host and the RTC HTTPRoute hostname, and it prefixes the scheme itself — `https://<rtc.domain>` for the `livekit_url` it injects into `config.toml` (without native minting), `wss://<rtc.domain>` for the derived `LIVEKIT_URL`, the native `[global.livekit]` URL and the compatibility transport entry. A scheme in the value is what used to render `https://https://rtc.ci.example` (and `wss://wss://…` on the JWT side) next to a host the API server refuses, so the schema's enabled branch pins the value to `^[a-z0-9]([-a-z0-9]*[a-z0-9])?(\.[a-z0-9]([-a-z0-9]*[a-z0-9])?)*$` — a scheme, a port, uppercase and underscores are all rejected before any template runs:

```text
Error: values don't meet the specifications of the schema(s) in the following chart(s):
tuwunel:
- at '/rtc/domain': 'https://rtc.ci.example' does not match pattern '^[a-z0-9]([-a-z0-9]*[a-z0-9])?(\\.[a-z0-9]([-a-z0-9]*[a-z0-9])?)*$'
```

The same render of `rtc.domain: "rtc.ci.example:8448"`, `"RTC.ci.example"` or `"rtc_ci.example"` fails on the same line with the value it read. Where the domain points depends on the network mode:

| Mode | `rtc.domain` must resolve to |
|---|---|
| `hostNetwork` (default) | the IP of the node the LiveKit pod lands on |
| `pod` | the Service address (a `LoadBalancer`/`NodePort` address), not a node |

The domain is also not allowed to be a homeserver host. When the RTC Gateway route and the
homeserver Gateway routes both render, the chart compares the normalised `rtc.domain` only with the
hosts those routes actually carry: `server_name` when `includeServerName` emits it, the delegated
domain (`config.global.well_known.server`) when it is set, and every `gateway.hostnames` entry. An
excluded `server_name` reaches no hostname and is not compared, so an IP literal (a legal Matrix
name, not a DNS host) is fine there. A match fails the render rather than attaching two path sets
to one listener host:

```text
rtc.domain "matrix.ci.example" collides with the homeserver exposure host server_name (matrix.ci.example): the RTC HTTPRoute would claim a hostname the homeserver routes already serve, and the two path sets would compete for it; give the RTC gateway a hostname of its own
```

The Ingress path does not carry that check - an Ingress rule for the same host simply competes at
the controller - so keep `rtc.domain` separate from the homeserver host in every mode.

### 3. TLS or a plain HTTP host

The chart references an existing TLS Secret for the RTC host (`rtc.ingress.tlsSecretName`, default `<fullname>-rtc-tls`) and creates no certificate. Either add a cert-manager annotation or create the Secret yourself — a TLS block pointing at a missing Secret leaves the host without a working listener ([Exposing the homeserver with Ingress](./ingress.md)).

### 4. Nothing else

`LIVEKIT_URL`, `LIVEKIT_FULL_ACCESS_HOMESERVERS`, `LIVEKIT_JWT_BIND`, the LiveKit `keys` entry, the webhook URL and `livekit_url` all follow from `rtc.domain` and `server_name` — see [What the chart derives](#what-the-chart-derives). With `rtc.native.enabled`, `[global.livekit]`, the compatibility `rtc_transports` entry and the `/_tuwunel/livekit/webhook` URL follow from the same two values instead.

## Quick start (default `hostNetwork` mode)

Start from `charts/tuwunel/ci/rtc-values.yaml`: it enables RTC, sources the credentials from the Secret, exposes the RTC host through an nginx Ingress with TLS, and deliberately leaves every derived value unset.

```yaml
server_name: matrix.ci.example

rtc:
  enabled: true
  domain: rtc.ci.example

  jwt:
    envFromSecret:
      LIVEKIT_KEY: livekit-secrets/LIVEKIT_KEY
      LIVEKIT_SECRET: livekit-secrets/LIVEKIT_SECRET

  livekit:
    envFromSecret:
      LIVEKIT_KEY: livekit-secrets/LIVEKIT_KEY
      LIVEKIT_SECRET: livekit-secrets/LIVEKIT_SECRET

  ingress:
    enabled: true
    class: nginx
    tls: true
    tlsSecretName: rtc-ci-tls
    annotations:
      cert-manager.io/cluster-issuer: letsencrypt-prod

config:
  global:
    allow_federation: false
```

`networkMode` is unset, so it keeps its default `hostNetwork`. Install it:

```console
$ helm install matrix tuwunel/tuwunel -f values.yaml
```

For native token minting the shape is the same with `native.enabled: true` and the credentials on
`rtc.livekit.envFromSecret` (`charts/tuwunel/ci/rtc-native-values.yaml` is the fixture): the JWT
workload and its image disappear, and the homeserver mints the tokens.

`hostNetwork: true` means the pod shares the node's network namespace, so clients connect to the node's address — not to the Service. The ports clients need are node ports and each one needs a firewall rule:

| Port | Source | Purpose |
|---|---|---|
| `7880/tcp` | `rtc.livekit.config.port` | LiveKit HTTP API (also the Ingress catch-all backend) |
| `7881/tcp` | `rtc.livekit.config.rtc.tcp_port` | RTC TCP |
| `50100-50200/udp` | `rtc.livekit.config.rtc.port_range_start` / `port_range_end` | RTC UDP media |

`rtc.livekit.config.port` is one value behind four manifests — the LiveKit container port, the port of `<fullname>-livekit`, and the backend port of the RTC Ingress and the RTC HTTPRoute — so it has to be a port number: digits only, 1–65535, and never empty. Both mistakes are refused at render time, before any of the four objects is written, with the messages quoted in [Troubleshooting](#troubleshooting).

The other ports have their own cross-field rules, because the values schema can only bound each one
separately:

| Rule | Refused combination |
|---|---|
| digits only, 1–65535 | a non-numeric `port`, `tcp_port`, `udp_port`, `port_range_start` or `port_range_end`; a range in a single-port key; a number outside the port range |
| distinct TCP ports | `rtc.livekit.config.port` equal to `rtc.livekit.config.rtc.tcp_port` — the Service would declare two TCP entries with the same number |
| ordered UDP range | `port_range_start` greater than `port_range_end` |
| TCP outside the UDP range | `tcp_port` inside `port_range_start`–`port_range_end`, since LiveKit would bind one number for two purposes |
| both range halves or neither | only one of `port_range_start`/`port_range_end` set in `hostNetwork` mode |

The homeserver's own `service.port` is separately pinned to 1024–65535 by the schema; in native
minting mode it also builds the webhook URL the LiveKit pod calls, so it is part of the RTC path even
though it is not an `rtc.*` value.

Point `rtc.domain` at that node's address, and pin the pod to that node with the placement knobs so the DNS record keeps matching — for example with Kubernetes' built-in `kubernetes.io/hostname` label, or whatever label your nodes carry:

```yaml
rtc:
  livekit:
    nodeSelector:
      kubernetes.io/hostname: node-1
```

Because LiveKit runs with `hostNetwork: true` and `dnsPolicy: ClusterFirstWithHostNet` (the chart sets it so the webhook target resolves — `<fullname>-jwt` without native minting, the homeserver's own `<fullname>.<namespace>.svc` with it), the LiveKit Service is still rendered, but it carries only these ports: `http` `7880/TCP`, `rtc-tcp` `7881/TCP`, and `metrics` (`metrics.serviceMonitor.port`, default `6789/TCP`, `targetPort: metrics`) when `metrics.serviceMonitor.enabled: true`. There is no `rtc-udp` port in this mode, and media never flows through the Service. ICE candidates come from `rtc.livekit.config.rtc.use_external_ip: true` (the default, which asks an external service for the advertised address) or from `node_ip` while `use_external_ip` is false. Add `external_ip_only: true` when clients are offered unreachable bridge addresses such as `docker0`.

The pod itself is non-root by default: `rtc.livekit.podSecurityContext` sets `runAsNonRoot: true`, `runAsUser`/`runAsGroup: 1000` and `seccompProfile: RuntimeDefault`, and `rtc.livekit.securityContext` gives both containers a read-only root filesystem, `allowPrivilegeEscalation: false` and `capabilities.drop: [ALL]`. That default is what a `restricted` namespace expects from a pod-mode install; in the default `hostNetwork` mode the same pod still fails `baseline` and `restricted`, because a host-network pod is outside both levels. Override the contexts only for a concrete requirement - LiveKit's own TURN wants privileged ports (53/3478/5349), which needs capabilities the default drops - and expect the pod to fall out of `restricted` when you do.

The `pod` mode keeps the same non-root default and is the mode to choose when Pod Security admission
enforces `baseline`/`restricted`.

Verify what actually rendered:

```console
$ kubectl get pods -l app.kubernetes.io/name=tuwunel
$ kubectl get svc -l app.kubernetes.io/component=rtc-livekit
$ curl -H "Authorization: Bearer <access_token>" \
    https://<server_name>/_matrix/client/unstable/org.matrix.msc4143/rtc/transports
```

The endpoint requires an access token in v2.1.0 and answers 401 without one. An empty `rtc_transports` list from an authenticated request means the transport configuration is missing from the rendered `config.toml` — `livekit_url` without native minting, `[global.livekit]`/the compatibility entry with it — not that LiveKit is down.

## `pod` network mode

In `pod` mode media arrives through `rtc.livekit.service` instead of the node's network namespace. The complete scenario is `charts/tuwunel/ci/rtc-pod-network-values.yaml`:

```yaml
server_name: matrix.ci.example

rtc:
  enabled: true
  domain: rtc.ci.example

  jwt:
    envFromSecret:
      LIVEKIT_KEY: livekit-secrets/LIVEKIT_KEY
      LIVEKIT_SECRET: livekit-secrets/LIVEKIT_SECRET

  livekit:
    networkMode: pod
    nodeSelector:
      ci.example/pool: rtc
    podAnnotations:
      ci.example/note: rtc
    envFromSecret:
      LIVEKIT_KEY: livekit-secrets/LIVEKIT_KEY
      LIVEKIT_SECRET: livekit-secrets/LIVEKIT_SECRET
    service:
      type: LoadBalancer
      externalTrafficPolicy: Local
      annotations:
        ci.example/managed: "true"
      loadBalancerIP: 203.0.113.30
      loadBalancerSourceRanges:
        - 203.0.113.0/24
    config:
      rtc:
        # A single multiplexed UDP port, exposed by the Service as rtc-udp
        udp_port: 7882
        tcp_port: 7881
        use_external_ip: false
        node_ip: 203.0.113.30
```

Setting `networkMode: pod` alone is not enough: a Kubernetes Service forwards one port per entry, never a range, so `config.rtc.udp_port` is mandatory and must be a single port. The chart refuses both mistakes at render time with the messages quoted in [Troubleshooting](#troubleshooting).

The `rtc.livekit.service` block is what carries media out of the cluster:

| Value | Default | Effect |
|---|---|---|
| `type` | `ClusterIP` | `ClusterIP`, `NodePort` or `LoadBalancer`; only meaningful in `pod` mode |
| `externalTrafficPolicy` | `Cluster` | rendered only for `NodePort`/`LoadBalancer`; use `Local` so a client reaches the node that actually hosts the pod |
| `loadBalancerIP` | `""` | rendered only for `LoadBalancer`; requests that address for the Service |
| `loadBalancerSourceRanges` | `[]` | rendered only for `LoadBalancer`; restricts which source CIDRs may reach it |

The Service exposes three ports — `http` `7880/TCP`, `rtc-tcp` `7881/TCP` and `rtc-udp` `7882/UDP` — and the Deployment's container ports match (`7880`, `7881`, `7882/UDP`). The rendered `livekit.yaml` for this fixture keeps the values it was given:

```yaml
bind_addresses:
- ""
keys:
  ${LIVEKIT_KEY}: ${LIVEKIT_SECRET}
port: 7880
room:
  auto_create: false
rtc:
  enable_loopback_candidate: false
  node_ip: 203.0.113.30
  tcp_port: 7881
  udp_port: 7882
  use_external_ip: false
webhook:
  api_key: ${LIVEKIT_KEY}
  urls:
  - http://podfull-tuwunel-jwt:8080/sfu_webhook
```

> **Note:** in `pod` mode the chart strips `port_range_start` and `port_range_end` from the rendered `livekit.yaml`, even when your `rtc.livekit.config` sets them. A Service forwards one port, not a range, so keeping the range would make LiveKit advertise ICE candidates on ports nothing routes to; the single `udp_port` is the whole media path. In `hostNetwork` mode the range is kept and the node carries it directly - that is the mode split, not a LiveKit-side mapping.

Two ways to get media to that Service, and the default one is not a path at all:

- `LoadBalancer`/`NodePort` with `externalTrafficPolicy: Local`: point `rtc.domain` at the Service address (the fixture uses `loadBalancerIP: 203.0.113.30`) instead of a node.
- Gateway API media routes: `rtc.livekit.gateway.udpRoute` / `tcpRoute`, which need `pod` mode and their own `parentRefs` ([Exposing the homeserver with Gateway API](./gateway-api.md)).

With the default `type: ClusterIP` and only an Ingress, clients can signal over HTTP but media has no path out of the cluster — that combination is a plausible-looking configuration that never carries a call.

## What the chart derives

Each value below is written only when you left it unset — the guards are `hasKey` checks, so an explicit value always wins, including a wrong one. The `rtc.jwt.env` rows and the `livekit_url` row apply only while native minting is off, the `webhook.urls` row changes target with it, and the two native rows apply only when `rtc.native.enabled` is true.

| Value | Derived from | Applied when |
|---|---|---|
| `rtc.jwt.env.LIVEKIT_URL` = `wss://<rtc.domain>` | `rtc.domain` | `rtc.jwt.env` has no `LIVEKIT_URL` |
| `rtc.jwt.env.LIVEKIT_FULL_ACCESS_HOMESERVERS` = `server_name` | `server_name` | `rtc.jwt.env` has no `LIVEKIT_FULL_ACCESS_HOMESERVERS` |
| `rtc.jwt.env.LIVEKIT_JWT_BIND` = `:8080` | fixed | `rtc.jwt.env` has no `LIVEKIT_JWT_BIND` |
| `rtc.livekit.config.keys` = `{"${LIVEKIT_KEY}": "${LIVEKIT_SECRET}"}` | fixed placeholders, resolved by the init container's `envsubst` | `rtc.livekit.config.keys` is absent |
| `rtc.livekit.config.room.auto_create` = `false` | fixed | `room.auto_create` is absent |
| `rtc.livekit.config.webhook.api_key` = `${LIVEKIT_KEY}` | fixed placeholder | `webhook.api_key` is absent |
| `rtc.livekit.config.webhook.urls` = `["http://<fullname>-jwt:8080/sfu_webhook"]`; with native `["http://<fullname>.<namespace>.svc:<service.port>/_tuwunel/livekit/webhook"]` | `<fullname>` | `webhook.urls` is absent |
| `config.global.well_known.livekit_url` = `https://<rtc.domain>` | `rtc.domain` | `rtc.enabled` and `rtc.domain` are set, native minting is off, and neither `livekit_url` nor `rtc_transports` is present |
| `config.global.livekit` = `url = "wss://<rtc.domain>"`, `api_key = "${LIVEKIT_KEY}"`, `api_secret = "${LIVEKIT_SECRET}"` | `rtc.domain` | `rtc.native.enabled` and `global.livekit` is absent |
| `config.global.well_known.rtc_transports` = one entry `{type = "livekit", url = "wss://<rtc.domain>"}` | `rtc.domain` | `rtc.native.enabled` and `rtc_transports` is absent |

`LIVEKIT_FULL_ACCESS_HOMESERVERS` is mandatory in `lk-jwt-service` 0.10.0 — it used to default to `*`, and without it every token request fails. It is set to `server_name`, i.e. the name clients and federating servers use ([Federation and delegation](./federation.md)). The 0.10.0 pin also carries the fix for GHSA-rq24-fh66-rq7x (the earlier advisory) and the two 0.9.0 membership fixes.

`room.auto_create: false` and the webhook URL are the pairing the JWT service expects: a token request must not create a room (that is the hole the service closes), and LiveKit reports room events back to `http://<fullname>-jwt:8080/sfu_webhook`. Override either half and you break the pair — a LiveKit that cannot reach the JWT service silently stops reporting room events. With native minting the same rule holds with the homeserver as the webhook target: LiveKit has to reach `<fullname>.<namespace>.svc:<service.port>/_tuwunel/livekit/webhook`, and a reached-but-wrong target silently drops room events instead of failing the render.

Four values fall back rather than being derived: `rtc.ingress.class` falls back to `ingress.class` (both empty means no `ingressClassName` at all), `rtc.ingress.tlsSecretName` to `<fullname>-rtc-tls`, both `rtc.gateway.parentRefs` and `rtc.livekit.gateway.parentRefs` to `gateway.parentRefs`, and `rtc.native.envFromSecret` to `rtc.livekit.envFromSecret`. The media routes never fall back to `rtc.gateway.parentRefs`.

> **Warning:** overriding `rtc.jwt.env.LIVEKIT_JWT_BIND` does not move anything else. The container port, the JWT Service port, the probe port, the Ingress/HTTPRoute backend port and the derived webhook URL all stay `8080`, so the service would listen on a port nothing routes to.

> **Warning:** `LIVEKIT_JWT_PORT` is deprecated but still read by `lk-jwt-service` 0.10.0; it still
> sets the listen port. The chart derives `LIVEKIT_JWT_BIND` and refuses a render that also sets the
> old name, because the service refuses to start with both present:
>
> ```text
> LIVEKIT_JWT_PORT is deprecated in lk-jwt-service 0.10.0 and still sets the listen port, but the chart sets LIVEKIT_JWT_BIND and the service refuses to start when both are present: remove LIVEKIT_JWT_PORT from rtc.jwt.env/rtc.jwt.envRaw and leave LIVEKIT_JWT_BIND to the chart (or set it explicitly)
> ```
>
> The `envRaw` form has the same refusal with `rtc.jwt.envRaw` in place of `rtc.jwt.env/rtc.jwt.envRaw`.
> Note that the bind still has to stay `:8080` for the routing reasons above; the variable is not a
> way to move the port.

The full list of derivations, with the same wording the packaged chart ships, is in the [chart README § What the chart derives](../charts/tuwunel/README.md#what-the-chart-derives).

## Native token minting (`rtc.native.enabled`)

tuwunel v2.1.0 mints LiveKit access tokens itself (MSC4195). With `rtc.native.enabled: true` the chart deploys no `lk-jwt-service`, injects the homeserver-side configuration, and leaves the RTC host routing only to LiveKit:

```yaml
server_name: matrix.ci.example

rtc:
  enabled: true
  domain: rtc.ci.example

  native:
    enabled: true

  livekit:
    envFromSecret:
      LIVEKIT_KEY: livekit-secrets/LIVEKIT_KEY
      LIVEKIT_SECRET: livekit-secrets/LIVEKIT_SECRET

  ingress:
    enabled: true
    class: nginx
    tls: true

config:
  global:
    allow_federation: false
```

`charts/tuwunel/ci/rtc-native-values.yaml` is this fixture. `rtc.native.envFromSecret` overrides where the pair is read from; both maps use the same `secret-name/key-name` format. The shared resolver reads `rtc.native.envFromSecret` when it is set, otherwise `rtc.livekit.envFromSecret`, and fails the render unless the resolved map defines `LIVEKIT_KEY` and `LIVEKIT_SECRET`. Set both maps only when they are identical; a divergence is refused (see [A LiveKit key/secret](#1-a-livekit-keysecret)).

What changes against the default deployment:

| Object or key | Default (`lk-jwt-service`) | `rtc.native.enabled: true` |
|---|---|---|
| `<fullname>-jwt` Deployment and Service | rendered | not rendered |
| RTC Ingress/HTTPRoute paths | five JWT prefixes plus `/` | `/` only, to LiveKit |
| `config.toml` | `well_known.livekit_url = https://<rtc.domain>` | `[global.livekit]` with `url`/`api_key`/`api_secret`, plus one `[[global.well_known.rtc_transports]]` entry with `type = "livekit"` and the same `wss://` URL |
| LiveKit webhook | `http://<fullname>-jwt:8080/sfu_webhook` | `http://<fullname>.<namespace>.svc:<service.port>/_tuwunel/livekit/webhook` |
| Credentials | `rtc.jwt.envFromSecret` and `rtc.livekit.envFromSecret` | `rtc.native.envFromSecret`, defaulting to `rtc.livekit.envFromSecret`; set on the tuwunel init container for `envsubst` |

The compatibility `rtc_transports` entry is deliberate: Element Call 0.28.1/0.28.2 and Element X 26.11 do not read `[global.livekit]` directly and use that compatibility transport instead, while Element Call 0.29+ prefers the native endpoint. Clients that cannot use native at all - Element Call 0.28.0 and older, Element X before 26.11, and experimental Element X iOS calls - need the JWT service, so leave `rtc.native.enabled: false` for them.

The chart pins `lk-jwt-service` 0.10.0. That release carries the fix for GHSA-rq24-fh66-rq7x (the
advisory) and the two 0.9.0 membership fixes; the chart's own JWT image is the
only minting path it deploys. `rtc.native.enabled` replaces that Deployment rather than running both:
the chart supports "native only" or "JWT service only", never both at once. Callers on older clients
that cannot use native MSC4195 still get no media from native callers, so leave native off for them.

## RTC ingress and Gateway routes

`rtc.ingress.enabled` and `rtc.gateway.enabled` are independent of each other and of the homeserver's own `ingress`/`gateway` settings; both need `rtc.enabled`. Without native minting the routing table is identical either way: five paths to the JWT service and everything else to LiveKit. With `rtc.native.enabled` there is no JWT service, so the host carries one rule only — everything to LiveKit.

| Path | Backend |
|---|---|
| `/get_token` | `<fullname>-jwt:8080` |
| `/sfu/get` | `<fullname>-jwt:8080` |
| `/healthz` | `<fullname>-jwt:8080` |
| `/delegate_delayed_leave` | `<fullname>-jwt:8080` |
| `/sfu_webhook` | `<fullname>-jwt:8080` |
| `/` (catch-all) | `<fullname>-livekit:<rtc.livekit.config.port>` (`7880`) |

The five JWT rows exist only without `rtc.native.enabled`.

The path set is fixed in 2.0.0 — `rtc.ingress.path` and `rtc.ingress.extraHosts` no longer exist and are rejected by the schema, so the RTC host cannot serve a sub-path.

The Ingress is named `<fullname>-rtc`, serves `rtc.domain` with `pathType: Prefix` for every entry. The four nginx annotations are emitted only when `rtc.ingress.class` (or the `ingress.class` it falls back to) is `nginx`; yours are merged last and win:

```yaml
nginx.ingress.kubernetes.io/proxy-read-timeout: "300"
nginx.ingress.kubernetes.io/proxy-send-timeout: "300"
nginx.ingress.kubernetes.io/websocket-services: <fullname>-livekit
nginx.ingress.kubernetes.io/proxy-buffering: "off"
```

Other controllers (Traefik, HAProxy, a cloud controller) do not read these keys and may reject them,
which is why they are scoped to the class name `nginx` rather than emitted for every Ingress. With an
empty class the chart cannot know the cluster default's name, so it emits none of the four; add your
controller's own timeout/websocket annotations under `rtc.ingress.annotations`.

With `rtc.ingress.tls: true` the Ingress gets a `tls` block for host `rtc.domain` and secret `rtc.ingress.tlsSecretName` (default `<fullname>-rtc-tls`). The catch-all means the RTC host also exposes LiveKit's own HTTP surface — anything outside the JWT paths (or all of it, with native minting) is LiveKit's API.

The Gateway API variant is an `HTTPRoute` named `<fullname>-rtc` with `hostnames: [rtc.domain]` and the same two rules — with `rtc.native.enabled` the JWT rule and its `<fullname>-jwt` backend are not rendered, and only the `/` rule remains. The chart renders routes only — the Gateway, its listeners and its GatewayClass are yours to own ([Exposing the homeserver with Gateway API](./gateway-api.md)). Rendered for a release named `rtcgw` that shares the homeserver's `gateway.parentRefs`:

```yaml
spec:
  parentRefs:
    - name: eg
      namespace: gateway-system
      sectionName: web
  hostnames:
    - rtc.ci.example
  rules:
    - matches:            # the five JWT path prefixes
        - path: {type: PathPrefix, value: /get_token}
        # ... /sfu/get, /healthz, /delegate_delayed_leave, /sfu_webhook
      backendRefs:
        - name: rtcgw-tuwunel-jwt
          port: 8080
    - matches:
        - path: {type: PathPrefix, value: /}
      backendRefs:
        - name: rtcgw-tuwunel-livekit
          port: 7880
```

Media routes are separate objects, `pod` mode only, and target the Service ports the mode creates. From `charts/tuwunel/ci/gateway-media-values.yaml` (release `rtcmedia`), which keeps `gateway.enabled: false`:

```yaml
apiVersion: gateway.networking.k8s.io/v1
kind: UDPRoute
metadata:
  name: rtcmedia-tuwunel-livekit-udp
spec:
  parentRefs:
    - name: eg
      namespace: gateway-system
      sectionName: media
  rules:
    - backendRefs:
        - name: rtcmedia-tuwunel-livekit
          port: 7882
```

`rtc.livekit.gateway.tcpRoute` renders the mirror image as `<fullname>-livekit-tcp` on `config.rtc.tcp_port`. Both routes share `rtc.livekit.gateway.parentRefs` and `rtc.livekit.gateway.annotations`, and both refuse to render in `hostNetwork` mode or without their port.

> **Warning:** `UDPRoute` and `TCPRoute` only reached Gateway API `v1` in Gateway API v1.6; earlier bundles serve them at `v1alpha2` only. The chart reads the cluster's served versions: it renders `gateway.networking.k8s.io/v1` when that version is advertised, and falls back to `v1alpha2` when the cluster serves `v1alpha2` and not `v1`. The fields used are identical in both. A render that advertises neither (plain `helm template`, `lint`) keeps `v1`. What the chart cannot detect is a data plane that accepts a route object but never programs it - UDP/TCP proxying is a conformance question, not a universal capability the way `HTTPRoute` is.

## TURN

There is no `turn` block in the chart's own values. TURN is passthrough LiveKit configuration under `rtc.livekit.config`, with commented examples in `values.yaml` and nothing else:

| Form | Key | Shape |
|---|---|---|
| External TURN (coturn, etc.) | `rtc.livekit.config.rtc.turn_servers` | list of `host`, `port`, `protocol`, `secret` — the commented example uses `host: turn.yourdomain.com`, `port: 5349`, `protocol: tls` |
| LiveKit's own TURN | `rtc.livekit.config.turn` | `enabled`, `udp_port` (`3478` in the example), `relay_range_start` (`50300`), `relay_range_end` (`65535`), `domain` |

What the chart supports today is exactly that: your object is merged into `livekit.yaml` verbatim. What it does not support is any validation or exposure of that path — a typo lands in `livekit.yaml` unchanged, there is no CI fixture, README example block or verification recipe for a TURN configuration, and LiveKit's own TURN server needs its own UDP ports reachable from the internet (`udp_port`, `relay_range_start`/`relay_range_end`), which in `pod` mode are not covered by the single multiplexed `rtc-udp` port or by the media routes.

Binding TURN's privileged ports is a security-context override, not a TURN value. The default LiveKit
containers run non-root with `capabilities.drop: [ALL]`, so a TURN listener on 53/3478/5349 cannot
bind. Override `rtc.livekit.podSecurityContext` (and, if needed,
`rtc.livekit.securityContext`) to run as root or to add `NET_BIND_SERVICE`; the schema accepts the
extra fields. That override necessarily takes the pod out of `restricted` and is the deliberate
exception described in [Secrets and hardening](./security.md#pod-hardening). The chart validates
nothing about TURN - the ports still have to be reachable and routed separately.

If calls connect but no media flows, check the mode and the UDP path first — see [Troubleshooting](./troubleshooting.md) for the media-side failure modes.

## Values reference

The values this page uses, with their defaults from `charts/tuwunel/values.yaml`. The `rtc.jwt.*` rows apply only without `rtc.native.enabled`:

| Value | Default | Notes |
|---|---|---|
| `rtc.enabled` | `false` | master switch; all `rtc/*` templates |
| `rtc.domain` | `""` | required when `rtc.enabled` is true; a bare lowercase DNS name, since the chart prefixes `https://`/`wss://` itself |
| `rtc.native.enabled` | `false` | let tuwunel mint LiveKit tokens itself (MSC4195); skips the `<fullname>-jwt` objects, needs `rtc.enabled` |
| `rtc.native.envFromSecret` | `{}` | secret env for `[global.livekit]`; defaults to `rtc.livekit.envFromSecret`; needs `LIVEKIT_KEY` and `LIVEKIT_SECRET` |
| `rtc.jwt.image.repository` / `.tag` | `ghcr.io/element-hq/lk-jwt-service` / `0.10.0` | 0.10.0 carries the GHSA-rq24-fh66-rq7x fix and the 0.9.0 membership fixes |
| `rtc.jwt.env` / `.envRaw` / `.envFromSecret` | `{}` / `[]` / `{}` | `envFromSecret` format `secret/key` |
| `rtc.jwt.resources` | `50m-200m` CPU, `128Mi-256Mi` memory | |
| `rtc.livekit.image.repository` / `.tag` | `livekit/livekit-server` / `v1.13.7` | |
| `rtc.livekit.podSecurityContext` | non-root with `runAsUser`/`runAsGroup: 1000` and `seccompProfile: RuntimeDefault` | overridden for a privileged-port TURN listener; breaks `restricted` |
| `rtc.livekit.securityContext` | `readOnlyRootFilesystem: true`, `allowPrivilegeEscalation: false`, `capabilities.drop: [ALL]` | applied to both LiveKit containers |
| `imagePullSecrets` | `[]` | top-level value; covers the StatefulSet, both RTC Deployments and the `helm test` pod |
| `metrics.serviceMonitor.*` | disabled | scrapes LiveKit only; needs `rtc.enabled` and the Prometheus Operator CRDs. `port` (default `6789`) is injected as `rtc.livekit.config.prometheus.port`, exposed as the LiveKit container/Service port `metrics`, and enabling it rolls the RTC pod |
| `rtc.livekit.networkMode` | `hostNetwork` | enum: `hostNetwork`, `pod` |
| `rtc.livekit.env` / `.envRaw` / `.envFromSecret` | `{}` / `[]` / `{}` | applied to the config-processor init container only; `rtc.livekit.envFromSecret` is also the fallback source for the native credentials |
| `rtc.livekit.service.type` | `ClusterIP` | `ClusterIP`, `NodePort`, `LoadBalancer` |
| `rtc.livekit.service.externalTrafficPolicy` | `Cluster` | `Cluster` or `Local`; `NodePort`/`LoadBalancer` only |
| `rtc.livekit.service.loadBalancerIP` | `""` | `LoadBalancer` only |
| `rtc.livekit.service.loadBalancerSourceRanges` | `[]` | `LoadBalancer` only |
| `rtc.livekit.gateway.udpRoute` / `.tcpRoute` | `false` / `false` | `pod` mode only |
| `rtc.livekit.gateway.parentRefs` | `[]` | falls back to `gateway.parentRefs` |
| `rtc.livekit.nodeSelector` / `.tolerations` / `.affinity` / `.podAnnotations` | `{}` / `[]` / `{}` / `{}` | where you pin LiveKit in `hostNetwork` mode |
| `rtc.livekit.config.port` | `7880` | HTTP API; digits only, and drives the container, Service, Ingress and HTTPRoute ports |
| `rtc.livekit.config.rtc.tcp_port` | `7881` | `rtc-tcp` port when set |
| `rtc.livekit.config.rtc.port_range_start` / `port_range_end` | `50100` / `50200` | hostNetwork media range; their presence without `udp_port` fails a `pod`-mode render |
| `rtc.livekit.config.rtc.udp_port` | unset | single multiplexed UDP port; mandatory in `pod` mode |
| `rtc.livekit.config.rtc.use_external_ip` | `true` | ask an external service for the advertised address |
| `rtc.livekit.config.rtc.node_ip` | unset | advertised address; only takes effect while `use_external_ip` is false |
| `rtc.livekit.config.rtc.external_ip_only` | unset | drops private/bridge interfaces from the candidates |
| `rtc.livekit.config.rtc.enable_loopback_candidate` | `false` | |
| `rtc.livekit.gateway.annotations` | `{}` | shared by UDPRoute and TCPRoute |
| `rtc.ingress.enabled` | `false` | RTC Ingress |
| `rtc.ingress.class` | `""` | falls back to `ingress.class` |
| `rtc.ingress.annotations` | `{}` | merged last, wins over the chart's four |
| `rtc.ingress.tls` | `false` | adds a `tls` block for `rtc.domain` |
| `rtc.ingress.tlsSecretName` | `""` → `<fullname>-rtc-tls` | the chart does not create it |
| `rtc.gateway.enabled` | `false` | RTC HTTPRoute |
| `rtc.gateway.parentRefs` / `.annotations` | `[]` / `{}` | falls back to `gateway.parentRefs` |
| `rtc.livekit.config` | LiveKit defaults above | passthrough: any LiveKit key is accepted |

For the complete parameter list including `rtc.jwt.podAnnotations`, `rtc.livekit.gateway.*` and the resource knobs, see the [chart README § RTC Configuration Parameters](../charts/tuwunel/README.md#rtc-configuration-parameters). The [chart README § Matrix RTC (Element Call) Support](../charts/tuwunel/README.md#matrix-rtc-element-call-support) and [§ Network Modes](../charts/tuwunel/README.md#network-modes) carry the same material the page above summarises; [§ RTC ingress](../charts/tuwunel/README.md#rtc-ingress) covers the route table.

## Troubleshooting

Messages in this table are verbatim from `helm template`: schema rejections abort before any template runs, and template failures cite the file they came from.

| Symptom | Cause | Fix |
|---|---|---|
| Calls connect, then no audio/video, in `pod` mode | `rtc.livekit.service.type` is left at the `ClusterIP` default, so media has no path out of the cluster | Use `LoadBalancer`/`NodePort` (with `externalTrafficPolicy: Local`) or the Gateway API media routes |
| Clients report no MatrixRTC transport; `/rtc/transports` returns an empty list | The injected transport configuration is missing from `config.toml` - `config.global.well_known.livekit_url` without native minting, `[global.livekit]`/the compatibility `rtc_transports` entry with it - commonly because the matching key is already set (`livekit_url` or `rtc_transports` without native, `global.livekit` or `rtc_transports` with it), which suppresses that injection | Remove the explicit key, or set the value yourself; with native also check that the token endpoint is reachable |
| `rtc.native.enabled needs rtc.enabled: native LiveKit tokens replace this chart's JWT service, which only renders with the RTC stack enabled` | Native minting replaces the JWT workload of an RTC install; it does not create one, so it is refused on its own | The message names `rtc.native.enabled` | Set `rtc.enabled: true` as well |
| `rtc.native.enabled needs LIVEKIT_KEY and LIVEKIT_SECRET: set both in rtc.native.envFromSecret (or rtc.livekit.envFromSecret) so the init container can substitute them into [global.livekit]` | The resolved native secret map (`rtc.native.envFromSecret`, defaulting to `rtc.livekit.envFromSecret`) lacks one of the two keys | The message names `rtc.native.enabled`; check both maps | Point `rtc.native.envFromSecret` at a Secret that defines `LIVEKIT_KEY` and `LIVEKIT_SECRET` |
| `rtc.livekit.envFromSecret needs LIVEKIT_KEY and LIVEKIT_SECRET when rtc.enabled is true: the LiveKit server and the homeserver read the same map (resolved credential map: {})` | The non-native resolved map (base `rtc.livekit.envFromSecret`) lacks the key pair | The resolved map in the message | Add both keys to `rtc.livekit.envFromSecret`, or set identical `rtc.native.envFromSecret` and `rtc.livekit.envFromSecret` maps |
| `rtc.native.envFromSecret ({"LIVEKIT_KEY":"livekit-native/LIVEKIT_KEY","LIVEKIT_SECRET":"livekit-native/LIVEKIT_SECRET"}) and rtc.livekit.envFromSecret ({"LIVEKIT_KEY":"livekit-media/LIVEKIT_KEY","LIVEKIT_SECRET":"livekit-media/LIVEKIT_SECRET"}) disagree: both RTC pods read one credential map, so set the same LIVEKIT_KEY/LIVEKIT_SECRET in both or in the one that is enabled` | Both maps are set to different secret/key references | The two maps the message prints | Make them identical, or set only the one the enabled token source reads |
| `rtc.jwt.envFromSecret and rtc.livekit.envFromSecret must be the same mapping, but they differ ({"LIVEKIT_KEY":"livekit-jwt/LIVEKIT_KEY","LIVEKIT_SECRET":"livekit-jwt/LIVEKIT_SECRET"} vs {"LIVEKIT_KEY":"livekit-media/LIVEKIT_KEY","LIVEKIT_SECRET":"livekit-media/LIVEKIT_SECRET"}): both RTC pods read one LIVEKIT_KEY/LIVEKIT_SECRET, so set both to the same secret/key references` | The JWT service's map differs from the resolved LiveKit map | The two maps the message prints | Use the resolved map for both pods, or drop `rtc.jwt.envFromSecret` and let the key pair come from `rtc.jwt.env` |
| `rtc.jwt.envFromSecret is empty and rtc.jwt.env/rtc.jwt.envRaw do not set both LIVEKIT_KEY and LIVEKIT_SECRET: without the LiveKit key pair the JWT service cannot sign any token, so set rtc.jwt.envFromSecret to the same map as rtc.livekit.envFromSecret or set both variables in rtc.jwt.env` | The JWT service has no credential map and no literal key pair | `rtc.jwt.envFromSecret`, `rtc.jwt.env`, `rtc.jwt.envRaw` | Set the map, or both variables in `rtc.jwt.env` |
| `LIVEKIT_JWT_PORT is deprecated in lk-jwt-service 0.10.0 and still sets the listen port, but the chart sets LIVEKIT_JWT_BIND and the service refuses to start when both are present: remove LIVEKIT_JWT_PORT from rtc.jwt.env/rtc.jwt.envRaw and leave LIVEKIT_JWT_BIND to the chart (or set it explicitly)` (the `envRaw` variant names `rtc.jwt.envRaw`) | A pre-0.10.0 values file still sets `LIVEKIT_JWT_PORT`; the variable still works, but the service refuses to start when the derived bind is present too | Which of `rtc.jwt.env`/`envRaw` carries the key | Delete the variable; never move the bind away from `:8080` (see [What the chart derives](#what-the-chart-derives)) |
| Calls work on Element Call 0.29+ but never connect on older clients | Native minting is on and the client cannot use MSC4195 | `rtc.native.enabled` in the values, and the client version | Leave `rtc.native.enabled: false` for those clients and run the JWT service instead (older clients still get no media from native callers) |
| `/rtc/transports` answers 401 anonymously | The RTC discovery endpoints require an access token in 2.1.0 | The same request with `Authorization` | Query it with a bearer token, or use `/_tuwunel/server_version` for health checks |
| `rtc.livekit.gateway.udpRoute needs rtc.livekit.networkMode=pod (it is "hostNetwork"): with hostNetwork the media ports are node ports, and the Service exposes rtc-udp only in pod mode` (`tcpRoute` says `rtc-tcp`) | A media route was enabled while `networkMode` was left at its `hostNetwork` default | Set `rtc.livekit.networkMode: pod`, or drop the media routes and open the node ports |
| `rtc.livekit.networkMode=pod needs rtc.livekit.config.rtc.udp_port: a Kubernetes Service cannot forward rtc.livekit.config.rtc.port_range_start/end, so media would have no path to the pod (use a single udp_port, or networkMode=hostNetwork)` | `pod` mode without `udp_port`; the default `port_range_start`/`port_range_end` trigger the guard even though you never set them | Add `rtc.livekit.config.rtc.udp_port: 7882` (a single port) |
| `rtc.livekit.config.port and rtc.livekit.config.rtc.tcp_port are both 7881: the ci-tuwunel-livekit Service would declare two TCP ports with the same port number, which the API server rejects; give the RTC TCP port a distinct value` | `port` and `tcp_port` were set to one number | Give the RTC TCP port its own value |
| `rtc.livekit.config.rtc.port_range_start 50200 is greater than rtc.livekit.config.rtc.port_range_end 50100: the UDP media range would be empty` | The range halves are reversed in `hostNetwork` mode | Put the lower number in `port_range_start` |
| `rtc.livekit.config.rtc.tcp_port 7881 lies inside rtc.livekit.config.rtc.port_range_start/end 7881-7890: LiveKit would bind the same number as its RTC TCP port and as a UDP media port; move the range or the TCP port` | The TCP port falls inside the UDP range | Move the range or the TCP port so they do not overlap |
| `rtc.livekit.config.rtc.port_range_start and rtc.livekit.config.rtc.port_range_end go together: set both halves of the UDP media range, or neither` | Only one range key is set in `hostNetwork` mode | Set both or neither (the chart default sets both) |
| `rtc.livekit.config.port: "70000" is outside the valid port range 1-65535, and it is rendered verbatim as the LiveKit container port, the port of ci-tuwunel-livekit and the backend port of the RTC Ingress and the RTC HTTPRoute` (the `tcp_port`/`udp_port` variants name their own keys) | A port value is outside 1–65535 | Use a number in range; a numeric but out-of-range value never reaches the API server |
| `rtc.domain "matrix.ci.example" collides with the homeserver exposure host server_name (matrix.ci.example): the RTC HTTPRoute would claim a hostname the homeserver routes already serve, and the two path sets would compete for it; give the RTC gateway a hostname of its own` | `rtc.domain` equals a host the homeserver Gateway routes actually render — `server_name` while `includeServerName` emits it, the delegated domain, or a `gateway.hostnames` entry — while `rtc.gateway.enabled` is on. An excluded `server_name` is not compared | Give the RTC host its own name |
| `rtc.livekit.gateway.udpRoute needs rtc.livekit.config.rtc.udp_port: the Service exposes no rtc-udp port without it` (`tcpRoute` names `rtc.livekit.config.rtc.tcp_port`) | A media route without its port | Set the port the route targets |
| `rtc.livekit.gateway.udpRoute needs parentRefs: set rtc.livekit.gateway.parentRefs, or gateway.parentRefs to share the homeserver's` | Media routes only fall back to `gateway.parentRefs` — a list set under `rtc.gateway.parentRefs` is not inherited | Set `rtc.livekit.gateway.parentRefs` or `gateway.parentRefs` |
| `rtc.gateway.enabled needs parentRefs: set rtc.gateway.parentRefs, or gateway.parentRefs to share the homeserver's` | RTC HTTPRoute enabled with no parentRefs anywhere | Set one of the two lists; `gateway.enabled` is not required |
| `at '/rtc/domain': minLength: got 0, want 1` | `rtc.enabled: true` with an empty `rtc.domain` | Set `rtc.domain` to the host clients use |
| `at '/rtc/domain': 'https://rtc.ci.example' does not match pattern '^[a-z0-9]([-a-z0-9]*[a-z0-9])?(\\.[a-z0-9]([-a-z0-9]*[a-z0-9])?)*$'` | `rtc.domain` carries a scheme, a port, uppercase or an underscore. The pattern is the schema's enabled branch; the value is written verbatim into an Ingress/HTTPRoute host and the chart prefixes `https://`/`wss://` itself, so a scheme used to render `https://https://…` | Write the bare lowercase DNS name, without a scheme or a port — `rtc.ci.example` |
| `rtc.livekit.config.port is empty: the LiveKit container port, this Service, the RTC Ingress and the RTC HTTPRoute are all built from rtc.livekit.config.port, so a release without it cannot be applied; set a port (the chart's default is 7880)` | `rtc.livekit.config.port` is `""`/null while one value has to fill the container, Service, Ingress and HTTPRoute ports — an empty one would render `port:`/`number:` (null) in all four | Give it a port number, or drop your `rtc.livekit.config` override so the `7880` default applies |
| `rtc.livekit.config.port: "78x0" is not a port number - it has to be digits only, because the same value is rendered as the LiveKit container port, the port of ci-tuwunel-livekit and the backend port of the RTC Ingress and the RTC HTTPRoute` (rendered for a release named `ci`; `ci-tuwunel-livekit` is that release's `<fullname>-livekit`) | Same value, a non-numeric one (a range such as `"7880-7890"` lands here too) | Digits only — the media port *range* belongs under `rtc.livekit.config.rtc.port_range_start`/`port_range_end`, not in `port` |
| `at '/rtc/livekit/networkMode': value must be one of 'hostNetwork', 'pod'` | A 1.x values file with `networkMode: bridge`, which was accepted and ignored before 2.0.0 | Delete the key or set `hostNetwork`/`pod` ([Upgrading](./upgrade.md)) |
| `at '/rtc/ingress': additional properties 'path' not allowed` | A 1.x values file carrying `rtc.ingress.path` (or `extraHosts`) | Drop the key; the RTC path set is fixed |
| Media never flows in `pod` mode although the Service exposes `rtc-udp` | Check the Service type (`ClusterIP` keeps media in-cluster), `externalTrafficPolicy: Local` for `NodePort`/`LoadBalancer`, and whether `rtc.domain` points at the Service address; the chart strips the UDP range, so the multiplexed `udp_port` is the only media port | Use a reachable Service type and address, or the media routes |
| Clients are offered unreachable addresses (e.g. `docker0`), so calls connect without media | ICE candidates include the host's private/bridge interfaces | Set `rtc.livekit.config.rtc.external_ip_only: true`, or pin `node_ip` with `use_external_ip: false` |
| Media never flows in `hostNetwork` mode | `rtc.domain` points somewhere else (the Service, or another node) or a node port is not reachable | Point it at the IP of the node the pod is pinned to and open `7880/tcp`, `7881/tcp` and `50100-50200/udp` |
| Room events stop arriving from LiveKit | The webhook target was overridden, or the hostNetwork pod cannot resolve its target | Keep `webhook.urls` at `http://<fullname>-jwt:8080/sfu_webhook` (native: `http://<fullname>.<namespace>.svc:<service.port>/_tuwunel/livekit/webhook`) and keep the chart's `dnsPolicy: ClusterFirstWithHostNet` |
| RTC host has no working TLS listener | `rtc.ingress.tlsSecretName` is left at its `<fullname>-rtc-tls` default and the chart creates no certificate | Add a cert-manager annotation or pre-create the Secret named in `rtc.ingress.tlsSecretName` |
| `kubectl get` lists nothing that looks like RTC | A selector on the wrong label — the documented selectors use `app.kubernetes.io/component` — or native minting is on, where no `rtc-jwt` workload exists | `kubectl get pods -l app.kubernetes.io/component=rtc-livekit`, `kubectl logs -l app.kubernetes.io/component=rtc-jwt` (non-native) |
| RTC pods sit in `Init:0/1` on an arm64 cluster | The init container image `initContainer.image` (`dibi/envsubst:1`) is published for `linux/amd64` only | Point `initContainer.image` at a multi-arch or mirrored equivalent, or pin the pod to an amd64 node |
| LiveKit env vars seem to do nothing | `rtc.livekit.env`/`envRaw`/`envFromSecret` are rendered on the config-processor init container, not on the LiveKit container; only `${VAR}` placeholders inside `livekit.yaml` reach LiveKit, and an undefined placeholder becomes an empty string | Reference the variable in `rtc.livekit.config` or check the init container's log |

The `livekit.yaml` the container actually runs is not the ConfigMap: it is `/tmp/config/livekit.yaml`, produced by the init container. When substitution looks wrong, read that container's log:

```console
$ kubectl logs <pod> -n <namespace> [-c config-processor]
```
