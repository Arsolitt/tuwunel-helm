# Tuwunel Helm Chart

Helm chart for deploying [Tuwunel](https://github.com/matrix-construct/tuwunel) - a Matrix homeserver based on Conduit.

Values are validated against [`values.schema.json`](values.schema.json): unknown top-level keys
and impossible values are rejected by `helm lint`, `helm template` and `helm install` instead of
being silently ignored.

The chart requires tuwunel **v1.9.0 or newer**. It configures the server through the canonical
`TUWUNEL_*` environment variables and probes it with `tuwunel --health-check`, both introduced in
v1.9.0. An older image still renders, but it ignores the chart-managed environment variables and
does not answer the exec probe.

> **Task-oriented guides** - installation, upgrades, exposure (Ingress, Gateway API, federation),
> RTC, storage and media, backups, secrets and hardening, day-2 operations and troubleshooting -
> live in the repository's [`docs/`](https://github.com/Arsolitt/tuwunel-helm/tree/main/docs)
> directory. This file stays the value reference and ships inside the chart package
> (`helm show readme`).

## Upgrading to 2.0.0

Breaking changes:

- **tuwunel v1.9.0 or newer is required.** The chart now sets `TUWUNEL_CONFIG`,
  `TUWUNEL_SERVER_NAME`, `TUWUNEL_DATABASE_PATH`, `TUWUNEL_PORT`, `TUWUNEL_ADDRESS` and
  `TUWUNEL_ROCKSDB_PARALLELISM_THREADS` (the prefix introduced in v1.9.0) and probes the
  container with `tuwunel --health-check`.
- **Registration is disabled by default** (`config.global.allow_registration: false`) and the
  published default token (`registration_token: supa-dupa-secret-token`) is gone. Token
  registration for the first user is described in
  [Registration and the first user](#registration-and-the-first-user).
- **A legacy `CONDUWUIT_PORT` no longer wins over the chart's port.** Upstream precedence is
  `CONDUIT_` < `CONDUWUIT_` < `TUWUNEL_`; the chart owns the port and renders `TUWUNEL_PORT` from
  `service.port`. Verified against v1.9.2 with both variables set: the server logs
  `Listening on ["tcp:[::]:8080"]` (the chart's port), not the legacy one.
- **`config.global.blurhashing` and `config.global.antispam` are gone from the defaults.** No
  released tuwunel registers either section — v1.9.2 and v1.9.3 start but warn
  `Config parameter "blurhashing" is unknown to tuwunel, ignoring.` — so remove them from your
  values. Upstream's `docs/media.md` still documents `[global.blurhashing]` (and the `blurhashing`
  compile-time feature it says the section needs, which the source does not define), and the shorter
  `blurhash` is not a key either: both spellings only warn, and neither produces a blurhash. See
  [Configuring the server](https://github.com/Arsolitt/tuwunel-helm/blob/main/docs/configuration.md).
- **The readiness probe is an exec probe**, `command: ["tuwunel", "--health-check"]`, not
  `httpGet /_tuwunel/server_version`. The server-version path still answers, but nothing probes it
  any more; `helm test` uses it instead.
- **`rtc.ingress.path` and `rtc.ingress.extraHosts` are rejected by the schema** instead of being
  accepted and ignored:
  `at '/rtc/ingress': additional properties 'path' not allowed`. The RTC ingress always routes the
  JWT paths listed in [RTC ingress](#rtc-ingress) and `/` to LiveKit.
- **`config.global.port` must equal `service.port`, and `config.global.server_name` must equal
  `server_name`**, or the render fails with
  `config.global.port (8008) must equal service.port (8080): the chart sets TUWUNEL_PORT from
  service.port`. An environment variable beats the configuration file, so a differing value would
  otherwise be silently ignored.
- **Editing `config` or the env vars now rolls the pod** (a `checksum/config` annotation covers the
  rendered ConfigMap plus `env`/`envRaw`/`envFromSecret`), and `terminationGracePeriodSeconds`
  defaults to 1800 rather than the Kubernetes default of 30.
- **RTC images moved to the current releases**: lk-jwt-service `0.10.0` (the `/get_token` contract,
  mandatory `LIVEKIT_FULL_ACCESS_HOMESERVERS`, and the fix for GHSA-rq24-fh66-rq7x) and LiveKit
  `v1.13.7`.

Also new in this release: [online backups](#backups-and-recovery), [media storage providers
(local and S3)](#media-storage-local-and-s3), [`ip_source`](#client-ip-behind-a-proxy),
[Gateway API exposure](#gateway-api), the `pod` network mode for LiveKit, and a `helm test` hook.

## Upgrading from 2.0.1 or older

Chart 2.0.2 renders `spec.selector.matchLabels` of the StatefulSet and of the two RTC Deployments
from a fixed label subset instead of the whole label set. Up to 2.0.1 that set carried
`helm.sh/chart: tuwunel-<chart version>`, which moves with every chart release, and a workload's
selector is immutable — so the first upgrade of a release created by 2.0.1 or older is refused by the
API server with `spec.selector: Invalid value: …: field is immutable`. From 2.0.2 the render detects
that state and prints the commands for your release; they are:

```console
$ kubectl -n <namespace> delete statefulset <fullname> --cascade=orphan
$ kubectl -n <namespace> delete deployment <fullname>-jwt <fullname>-livekit   # only with rtc.enabled
```

Then repeat the upgrade. The StatefulSet's pod keeps running — the recreated StatefulSet adopts it and
the database stays on its PersistentVolumeClaim — while the two RTC Deployments recreate their pods
(a couple of seconds without media forwarding). Fresh installs and releases created by 2.0.2 or later
are not affected. The measured detail, including the Flux variant, is in
[Upgrading from 2.0.1 or older](https://github.com/Arsolitt/tuwunel-helm/blob/main/docs/upgrade.md#upgrading-from-201-or-older).

## Upgrading the image to tuwunel 2.1.0

Chart 2.2.4 moves the default from v1.9.4 to v2.1.0, a jump that crosses upstream 2.0 as well as
2.1. The full list and the recovery paths are in
[Upgrading the image to tuwunel 2.1.0](https://github.com/Arsolitt/tuwunel-helm/blob/main/docs/upgrade.md#upgrading-the-image-to-tuwunel-210);
these are the parts a running deployment notices:

- **The SSO callback path moved** to `/_tuwunel/sso/callback/<client_id>`, derived from
  `config.global.well_known.client` when a provider sets no `callback_url`. Register the new URL
  with the IdP before upgrading, or pin the old `callback_url` - it keeps working through 2.x and
  the server logs a startup warning. A reverse proxy has to forward `/_tuwunel/`.
- **Access tokens in the query string are refused** (MSC4127). Clients, bridges and scripts have
  to send `Authorization: Bearer …`; anything that appended `?access_token=` stops working.
- **Room policy servers are on by default and fail closed** (MSC4284): a room whose policy server
  cannot be reached refuses the action. Opt out with
  `config.global.rooms.policy_server.enable: false`, or set `fail_open: true` for the softer
  behaviour.
- **`/_matrix/client/v1/auth_issuer` is gone**; the endpoint is `/_matrix/client/v1/auth_metadata`.
- **Config is organized into tables**, but flat names still work through 2.x, which is why the
  chart's legacy `address`/`port` contract is unchanged. The first start after 1.x rebuilds the
  thread activity index once: on a large database raise `probes.startup.failureThreshold`.
- **`media.upload_min_free_space` defaults to 1 GiB**, so uploads are refused while the data volume
  is below it.
- The database schema is version 17 in both 1.9.4 and 2.1.0, so this jump runs no schema migration.
  The apt repository move affects non-container installs only.
- **RTC discovery endpoints require an access token** (401 without `Authorization`), so a health
  check that fetched `/_matrix/client/unstable/org.matrix.msc4143/rtc/transports` anonymously has to
  authenticate or move to `/_tuwunel/server_version`.

With RTC enabled, `rtc.native.enabled` is the new opt-in: it lets tuwunel mint LiveKit tokens
(MSC4195) and drops the `lk-jwt-service` Deployment and Service. See
[Matrix RTC (Element Call) Support](#matrix-rtc-element-call-support).

## Configuration

The following tables list the configurable parameters of the tuwunel chart and their default values.

### Core Configuration

| Parameter                          | Description                                                                                 | Default                            |
| ---------------------------------- | ------------------------------------------------------------------------------------------- | ---------------------------------- |
| `server_name`                      | Server name (your Matrix domain); required, the render refuses an empty value               | `""` (required)                    |
| `includeServerName`                | Whether the host fields derived from `server_name` are rendered (Ingress, TLS, HTTPRoute)   | `true`                             |
| `serverNameWellKnownOnly`          | Whether the `server_name` host serves only `/.well-known/matrix`                            | `false`                            |
| `image.repository`                 | Image repository                                                                            | `ghcr.io/matrix-construct/tuwunel` |
| `image.tag`                        | Image tag; needs v1.9.0 or newer for the chart's env and probe contract                     | `v2.1.0`                           |
| `image.digest`                     | Optional `sha256:` digest; rendered as `repository@digest` and wins over `tag`              | unset                              |
| `image.pullPolicy`                 | Image pull policy                                                                           | `IfNotPresent`                     |
| `initContainer.image.repository`   | Init container image for envsubst                                                           | `dibi/envsubst`                    |
| `initContainer.image.tag`          | Init container image tag                                                                    | `1`                                |
| `initContainer.image.digest`       | Optional `sha256:` digest for the init image                                                | unset                              |
| `initContainer.image.pullPolicy`   | Init container pull policy                                                                  | `IfNotPresent`                     |
| `busybox.image.repository`         | Image for the backup cron sidecar and the `helm test` pod                                   | `busybox`                          |
| `busybox.image.tag`                | busybox tag (has to stay multi-arch)                                                        | `1.37`                             |
| `busybox.image.digest`             | Optional `sha256:` digest for the busybox image                                             | unset                              |
| `busybox.image.pullPolicy`         | busybox pull policy                                                                         | `IfNotPresent`                     |
| `imagePullSecrets`                 | Pull secrets for the StatefulSet, both RTC Deployments and the `helm test` pod              | `[]`                               |
| `serviceAccount.create`            | Create the chart's ServiceAccount; the pods run as it                                       | `true`                             |
| `serviceAccount.name`              | ServiceAccount name; empty uses `<fullname>` with `create: true` and the namespace default account with `create: false`; a non-empty name must be a DNS-1123 subdomain | `""`                               |
| `serviceAccount.automountServiceAccountToken` | Mount an API token into the pods; the workloads do not call the API server                  | `false`                            |

With `serviceAccount.create: true` the chart renders a ServiceAccount named
`serviceAccount.name` (the release fullname when empty) and points the StatefulSet, both RTC
Deployments and the `helm test` pod at it. With `create: false` a non-empty `name` attaches that
existing account; an empty `name` renders no `serviceAccountName`, so the pods run as the
namespace's default account. A non-empty `name` also has to be a DNS-1123 subdomain (lowercase
labels, no underscores, at most 253 characters): the schema refuses anything else instead of the
API server rejecting the rendered ServiceAccount. `automountServiceAccountToken` is set on the
created ServiceAccount only, so it does not apply to an account you point at with `create: false`.

`includeServerName: false` takes `server_name` out of the host fields the chart renders: the Ingress
rule and its TLS host, and the `HTTPRoute` hostname. Set it to `false` when the apex is served
elsewhere - the upstream-documented "Option 1: static JSON files", where
`/.well-known/matrix/client` and `/.well-known/matrix/server` sit next to a site on another host - so
the apex resolves to that site rather than to the cluster and can never answer an ACME challenge.
The chart renders one `spec.tls` entry with one secret, so cert-manager issues a single certificate
covering `server_name`, the delegated domain and the extra hosts; a name that cannot complete its
challenge leaves the whole certificate unissued - the delegated host included. The identity does not
move: `TUWUNEL_SERVER_NAME` and `config.toml` keep `server_name`, and the delegated domain,
`ingress.extraHosts` and `gateway.hostnames` still render. The render refuses the value when it
would leave an Ingress or an `HTTPRoute` without a hostname: an Ingress with an empty `rules` list
routes nothing, and a route with an empty `hostnames` list matches every hostname its listener
serves. While it is excluded, `server_name` reaches no host field and is not validated as one: a
legal Matrix name that is not a DNS hostname, such as an IP literal, renders as long as
`TUWUNEL_SERVER_NAME` and `config.toml` carry it. See
[Exposing the homeserver with Ingress](https://github.com/Arsolitt/tuwunel-helm/blob/main/docs/ingress.md).

The Gateway API render splits the homeserver across two routes whenever the apex is rendered
(`includeServerName` true with a delegated domain set): `<fullname>` serves the delegated domain
and `gateway.hostnames` with its catch-all `/` rule, and `<fullname>-server-name` carries
`server_name` with only `/.well-known/matrix`, `/_matrix` and `/_tuwunel` - never `/` - so the apex
root stays free for a route of your own. `serverNameWellKnownOnly: true` narrows that host to the
discovery documents: the Ingress rule for the apex keeps only the `/.well-known/matrix` path, and
the `<fullname>-server-name` route drops its `/_matrix` and `/_tuwunel` matches. The default keeps
all three paths: clients and scripts that address `server_name` directly and skip discovery rely on
`/_matrix` being routed there, and `/_tuwunel` carries the SSO callback
(`/_tuwunel/sso/callback/<client_id>`), the built-in OIDC surface, the LiveKit webhook and
`/_tuwunel/server_version`. Upstream's root-domain delegation guide proxies only
`/.well-known/matrix/*` from the apex, which is the layout this value opts into. The apex keeps its
TLS host either way: its DNS points at the cluster, which is why the chart serves it at all. The
render refuses the value without a delegated domain - there is no apex route to narrow, and
narrowing the only host served would leave the client API unroutable. With the apex rendered, it
also refuses the value when the delegated domain normalises to `server_name` itself (a
self-delegation): the two routes
would then share one host, the catch-all would keep serving `/_matrix` there, and the narrowing
would be a silent no-op. The Ingress and the Gateway API path apply that check alike; a
self-delegation without `serverNameWellKnownOnly` is legal and keeps rendering.

`dibi/envsubst:1` is published for `linux/amd64` only. On an arm64 node either point
`initContainer.image` at a multi-arch (or mirrored) equivalent or pin the pod to an amd64 node;
the tuwunel image itself is multi-arch.

Every image `tag` is required and non-empty unless the block sets a `digest` instead - `image`,
`initContainer.image`, `busybox.image` and, further down, `rtc.jwt.image` and `rtc.livekit.image`.
A set digest has to be a full `sha256:<64 hex>` value, renders as `repository@digest` and wins over
the tag; the schema rejects a malformed one. The tag's `minLength` still refuses an empty tag at
`helm lint`/`helm template` time, where it used to render `<repository>:` and fail in the kubelet
as `InvalidImageName`.

Only the main `image.tag` is rendered through `tpl()`, so it may reference other values (for
example `{{ .Chart.AppVersion }}`). `initContainer.image.tag`, `busybox.image.tag`,
`rtc.jwt.image.tag` and `rtc.livekit.image.tag` are literal: a templated value there is refused by
the schema rather than rendered into an image reference the kubelet cannot resolve.

### Environment Variables

| Parameter              | Description                                          | Default |
| ---------------------- | ---------------------------------------------------- | ------- |
| `env`                  | Plain text environment variables for config          | `{}`    |
| `envRaw`               | Raw environment variable sections (complex configs)  | `[]`    |
| `envFromSecret`        | Environment variables from Kubernetes secrets        | `{}`    |
| `extraEnv`             | Additional environment variables for the container   | `[]`    |

Format for `envFromSecret`: `ENV_VAR: secretName/secretKey`

Example:
```yaml
envFromSecret:
  REGISTRATION_TOKEN: tuwunel-secrets/REGISTRATION_TOKEN
```

`env`, `envRaw` and `envFromSecret` are set on **both** the init container and the tuwunel
container, so a `${VAR}` placeholder in `config` and a direct reference to the same variable
always agree. `extraEnv` is applied to the tuwunel container last, on top of everything else.

Every name in those four values is checked against Kubernetes' environment-variable rule -
`[-._a-zA-Z]` first, then `[-._a-zA-Z0-9]` - by the schema, for `env`, `envFromSecret`, `extraEnv`
and the `name` of an `envRaw` entry. A name like `2FA_TOKEN` is refused at `helm lint`/
`helm template` time with the key and the pattern in the message, instead of by the API server at
apply time.

### Tuwunel Configuration

The `config` section is converted directly into the tuwunel configuration file. See the [tuwunel documentation](https://github.com/matrix-construct/tuwunel) for all available options.

| Parameter                                   | Description                                                                                 | Default                  |
| ------------------------------------------- | ------------------------------------------------------------------------------------------- | ------------------------ |
| `config.global.address`                     | Address tuwunel listens on; `::` is a dual-stack socket, `0.0.0.0` is IPv4 only             | `::`                     |
| `config.global.allow_registration`          | Whether to allow users to register new accounts                                             | `false`                  |
| `config.global.allow_federation`            | Whether to allow federating with other Matrix servers                                       | `false`                  |
| `config.global.trusted_servers`             | Servers to trust when federating                                                            | `[]`                     |
| `config.global.tls`                         | TLS configuration                                                                           | `{}`                     |
| `config.global.log`                         | Log level: a named level (`trace`, `debug`, `info`, `warn`, `error`) or a tracing-subscriber directive list such as `info,tuwunel=debug`. Standalone `off` and span directives such as `tuwunel[span]=debug` are valid tracing-subscriber/EnvFilter forms but deliberately not accepted, so a bare typo stays detectable | `info`                   |
| `config.global.ip_source`                   | Where the client IP is read from (`connect_info` plus 7 header sources); see below          | unset (`connect_info`)   |
| `config.global.ip_source_trusted_subnets`   | CIDRs that keep their connection address instead of `ip_source`                             | unset (`[]`)             |
| `config.global.db_pool_max_workers`         | RocksDB thread pool size; upstream default 2048 can exceed the pod task limit                | unset (upstream `2048`)  |
| `config.global.well_known.client`           | Client delegation URL (for delegated domains)                                               |                          |
| `config.global.well_known.server`           | Server delegation: a bare `host:port`, never a URL - the render refuses a scheme             |                          |
| `config.global.well_known.livekit_url`      | MatrixRTC focus URL; set by the chart when `rtc.enabled` is true and native minting is off  |                          |
| `config.global.well_known.rtc_transports`   | RTC transports for Element Call; escape hatch for a non-LiveKit focus; native minting injects the LiveKit compatibility entry |  |
| `config.global.ldap`                        | LDAP configuration                                                                          | `{}`                     |

Everything else under `config` is written to `config.toml` as-is, so any upstream key works as
long as it is valid TOML.

Booleans have to be TOML booleans, not strings: `allow_federation: "false"` renders
`allow_federation = "false"` into `config.toml` and tuwunel exits 1 at startup with
`invalid type: found string "false", expected a boolean for key "global.allow_federation"`.
`values.schema.json` pins `config.global.allow_federation` and `config.global.allow_registration`
to type `boolean`, so the quoted form is rejected at render time - existing values files that still
carry quoted booleans have to be fixed before upgrading the chart.

Keys that upstream defines as an **array of tables** (TOML `[[global.<key>]]`) have to be written as
a YAML list. A nested mapping renders as a single table instead, which is not the shape tuwunel
deserializes and stops the server at startup - `config` is a passthrough, so the chart cannot catch
this for you:

```yaml
config:
  global:
    # WRONG: renders [global.identity_provider] with brand = "..." in it, and
    # v1.9.2 exits with `invalid type: found string "Authentik", expected struct
    # IdentityProvider for key "global.identity_provider.brand"`
    # identity_provider:
    #   brand: Authentik
    #   client_id: ...
    #
    # RIGHT: `-` makes it a list, which renders [[global.identity_provider]]
    identity_provider:
      - brand: Authentik
        client_id: ...
        client_secret: ...
        issuer_url: "https://sso.example.com/application/o/tuwunel/"
        callback_url: "https://matrix.example.com/_matrix/client/unstable/login/sso/callback/<client_id>"
```

`identity_provider` (OIDC/LDAP providers) and `well_known.rtc_transports` are the two keys this
chart's examples and its native RTC injection use; the rule holds for every upstream key documented
with `[[...]]`.

#### Bind address

kubelet probes exec inside the container, but the Service, the `helm test` pod and the RTC webhook
still reach the server over the pod network, so it has to listen on the family the cluster assigns:

- the cluster assigns IPv6 pod addresses: keep the default `config.global.address: "::"` - one
  dual-stack socket that serves IPv6 and IPv4-mapped clients;
- the pod network has no usable IPv6 stack: set `config.global.address: "0.0.0.0"` - IPv4 only.

`config.global.address` also accepts a list. Prefer a single address: an address that cannot be
bound is not a degraded listener but a dead server - v1.9.2 exits 1 with
`Failed to bind 192.0.2.1:8080: Cannot assign requested address (os error 99)` and
`There was a problem with the 'address' directive in your configuration`. The chart passes the same
value as `TUWUNEL_ADDRESS`.

### Service Configuration

| Parameter                          | Description                                                                                 | Default                            |
| ---------------------------------- | ------------------------------------------------------------------------------------------- | ---------------------------------- |
| `service.annotations`              | Annotations for Service resource                                                            | `{}`                               |
| `service.type`                     | Type of service: `ClusterIP`, `NodePort` or `LoadBalancer` (`ExternalName` unsupported)     | `ClusterIP`                        |
| `service.clusterIP`                | `None` makes it headless; rendered on `ClusterIP`, or on `NodePort`/`LoadBalancer` only when it names an explicit address | `None`                             |
| `service.port`                     | Port to expose service; the chart's single port knob                                        | `8080`                             |
| `service.externalIPs`              | External IPs for service                                                                    | `[]`                               |
| `service.loadBalancerIP`           | Deprecated upstream; load balancer IP, rendered when `type` is `LoadBalancer`               | `""`                               |
| `service.loadBalancerSourceRanges` | List of IP CIDRs allowed to access the load balancer; `LoadBalancer` only                   | `[]`                               |
| `service.loadBalancerClass`        | LoadBalancer implementation (Kubernetes 1.24+); `LoadBalancer` only, empty uses the cluster default | `""`                               |

`service.type` accepts `ClusterIP`, `NodePort` and `LoadBalancer`. `ExternalName` is not one of
them: the chart renders no `externalName`, so a Service of that type could never be valid.

The default `service.clusterIP: "None"` makes the Service headless. That is what the StatefulSet
needs - the Service governs it and provides the pod's stable DNS name - and an explicit address
works as well. `clusterIP` is rendered on a `ClusterIP` Service, and on `NodePort` or
`LoadBalancer` only when it names an explicit address: the API server rejects `None` on those
types, so they omit the field whenever it is `None` or empty and the cluster allocates the VIP;
set an address to pin it. `loadBalancerIP`, `loadBalancerClass` and `loadBalancerSourceRanges` are
rendered for a `LoadBalancer` only, `externalIPs` for every type. `loadBalancerIP` is deprecated
upstream and ignored when `loadBalancerClass` names a non-default provider; prefer
`loadBalancerClass` on new installs.

`loadBalancerClass` is immutable only while both the live and the rendered Service are
`LoadBalancer`s: adding it, changing it or removing it then changes who programs the Service, and
the API server refuses the update. On a cluster-connected upgrade the chart reads the live Service
with `lookup` and fails the render first, printing the `kubectl delete service` command to run
before repeating the upgrade. Changing `service.type` away from `LoadBalancer` is allowed by the
API and is not guarded. The guard is upgrade-only: `lookup` is empty under `helm template` and
`helm lint`, and the kind fixtures set no `loadBalancerClass`, so neither exercises the class
branch.

`service.port` is rendered into the Service, the Ingress backends, the container port and
`TUWUNEL_PORT`. Setting `config.global.port` to a different number fails the render instead of
being ignored (see [Upgrading to 2.0.0](#upgrading-to-200)).

### Ingress Configuration

| Parameter                    | Description                                           | Default       |
| ---------------------------- | ----------------------------------------------------- | ------------- |
| `ingress.enabled`            | Whether to deploy the Ingress resource                | `false`       |
| `ingress.class`              | Ingress class                                         | `""`          |
| `ingress.annotations`        | Ingress annotations                                   | `{}`          |
| `ingress.path`               | Ingress path                                          | `/`           |
| `ingress.extraHosts`         | Additional hostnames                                  | `[]`          |
| `ingress.tls`                | Whether to configure TLS for the ingress              | `false`       |
| `ingress.tlsSecretName`      | TLS secret name (defaults to `<release-name>-tls`)    | `""`          |

`ingress.tls: true` adds one `spec.tls` entry covering every hostname the rules serve:
`server_name`, the delegated domain from `config.global.well_known.server` when one is set, and
`ingress.extraHosts`. A delegated domain is not required for TLS - without one the list is
`server_name` plus the extra hosts (with `includeServerName: false`, just the extra hosts) - and the
certificate has to cover each name (through cert-manager annotations issuing it, for example).
Setting `ingress.extraHosts` adds a hostname to both the rules and that list. With
`includeServerName: false` the `server_name` rule and its host in that list are dropped, while the
delegated domain and `ingress.extraHosts` stay; a render whose rules would be empty is refused
instead of applied with nothing to route. With the default `serverNameWellKnownOnly: false` the
apex rule carries three prefixes - `/.well-known/matrix`, `/_matrix` and `/_tuwunel`. With
`serverNameWellKnownOnly: true` it keeps only the `/.well-known/matrix` path - neither `/_matrix`
nor `/_tuwunel` is routed on the apex - while the delegated catch-all rule, `ingress.extraHosts`
and the `spec.tls` host list are unchanged.

Every host field the chart renders goes through the same normalisation: a trailing `:port` is
stripped from `server_name`, `ingress.extraHosts`, `gateway.hostnames` and the delegated domain,
because an Ingress rule host, an Ingress TLS host and an `HTTPRoute` hostname all take a bare
hostname. `server_name` itself may carry a port - Matrix allows one - and `TUWUNEL_SERVER_NAME` and
`config.toml` keep the configured value; only the host fields are stripped. A value containing
`://` has no hostname to strip to, so the render fails with a message naming the field and the
value instead of emitting an unusable host.

### Gateway API

The chart can expose the homeserver through `gateway.networking.k8s.io` routes instead of an
Ingress, or next to one. It renders `HTTPRoute` objects that attach to a `Gateway` you already run:
the listeners, the TLS certificates and the addresses of that Gateway stay yours. As with
`ingress.class` and an IngressClass, the chart never creates a `Gateway` or a `GatewayClass` -
`parentRefs` name the Gateway your controller serves. Ingress and Gateway API may be enabled at the
same time; they are served by different controllers, so running both is the supported state during
a cutover.

The homeserver route is named `<fullname>` and carries the hostnames of the delegated homeserver:
the delegated domain from `config.global.well_known.server` and `gateway.hostnames`, each through
the same host normalisation the Ingress uses - a trailing `:port` is stripped and a scheme fails the
render - so a route hostname is always a bare hostname. `server_name` joins them when there is no
delegated domain, because the apex is the homeserver then. With `includeServerName: false` the
`server_name` hostname is dropped, while the delegated domain and `gateway.hostnames` stay; a render
that would leave the list empty is refused, because a route with an empty `hostnames` list matches
every hostname its listener serves. A single catch-all `PathPrefix /` rule points at
`<fullname>:service.port`.

Whenever the apex is rendered as well, the chart adds an apex route named `<fullname>-server-name`.
It carries only `server_name` and matches the same three prefixes the Ingress serves on that host -
`/.well-known/matrix`, `/_matrix` and `/_tuwunel` - and never `/`, so the apex root stays free for a
route of your own; with `serverNameWellKnownOnly: true` only `/.well-known/matrix` remains. The
route reuses `gateway.parentRefs` and `gateway.annotations`, since a controller opt-in has to reach
every route the chart renders. Listing the apex in `gateway.hostnames` serves it in full again,
because the catch-all route then claims it - and a delegated domain equal to `server_name` is not
special-cased, landing in the same place. Without a delegated domain there is one route, whose
catch-all claims `/` on the apex, because the apex is the homeserver then.

| Parameter             | Description                                             | Default         |
| --------------------- | ------------------------------------------------------- | --------------- |
| `gateway.enabled`     | Render the homeserver `HTTPRoute`                       | `false`         |
| `gateway.parentRefs`  | Gateways the route attaches to                          | `[]`            |
| `gateway.hostnames`   | Additional hostnames for the route                      | `[]`            |
| `gateway.annotations` | Annotations for the `HTTPRoute`                         | `{}`            |

A `parentRefs` entry needs at least a `name`; `namespace` defaults to the release namespace when
omitted and `sectionName` picks one listener of a multi-listener Gateway (TLS and hostname binding
belong to that listener). `gateway.annotations` are written onto the `HTTPRoute`, for the
controller-specific opt-ins a route may need.

Enabling `gateway.enabled` without any `parentRefs` fails the render with
`gateway.enabled needs gateway.parentRefs`: a route with an empty `parentRefs` list is valid for
the CRD and would simply never be attached, so the chart refuses it instead.

```yaml
gateway:
  enabled: true
  parentRefs:
    - name: eg
      namespace: gateway-system
    - name: eg
      sectionName: https
  hostnames:
    - alias.example.com
  annotations:
    example.com/note: rendered
```

#### RTC on the Gateway API

With `rtc.enabled` and `rtc.gateway.enabled` the chart renders a second `HTTPRoute`, named
`<fullname>-rtc`, for `rtc.domain`: the JWT paths listed in [RTC ingress](#rtc-ingress) go to
`<fullname>-jwt:8080` and everything else to `<fullname>-livekit:<rtc.livekit.config.port>` - the
same routing table the RTC ingress uses. The route is rendered only when `rtc.enabled` is true,
exactly like `rtc.ingress`; `gateway.enabled` is not required for it, but it needs
`rtc.gateway.parentRefs` or the shared `gateway.parentRefs`, and a render with neither fails with a
message naming `rtc.gateway.parentRefs`.

| Parameter                 | Description                                             | Default |
| ------------------------- | ------------------------------------------------------- | ------- |
| `rtc.gateway.enabled`     | Render the RTC `HTTPRoute`                              | `false` |
| `rtc.gateway.parentRefs`  | Gateways the RTC route attaches to                      | `[]`    |
| `rtc.gateway.annotations` | Annotations for the RTC `HTTPRoute`                     | `{}`    |

LiveKit's media is UDP and raw TCP, which an `HTTPRoute` cannot carry, so the chart renders a
`UDPRoute` named `<fullname>-livekit-udp` and a `TCPRoute` named `<fullname>-livekit-tcp` - in
`pod` mode only, because in the default `hostNetwork` mode the media ports are node ports on the
node `rtc.domain` resolves to and no Service fronts them. A media route in `hostNetwork` mode fails
the render with a message naming `rtc.livekit.networkMode`; with `networkMode: pod` the ports live
on the Service in `rtc.livekit.service`, and the routes target `config.rtc.udp_port` and
`config.rtc.tcp_port`. A route whose port is unset fails the render with a message naming that port
value.

| Parameter                         | Description                                             | Default |
| --------------------------------- | ------------------------------------------------------- | ------- |
| `rtc.livekit.gateway.udpRoute`    | Render a `UDPRoute` for `config.rtc.udp_port`           | `false` |
| `rtc.livekit.gateway.tcpRoute`    | Render a `TCPRoute` for `config.rtc.tcp_port`           | `false` |
| `rtc.livekit.gateway.parentRefs`  | Gateways the media routes attach to                     | `[]`    |
| `rtc.livekit.gateway.annotations` | Annotations for the media routes                        | `{}`    |

The media routes also need `rtc.enabled`, and `rtc.livekit.gateway.parentRefs` falls back to
`gateway.parentRefs` - not to `rtc.gateway.parentRefs`, so a media-only configuration needs its own
list or the shared one.

Whether a `UDPRoute`/`TCPRoute` actually carries media depends on the Gateway implementation's data
plane: HTTPRoute proxying is universally implemented, UDP/TCP proxying is not, so check your
controller's conformance before relying on the media routes. The Service path needs no Gateway
support at all and keeps working on any controller (or none).

Gateway API versions: `HTTPRoute` and `Gateway` have been `v1` since Gateway API v1.0, but
`UDPRoute` and `TCPRoute` only reach `v1` in **Gateway API v1.6** and are still absent from some
vendor bundles. A cluster running an older bundle cannot serve the media routes, while the
homeserver and RTC `HTTPRoute`s are unaffected.

### Persistence Configuration

| Parameter                          | Description                                           | Default          |
| ---------------------------------- | ----------------------------------------------------- | ---------------- |
| `persistence.data.enabled`         | Use persistent volume to store data                   | `true`           |
| `persistence.data.size`            | Size of persistent volume claim                       | `4Gi`            |
| `persistence.data.existingClaim`   | Use an existing PVC to persist data                   | `""`             |
| `persistence.data.storageClass`    | Storage class for the data claim                      | `""`             |
| `persistence.data.accessMode`      | PVC access mode                                       | `ReadWriteOnce`  |
| `persistence.data.retain`          | Keep the claim Helm creates (`helm.sh/resource-policy: keep`); the volume survives uninstall | `true`           |
| `pvcAnnotations`                   | Annotations added to every PVC the chart creates       | `{}`             |

`retain` keeps the claim Helm creates: `persistence.data.retain: true` and `backup.retain: true`
render `helm.sh/resource-policy: keep`, so `helm uninstall` leaves the volume - and the database or
backups on it - behind. The mounted claim changes identity, and the data looks lost, when the block
is disabled, an `existingClaim` is set, or the release is renamed through
`fullnameOverride`/`nameOverride`; the kept claim is what still holds the old data. Setting
`helm.sh/resource-policy` to anything but `keep` through `pvcAnnotations` while `retain` is true
fails the render.

`storageClass` (here and in `backup`, below) is a three-way switch:

- unset or `""` - no `storageClassName` in the claim, the cluster's default provisioner decides;
- `"-"` - renders `storageClassName: ""`, i.e. bind a pre-created PersistentVolume by hand
  (the sentinel Kubernetes itself uses for an explicitly empty class name);
- anything else - that class, quoted, e.g. `storageClass: "fast-ssd"`.

The StatefulSet runs a single replica with a RocksDB store on a `ReadWriteOnce` volume; scaling it
up is not supported.

### Backups and Recovery

tuwunel has built-in online backups - no external tooling, and the server keeps running while a
backup is written. The chart's `backup` block gives the backup repository its own volume and
points the server at it:

```yaml
backup:
  enabled: true
  size: 20Gi
  scheduled: true
  schedule: "0 3 * * *"
  keep: 14
```

What `backup.enabled: true` renders:

- a PVC `<fullname>-backup` (or `backup.existingClaim`) mounted at `backup.path`;
- `database_backup_path` and `database_backups_to_keep` in `config.toml` - only when you did not
  set those keys yourself;
- with `backup.scheduled: true` additionally: `admin_signal_execute: ["server backup-database"]`, a
  `backup` sidecar (`busybox`, running `crond -f -l 8 -c /etc/crontabs` as root - see below), a
  `<fullname>-backup-crontabs` ConfigMap whose only entry is
  `<schedule> pkill -USR2 -x tuwunel`, and `shareProcessNamespace: true` so that signal reaches the
  server process. SIGUSR2 makes the server run the configured admin command, i.e. the same online
  backup as `!admin server backup-database`.

| Parameter                    | Description                                                          | Default                |
| ---------------------------- | -------------------------------------------------------------------- | ---------------------- |
| `backup.enabled`             | Create the backup volume and render the backup configuration keys     | `false`                |
| `backup.existingClaim`       | Use an existing claim instead of creating `<fullname>-backup`         | `""`                   |
| `backup.retain`              | Keep the backup claim (`helm.sh/resource-policy: keep`); the backups survive uninstall | `true`                 |
| `backup.storageClass`        | Storage class for the backup claim (same three-way rule as above)     | `""`                   |
| `backup.accessMode`          | Backup PVC access mode                                               | `ReadWriteOnce`        |
| `backup.size`                | Backup PVC size                                                      | `5Gi`                  |
| `backup.path`                | Mount path and `database_backup_path`; normalized before use, so a trailing `/` is dropped, and `.`/`..`/`//` are refused. May not be `/`, lie at or under `/data`, or overlap the database or an extra mount | `/backups`             |
| `backup.keep`                | `database_backups_to_keep`; older backups are pruned after a new one  | `7`                    |
| `backup.scheduled`           | Add the SIGUSR2 cron sidecar and crontab ConfigMap; needs `enabled`   | `false`                |
| `backup.schedule`            | Five-field cron expression for the sidecar; any whitespace between fields is accepted and the rendered crontab line is normalized to single spaces | `0 3 * * *`            |
| `backup.command`             | The admin command a SIGUSR2 runs (`admin_signal_execute`)            | `server backup-database` |
| `backup.sidecar.resources`   | Resources for the cron sidecar                                       | 10m/32Mi requests, 100m/64Mi limits |

`backup.scheduled: true` requires `backup.enabled: true`. The cron sidecar mounts the crontab
ConfigMap, and that ConfigMap is rendered only when both are set, so the combination is refused at
render time instead of producing a pod that cannot start.

The sidecar runs as root with the `SETGID`, `SETUID` and `KILL` capabilities added, and nothing
else relaxed: it keeps the read-only root filesystem, no privilege escalation, every other
capability dropped and the same resource limits. busybox `crond` runs a spool file as the user that
file is named after, and the chart names it `root`, so a container started as the pod's
unprivileged user cannot switch identity and silently skips the job; the added capabilities are
what let the job signal a server running as a different uid. The job fires on its schedule, and the
evidence is on the server side: its `Created database backup` log line and the entries under
`<backup.path>/meta/`. `crond` logs through syslog, which nothing in the pod collects, so
`kubectl logs <pod> -c backup` looks the same whether or not the job ran - an empty sidecar log is
not a missing backup.

`backup.path` is a mount path, so the chart normalizes it and then checks it against its own
mounts. The canonical form drops one trailing `/` (`/backups/` becomes `/backups`), and a path
containing a `.` segment, a `..` segment or a doubled `//` is refused outright - the kubelet and
the chart's prefix tests would otherwise disagree about where it points. The normalized path may
not be `/`, may not equal `/tmp` or `/tmp/config`, and may not be at or under `/data`: a backup
volume under the data mount would shadow the database and would not survive losing that volume.
It also may not cover `config.global.database_path`, be covered by it, or overlap an
`extraVolumeMounts` mount by prefix. The injected `database_backup_path` is the same normalized
path, so the volume and the server's write path always agree. The check only applies while
`backup.enabled` is true. `extraVolumeMounts` may not collide with those chart-owned paths, with
`backup.path` or with each other, and `config.global.database_path` has to stay under `/data` or
under one of the extra mounts; all of these rules fail the render with the offending path named.
Keep `backup.path` on its own volume - a backup that shares a volume with the database does not
survive losing it.

The managed backup covers the database only: it does not include `media/` or any configured storage
provider, so back those up separately (a second volume, `restic`, or the provider's own bucket
replication) - otherwise a restore brings the database back without the files it references.

In the admin room (`!admin` commands; the backup commands live under the `server` group):

- `!admin server backup-database` - take a backup now;
- `!admin server list-backups` - what the backup repository holds;
- `!admin server verify-backup [id]` - check one backup (newest when the id is omitted);
- `!admin server delete-backups <keep>` - prune everything but the newest `<keep>`; the argument is
  a count, not a backup id, and `0` deletes every managed backup.

Restore a backup (verified end to end: the server restores `backup_id=1` into a fresh database path
and exits 0):

```console
# 1. stop the server
kubectl scale statefulset/<fullname> --replicas=0

# 2. start it once in restore mode: --restore-backup [<id>] picks the newest by default,
#    --maintenance keeps client traffic out, --execute runs one admin command and exits
helm upgrade my-release tuwunel/tuwunel -f values.yaml \
  --set 'args={--restore-backup,--maintenance,--execute,server shutdown}'

# 3. watch it
kubectl logs -f statefulset/<fullname>
#    ... "Restoring database backup backup_id=..." then "Restored database backup"

# 4. back to normal: drop args again (the upgrade restores replicas: 1) and confirm the pod is up
helm upgrade my-release tuwunel/tuwunel -f values.yaml
kubectl scale statefulset/<fullname> --replicas=1
```

`args` is appended to the container command, and `tuwunel --help` lists the other flags that go
with it: `--read-only`, `--maintenance`, `--health-check`, `--restore-backup [<id>]`,
`--execute <command>`, `--generate-config`, `--regenerate-config`.

### Media Storage (local and S3)

Without configuration, media lives in a `media/` subdirectory of the database path on the data
volume (the chart renders `TUWUNEL_DATABASE_PATH`, `/data/db` by default; the volume is mounted at
`/data`). Nothing to configure for a single-node install with the data volume as the only store.

An S3-compatible provider is a passthrough config block plus the credentials through envsubst:

```yaml
envFromSecret:
  S3_ACCESS_KEY: tuwunel-secrets/S3_ACCESS_KEY
  S3_SECRET_KEY: tuwunel-secrets/S3_SECRET_KEY

config:
  global:
    ## Name the provider here or it is never used
    media_storage_providers: ["media", "media_on_s3"]
    ## Where new media is written while old media is still read from "media"
    store_media_on_providers: ["media_on_s3"]
    storage_provider:
      media_on_s3:
        s3:
          url: "s3://tuwunel-media/matrix"          # or bucket/region/base_path separately
          endpoint: "https://s3.example.com"        # self-hosted / non-AWS endpoints
          region: "us-east-1"
          key: "${S3_ACCESS_KEY}"
          secret: "${S3_SECRET_KEY}"
          # startup_check: false
```

- `media_storage_providers` is what makes the provider exist; `store_media_on_providers` decides
  which of the listed providers new media goes to. Listing `media` as a fallback keeps existing
  uploads reachable.
- Credentials are placeholders - `${S3_ACCESS_KEY}` is substituted by the init container's envsubst
  from `env`/`envRaw`/`envFromSecret` (see
  [Using Secrets for Configuration](#using-secrets-for-configuration)), so the bucket keys never
  have to be written into a values file.
- The provider-level `startup_check` (upstream default `true`) pings the bucket while the server
  starts and aborts the start when it is unreachable. Turn it off only when the store is expected
  to be down while the homeserver boots.
- Other provider keys from `tuwunel --generate-config` work as-is: `base_path`, `use_vhost_request`,
  `token`, `kms`, `use_bucket_key`.
- To migrate an existing install without downtime, list both providers, point
  `store_media_on_providers` at the new one, then run `!admin query storage sync <src> <dst>` to
  copy the old media across.

### Client IP behind a proxy

`config.global.ip_source` decides where tuwunel reads the client IP from. Rate limiting, invites and
moderation all read it. Unset means `connect_info`: the address of whoever opened the TCP
connection, which behind an ingress is the proxy - every client then looks like the same IP.

```yaml
config:
  global:
    ip_source: rightmost_x_forwarded_for
    ip_source_trusted_subnets:
      - 10.42.0.0/16
```

The accepted values are `connect_info`, `rightmost_x_forwarded_for`, `rightmost_forwarded`,
`x_real_ip`, `cf_connecting_ip`, `true_client_ip`, `fly_client_ip` and
`cloudfront_viewer_address`; anything else makes tuwunel exit at startup (`unknown variant ...,
expected one of ...`).

Header-based sources are only correct when the proxy sets the header on **every** request. Verified
on v1.9.2 with `ip_source: rightmost_x_forwarded_for`:

- a request that needs the client IP and arrives without the header is answered
  `500 M_UNKNOWN` / `Can't extract client IP from configured ip_source` (checked with
  `POST /_matrix/client/v3/register` and `/_matrix/client/v3/login`);
- paths that do not need it, such as `/_tuwunel/server_version` and `/_matrix/client/versions`,
  still answer 200;
- startup logs a warning:
  `ip_source is set to RightmostXForwardedFor, a header-based source. Ensure a trusted reverse
  proxy populates this header for every request; otherwise clients can spoof their IP address.`

`ip_source_trusted_subnets` is the escape hatch for peers whose connection address is already
trustworthy: they bypass `ip_source` entirely. Put the in-cluster pod CIDR there so probes and
in-cluster calls do not depend on a header. Any peer inside those subnets can forge the client IP
through headers, so only list networks you control end to end. Changing the list requires a restart.

### Registration and the first user

Registration is closed by default (`config.global.allow_registration: false`) and the chart no
longer ships a default token. A registration attempt against a closed server is answered
`403 M_FORBIDDEN: Registration has been disabled.`

To create the first user with a token, keep the token in a Secret and let envsubst expand it:

```yaml
envFromSecret:
  REGISTRATION_TOKEN: tuwunel-secrets/REGISTRATION_TOKEN

config:
  global:
    allow_registration: true
    registration_token: "${REGISTRATION_TOKEN}"
```

or point `registration_token_file` at a file on the pod (mounted through `extraVolumes` /
`extraVolumeMounts`); multiple whitespace-separated tokens are accepted there.

A placeholder never fails silently in a way that opens the server: a missing or typo'd environment
variable expands to `registration_token = ""`, and v1.9.2 then refuses to start with
`Registration token was specified but is empty ("")` and
`There was a problem with the 'registration_token' directive in your configuration`. A broken secret
is loud, not an open server.

The client flow is the standard Matrix UIAA one: `POST /_matrix/client/v3/register` without a token
answers `401` with `{"flows":[{"stages":["m.login.registration_token"]}], "session": "..."}`, and
the same request with `"auth": {"type": "m.login.registration_token", "token": "..."}` creates the
account and returns an access token. Turn `allow_registration` back off once the accounts you need
exist.

Two related keys, both from `tuwunel --generate-config`:

- `registration_shared_secret` (or `registration_shared_secret_file`) enables out-of-band account
  creation through the Synapse-style `/_synapse/admin/v1/register` endpoint, authenticated by
  HMAC-SHA1 with that secret. Treat it as equivalent to an admin access token.
- Open registration without any token requires **both** `allow_registration: true` and
  `yes_i_am_very_very_sure_i_want_an_open_registration_server_prone_to_abuse: true`; with only the
  first, startup fails demanding the second. This is not the recommended path.

### Probes and database migrations

All three probes are exec probes running `tuwunel --health-check` inside the container, which asks
the running server whether it is healthy instead of dialing a path that may answer for an
unrelated reason.

| Parameter                        | Description                                                            | Default                                 |
| -------------------------------- | ---------------------------------------------------------------------- | --------------------------------------- |
| `probes.startup`                 | First-start probe; covers the one-time database migration               | `enabled: true`, 10s x 180 = 30 minutes |
| `probes.readiness`               | Readiness probe                                                         | `enabled: true`, 10s, threshold 3       |
| `probes.liveness`                | Liveness probe                                                          | `enabled: true`, 10s, threshold 3       |

Each block takes `enabled`, `periodSeconds`, `timeoutSeconds`, `failureThreshold` and
`initialDelaySeconds`; the defaults are `true/10/5/180/0` for the startup probe and
`true/10/5/3/0` for readiness and liveness.

The first start after a homeserver upgrade runs a **one-time blocking database migration** before
the server listens. Two settings exist so it can finish:

- the startup probe allows 30 minutes (10 s x 180), the budget upstream's own deployment guidance
  asks for, and the readiness probe stays out of the way until then;
- `terminationGracePeriodSeconds` defaults to 1800. A SIGKILL in the middle of the migration
  leaves the database half-migrated, not merely slow to start, and Kubernetes' default grace period
  of 30 s would do exactly that.

On a node with many cores, watch the pool size: upstream's `db_pool_max_workers` default of 2048
can exceed the pod's task limit and fail startup with `EAGAIN`. Setting
`config.global.db_pool_max_workers` to roughly the CPU limit (for example `64`) is plenty and
removes the failure mode on large machines.

### Pod Configuration

| Parameter                          | Description                                                     | Default  |
| ---------------------------------- | --------------------------------------------------------------- | -------- |
| `terminationGracePeriodSeconds`    | Grace period; has to cover the one-time migration                | `1800`   |
| `args`                             | Extra arguments for the tuwunel container (restore recipe)        | `[]`     |
| `podLabels`                        | Labels added to the pod template                                  | `{}`     |
| `podAnnotations`                   | Annotations added to the pod template                             | `{}`     |
| `priorityClassName`                | Pod `priorityClassName`, applied when set                         | `""`     |
| `nodeSelector`                     | Node labels for pod assignment                                    | `{}`     |
| `tolerations`                      | Toleration labels for pod assignment                              | `[]`     |
| `affinity`                         | Affinity settings for pod assignment                              | `{}`     |
| `extraVolumes`                     | Extra volumes for the tuwunel container                           | `[]`     |
| `extraVolumeMounts`                | Extra mounts; each entry needs `name` and a `mountPath`           | `[]`     |
| `extraLabels`                      | Additional labels for all resources                               | `{}`     |
| `statefulsetAnnotations`           | Annotations for the StatefulSet                                   | `{}`     |

`extraVolumeMounts` entries are appended after the chart's own mounts; a `name` has to match one of
`extraVolumes` or one of the chart's volumes (`data`, `config-template`, `config`, `tmp`, `backup`).
The pod template always carries a `checksum/config` annotation over the rendered configuration and
the environment, so a values edit rolls the pod.

### Pod Disruption and Network Policy

| Parameter                          | Description                                                          | Default |
| ---------------------------------- | -------------------------------------------------------------------- | ------- |
| `podDisruptionBudget.enabled`      | Render a PodDisruptionBudget for the homeserver pod                  | `false` |
| `podDisruptionBudget.minAvailable` | Pods that must stay available: an integer `>= 0` or a `0-100%` string; `""` means unset. Set it or `maxUnavailable` | `1` |
| `podDisruptionBudget.maxUnavailable` | Pods that may be unavailable: an integer `>= 0` or a `0-100%` string; `""` means unset. Set it or `minAvailable` | `""` |
| `networkPolicy.enabled`            | Render a NetworkPolicy selecting every pod of the release            | `false` |
| `networkPolicy.ingress`            | Additional ingress rules, passed through with `toYaml`               | `[]`    |
| `networkPolicy.egress`             | Additional egress rules, passed through with `toYaml`                | `[]`    |

The StatefulSet runs a single replica, so `minAvailable: 1` (or `maxUnavailable: 0`) cannot be
satisfied while a node drains and blocks the eviction. To allow the drain, set
`podDisruptionBudget.maxUnavailable: 1` and clear `podDisruptionBudget.minAvailable` (its default is
`1`) by setting it to `""`; leave the budget disabled to take no position. The render refuses both
bounds set together and both empty, so always clear the bound you are not using - `minAvailable: ""`
when choosing `maxUnavailable`, and the reverse. Each bound is either a non-negative integer, the
empty string (unset), or a `0-100%` string: a negative integer, a value like `"half"`, and a
percentage outside that range are schema errors before a PodDisruptionBudget is rendered. The
budget selects the homeserver pod only, not the RTC Deployments or the `helm test` pod.

`networkPolicy.enabled` renders one policy selecting every pod of the release - the selector is
name and instance labels with no component, so the homeserver, both RTC pods and the test pod are
covered. The rendered baseline allows ingress from the release's own pods and egress to
`kube-system` DNS (UDP and TCP 53) plus the release's own pods; add `networkPolicy.ingress` and
`networkPolicy.egress` for anything else the pods need (an ingress controller, federation peers, an
S3 endpoint). A CNI does not apply a NetworkPolicy to `hostNetwork` pods, so the render refuses
`networkPolicy.enabled` with `rtc.livekit.networkMode: hostNetwork` instead of shipping a policy
that looks effective while host traffic stays open; use `pod` mode or leave the policy off.

### Metrics

| Parameter                              | Description                                                          | Default |
| -------------------------------------- | -------------------------------------------------------------------- | ------- |
| `metrics.serviceMonitor.enabled`       | Render a ServiceMonitor for the LiveKit Service                      | `false` |
| `metrics.serviceMonitor.port`          | TCP port LiveKit serves Prometheus metrics on; injected as `rtc.livekit.config.prometheus.port`, and exposed as the LiveKit container and Service port named `metrics` | `6789` |
| `metrics.serviceMonitor.interval`      | Scrape interval                                                      | `30s`   |
| `metrics.serviceMonitor.scrapeTimeout` | Per-scrape timeout                                                   | `10s`   |
| `metrics.serviceMonitor.labels`        | Extra labels for the ServiceMonitor (the Prometheus selector)        | `{}`    |

`metrics.serviceMonitor` needs the `monitoring.coreos.com` CRDs in the cluster and
`rtc.enabled: true`: it scrapes the LiveKit Service, and a render without that Service fails with a
message naming both. The chart owns the metrics port end to end. `metrics.serviceMonitor.port`
(default `6789`) is injected as `rtc.livekit.config.prometheus.port` in `livekit.yaml`, declared as
the LiveKit container port named `metrics`, and exposed on the `<fullname>-livekit` Service as the
`metrics` port targeting that container port. The rendered ServiceMonitor selects that Service and
scrapes endpoint `metrics` at path `/metrics`, using `interval` and `scrapeTimeout`.

With the ServiceMonitor enabled, two contradictions fail the render instead of shipping a target that can never be up:

- a user-supplied `rtc.livekit.config.prometheus.port` that differs from
  `metrics.serviceMonitor.port` - the Service would expose one port and LiveKit would listen on
  another;
- a `metrics.serviceMonitor.port` that equals `rtc.livekit.config.port` or
  `rtc.livekit.config.rtc.tcp_port` - the LiveKit Service cannot declare two TCP ports with the
  same number.

Enabling or disabling the ServiceMonitor changes `livekit.yaml` and the LiveKit pod template (the
`checksum/livekit-config` annotation and the `metrics` container port), so it rolls the RTC pod.
The default `rtc.livekit.networkMode: hostNetwork` binds this listener on the node's interfaces,
where a NetworkPolicy cannot restrict it; see [Security § LiveKit ServiceMonitor](../../docs/security.md#livekit-servicemonitor-and-missing-homeserver-metrics).
The homeserver has no Prometheus endpoint and the chart renders no ServiceMonitor for it.

### Resource Configuration

| Parameter              | Description                   | Default         |
| ---------------------- | ----------------------------- | --------------- |
| `resources.requests`   | CPU/Memory resource requests  | 50m/128Mi       |
| `resources.limits`     | CPU/Memory resource limits    | 1/512Mi         |

The CPU limit also derives the thread counts the chart passes to the server
(`TOKIO_WORKER_THREADS` and `TUWUNEL_ROCKSDB_PARALLELISM_THREADS`). The limit is read as a
Kubernetes CPU quantity: `m` is the only millicore form, so `"2"` is two cores and `"1500m"` is
1.5 cores; a fractional number of cores rounds up, so `"1500m"` yields two threads and `0.5` yields
one. A limit that is zero or cannot be parsed fails the render, because a zero-worker runtime
cannot serve. When `resources.limits` has no `cpu` key, neither variable is rendered and the server's own
defaults apply.

### Verifying the deployment

The chart ships a `helm test` hook: a busybox pod that fetches
`http://<fullname>.<namespace>.svc:<service.port>/_tuwunel/server_version` from inside the cluster,
which is the one check a rendered manifest cannot make.

```console
helm test my-release
```

Specify each parameter using the `--set key=value[,key=value]` argument to `helm install`. For example,

```console
helm install my-release \
	--set ingress.enabled=true \
	tuwunel/tuwunel
```

Alternatively, a YAML file that specifies the values for the above parameters can be provided while installing the chart. For example,

```console
helm install my-release -f values.yaml tuwunel/tuwunel
```

Read through the [values.yaml](values.yaml) file for all available options.

## Matrix RTC (Element Call) Support

This chart supports Matrix RTC via LiveKit for Element Call functionality. This enables audio/video calling features in Element Web and other Matrix clients.

By default the chart deploys `lk-jwt-service` to mint LiveKit access tokens. With
`rtc.native.enabled` tuwunel mints them itself (MSC4195) and the JWT service is not deployed - see
[Native token minting](#native-token-minting-rtcnativeenabled).

### Prerequisites

1. **Create Kubernetes secret with LiveKit credentials:**

```bash
LIVEKIT_KEY=$(openssl rand -hex 10)
LIVEKIT_SECRET=$(openssl rand -hex 32)

kubectl create secret generic livekit-secrets \
  --from-literal=LIVEKIT_KEY=$LIVEKIT_KEY \
  --from-literal=LIVEKIT_SECRET=$LIVEKIT_SECRET
```

2. **Configure DNS for the RTC domain.** Where it has to point depends on the network mode:
   `rtc.domain` resolves to the node IP in `hostNetwork` mode and to the Service address in `pod`
   mode (see [Network modes](#network-modes)).

3. **Nothing else.** `LIVEKIT_URL`, `LIVEKIT_FULL_ACCESS_HOMESERVERS`, the LiveKit webhook URL,
   the LiveKit `keys` entry and `config.global.well_known.livekit_url` all follow from `rtc.domain`
   and `server_name`. With `rtc.native.enabled` the webhook URL, `config.global.livekit` and the
   compatibility `config.global.well_known.rtc_transports` entry follow from the same two values,
   and the credentials are read from `rtc.native.envFromSecret`, which defaults to
   `rtc.livekit.envFromSecret`.

### Basic Configuration

Add the following to your `values.yaml`:

```yaml
server_name: "yourdomain.com"

rtc:
  enabled: true
  domain: "matrix-rtc.yourdomain.com"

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
    annotations:
      cert-manager.io/cluster-issuer: "letsencrypt-prod"
```

### What the chart derives

Every value below is used only when you did not set it yourself, so an existing configuration keeps
working:

- JWT service (`rtc.jwt.env`), not rendered with `rtc.native.enabled`: `LIVEKIT_URL` =
  `wss://<rtc.domain>`, `LIVEKIT_FULL_ACCESS_HOMESERVERS` = `server_name` (mandatory in
  lk-jwt-service 0.10.0, which used to default it to `*`), `LIVEKIT_JWT_BIND` = `:8080`.
- LiveKit config (`rtc.livekit.config`): `keys` = `{"${LIVEKIT_KEY}": "${LIVEKIT_SECRET}"}`,
  `room.auto_create: false`, `webhook.api_key: "${LIVEKIT_KEY}"`, and - without native minting -
  `webhook.urls: ["http://<fullname>-jwt:8080/sfu_webhook"]`. That is the pairing lk-jwt-service
  expects: rooms are not created by a token request, and LiveKit reports room events back to the
  service over the webhook.
- Homeserver config, without native minting:
  `config.global.well_known.livekit_url = https://<rtc.domain>` when `rtc.enabled` is true and
  neither `livekit_url` nor `rtc_transports` is set.
- Homeserver config, with `rtc.native.enabled`: `[global.livekit]` (`url` = `wss://<rtc.domain>`,
  `api_key` = `${LIVEKIT_KEY}`, `api_secret` = `${LIVEKIT_SECRET}`) when `global.livekit` is absent,
  and one `[[global.well_known.rtc_transports]]` entry (`type = "livekit"`, the same `wss://` URL)
  when `rtc_transports` is absent. `livekit_url` is not injected in this mode.

The chart adds the scheme to `rtc.domain` itself, so the value has to be a bare lowercase hostname.
With `rtc.enabled: true` the schema refuses a scheme, a port, uppercase and underscores; a scheme
would otherwise render `https://https://...`.

Without native minting, `livekit_url` is what the client API endpoint
`/_matrix/client/unstable/org.matrix.msc4143/rtc/transports` answers from. With it unset that
endpoint returns an empty transport list and clients report that no MatrixRTC transport is
configured ("no transport"), even when a `.well-known/matrix/client` document served by your
ingress looks correct. Set `config.global.well_known.rtc_transports` (the escape hatch for a
non-LiveKit focus) or `livekit_url` yourself to override the injected value; only one of the two
belongs in a config file. With native minting the same endpoint answers from `[global.livekit]`,
and overriding `global.livekit` or `rtc_transports` yourself suppresses that injection in the same
way.

### Native token minting (`rtc.native.enabled`)

tuwunel v2.1.0 can mint LiveKit access tokens itself (MSC4195), so the chart does not need
`lk-jwt-service`:

```yaml
rtc:
  enabled: true
  domain: "matrix-rtc.yourdomain.com"

  native:
    enabled: true

  livekit:
    envFromSecret:
      LIVEKIT_KEY: livekit-secrets/LIVEKIT_KEY
      LIVEKIT_SECRET: livekit-secrets/LIVEKIT_SECRET
```

`rtc.native.envFromSecret` is optional: when empty, the chart reads `rtc.livekit.envFromSecret`
and requires both `LIVEKIT_KEY` and `LIVEKIT_SECRET` there - the render fails otherwise - then sets
them on the tuwunel init container so `envsubst` resolves the placeholders in `config.toml`. The
chart skips the `<fullname>-jwt` Deployment and Service, the RTC Ingress and HTTPRoute carry only
the `/` rule to LiveKit, and the LiveKit webhook moves into the homeserver:
`http://<fullname>.<namespace>.svc:<service.port>/_tuwunel/livekit/webhook`.

Client support decides whether this works for you:

| Client | With `rtc.native.enabled` |
| --- | --- |
| Element Call 0.29+ | Uses the native endpoint directly |
| Element Call 0.28.1 / 0.28.2, Element X 26.11 | Use the compatibility `rtc_transports` entry the chart injects (`type = "livekit"`, the same `wss://` URL) |
| Element Call ≤ 0.28.0, Element X < 26.11, experimental Element X iOS calls | Cannot use it - they need `lk-jwt-service` |

The chart's `lk-jwt-service` pin is `0.10.0`, which carries the fix for GHSA-rq24-fh66-rq7x (the
advisory that affected the earlier pin) and the two later membership fixes. It can run beside native
minting; even so, callers on older clients get no media from native callers, because the two
disagree about room naming. Leaving `rtc.native.enabled: false` keeps the previous render.

### RTC ingress

With `rtc.ingress.enabled: true`, the host `rtc.domain` routes to the JWT service for
`/get_token`, `/sfu/get`, `/healthz`, `/delegate_delayed_leave` and `/sfu_webhook`, and everything
else to LiveKit. `/get_token` is the lk-jwt-service entry point; `/sfu/get` is the older
one and is kept for clients that still call it. With `rtc.native.enabled` there is no JWT service
at all, so the whole host routes to LiveKit and the token endpoint and webhook live on the
homeserver under `/_tuwunel`. The annotations set on the ingress are the
websocket/read-timeout ones plus `nginx.ingress.kubernetes.io/proxy-buffering: "off"`; your own
`rtc.ingress.annotations` are applied last and win.

The same host can be served by an `HTTPRoute` instead: `rtc.gateway.enabled` with
`rtc.gateway.parentRefs`, and `rtc.livekit.gateway.udpRoute`/`tcpRoute` for the media ports in `pod`
mode. The routing table and the JWT paths are identical in both cases - see
[RTC on the Gateway API](#rtc-on-the-gateway-api).

### Network Modes

`rtc.livekit.networkMode` chooses how media reaches the server:

**`hostNetwork` (default)** - the pod shares the node's network namespace, so clients connect to
the node IP that `rtc.domain` resolves to, and every port below is a node port that needs a
firewall rule:

- `7880/tcp` - HTTP API
- `7881/tcp` - RTC TCP (`config.rtc.tcp_port`)
- `50100-50200/udp` - RTC UDP media range (`config.rtc.port_range_start`/`port_range_end`)

The chart sets `dnsPolicy: ClusterFirstWithHostNet` in this mode, otherwise a hostNetwork pod keeps
the node's resolver and cannot resolve the Service it posts webhooks to (`<fullname>-jwt` without
native minting, the homeserver's own `<fullname>` with it). ICE
candidates come from `config.rtc.use_external_ip: true` (default, asks an external service for the
address) or from `config.rtc.node_ip` with `use_external_ip: false`; `external_ip_only: true` drops
the host's private/bridge interfaces from the candidates when clients are offered unreachable
`docker0` addresses.

`hostNetwork: true` is a host namespace, so a namespace that enforces the `baseline` or
`restricted` Pod Security level refuses the pod; use `pod` mode there, or a namespace whose level
is `privileged`. Pod Security applies to the pod, not to a single container, so there is no
security-context override that lifts it.

**`pod`** - media goes through the Service in `rtc.livekit.service` (`ClusterIP`, `NodePort` or
`LoadBalancer`). A Kubernetes Service forwards one port per entry, never a range, so the media port
has to collapse into a single multiplexed UDP port:

- set `config.rtc.udp_port` to a single port (for example `7882`); the render fails if it holds a
  range, and it also fails when a range is configured without any `udp_port`, because media would
  have no path to the pod;
- use `externalTrafficPolicy: Local` on a `NodePort`/`LoadBalancer` so clients reach the node that
  actually hosts the pod;
- candidates come from `config.rtc.node_ip` (or `use_external_ip: true`), and `rtc.domain` has to
  resolve to the Service address rather than a node.

In both modes the LiveKit pod and the JWT service take `nodeSelector`, `tolerations`, `affinity`
and `podAnnotations` (`rtc.livekit.*`, `rtc.jwt.*`). `hostNetwork` pins the RTC endpoint to one
node, so this is where you pin LiveKit to the node whose address `rtc.domain` names.

TURN: pass an external TURN server through to clients with `rtc.livekit.config.rtc.turn_servers`
(`host`, `port`, `protocol`, `secret`), or run LiveKit's own TURN server with
`rtc.livekit.config.turn.*` - the latter needs its own UDP ports reachable from the internet
(`udp_port`, `relay_range_start`/`relay_range_end`).

LiveKit runs unprivileged by default: `rtc.livekit.podSecurityContext` makes the pod non-root
(uid and gid 1000) with the `RuntimeDefault` seccomp profile, and `rtc.livekit.securityContext`
makes the container root filesystem read-only, forbids privilege escalation and drops every
capability. Override either object only when LiveKit's own TURN has to bind a privileged port -
53 is the common one, while 3478 and 5349 need no capability - which means adding
`NET_BIND_SERVICE` back to the container's capabilities and running under a Pod Security level
that admits it (`baseline` does, `restricted` does not). The schema accepts extra fields in both
objects.

### RTC Configuration Parameters

| Parameter                              | Description                                           | Default                    |
| -------------------------------------- | ----------------------------------------------------- | -------------------------- |
| `rtc.enabled`                          | Enable Matrix RTC support                             | `false`                    |
| `rtc.domain`                           | Bare lowercase hostname; no scheme or port            | `""`                       |
| `rtc.native.enabled`                   | Let tuwunel mint LiveKit tokens itself (MSC4195) instead of deploying `lk-jwt-service`; needs `rtc.enabled` | `false` |
| `rtc.native.envFromSecret`             | Secret env for `[global.livekit]`; defaults to `rtc.livekit.envFromSecret`; needs `LIVEKIT_KEY` and `LIVEKIT_SECRET` | `{}` |
| `rtc.jwt.image.repository`             | JWT service image                                     | `ghcr.io/element-hq/lk-jwt-service` |
| `rtc.jwt.image.tag`                    | JWT service image tag; `0.10.0` carries the GHSA-rq24-fh66-rq7x fix | `0.10.0`                   |
| `rtc.jwt.image.digest`                 | Optional `sha256:` digest; wins over the tag          | unset                      |
| `rtc.jwt.image.pullPolicy`             | JWT service image pull policy                         | `IfNotPresent`             |
| `rtc.jwt.resources`                    | JWT service resources                                 | 50m-200m/128Mi-256Mi       |
| `rtc.jwt.env`                          | JWT service environment variables (defaults derived)  | `{}`                       |
| `rtc.jwt.envRaw`                       | Raw environment variable sections                     | `[]`                       |
| `rtc.jwt.envFromSecret`                | JWT service env from secrets                          | `{}`                       |
| `rtc.jwt.podAnnotations`               | Annotations for the JWT pod                           | `{}`                       |
| `rtc.jwt.nodeSelector`                 | Node labels for the JWT pod                           | `{}`                       |
| `rtc.jwt.tolerations`                  | Tolerations for the JWT pod                           | `[]`                       |
| `rtc.jwt.affinity`                     | Affinity for the JWT pod                              | `{}`                       |
| `rtc.livekit.image.repository`         | LiveKit server image                                  | `livekit/livekit-server`   |
| `rtc.livekit.image.tag`                | LiveKit server image tag                              | `v1.13.7`                  |
| `rtc.livekit.image.digest`             | Optional `sha256:` digest; wins over the tag          | unset                      |
| `rtc.livekit.image.pullPolicy`         | LiveKit image pull policy                             | `IfNotPresent`             |
| `rtc.livekit.resources`                | LiveKit server resources                              | 50m-1/128Mi-1Gi            |
| `rtc.livekit.podSecurityContext`       | Pod security context; default `runAsNonRoot`, uid/gid 1000, `RuntimeDefault` seccomp | non-root + seccomp         |
| `rtc.livekit.securityContext`          | Container security context; default read-only root, no escalation, capabilities dropped | read-only root, drop ALL   |
| `rtc.livekit.networkMode`              | `hostNetwork` or `pod`                                | `hostNetwork`              |
| `rtc.livekit.gateway.udpRoute`         | `UDPRoute` for `config.rtc.udp_port`                  | `false`                    |
| `rtc.livekit.gateway.tcpRoute`         | `TCPRoute` for `config.rtc.tcp_port`                  | `false`                    |
| `rtc.livekit.gateway.parentRefs`       | Gateways the media routes attach to                   | `[]`                       |
| `rtc.livekit.gateway.annotations`      | Annotations for the media routes                      | `{}`                       |
| `rtc.livekit.env`                      | LiveKit environment variables                         | `{}`                       |
| `rtc.livekit.envRaw`                   | Raw environment variable sections                     | `[]`                       |
| `rtc.livekit.envFromSecret`            | LiveKit env from secrets (needs `LIVEKIT_KEY`/`LIVEKIT_SECRET`) | `{}`              |
| `rtc.livekit.podAnnotations`           | Annotations for the LiveKit pod                       | `{}`                       |
| `rtc.livekit.nodeSelector`             | Node labels for the LiveKit pod                       | `{}`                       |
| `rtc.livekit.tolerations`              | Tolerations for the LiveKit pod                       | `[]`                       |
| `rtc.livekit.affinity`                 | Affinity for the LiveKit pod                          | `{}`                       |
| `rtc.livekit.service.type`             | LiveKit Service type (used in `pod` mode)             | `ClusterIP`                |
| `rtc.livekit.service.annotations`      | LiveKit Service annotations                           | `{}`                       |
| `rtc.livekit.service.externalTrafficPolicy` | `Cluster` or `Local`; `Local` is what a LoadBalancer should use | `Cluster`    |
| `rtc.livekit.service.loadBalancerIP`   | Load balancer IP for the LiveKit Service              | `""`                       |
| `rtc.livekit.service.loadBalancerSourceRanges` | Allowed CIDRs for the LiveKit Service         | `[]`                       |
| `rtc.livekit.service.loadBalancerClass` | LoadBalancer implementation for the LiveKit Service; `LoadBalancer` only | `""`                       |
| `rtc.livekit.config.port`              | HTTP API port; a port number, digits only             | `7880`                     |
| `rtc.livekit.config.rtc.tcp_port`      | RTC TCP port                                          | `7881`                     |
| `rtc.livekit.config.rtc.port_range_start` | UDP port range start (hostNetwork)                 | `50100`                    |
| `rtc.livekit.config.rtc.port_range_end` | UDP port range end (hostNetwork)                     | `50200`                    |
| `rtc.livekit.config.rtc.udp_port`      | Single multiplexed UDP port (required in `pod` mode)  | unset                      |
| `rtc.livekit.config.rtc.use_external_ip` | Ask an external service for the advertised IP       | `true`                     |
| `rtc.livekit.config.rtc.node_ip`       | Address advertised to clients when `use_external_ip` is false | unset              |
| `rtc.ingress.enabled`                  | Enable RTC ingress                                    | `false`                    |
| `rtc.ingress.class`                    | Ingress class; falls back to `ingress.class`          | `""`                       |
| `rtc.ingress.annotations`              | Extra ingress annotations (applied last)              | `{}`                       |
| `rtc.ingress.tls`                      | Enable TLS                                            | `false`                    |
| `rtc.ingress.tlsSecretName`            | TLS secret name (defaults to `<release-name>-rtc-tls`) | `""`                      |
| `rtc.gateway.enabled`                  | Enable the RTC HTTPRoute                              | `false`                    |
| `rtc.gateway.parentRefs`               | Gateways the RTC route attaches to                    | `[]`                       |
| `rtc.gateway.annotations`              | Annotations for the RTC HTTPRoute                     | `{}`                       |

`rtc.livekit.config.port` is the one port the chart builds four objects from: the LiveKit container
port, the `http` port of the LiveKit Service, and the backend port of both the RTC Ingress and the
RTC HTTPRoute. It therefore has to be a port number: an empty value fails the render with a message
naming those four consumers, and so does a value that is not digits only.

### Deployment

```bash
helm install matrix tuwunel/tuwunel \
  -f values.yaml
```

### Troubleshooting

1. **Check pods are running:**
   ```bash
   kubectl get pods -l app.kubernetes.io/name=tuwunel
   ```

2. **Check the LiveKit Service:**
   ```bash
   kubectl get svc -l app.kubernetes.io/component=rtc-livekit
   ```

3. **Check that the homeserver advertises a transport:**
   ```bash
   curl -H "Authorization: Bearer <access_token>" \
     https://yourdomain.com/_matrix/client/unstable/org.matrix.msc4143/rtc/transports
   ```
   The endpoint requires an access token in v2.1.0 and answers 401 without one. Without native
   minting an empty `rtc_transports` list means `livekit_url` is missing from the
   rendered `config.toml`, not that LiveKit is down. With `rtc.native.enabled` the chart injects
   `[global.livekit]` and the compatibility transport entry instead, so an empty list points at an
   explicit override of one of the two.

4. **Check logs:**
   ```bash
   kubectl logs -l app.kubernetes.io/component=rtc-jwt
   kubectl logs -l app.kubernetes.io/component=rtc-livekit
   ```

## Using with Other Conduit Forks

This chart is primarily designed for tuwunel but can work with other Conduit forks like Continuwuity. To override the image:

```yaml
image:
  repository: ghcr.io/continuwuity/continuwuity
  tag: latest
```

Note that the chart's env, probe and configuration contract targets tuwunel v1.9.0 or newer
(`TUWUNEL_*`, `tuwunel --health-check`, `config.toml`): a fork without those will need `env`,
`extraEnv` and `probes.*.enabled` adjustments.

## Using Secrets for Configuration

Sensitive configuration reaches `config.toml` as a `${VAR}` placeholder that the init container
substitutes with `envsubst` before the server starts:

```yaml
envFromSecret:
  EMERGENCY_PASSWORD: my-secret/emergency-password

config:
  global:
    emergency_password: "${EMERGENCY_PASSWORD}"
```

The variables come from `env`, `envRaw` and `envFromSecret`, and the same set is exported on the
tuwunel container as well, so a `${VAR}` placeholder and a direct environment reference always
carry the same value. There is no `{__env: X}` key - a placeholder the environment does not define
expands to the empty string, which makes the rendered value empty rather than falling back to
anything (and for `registration_token`, an empty token stops startup; see
[Registration and the first user](#registration-and-the-first-user)).

## Examples

### Basic Installation with Ingress

```yaml
server_name: "matrix.example.org"

ingress:
  enabled: true
  class: nginx
  tls: true
  annotations:
    cert-manager.io/cluster-issuer: "letsencrypt-prod"

envFromSecret:
  REGISTRATION_TOKEN: tuwunel-secrets/REGISTRATION_TOKEN

config:
  global:
    allow_registration: true
    registration_token: "${REGISTRATION_TOKEN}"
```

### With Federation Enabled

```yaml
server_name: "matrix.example.org"

config:
  global:
    allow_federation: true
    trusted_servers:
      - "matrix.org"

ingress:
  enabled: true
  class: nginx
  tls: true
```

### Production Deployment

```yaml
server_name: "matrix.example.org"

image:
  tag: "v2.1.0"

persistence:
  data:
    size: 50Gi
    storageClass: "fast-ssd"

resources:
  requests:
    cpu: "200m"
    memory: "512Mi"
  limits:
    cpu: "2"
    memory: "2Gi"

ingress:
  enabled: true
  class: nginx
  tls: true
  annotations:
    cert-manager.io/cluster-issuer: "letsencrypt-prod"
    nginx.ingress.kubernetes.io/proxy-body-size: "0"

backup:
  enabled: true
  size: 20Gi
  scheduled: true
  keep: 14

config:
  global:
    allow_registration: false
    allow_federation: true
    log: "info"
```

## License

This project is licensed under the GNU General Public License v3.0 - see the [LICENSE](LICENSE) file for details.

## Credits

Based on [modern-conduwuit-helm](https://github.com/magikid/modern-conduwuit-helm) by [magikid](https://github.com/magikid).

## Additional Resources

- [Tuwunel GitHub](https://github.com/matrix-construct/tuwunel)
- [Matrix Protocol](https://matrix.org/)
- [Element Call Documentation](https://call.element.io/)
- [LiveKit Documentation](https://docs.livekit.io/)
- [lk-jwt-service](https://github.com/element-hq/lk-jwt-service)
