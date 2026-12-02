# How the chart renders a running server

> What happens between your values and a running tuwunel process: the ConfigMap template, the envsubst init container, the chart-owned environment, every value the chart derives and every guard that stops a bad render.

## Table of Contents

- [From values to a running server](#from-values-to-a-running-server)
- [The config processor init container](#the-config-processor-init-container)
- [Chart-managed environment](#chart-managed-environment)
- [Derivations and precedence](#derivations-and-precedence)
- [Render-time guards](#render-time-guards)
- [Reconciliation and rollouts](#reconciliation-and-rollouts)
- [What the chart does not do](#what-the-chart-does-not-do)
- [How CI proves a render](#how-ci-proves-a-render)

---

## From values to a running server

Every install walks the same six steps. Only two templates decide the behaviour of the running server: `templates/tuwunnel/configmap.yaml` produces the configuration template, and `templates/tuwunnel/statefulset.yaml` produces the init container that substitutes it plus the environment the server reads.

1. **Schema validation.** Helm validates your values against [`charts/tuwunel/values.schema.json`](../charts/tuwunel/values.schema.json) before any template runs. A shape the schema can express — a boolean written as a string, an unknown top-level key, a four-field cron expression — fails here and never reaches a template.
2. **The config template.** `templates/tuwunnel/configmap.yaml` takes a `deepCopy` of `.Values.config`, injects the chart-derived keys (see [Derivations and precedence](#derivations-and-precedence)), and renders the whole tree with Helm's `toToml` into the ConfigMap `<fullname>-configmap` under the single key `config.toml`. Keys come out sorted and empty tables are still emitted.
3. **The ConfigMap holds a template, not a file.** Its `config.toml` value may contain `${VAR}` placeholders — that is how secrets and S3 credentials stay out of the ConfigMap.
4. **The init container substitutes it.** `config-processor` mounts the ConfigMap read-only over `/tmp/config-template`, runs `envsubst`, and writes the result to an `emptyDir` at `/tmp/config`.
5. **The server reads the substituted file.** The `tuwunel` container mounts the same `emptyDir` at `/tmp/config` and finds its configuration through `TUWUNEL_CONFIG=/tmp/config/config.toml`.
6. **The environment carries the same facts.** The chart exports `TUWUNEL_SERVER_NAME`, `TUWUNEL_PORT`, `TUWUNEL_ADDRESS`, `TUWUNEL_DATABASE_PATH` and the two thread counts on the server container, so the values that decide reachability never depend on the file being read.

```text
values.yaml + your values
        │
        ▼
values.schema.json .......... shapes, enums, formats (aborts before any template)
        │
        ▼
templates/tuwunnel/configmap.yaml
  deepCopy .Values.config → inject derived keys → toToml
        │
        ▼
ConfigMap <fullname>-configmap
  data["config.toml"] = a template containing ${VAR} placeholders
        │  mounted read-only at /tmp/config-template
        ▼
initContainer config-processor   (initContainer.image, default dibi/envsubst:1)
  envsubst < /tmp/config-template/config.toml > /tmp/config/config.toml
  env: env / envRaw / envFromSecret only — nothing else
        │
        ▼
emptyDir "config" → /tmp/config/config.toml
        │  mounted into the server container at the same path
        ▼
container tuwunel → TUWUNEL_CONFIG=/tmp/config/config.toml
```

The moment that matters is step 4: the file the server opens exists only inside the pod, in an `emptyDir`. `kubectl get configmap ci-tuwunel-configmap -o jsonpath='{.data.config\.toml}'` shows the template, not the file; `.Values.config` alone therefore never reaches the server.

A minimal render shows the TOML passthrough shape (`helm template ci charts/tuwunel -f charts/tuwunel/ci/minimal-values.yaml`):

```toml
[global]
  address = "::"
  allow_federation = false
  allow_registration = false
  log = "info"
  trusted_servers = []
  [global.ldap]
  [global.tls]
  [global.well_known]
```

### Volumes and the read-only root filesystem

The server container runs with `readOnlyRootFilesystem: true`, so the only writable paths are mounted volumes. `extraVolumeMounts` and `extraVolumes` are your extension points.

| Volume | Kind | Mounted at | Purpose |
|---|---|---|---|
| `data` | PVC `<fullname>-data`, or `emptyDir` when `persistence.data.enabled` is false | `/data` with `subPath: data` | Database (`/data/db` by default) and media (`media/` under the database path) |
| `config-template` | ConfigMap `<fullname>-configmap` | `/tmp/config-template` (init container only) | The unsubstituted `config.toml` |
| `config` | `emptyDir` | `/tmp/config` in both containers | The substituted `config.toml` |
| `tmp` | `emptyDir` | `/tmp` | Scratch space for the container |
| `backup` | PVC `<fullname>-backup` (only when `backup.enabled`) | `backup.path` (default `/backups`) | Online database backups |
| `backup-crontabs` | ConfigMap `<fullname>-backup-crontabs` (only when `backup.scheduled`) | `/etc/crontabs` in the sidecar | The single crontab line |

> **Danger:** Because the root filesystem is read-only, `config.global.database_path` has to be
> inside `/data` or inside an `extraVolumeMounts` mount path. The render refuses anything else:
> `config.global.database_path "/var/lib/db" must be under /data or under one of the extraVolumeMounts mount paths (/data); otherwise the database is not on a mounted volume and is lost with the container`.
> See [Storage and media](./storage-and-media.md).

## The config processor init container

`config-processor` is the only init container in the pod, and it never mounts the data volume. Everything it does is visible in the render:

| Field | Rendered value |
|---|---|
| `image` | `{{ .Values.initContainer.image.repository }}:{{ .Values.initContainer.image.tag }}` — default `dibi/envsubst:1` |
| `command` | `["/bin/sh", "-c"]` |
| `args` | `envsubst < /tmp/config-template/config.toml > /tmp/config/config.toml` |
| `volumeMounts` | `config-template` → `/tmp/config-template`, `config` → `/tmp/config`, `tmp` → `/tmp` |
| `securityContext` | `allowPrivilegeEscalation: false`, `readOnlyRootFilesystem: true`, `capabilities.drop: [ALL]` — no `runAs*` fields, so the pod-level `runAsNonRoot`/uid 2020/`seccompProfile` apply |
| `env` | Your `env`, `envRaw` and `envFromSecret` entries — plus `LIVEKIT_KEY`/`LIVEKIT_SECRET` from the resolved RTC map when `rtc.native.enabled` is true. The block is emitted only when at least one source is non-empty; `envFromSecret` entries are resolved through `secretKeyRef` like everywhere else |

The substitution step has consequences you cannot see in the ConfigMap:

- `envsubst` runs **without a variable list**, so every `${VAR}` and `$VAR` reference in the configuration is replaced. A name the environment does not define expands to the empty string rather than failing.
- The chart's own `TUWUNEL_*` / `TOKIO_*` variables are **not** exported to the init container. A `${TUWUNEL_PORT}` or `${TUWUNEL_DATABASE_PATH}` placeholder written into `config` therefore renders as an empty value, silently.
- `extraEnv` is not exported either: it is appended to the server container only, so it is invisible to `envsubst` as well.
- The init container image is shared with the LiveKit pod's init container — see [Matrix RTC with LiveKit](./rtc.md).

> **Warning:** `dibi/envsubst:1` is published for `linux/amd64` only. On an arm64 cluster both the homeserver pod and the LiveKit pod stay in `Init:0/1` with no application-level error until you point `initContainer.image` at a multi-arch or mirrored equivalent ([Troubleshooting](./troubleshooting.md)).

## Chart-managed environment

The chart writes up to seven variables on the server container, in this order, before any user-supplied environment. The first five always render; the two thread counts render only when `resources.limits.cpu` is set. The example column is the value from `helm template ci charts/tuwunel -f charts/tuwunel/ci/minimal-values.yaml` (`server_name: matrix.ci.example`, default `service.port` and default CPU limit):

| Variable | Source | Example value |
|---|---|---|
| `TUWUNEL_CONFIG` | Literal in `statefulset.yaml` | `/tmp/config/config.toml` |
| `TUWUNEL_SERVER_NAME` | `server_name`, through `required` | `matrix.ci.example` |
| `TUWUNEL_DATABASE_PATH` | `config.global.database_path`, default `/data/db` | `/data/db` |
| `TUWUNEL_PORT` | `service.port` | `8080` |
| `TUWUNEL_ADDRESS` | `config.global.address`, default `::`, passed through `toJson` and then quoted | `"::"` |
| `TOKIO_WORKER_THREADS` | Derived from `resources.limits.cpu` | `1` |
| `TUWUNEL_ROCKSDB_PARALLELISM_THREADS` | The same derived thread count | `1` |

After the chart-owned block the template appends, in order: `env`, then `envRaw` verbatim, then `envFromSecret` as `secretKeyRef`, then `extraEnv` last with both name and value quoted. A user entry that reuses a chart-managed name is not rejected — it appears twice in the container spec.

**Precedence.** An environment variable beats a value in the configuration file, and the canonical `TUWUNEL_` prefix outranks the legacy `CONDUIT_` / `CONDUWUIT_` aliases of older releases. A leftover `CONDUWUIT_PORT` in `env` no longer decides the port: with both set, tuwunel v1.9.2 listens on the `TUWUNEL_PORT` port. That is also why the chart fails the render when `config.global.port` or `config.global.server_name` disagrees with the chart-owned value instead of letting the environment win silently ([Render-time guards](#render-time-guards), and [Upgrading](./upgrade.md) for leftovers from 1.x values files).

> **Note:** `TUWUNEL_ADDRESS` is a JSON string literal — the quotes are part of the value. A string address renders as `"::"`, a list address as `["::","0.0.0.0"]`. The environment value is deliberately not textually identical to `address = "::"` in the configuration file.

## Derivations and precedence

Every value the chart fills in is additive-only. Each injection is guarded by `hasKey` / `not hasKey` (or `default`), so **the chart never overwrites a value it finds** — if you set the key, your value wins and nothing else is nested. The two deliberate exceptions are the port and server-name guards, which fail the render instead of losing silently.

| Left empty | What the chart supplies | Where |
|---|---|---|
| `config.global.address` | `"::"` in `config.toml` and as `TUWUNEL_ADDRESS` | `statefulset.yaml` |
| `config.global.database_path` | `/data/db` | `statefulset.yaml` |
| `resources.limits.cpu` | Nothing — with `cpu` absent, neither `TOKIO_WORKER_THREADS` nor `TUWUNEL_ROCKSDB_PARALLELISM_THREADS` is rendered (the schema still requires the `limits` block itself) | `statefulset.yaml` |
| Data volume claim name | `<fullname>-data` (`persistence.data.existingClaim` wins) | `pvc-data.yaml`, `statefulset.yaml` |
| Backup volume claim name | `<fullname>-backup` (`backup.existingClaim` wins) | `pvc-backup.yaml`, `statefulset.yaml` |
| `ingress.tlsSecretName` | `<fullname>-tls` | `tuwunnel/ingress.yaml` |
| RTC ingress class / TLS secret | `ingress.class` / `<fullname>-rtc-tls` | `rtc/ingress.yaml` |
| RTC route `parentRefs` | `gateway.parentRefs` | `rtc/httproute.yaml`, `rtc/tcproute.yaml`, `rtc/udproute.yaml` |
| `config.global.well_known.livekit_url` | `https://<rtc.domain>`, only when `rtc.enabled` and `rtc.domain` are set, native minting is off, and neither `livekit_url` nor `rtc_transports` exists | `tuwunnel/configmap.yaml` |
| `config.global.livekit` | `url = "wss://<rtc.domain>"`, `api_key = "${LIVEKIT_KEY}"`, `api_secret = "${LIVEKIT_SECRET}"`, only when `rtc.native.enabled` is true and `global.livekit` is absent | `tuwunnel/configmap.yaml` |
| `config.global.well_known.rtc_transports` | one `[[global.well_known.rtc_transports]]` entry with `type = "livekit"` and `url = "wss://<rtc.domain>"`, only when `rtc.native.enabled` is true and `rtc_transports` is absent | `tuwunnel/configmap.yaml` |
| `config.global.database_backup_path` | `backup.path` as normalized (`/backups`), only when `backup.enabled` | `tuwunnel/configmap.yaml` |
| `config.global.database_backups_to_keep` | `backup.keep` as an integer (`7`), only when `backup.enabled` | `tuwunnel/configmap.yaml` |
| `config.global.admin_signal_execute` | A one-element list `["server backup-database"]` from `backup.command`, only when `backup.enabled` and `backup.scheduled` | `tuwunnel/configmap.yaml` |
| `rtc.jwt.env` entries | `LIVEKIT_URL=wss://<rtc.domain>`, `LIVEKIT_FULL_ACCESS_HOMESERVERS=<server_name>`, `LIVEKIT_JWT_BIND=:8080`; only without `rtc.native.enabled`, whose credentials come from `rtc.native.envFromSecret` (default `rtc.livekit.envFromSecret`) on the homeserver init container | `rtc/jwt-deployment.yaml` |
| `rtc.livekit.config` keys | `keys: {"${LIVEKIT_KEY}": "${LIVEKIT_SECRET}"}`, `room.auto_create: false`, `webhook.api_key: ${LIVEKIT_KEY}`, `webhook.urls: [http://<fullname>-jwt:8080/sfu_webhook]` (with `rtc.native.enabled`: `[http://<fullname>.<namespace>.svc:<service.port>/_tuwunel/livekit/webhook]`) | `rtc/livekit-configmap.yaml` |
| Probe timings | The `values.yaml` defaults, emitted verbatim — startup `10 / 5 / 180 / 0`, readiness and liveness `10 / 5 / 3 / 0` (period / timeout / failure threshold / initial delay). There is no defaulting in the template: a probe block is omitted entirely when its `enabled` is false | `values.yaml`, `statefulset.yaml` |

Two layouts are derived rather than defaulted, and both matter as soon as you delegate a domain:

- **Ingress hosts.** When `config.global.well_known.server` is set, the chart strips its `:port` suffix and uses the result as the delegated domain. The `server_name` host is then narrowed to `/.well-known/matrix` and `/_matrix` — to the well-known prefix alone when `serverNameWellKnownOnly: true`, and dropped altogether when `includeServerName: false` — while the delegated host serves `ingress.path`, and `ingress.extraHosts` are appended. The TLS host list is `server_name` + delegated domain + `ingress.extraHosts`, which neither value changes. See [Ingress](./ingress.md) and [Federation and delegation](./federation.md).
- **Gateway hostnames.** Without a delegated domain the HTTPRoute carries `server_name` + `gateway.hostnames` behind one catch-all rule. With one, the chart splits the roles the way the Ingress splits its rules: `<fullname>` carries the delegated domain + `gateway.hostnames` behind the catch-all, and `<fullname>-server-name` carries the apex behind the Matrix path set (`/.well-known/matrix` and `/_matrix`, never `/`). Both lists are deduplicated with `uniq`, and `includeServerName: false` drops the apex route along with the apex hostname. `serverNameWellKnownOnly: true` narrows that path set to `/.well-known/matrix`. See [Gateway API](./gateway-api.md).

`service.port` is propagated as well: it is the Service port, the container port, `TUWUNEL_PORT`, every Ingress and HTTPRoute backend, and the URL the test hook calls. It is the only port knob in the chart.

### Thread count from the CPU limit

`TOKIO_WORKER_THREADS` and `TUWUNEL_ROCKSDB_PARALLELISM_THREADS` both come from `resources.limits.cpu`, with Kubernetes quantity semantics (all values measured with `helm template`):

| `resources.limits.cpu` | Derived threads |
|---|---|
| unset | neither `TOKIO_WORKER_THREADS` nor `TUWUNEL_ROCKSDB_PARALLELISM_THREADS` is rendered |
| `1` (number, the chart default) | `1` |
| `2` (number) | `2` |
| `0.25` (number) | `1` — fractional cores round up |
| `"1"` (string) | `1` |
| `"2"` (string) | `2` — a bare number is cores, not millicores |
| `"100m"`, `"250m"`, `"500m"`, `"1000m"` | `1` |
| `"1500m"`, `"2000m"` | `2` |
| `"0.5"` | `1` |
| `"1.5"` | `2` |
| `0`, `"0m"` | render fails: `resources.limits.cpu must be greater than zero: got "0"` (the message quotes the value you wrote, so `"0m"` reports `got "0m"`) |
| `"banana"` | render fails: `resources.limits.cpu must be a positive CPU quantity such as "1500m" or "2": got "banana"` |

The `m` suffix is the only millicore form: it is stripped, divided by 1000 and rounded up. Everything else is a core count, fractional or not, also rounded up. Zero, a negative value and an unparseable string fail the render rather than yield a runtime with no worker; the result is never below `1`.

**Never derived** (fixed in the templates or required from you): `server_name` (required, non-empty), `replicas` (hardcoded `1` on all three workloads), the fixed security contexts for the homeserver/RTC JWT/test pods, and the probe commands themselves. The LiveKit security contexts are values, not derived.

## Render-time guards

Guards fail with `Error: execution error at (<template>:<line>:<column>): <message>` and abort the whole render — nothing is installed or upgraded. These are the template-level refusals; each message below is quoted as the chart emits it (values in parentheses are interpolated from your values).

| Guard | Fires when | Exact message |
|---|---|---|
| Required `server_name` | `server_name` is empty | `You must set a server name otherwise no one will be able to reach you` |
| Port agreement | `config.global.port` is set and differs from `service.port` | `config.global.port (8008) must equal service.port (8080): the chart sets TUWUNEL_PORT from service.port` |
| Server-name agreement | `config.global.server_name` is set and differs from `server_name` | `config.global.server_name (other.example) must equal server_name (matrix.ci.example): the chart sets TUWUNEL_SERVER_NAME from server_name` |
| Selector migration | a live StatefulSet or RTC Deployment still selects its pods on `helm.sh/chart` | `the live release still selects its pods with the chart version in spec.selector.matchLabels, which chart 2.0.1 and older rendered from helm.sh/chart. A workload's selector is immutable, so the API server refuses this upgrade ("spec.selector: Invalid value: ...: field is immutable"). Run the commands below once and start the upgrade again.` followed by the delete commands |
| Ingress class | `ingress.enabled` with an empty `ingress.class` | `If ingress.enabled is set to true, ingress.class is required` |
| Gateway parentRefs | `gateway.enabled` without `gateway.parentRefs` | `gateway.enabled needs gateway.parentRefs: the chart renders HTTPRoutes that attach to a Gateway you run, it does not create one` |
| Include-serverName Ingress | `includeServerName: false` with no delegated domain and no `ingress.extraHosts` | `includeServerName=false leaves the Ingress without a hostname: server_name is its only host unless the delegated domain (config.global.well_known.server) or ingress.extraHosts supplies one` |
| Include-serverName Gateway | the same on the Gateway path with no `gateway.hostnames` | `includeServerName=false leaves the HTTPRoute without a hostname: server_name is its only hostname unless the delegated domain (config.global.well_known.server) or gateway.hostnames supplies one; a route with an empty hostnames list matches every hostname its listener serves` |
| RTC route parentRefs | `rtc.gateway.enabled` without `rtc.gateway.parentRefs` or `gateway.parentRefs` | `rtc.gateway.enabled needs parentRefs: set rtc.gateway.parentRefs, or gateway.parentRefs to share the homeserver's` |
| Native tokens without RTC | `rtc.native.enabled` with `rtc.enabled: false` | `rtc.native.enabled needs rtc.enabled: native LiveKit tokens replace this chart's JWT service, which only renders with the RTC stack enabled` |
| UDP media route, mode | `rtc.livekit.gateway.udpRoute` while `rtc.livekit.networkMode` is not `pod` | `rtc.livekit.gateway.udpRoute needs rtc.livekit.networkMode=pod (it is "hostNetwork"): with hostNetwork the media ports are node ports, and the Service exposes rtc-udp only in pod mode` |
| UDP media route, port | `udpRoute` without `rtc.livekit.config.rtc.udp_port` | `rtc.livekit.gateway.udpRoute needs rtc.livekit.config.rtc.udp_port: the Service exposes no rtc-udp port without it` |
| UDP media route, parentRefs | `udpRoute` without `rtc.livekit.gateway.parentRefs` or `gateway.parentRefs` | `rtc.livekit.gateway.udpRoute needs parentRefs: set rtc.livekit.gateway.parentRefs, or gateway.parentRefs to share the homeserver's` |
| TCP media route, mode | `rtc.livekit.gateway.tcpRoute` while `networkMode` is not `pod` | `rtc.livekit.gateway.tcpRoute needs rtc.livekit.networkMode=pod (it is "hostNetwork"): with hostNetwork the media ports are node ports, and the Service exposes rtc-tcp only in pod mode` |
| TCP media route, port | `tcpRoute` with no `rtc.livekit.config.rtc.tcp_port` | `rtc.livekit.gateway.tcpRoute needs rtc.livekit.config.rtc.tcp_port: the Service exposes no rtc-tcp port without it` |
| TCP media route, parentRefs | `tcpRoute` without `rtc.livekit.gateway.parentRefs` or `gateway.parentRefs` | `rtc.livekit.gateway.tcpRoute needs parentRefs: set rtc.livekit.gateway.parentRefs, or gateway.parentRefs to share the homeserver's` |
| Pod-mode UDP range | `rtc.livekit.networkMode: pod` with a range in `config.rtc.udp_port` | `rtc.livekit.config.rtc.udp_port: a Kubernetes Service cannot expose a UDP port range; set a single port (e.g. 7882) or use rtc.livekit.networkMode=hostNetwork` |
| Pod-mode range-only config | `networkMode: pod` with `port_range_start`/`port_range_end` and no `udp_port` | `rtc.livekit.networkMode=pod needs rtc.livekit.config.rtc.udp_port: a Kubernetes Service cannot forward rtc.livekit.config.rtc.port_range_start/end, so media would have no path to the pod (use a single udp_port, or networkMode=hostNetwork)` |
| RTC port empty | `rtc.livekit.config.port` is absent or empty | `rtc.livekit.config.port is empty: the LiveKit container port, this Service, the RTC Ingress and the RTC HTTPRoute are all built from rtc.livekit.config.port, so a release without it cannot be applied; set a port (the chart's default is 7880)` |
| RTC port collision | `rtc.livekit.config.port` equals `rtc.livekit.config.rtc.tcp_port` | `rtc.livekit.config.port and rtc.livekit.config.rtc.tcp_port are both 7881: the ci-tuwunel-livekit Service would declare two TCP ports with the same port number, which the API server rejects; give the RTC TCP port a distinct value` |
| RTC port type | `rtc.livekit.config.port`, `tcp_port` or `udp_port` is not digits | `rtc.livekit.config.port: "78x0" is not a port number - it has to be digits only, because the same value is rendered as the LiveKit container port, the port of ci-tuwunel-livekit and the backend port of the RTC Ingress and the RTC HTTPRoute`; `rtc.livekit.config.rtc.tcp_port: "78x1" is not a port number - it has to be digits only, because the LiveKit container binds it and ci-tuwunel-livekit exposes it as rtc-tcp`; `rtc.livekit.config.rtc.udp_port: "78x2" is not a port number - it has to be digits only, because the LiveKit container binds it and ci-tuwunel-livekit exposes it as rtc-udp` |
| RTC port/range bounds | a port key is outside 1–65535 | `rtc.livekit.config.port: 70000 is outside the valid port range 1-65535, and it is rendered verbatim as the LiveKit container port, the port of ci-tuwunel-livekit and the backend port of the RTC Ingress and the RTC HTTPRoute`; `rtc.livekit.config.rtc.tcp_port: 70000 is outside the valid port range 1-65535, and it is rendered verbatim as the LiveKit container port and as rtc-tcp on ci-tuwunel-livekit`; `rtc.livekit.config.rtc.udp_port: 70000 is outside the valid port range 1-65535, and it is rendered verbatim as the LiveKit container port and as rtc-udp on ci-tuwunel-livekit`; `rtc.livekit.config.rtc.port_range_start: 70000 is outside the valid port range 1-65535`; `rtc.livekit.config.rtc.port_range_end: 70000 is outside the valid port range 1-65535` |
| RTC range type | `port_range_start` or `port_range_end` is not digits | `rtc.livekit.config.rtc.port_range_start: "x" is not a port number - it has to be digits only`; `rtc.livekit.config.rtc.port_range_end: "x" is not a port number - it has to be digits only` |
| RTC range order | `port_range_start` > `port_range_end` in `hostNetwork` mode | `rtc.livekit.config.rtc.port_range_start 50200 is greater than rtc.livekit.config.rtc.port_range_end 50100: the UDP media range would be empty` |
| RTC range halves | only one of `port_range_start`/`port_range_end` set in `hostNetwork` mode | `rtc.livekit.config.rtc.port_range_start and rtc.livekit.config.rtc.port_range_end go together: set both halves of the UDP media range, or neither` |
| RTC TCP/range overlap | `tcp_port` lies inside the UDP range | `rtc.livekit.config.rtc.tcp_port 7881 lies inside rtc.livekit.config.rtc.port_range_start/end 7881-7890: LiveKit would bind the same number as its RTC TCP port and as a UDP media port; move the range or the TCP port` |
| RTC host collision | the RTC Gateway route renders (`rtc.gateway.enabled`) and `rtc.domain` equals a host the homeserver Gateway routes render: `gateway.enabled` must be true, `server_name` is compared only when `includeServerName` is true, and the delegated host and `gateway.hostnames` are compared when they supply a hostname (all after port/scheme normalisation) | `rtc.domain "matrix.ci.example" collides with the homeserver exposure host server_name (matrix.ci.example): the RTC HTTPRoute would claim a hostname the homeserver routes already serve, and the two path sets would compete for it; give the RTC gateway a hostname of its own` |
| Deprecated JWT variable | `LIVEKIT_JWT_PORT` appears in `rtc.jwt.env` or `rtc.jwt.envRaw` (the variable is deprecated but still read, and the chart also sets `LIVEKIT_JWT_BIND`, which the service refuses to run with) | `LIVEKIT_JWT_PORT is deprecated in lk-jwt-service 0.10.0 and still sets the listen port, but the chart sets LIVEKIT_JWT_BIND and the service refuses to start when both are present: remove LIVEKIT_JWT_PORT from rtc.jwt.env/rtc.jwt.envRaw and leave LIVEKIT_JWT_BIND to the chart (or set it explicitly)` (`envRaw` has a variant naming only `rtc.jwt.envRaw`) |
| RTC credential divergence | `rtc.native.envFromSecret` and `rtc.livekit.envFromSecret` differ | `rtc.native.envFromSecret ({...}) and rtc.livekit.envFromSecret ({...}) disagree: both RTC pods read one credential map, so set the same LIVEKIT_KEY/LIVEKIT_SECRET in both or in the one that is enabled` |
| RTC credential map incomplete | the resolved map lacks `LIVEKIT_KEY` or `LIVEKIT_SECRET` while `rtc.enabled` is true | `rtc.livekit.envFromSecret needs LIVEKIT_KEY and LIVEKIT_SECRET when rtc.enabled is true: the LiveKit server and the homeserver read the same map (resolved credential map: {})`; native minting emits `rtc.native.enabled needs LIVEKIT_KEY and LIVEKIT_SECRET: set both in rtc.native.envFromSecret (or rtc.livekit.envFromSecret) so the init container can substitute them into [global.livekit] (resolved credential map: {})` |
| JWT credential map differs | `rtc.jwt.envFromSecret` is set but differs from the resolved LiveKit map | `rtc.jwt.envFromSecret and rtc.livekit.envFromSecret must be the same mapping, but they differ ({...} vs {...}): both RTC pods read one LIVEKIT_KEY/LIVEKIT_SECRET, so set both to the same secret/key references` |
| JWT key pair missing | `rtc.jwt.envFromSecret` is empty and neither `rtc.jwt.env` nor `envRaw` sets both keys | `rtc.jwt.envFromSecret is empty and rtc.jwt.env/rtc.jwt.envRaw do not set both LIVEKIT_KEY and LIVEKIT_SECRET: without the LiveKit key pair the JWT service cannot sign any token, so set rtc.jwt.envFromSecret to the same map as rtc.livekit.envFromSecret or set both variables in rtc.jwt.env` |
| Reserved label | `extraLabels` or `podLabels` repeats a chart label | `extraLabels and podLabels must not set the reserved label "app.kubernetes.io/name" (value "other"): the chart renders it from the release, and a second key would duplicate it` |
| Reserved annotation | `podAnnotations` (homeserver or LiveKit) sets a chart checksum | `podAnnotations must not set the reserved annotation "checksum/config" (value "forced"): the chart computes it to decide when the pod has to restart` (the LiveKit pod names `checksum/livekit-config`) |
| Service transition, headless | the live Service is headless and the render no longer is | `service.type="NodePort"/service.clusterIP="None" cannot replace the live headless Service "ci-tuwunel": a Service's clusterIP is immutable, so the Service must be deleted and recreated. Run:` followed by `kubectl -n <namespace> delete service <fullname>` |
| Service transition, VIP | the live Service has a VIP and the render changes or removes it | `service.type="ClusterIP"/service.clusterIP="None" cannot replace the live Service "ci-tuwunel" (clusterIP "10.43.0.12"): a Service's clusterIP is immutable, so the Service must be deleted and recreated. Run:` followed by the delete command |
| Service transition, loadBalancerClass | the live Service and the rendered Service are both `LoadBalancer`s and `spec.loadBalancerClass` differs (add, change or remove); a type change away from `LoadBalancer` is not guarded | `service.type="LoadBalancer"/service.loadBalancerClass="example.com/other" cannot replace the live Service "ci-tuwunel" (loadBalancerClass "example.com/lb"): a LoadBalancer Service's spec.loadBalancerClass is immutable once set, so the Service must be deleted and recreated. Run:` followed by the delete command |
| Backup path collision | `backup.path` is `/data`, `/tmp` or `/tmp/config` | `backup.path "/data" collides with the chart-owned mount at that path; choose a directory outside /data, /tmp and /tmp/config` |
| Backup path inside data | `backup.path` is any path under `/data/` (for example `/data/backups` or `/data/db`) | `backup.path "/data/db" is inside the chart-owned data mount /data; the backup volume must not shadow the data volume or the database, so choose a directory outside /data` |
| Backup path equals the database path | `backup.path` equals `config.global.database_path` | `backup.path "/backups" is also config.global.database_path; the backup volume would cover the database, so choose a separate directory` |
| Database path inside the backup path | `config.global.database_path` is under `backup.path` by prefix | `config.global.database_path "/backups/db" is inside backup.path "/backups"; the backup volume would cover the database, so choose a separate directory` |
| Backup path root | `backup.path` is `/` | `backup.path "/" would mount the container root; choose a directory on its own volume` |
| Scheduled sidecar without backups | `backup.scheduled` with `backup.enabled: false` | `backup.scheduled needs backup.enabled: the sidecar mounts the crontab ConfigMap, which only the backups-enabled render creates` |
| Extra mount collision | an `extraVolumeMounts` path collides with a chart mount, with `backup.path`, overlaps `backup.path` by prefix, or repeats another entry | `extraVolumeMounts[0].mountPath "/data" collides with the chart-owned mount at that path`; `extraVolumeMounts[0].mountPath "/backups" collides with backup.path "/backups"`; `extraVolumeMounts[0].mountPath "/backups/media" overlaps backup.path "/backups" by prefix; the backup volume must not cover another mount`; `extraVolumeMounts[1].mountPath "/mnt/x" is also used by extraVolumeMounts[0]; every mountPath must be unique` |
| Database path | `config.global.database_path` is outside `/data` and every extra mount | `config.global.database_path "/var/lib/db" must be under /data or under one of the extraVolumeMounts mount paths (/data); otherwise the database is not on a mounted volume and is lost with the container` |
| Backup config conflict | an explicit `config.global.database_backup_path` differs from `backup.path` | `config.global.database_backup_path (/elsewhere) must equal backup.path (/backups): the chart mounts backup.path and the server writes backups there` |
| Retention config conflict | an explicit `config.global.database_backups_to_keep` differs from `backup.keep` | `config.global.database_backups_to_keep (3) must equal backup.keep (7): the chart renders one retention value` |
| Signal-config conflict | an explicit `config.global.admin_signal_execute` differs from `backup.command` | `config.global.admin_signal_execute ([server backup-database]) must equal backup.command (server backup-database): the sidecar's SIGUSR2 runs backup.command, and a different configured command would be overridden` |
| PDB bounds, both | `minAvailable` and `maxUnavailable` are both set | `podDisruptionBudget.minAvailable (1) and podDisruptionBudget.maxUnavailable (0) are both set: set exactly one of the two bounds` |
| PDB bounds, none | neither bound is set | `podDisruptionBudget.minAvailable and podDisruptionBudget.maxUnavailable are both empty: set exactly one of the two bounds` |
| NetworkPolicy with hostNetwork | `networkPolicy.enabled` and RTC `hostNetwork` | `networkPolicy.enabled cannot govern rtc.livekit.networkMode=hostNetwork: a CNI NetworkPolicy does not apply to hostNetwork pods, so the policy would look effective while all host traffic stayed open; set rtc.livekit.networkMode=pod or disable networkPolicy.enabled` |
| ServiceMonitor without RTC | `metrics.serviceMonitor.enabled` with `rtc.enabled: false` | `metrics.serviceMonitor.enabled is true but rtc.enabled is false: there is no LiveKit Service to scrape; enable rtc or disable metrics.serviceMonitor.enabled` |
| Metrics port divergence | `metrics.serviceMonitor.enabled` and a user-supplied `rtc.livekit.config.prometheus.port` differs from `metrics.serviceMonitor.port` | `metrics.serviceMonitor.port is 6789 but rtc.livekit.config.prometheus.port is 6790: the chart renders the metrics Service port and the LiveKit prometheus.port from metrics.serviceMonitor.port, so the two must not diverge; remove the prometheus.port override or set it to the same value` |
| Metrics port collision | `metrics.serviceMonitor.port` equals `rtc.livekit.config.port` or `rtc.livekit.config.rtc.tcp_port` | `metrics.serviceMonitor.port 6789 collides with a LiveKit TCP listener: rtc.livekit.config.port is 6789 and rtc.livekit.config.rtc.tcp_port is 7881, and the ci-tuwunel-livekit Service cannot declare two TCP ports with the same number; give the metrics port a distinct value` |
| PVC retention conflict | `pvcAnnotations` sets `helm.sh/resource-policy` to something other than `keep` while `retain` is true | `pvcAnnotations sets helm.sh/resource-policy to "delete" while persistence.data.retain is true; set persistence.data.retain=false or drop the annotation` (the backup claim names `backup.retain`) |
| Gateway hostname cap | the rendered HTTPRoute hostname union exceeds 16 | `gateway renders 17 hostnames across its HTTPRoutes (delegate.ci.example, h01.ci.example, ...), more than the 16 the chart allows for one Gateway exposure: reduce gateway.hostnames` |
| Narrowed apex, no delegation (Ingress) | `serverNameWellKnownOnly` with no delegated domain | `serverNameWellKnownOnly=true needs config.global.well_known.server: without a delegated domain the server_name host is the only host this Ingress serves, so narrowing it to /.well-known/matrix would leave every other path unroutable` |
| Narrowed apex, no delegation (Gateway) | the same on the Gateway path | `serverNameWellKnownOnly=true needs config.global.well_known.server: without a delegated domain the server_name host is the only hostname the route serves, so narrowing it to /.well-known/matrix would leave every other path unroutable` |
| Self-delegation narrowed | `serverNameWellKnownOnly` with `well_known.server == server_name` while `includeServerName` renders the apex; both exposure paths refuse it | `serverNameWellKnownOnly=true cannot narrow the only host to discovery: config.global.well_known.server equals server_name (ci.example), so that host carries both the discovery documents and the client API; drop the value to keep the catch-all rule, or delegate to a different host`; the Gateway emits its own wording: `serverNameWellKnownOnly=true cannot narrow the only host to discovery: config.global.well_known.server equals server_name ("ci.example"); set config.global.well_known.server to a different host or disable serverNameWellKnownOnly` |
| Delegated-domain URL | `config.global.well_known.server` contains `://` | `config.global.well_known.server must be a bare host:port, not a URL: "https://delegated.ci.example" - it is written into config.toml and served as m.server, and the server refuses a URL at startup` |
| Host field shape | a rendered host value is a URL, a wildcard where none is allowed, or not a DNS name | `server_name must be a bare hostname, not a URL: "https://matrix.ci.example"`; `server_name must not be a wildcard hostname: "*.ci.example"`; `server_name must be a DNS hostname (lowercase RFC 1123 labels, no IP literal and no trailing dot): "[2001:db8::5]:8448"`; `server_name must be a DNS hostname, not an IP address: "203.0.113.10"` |

The PDB bounds are validated by the schema before the template: each accepts a non-negative integer,
the empty string (unset), or a `0%`–`100%` string, so `"half"`, `-1` and `"101%"` are schema errors
and never reach the guard. The template owns only the set-one-not-both rule, and `""` counts as
unset for both PDB rows in this table.

The host-shape messages substitute the label that produced the value, so the same four sentences
appear with `ingress.extraHosts`, `gateway.hostnames`, `rtc.domain` or
`config.global.well_known.server` in place of `server_name`. `server_name` goes through
`tuwunel.host` only when `includeServerName` is true: with it false the apex is excluded from every
host field, so a Matrix name that is not a DNS hostname (an IP literal, for example) renders, while
every host that is rendered still has to be DNS.

Two properties cut across the table:

- **Paths are normalized before they are compared.** Every container path is trimmed, an empty or
  relative path is refused, a doubled slash and a `.` or `..` segment are refused, and one trailing
  slash is removed (`/backups/` becomes `/backups`; `/` stays `/`). `backup.path` and
  `config.global.database_path` (rendered as `TUWUNEL_DATABASE_PATH`) render the normalized form,
  and only the chart-injected `database_backup_path` is written normalized. An explicit
  `database_backup_path` renders exactly as written but is compared to `backup.path` after
  normalization. The backup-path checks run only while `backup.enabled` is true, because that is
  the only time the path is mounted.
- **The Service-transition guard is upgrade-only.** It reads the live Service through `lookup`,
  which is empty under `helm template` and `helm lint`, so a plain render never fires it. The kind
  gate does not exercise the `loadBalancerClass` branch either: kind accepts a class, but the kind
  fixtures set none.

### Cron validation messages

The values schema checks only that `backup.schedule` has five whitespace-separated fields. The
template accepts any whitespace between the fields, collapses every run of it to a single space,
validates the five fields, and writes the **normalized** expression to the crontab — busybox `crond`
splits a spool line on single spaces, so `0  3 * * *` would otherwise reach it as six fields. A block
scalar with a trailing newline is accepted; a block holding two complete expressions is refused by
the schema's five-field pattern (the template count repeats the check when schema validation is
skipped). The parser accepts `*`, numbers, comma lists, `a-b` ranges and `/step` on `*` or a
range, checks each field's bounds and rejects reversed ranges and zero steps. It emits one of:

```text
backup.schedule must be a five-field cron expression, got 4 fields: "0 3 * *"
backup.schedule has an empty <field> field: "<expression>"
backup.schedule has an empty list item in the <field> field: "<expression>"
backup.schedule has a malformed step in the <field> field ("<token>"): "<expression>"
backup.schedule has a non-numeric step in the <field> field ("<token>"): "<expression>"
backup.schedule has a zero step in the <field> field ("<token>"): "<expression>"
backup.schedule uses a step on "<base>" in the <field> field; a step needs * or a range: "<expression>"
backup.schedule has "<value>" out of range <low>-<high> in the <field> field: "<expression>"
backup.schedule has a reversed range "<range>" in the <field> field: "<expression>"
backup.schedule has a non-numeric token "<token>" in the <field> field: "<expression>"
```

Month and weekday names are not accepted - the chart documents numeric cron only. The concrete
failure for the `banana apple pear plum kiwi` fixture is quoted in
[Troubleshooting](./troubleshooting.md#rejected-at-render-time-template-guards).

### CPU-limit messages

`tuwunel.tokioThreads` fails the render rather than leave the server with no worker:

```text
resources.limits.cpu must be a positive CPU quantity such as "1500m" or "2": got "banana"
resources.limits.cpu must be greater than zero: got "0"
resources.limits.cpu must yield at least one worker thread: got "0.0001"
```

The last one is defensive: a positive quantity always rounds up to at least one, so only a value
that parses but rounds to zero could reach it.

Two notes on reachability: the TCP "port" branch only fires if you explicitly null `tcp_port`, because the chart's default `rtc.livekit.config` already carries `tcp_port: 7881` and the `50100`–`50200` range; and for the media routes the *mode* guard is the one you meet first — it fires in the default `hostNetwork` mode, which is what `ci/invalid-render/rtc-media-route-without-pod-mode.yaml` exists to prove — while the port and parentRefs branches of those two templates only become reachable once `networkMode: pod`.

Above the templates, `Chart.yaml` sets `kubeVersion: '>=1.31.0-0'`, so Helm refuses the release on an older cluster before producing any manifest: `Error: chart requires kubeVersion: >=1.31.0-0 which is incompatible with Kubernetes v1.30.0`.

### What the schema refuses first

`values.schema.json` runs before the templates, so its rejections never look like the guards above. Examples, quoted as Helm prints them:

| Fixture | Message fragment |
|---|---|
| Unknown top-level key | `at '': additional properties 'ingres' not allowed` |
| Quoted boolean | `at '/config/global/allow_federation': got string, want boolean` |
| Secret reference without a key | `at '/envFromSecret/LIVEKIT_KEY': 'livekit-secrets' does not match pattern '^[^/]+/[^/]+$'` |
| `extraEnv` entry without a value | `missing property 'value'` |
| `resources.limits` nulled | `at '/resources': missing property 'limits'` |
| `rtc.enabled` with an empty domain | `at '/rtc/domain': minLength: got 0, want 1` |
| `service.port` below 1024 or above 65535 | `at '/service/port': 'oneOf' failed, none matched` |
| `config.global.log` outside the accepted levels and directive lists | `at '/config/global/log': 'oneOf' failed` — `verbose` matches neither the five named levels nor the directive-list grammar |
| `image.digest` in the wrong shape | `at '/image/digest': 'sha256:not-a-digest' does not match pattern '^sha256:[a-f0-9]{64}$'` |
| `podDisruptionBudget.minAvailable: -1`, `"half"` or `"101%"` (same for `maxUnavailable`) | `at '/podDisruptionBudget/minAvailable': 'oneOf' failed, none matched` |
| `serviceAccount: null` (or `podDisruptionBudget`, `networkPolicy`, `metrics`) | `at '': missing property 'serviceAccount'` (the same shape naming the nulled block) |
| `rtc.native: null` | `at '/rtc': missing property 'native'` |
| More than 16 `gateway.hostnames` | `at '/gateway/hostnames': maxItems: got 17, want 16` |
| A required block removed (`probes`, `backup`, `gateway`) | `at '': missing property 'probes'` (the same shape for `backup` and `gateway`) |
| `server_name` empty | `at '/server_name': minLength: got 0, want 1` |

Enums (`image.pullPolicy`, `persistence.data.accessMode`, `rtc.livekit.networkMode`, `ip_source`), `backup.keep` below 1, a cron schedule that is not five fields, the 1024–65535 port range and the RFC-1123/image-digest patterns are rejected the same way. `config.global.log` is a `oneOf` instead: a named level or a `target=level`/comma directive list, so `verbose` fails with `'oneOf' failed`, not an enum message. Standalone `off` and span directives such as `tuwunel[span]=debug` are valid tracing-subscriber/EnvFilter forms, but they are deliberately not accepted, so a bare typo stays detectable. The schema's root also *requires* `server_name`, `image`, `config`, `service`, `ingress`, `persistence`, `resources`, `rtc`, `probes`, `backup`, `gateway`, `serviceAccount`, `podDisruptionBudget`, `networkPolicy` and `metrics` to be present, even when you only intend to disable them — a `null` removes the key instead of merging, so nulling any of those blocks fails here, before a template runs rather than with a nil-pointer template error. `rtc` itself requires `native` and `livekit`. Only the main `image.tag` accepts a `{{ ... }}` template; `initContainer.image.tag`, `busybox.image.tag`, `rtc.jwt.image.tag` and `rtc.livekit.image.tag` use the plain tag pattern and refuse one. See [Configuring the server](./configuration.md) for the value-by-value view.

## Reconciliation and rollouts

The configuration and the environment reach the server only at container start, and neither changes the pod template on its own. The chart therefore puts a digest on the pod template:

```yaml
checksum/config: <64 hex chars><64 hex chars>
```

It is the **concatenation of two `sha256sum`s** — the first 64 characters hash the rendered `configmap.yaml` template, the last 64 hash `printf "%v%v%v" .Values.env .Values.envRaw .Values.envFromSecret` — so the value is 128 hex characters, not a hash of a hash. The ConfigMap template renders only its name and `data.config.toml` (it carries no metadata labels), so the first half covers **config data alone**: a chart-version bump does not move it. Changing `config` moves the first half (and the pod rolls); changing `env`, `envRaw` or `envFromSecret` moves the second half.

A chart version bump by itself therefore does not recreate the homeserver pod: the pod template carries
`tuwunel.podLabels` (no `helm.sh/chart`), and neither checksum hashes a chart label. Only an object's
metadata labels move with the chart version, and changing those is not a pod-template change. This is
intentional - the chart release metadata already says which chart produced the object, and a pod
restart on every release is not an upgrade.

`extraEnv` is the one gap in the annotation, not in the rollout: an `extraEnv`-only change leaves the annotation byte-identical (confirmed by rendering with and without an entry), but `extraEnv` still renders into `containers[].env`, so the pod template changes and the StatefulSet — no `updateStrategy`, so the default `RollingUpdate` at `replicas: 1` — recreates the pod anyway. Only the chart's own roll trigger misses the edit.

| Workload | Strategy | Notes |
|---|---|---|
| StatefulSet `<fullname>` | No `spec.strategy` (Kubernetes default `RollingUpdate`), `replicas: 1`, `podManagementPolicy: Parallel` | Carries `checksum/config`; `terminationGracePeriodSeconds: 1800` by default, sized for the one-time database migration that a `SIGKILL` would leave half-applied |
| Deployment `<fullname>-livekit` (RTC) | `strategy.type: Recreate`, `replicas: 1` | Carries `checksum/livekit-config` because `livekit.yaml` only reaches the pod through its own init container; in `hostNetwork` mode its media ports are node ports, so there is no rolling path |
| Deployment `<fullname>-jwt` (RTC) | Default strategy, `replicas: 1` | No checksum annotation: its derived environment lives inline in the pod template, so an env change already changes the template |

> **Warning:** `podAnnotations` cannot carry a checksum key. The chart refuses a duplicate before the
> template renders: `podAnnotations must not set the reserved annotation "checksum/config" (value "forced"): the chart computes it to decide when the pod has to restart` (the LiveKit pod names
> `checksum/livekit-config`). Without the guard the later duplicate would win and silently replace the
> roll trigger.

`backup.scheduled: true` additionally sets `shareProcessNamespace: true` on the pod, because the crond sidecar signals the server by name (`pkill -USR2 -x tuwunel`) from the ConfigMap-provided crontab — and the sidecar itself runs as root with `SETGID`/`SETUID`/`KILL` added, since crond starts a spool file as the user that file is named after ([Backups and restore](./backups.md#the-scheduled-sidecar)).

The test hook adds one Pod that plain `helm template` already shows: `<fullname>-test-connection`, a busybox container running `wget -q --spider http://<fullname>.<namespace>.svc:<service.port>/_tuwunel/server_version` as UID/GID `65534`, annotated `helm.sh/hook: test` with `helm.sh/hook-delete-policy: before-hook-creation,hook-succeeded`. It is created only by `helm test` and removed when the hook succeeds (and before the next creation), so its absence from a live cluster is expected ([Day-2 operations](./operations.md)). It reuses the homeserver's scheduling knobs - `imagePullSecrets`, `serviceAccountName`, `priorityClassName`, `nodeSelector`, `tolerations` and `affinity` - and its container is in the `restricted` shape.

### Selectors are a fixed label subset

Every selector in the chart - `spec.selector.matchLabels` on the StatefulSet and the two RTC
Deployments, and the `selector` of each Service - is rendered from `tuwunel.selectorLabels`
(`app.kubernetes.io/name`, `app.kubernetes.io/instance`) plus the component of the resource. The pod
templates render `tuwunel.podLabels` instead of the full `tuwunel.labels` set: name, instance,
managed-by and your `extraLabels`, with no `helm.sh/chart`. Object metadata still gets the full set,
so the version lives where it belongs and never enters a pod template. Three labels are held out of
the selectors on purpose:

| Label | Why it stays out |
| --- | --- |
| `helm.sh/chart` | It carries the chart version, so it moves on every chart release. `spec.selector` is immutable on a StatefulSet and on a Deployment, which makes the next `helm upgrade` unapplyable - that is exactly what happened up to 2.0.1, and what [Upgrading from 2.0.1 or older](./upgrade.md#upgrading-from-201-or-older) cleans up |
| `app.kubernetes.io/managed-by` | Constant for a Helm-managed release, but it says nothing about which pod is which: a Service that selects on it stops matching pods the moment the release is adopted by another manager |
| `extraLabels` | Yours, so changing one would move a selector the same way `helm.sh/chart` does - the guarantee "my labels cannot break an upgrade" is worth more than selecting on a label the chart does not own |

The Service selectors are not immutable, but they are held to the same subset for a second reason:
the new selector is applied before the new pods exist, so a Service that selected on the chart version
would drop the old pods' endpoints for the whole rollout window. With the fixed subset the old pods
match the new selector too, and the endpoints never empty.

The `lint` job asserts both properties on every render - no moving label in any selector, and every
workload's own pod template carrying what its selector asks for - because a single render cannot show
an immutability defect: the API server only refuses the *next* chart version.

## What the chart does not do

Each row was checked against the rendered output of the CI scenarios and against the chart's file list:

| Not done | Evidence |
|---|---|
| No CRDs and no `crds/` directory | `charts/tuwunel/` contains only `Chart.yaml`, `.helmignore`, `README.md`, `values.yaml`, `values.schema.json`, `ci/` and `templates/` |
| No Gateway or GatewayClass | The Gateway API templates render only `HTTPRoute`, `TCPRoute` and `UDPRoute`; attaching to a Gateway you run is the contract ([Gateway API](./gateway-api.md)) |
| No database bootstrap Job, no wait-for-database init container | The pod has exactly one init container (`config-processor`) and it never mounts the data volume; the server migrates itself on first start, which is what the startup probe budget covers |
| No RBAC | The chart can create a ServiceAccount (`serviceAccount.create`, token mount off) but no `Role`, `RoleBinding`, `ClusterRole` or `ClusterRoleBinding` |
| No homeserver metrics | The only metrics object is the opt-in LiveKit ServiceMonitor: when `metrics.serviceMonitor.enabled` is true the chart injects `prometheus.port` into `livekit.yaml`, adds the same `metrics` port to the LiveKit Deployment and Service, and scrapes it at `/metrics`. tuwunel exposes no supported Prometheus endpoint, and the chart renders no PodMonitor for it |
| No autoscaling | No HPA or VPA: upstream does not support horizontal scalability, and `replicas` is fixed at `1` on the StatefulSet and both RTC Deployments |
| No high availability | `replicas` is hardcoded to `1` on the StatefulSet and both RTC Deployments; the release notes warn that scaling the StatefulSet risks quiet data corruption, and nothing in the chart stops two writers on one RocksDB directory |
| No validation of the configuration *contents* | `config` is a free-form object; a nested mapping where upstream wants an array of tables — `config.global.identity_provider` written as a YAML mapping — passes `helm lint` and renders `[global.identity_provider]`, and stops the server at startup instead ([Troubleshooting](./troubleshooting.md), [Configuring the server](./configuration.md)) |

## How CI proves a render

`hack/runtime-check.sh` is the layer that executes something: it renders a fixture and then drives the real image with what the render says. It takes the environment from the *rendered* init container (same image, command, args and env, with each `secretKeyRef` faked by a placeholder), the config path from the rendered `TUWUNEL_CONFIG` (falling back to the init container's output path), the database path from the rendered `TUWUNEL_DATABASE_PATH`, and finally runs the rendered probe command and readiness URL. It hardcodes no env name, no path and no probe **except four fixed fallbacks it knows by name**: the `LIVEKIT_KEY`/`LIVEKIT_SECRET` credential names it checks in the resolved map, `/data/db` when the render supplies no database path, and `busybox:1.37` as the image for the manual crontab-signal fallback. Everything else comes from the manifests; `AGENTS.md` states the rule that keeps it honest — if the script has to know something the manifests do not say, that is a bug in the manifests.

The release pipeline, the fixture conventions and the exact commands are on [Development and releases](./development.md); the value-level reference is the [chart README § Environment Variables](../charts/tuwunel/README.md#environment-variables) and [chart README § What the chart derives](../charts/tuwunel/README.md#what-the-chart-derives).
