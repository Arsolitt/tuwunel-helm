# Changelog

All notable changes to the tuwunel Helm chart. The section for a released
version is published as that GitHub release's body by the `release` job in
`.github/workflows/ci.yaml`.

Versions come from the git tag, not from a hand-edited `Chart.yaml`: the tag is
`v<version>`, where `<version>` is either a stable release (`2.1.0`) or a
release candidate (`2.1.0-rc.1`); earlier releases used `release-*` tags, and
`tuwunel-*` before that. The section published is `## [<version>]` - a
candidate publishes the section of the version it is a candidate of, so
`2.1.0-rc.1` publishes `## [2.1.0]`. Write the section before cutting the first tag
of the version; its heading date is the day the section was opened.

Format: [Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

## [2.3.1] - 2026-12-20

### Changed

- **LiveKit security fixes.** The default server image moves from `v1.13.7` to `v1.14.1`. Review [Upgrading to LiveKit v1.14](./docs/upgrade.md#upgrading-to-livekit-v114) for changes to clients, token grants and webhooks.
- **Multi-arch init image.** `nginx:1.31-alpine-slim` replaces the amd64-only `dibi/envsubst:1`, which used an end-of-life Alpine release. Arm64 nodes no longer need an override. GNU `envsubst` behaviour is unchanged.

## [2.3.0] - 2026-12-02

### Added

- **Opt-in hardening objects.** A permission-less ServiceAccount with token automount off, a
  PodDisruptionBudget, a default-deny NetworkPolicy, and a LiveKit-only ServiceMonitor. All are off
  by default except the ServiceAccount.
- **The LiveKit metrics path is real.** With `metrics.serviceMonitor.enabled`, the chart injects
  `metrics.serviceMonitor.port` (default `6789`) as `rtc.livekit.config.prometheus.port`, renders a
  `metrics` container and Service port, and points the ServiceMonitor at it. A divergent
  `prometheus.port` or a collision with the LiveKit HTTP/TCP port fails the render; enabling the
  monitor rolls the RTC pod.
- **Schema and template guards** for required blocks, PDB bounds, log directive lists, literal image
  tags, DNS-1123 ServiceAccount names, normalized backup and database paths, cron whitespace, backup
  path collisions, exposure hosts, Service transitions, and RTC credentials and ports. The Gateway
  refuses `serverNameWellKnownOnly` with a self-delegating `config.global.well_known.server`; the
  RTC collision guard compares only the hosts the homeserver routes carry; `server_name` is
  validated only when it is rendered.
- **Supply-chain and release tooling.** Image digests are supported and validated; actions and
  Kubernetes schemas are pinned by commit and checksum; the release package and OCI artifact are
  signed keylessly with build provenance; the schema tarball is cached but still verified on every
  run; the release `--latest` flag is semver-gated; the Renovate config is valid again and the
  kubectl pin keeps its `v` prefix.

### Changed

- `server_name` is required, `service.port` must be 1024-65535, chart version bumps no longer
  recreate the homeserver pod, PVCs are retained by default, and the hardening objects are values.
- The `loadBalancerClass` guard fires only while both the live and rendered Service are
  `LoadBalancer`s. A type change away from `LoadBalancer` is allowed by the API and is no longer
  refused; add/change/remove on a live LoadBalancer still requires delete/recreate.
- Schema validation is stricter: a PDB bound outside the accepted shapes, a templated non-main
  image tag, a null required block, or a backup path at or under `/data` now fails the render
  instead of being accepted or failing later.
- `LIVEKIT_JWT_PORT` is documented as deprecated but still read; the chart refuses it because it
  sets `LIVEKIT_JWT_BIND` and the service will not start with both.

### Fixed

- The `loadBalancerClass` guard no longer refuses legal Service type changes.
- An explicit `config.global.database_backup_path` is compared normalized but rendered as written;
  only the chart-injected value is rendered normalized.
- Cron whitespace no longer reaches the crontab as extra fields, a schedule with a trailing newline
  is accepted, and the unused `assertCron` wrapper was removed.
- The default LiveKit image/tag and the kubectl pin are managed with the correct Renovate rules.

### Security

- Images are pinned by digest where the chart supports it, actions and schemas by commit and
  checksum, and the release package is signed keylessly with build provenance. The tracked-secret
  and selector gates run in CI.

## [2.2.4] - 2026-12-01

### Changed

- **The default image is tuwunel v2.1.0** (was v1.9.4), and `appVersion` follows it. The jump
  crosses upstream 2.0 as well as 2.1, so read
  [Upgrading the image to tuwunel 2.1.0](./docs/upgrade.md#upgrading-the-image-to-tuwunel-210)
  before moving a release. The parts that break a running deployment are the SSO callback, which
  moved to `/_tuwunel/sso/callback/<client_id>` (register it with the IdP before upgrading, or pin
  the old `callback_url`, which still works through 2.x with a startup warning); access tokens in
  the query string, which are refused (MSC4127 - clients, bridges and scripts have to send
  `Authorization`); and room policy servers, which are on by default and fail closed (MSC4284 -
  opt out with `config.global.rooms.policy_server.enable: false`, or soften it with
  `fail_open: true`). `/_matrix/client/v1/auth_issuer` is gone in favour of
  `/_matrix/client/v1/auth_metadata`, and `media.upload_min_free_space` defaults to 1 GiB. The
  database schema is version 17 in both 1.9.4 and 2.1.0, so the jump runs no schema migration; the
  first start still rebuilds the thread activity index once, inside the startup-probe budget.
  `ci/overrides-values.yaml` keeps its pin one release behind the default (`v1.9.4`), so the
  runtime gate starts both upstream releases.

- **The apex route serves `/_tuwunel` next to `/.well-known/matrix` and `/_matrix`** when
  delegation is on and `serverNameWellKnownOnly` is false. The path carries the SSO callback
  (`/_tuwunel/sso/callback/<client_id>`), the built-in OIDC surface, the LiveKit webhook and
  `/_tuwunel/server_version`, so an apex that answered only the Matrix prefixes broke an SSO login
  that starts from `server_name`, even with `/_matrix` routed there. `serverNameWellKnownOnly: true`
  still narrows the apex to `/.well-known/matrix` alone.

### Added

- **Native LiveKit token minting (`rtc.native.enabled`)** replaces `lk-jwt-service` with tuwunel's
  MSC4195 token endpoint. The chart then skips the `<fullname>-jwt` Deployment and Service, injects
  `[global.livekit]` and a compatibility `[[global.well_known.rtc_transports]]` entry
  (`type = "livekit"`, the same `wss://<rtc.domain>` URL) for Element Call 0.28.1/0.28.2 and
  Element X 26.11, and points the LiveKit webhook at
  `http://<fullname>.<namespace>.svc:<service.port>/_tuwunel/livekit/webhook`; the RTC Ingress and
  HTTPRoute keep only the `/` rule to LiveKit. Element Call 0.29+ uses the native endpoint
  directly, while Element Call up to 0.28.0, Element X before 26.11 and experimental Element X iOS
  calls cannot use it at all. The chart's `lk-jwt-service` pin (0.7.0) does not run beside native
  minting - that needs lk-jwt-service 0.10.0 or newer, and even then older clients get no media
  from native callers. Credentials come from `rtc.native.envFromSecret`, falling back to
  `rtc.livekit.envFromSecret`, and must define `LIVEKIT_KEY` and `LIVEKIT_SECRET`. Default
  `false`, so an existing values file renders exactly as before.

## [2.2.3] - 2026-11-10

### Changed

- **The default image is tuwunel v1.9.4.** `appVersion` and the `image.tag` default follow the
  10 October 2026 upstream release; no template, value or schema changed, so the only difference
  from 2.2.2 is the image a default-value install runs.

  v1.9.4 adds a Google Cloud Storage media provider, a choice of provider on the native OIDC
  authorization and device-login pages, profile-read / display-name / room-alias controls, and
  per-account password login rate limits, alongside a long list of federation fixes. It also moves
  upstream defaults the chart does not set: `ip_range_denylist` gains `0.0.0.0/8` and `::/128`,
  `servername_status_cache_capacity` scales with the available CPUs, and commands escaped from
  outside the admin room (`admin_escape_commands`) are off unless enabled. The first start on an
  existing database runs a one-time repair pass for short-id residue left by releases before the
  short-id fix.

  `ci/overrides-values.yaml` keeps its pin one release behind the default (`v1.9.3`), so the
  runtime gate starts both upstream releases.

## [2.2.2] - 2026-10-17

### Added

- **The chart is published to GHCR as an OCI artifact.** Every release pushes the same package the
  GitHub release asset comes from to `ghcr.io/arsolitt/charts/tuwunel`, so an install needs no
  `helm repo add` at all:

  ```console
  helm install my-release oci://ghcr.io/arsolitt/charts/tuwunel --version 2.2.2
  ```

  The GitHub Pages repository keeps working unchanged. Nothing in the chart itself changed: no
  template, value or default is different from 2.2.1.

## [2.2.1] - 2026-10-02

### Changed

- **A release tag is `v<version>` now.** `hack/release.sh <version>` cuts the tag exactly as before,
  but under the `v` prefix (for example `v2.2.1`) instead of `release-<version>`; the workflow's tag
  filter, the compare link in the release notes and the documentation moved with it. The earlier
  releases keep their `release-*` tags, and the chart repository index serves both. Nothing in the
  chart itself changed: no template, value or default is different from 2.2.0.

## [2.2.0] - 2026-09-26

### Added

- **A new `includeServerName` value, `true` by default, keeps `server_name` out of the host fields the
  chart renders.** Set it to `false` when the apex is served outside the cluster - static
  `/.well-known/matrix/client` and `/.well-known/matrix/server` documents next to a site on another
  host - because the chart otherwise puts `server_name` into the Ingress rules, the `spec.tls` host
  list and the `HTTPRoute` hostnames. A certificate is requested for every host in that list under a
  single secret, so a name whose DNS points elsewhere fails its challenge and the certificate is not
  issued for the delegated domain either. The identity does not move (`TUWUNEL_SERVER_NAME` and
  `config.toml` keep `server_name`), the delegated domain and `ingress.extraHosts`/`gateway.hostnames`
  render as before, and the render refuses the value when it would leave an exposure path without any
  hostname at all. See [Exposing the homeserver with Ingress](./docs/ingress.md).
- **A second value, `serverNameWellKnownOnly`, `false` by default, narrows the apex to the discovery
  prefix.** Set to `true`, the `server_name` host serves only `/.well-known/matrix`: the Ingress rule
  for the apex drops its `/_matrix` entry, and so does the `<fullname>-server-name` `HTTPRoute`. The
  default keeps both prefixes, because clients and scripts that address `server_name` directly and
  skip discovery rely on `/_matrix` being routed there - upstream's root-domain delegation guide
  proxies only `/.well-known/matrix/*` from the apex. The value needs a delegated domain
  (`config.global.well_known.server`) and the render refuses it otherwise, because narrowing the only
  host served would leave the client API unroutable. See
  [Exposing the homeserver with Ingress](./docs/ingress.md).

### Changed

- **The Gateway API render splits the homeserver across an apex route and a homeserver route.** With a
  delegated domain set and `includeServerName` true, `<fullname>-server-name` carries the apex with
  the Matrix paths (`/.well-known/matrix` and `/_matrix`, never `/`) and `<fullname>` keeps the
  delegated domain and `gateway.hostnames` under its catch-all `/` rule, so the apex root is no
  longer claimed by the chart and a route of your own can serve it. The Ingress has always described
  the two hosts that way; the Gateway API render now uses the same host roles. A Gateway API install
  that served the apex in full - admin paths, `/_tuwunel/*` and RTC control paths were reachable on
  it through the catch-all - can restore that by listing the apex in `gateway.hostnames`. Without a
  delegated domain there is one route, and its catch-all still claims `/` on the apex, because the
  apex is the homeserver then.

## [2.1.0] - 2026-09-25

### Added

- **There is a pre-release channel.** A candidate is published from a `release-<version>-rc.<n>` tag
  as an ordinary Helm pre-release: an unqualified `helm install` keeps resolving the newest stable,
  and the candidate is reached with `helm search repo tuwunel/tuwunel --versions --devel` and
  `helm install … --version 2.1.0-rc.1`. A candidate reuses the changelog section of the version it is
  a candidate of and never takes the repository's "Latest" badge.

### Changed

- **The default image is tuwunel v1.9.3** (was v1.9.2), and `appVersion` follows it. v1.9.3 fixes
  Sliding Sync for a database whose join records were written before tuwunel 1.4.3.1 - such a user got
  a 500 on every Sliding Sync request, logged as `u64 buffer underflow`, and clients restarted in a
  loop - keeps OIDC sessions imported from a Conduit-lineage fork from logging their users out on the
  first request, and makes the Synapse-compatible admin join (`POST
  /_synapse/admin/v1/join/{room_id_or_alias}`) invite into a private room instead of answering 403. No
  configuration key changed; pin `image.tag` to stay on v1.9.2 - the chart's contract needs v1.9.0 or
  newer either way. The CI runtime gate starts both images on every change: the default for every
  fixture, the pinned v1.9.2 of `ci/overrides-values.yaml`.
- **A release is a pushed tag.** Nothing in the tree is bumped by hand any more: a
  `release-<version>` tag carries the version, the release job stamps it into the package and records
  it in `Chart.yaml` on `main` afterwards, and a merge publishes nothing until a tag is cut.
- Docs: [Development and releases](./docs/development.md) documents the tag contract, the jobs that
  enforce it and how a failure is recovered, [Upgrading](./docs/upgrade.md) how a version reaches the
  chart repository and how a candidate is opted into, and the README the steps that cut a release.

## [2.0.2] - 2026-09-25

### Fixed

- **A chart upgrade no longer fails on an immutable selector.** `spec.selector.matchLabels` of the
  StatefulSet and of the two RTC Deployments was rendered from the whole label set, which carries
  `helm.sh/chart: tuwunel-<chart version>`. That value moves with every chart release and a workload's
  selector is immutable, so the first upgrade of any release created by 2.0.1 or older was refused by
  the API server with `spec.selector: Invalid value: …: field is immutable` - naming the three objects
  and no cause. Every selector, Services included, now renders from a subset that cannot move:
  `app.kubernetes.io/name`, `app.kubernetes.io/instance` and the resource's component.
- **The render refuses that upgrade itself, with the commands that fix it.** The statefulset template
  reads the live StatefulSet and the two RTC Deployments through `lookup`; when one of them still
  carries `helm.sh/chart` in its selector, the render fails before anything is applied and prints the
  ready `kubectl delete` commands for the release at hand (`--cascade=orphan` for the StatefulSet, a
  plain delete for the RTC Deployments). Measured on Kubernetes 1.35: the homeserver pod is not
  restarted - the recreated StatefulSet adopts it, same pod UID, `restartCount` unchanged, the
  database on its PersistentVolumeClaim untouched - and the two RTC Deployments recreate their pods.
  `lookup` has nothing to ask without a cluster, so `helm template` and `helm lint` (`lint`, CI) never
  see the check, and it goes silent for good once the commands have run.
- **A Service no longer drops its endpoints during a chart upgrade.** The three Services selected on
  the same moving label set, `helm.sh/chart` included, and the new selector is applied before any new
  pod exists - so from the first apply until the first new pod was Ready the Service matched no pod.
  The stable subset matches the pods that are still running, so the endpoints never empty.

### Changed

- **`lint` asserts both selector properties on every render** - the defaults and each
  `ci/*-values.yaml` fixture: no selector carries a label that moves with the chart version
  (`helm.sh/chart`, `app.kubernetes.io/version`, `app.kubernetes.io/managed-by`), and every
  workload's own pod template carries everything its selector asks for. Chart 2.0.1 fails the first
  assertion, so a single render can no longer ship a defect only the next chart release discovers.
- Docs: [Upgrading](./docs/upgrade.md) gains the one-time migration with the measured effect of each
  command, [Troubleshooting](./docs/troubleshooting.md) gains the raw API error and the new guard,
  [How the chart renders a running server](./docs/internals.md) explains why the selectors are a fixed
  subset, [Installing the chart](./docs/installation.md) documents the label split, and
  [Configuring the server](./docs/configuration.md) records that upstream documents
  `[global.blurhashing]` without implementing it - no released image registers the section (nor the
  shorter `blurhash`), so neither spelling can turn blurhashes on.

## [2.0.1] - 2026-09-24

### Fixed

- An Ingress with `ingress.tls: true` and no delegated domain renders an applyable `spec.tls` list.
  The delegated domain is added only when `config.global.well_known.server` is set; the empty host
  the list used to carry made the API server refuse the whole Ingress with
  `spec.tls[0].hosts[1]: Invalid value: ""`.
- `service.type: LoadBalancer` and `service.type: NodePort` install without a workaround. The
  headless default (`clusterIP: "None"`) is rendered for a `ClusterIP` Service, which is where the
  StatefulSet needs it; the other two types let the cluster allocate the VIP instead of shipping a
  `None` the API server rejects, and an explicitly named address still pins it. `loadBalancerIP`
  and `loadBalancerSourceRanges` are rendered for a `LoadBalancer` only, the one type they are
  legal on.
- `backup.scheduled: true` now actually runs its job. The sidecar was started as the pod's
  unprivileged user, while busybox `crond` runs a crontab file as the user that file is named after
  - and the chart names it `root` - so `crond` could not switch identity, skipped the job, and
  reported nothing because its log goes to syslog. No scheduled backup was ever produced; a working
  schedule shows up as the server's `Created database backup` line and the `<backup.path>/meta/`
  entries.
- Host fields are normalised through one helper: a trailing `:port` is stripped from `server_name`,
  each `ingress.extraHosts` entry, each `gateway.hostnames` entry and
  `config.global.well_known.server`, because those values become Ingress rule/TLS hosts and
  HTTPRoute hostnames, where a port is invalid - a `server_name` like `host:8448` used to render
  hosts the API server refuses. A value carrying a scheme has nothing to strip to a hostname, so the
  render fails naming the field and the value instead of emitting an unusable host. `server_name`
  keeps its port in `TUWUNEL_SERVER_NAME` and in `config.toml`; only the host fields are stripped.
- `rtc.domain` is pinned to a bare lowercase DNS name: the schema refuses a scheme, a port,
  uppercase and underscores when `rtc.enabled` is true. The chart prefixes the value itself
  (`https://<rtc.domain>` for the well-known document, `wss://<rtc.domain>` for `LIVEKIT_URL`), so a
  scheme in the value used to render `https://https://...`.
- `rtc.livekit.config.port` has to be a port number. The LiveKit container port, the LiveKit
  Service, the RTC Ingress and the RTC HTTPRoute are all built from it, so an empty value now fails
  the render with a message naming those four consumers, and one that is not digits only is refused
  with the same explanation.
- Environment-variable names are validated against Kubernetes' rule
  (`[-._a-zA-Z][-._a-zA-Z0-9]*`) by the schema, for `env`, `envFromSecret`, `extraEnv` and the
  `name` of `envRaw` entries: a name like `2FA_TOKEN` is refused at `helm lint`/`helm template` time
  instead of by the API server at apply time.
- Image `tag` is required to be non-empty (the schema's `minLength`; `repository` already had it)
  for `image`, `initContainer.image`, `busybox.image`, `rtc.jwt.image` and `rtc.livekit.image`: an
  empty tag rendered `ghcr.io/matrix-construct/tuwunel:` and failed in the kubelet as
  `InvalidImageName`.

### Changed

- The `backup` sidecar container runs as root with only `SETGID`, `SETUID` and `KILL` added to an
  otherwise dropped capability set, keeping its read-only root filesystem and no privilege
  escalation.
- `backup.scheduled: true` without `backup.enabled: true` is refused at render time with a message
  naming the pair: the sidecar mounts a crontab ConfigMap that only the enabled render creates.
- `service.type: ExternalName` is no longer accepted by the schema. The chart renders no
  `externalName`, so a Service of that type could never be valid.
- `config.global: null` no longer aborts an Ingress render.
- `config.global.well_known.server` written as a URL is refused at render time, with or without an
  Ingress or a Gateway API route: the key is a bare `host:port` and the server refuses anything
  else at startup, so the render says so first instead of leaving a crash-looping pod behind.

## [2.0.0] - 2026-09-24

### Added

- Gateway API exposure next to the Ingress: `gateway.*` renders a homeserver `HTTPRoute` for
  `server_name`, the delegated domain and `gateway.hostnames` with one catch-all path to
  `service.port`; `rtc.gateway.*` renders the RTC route with the JWT path set the RTC ingress
  already uses; `rtc.livekit.gateway.udpRoute` and `.tcpRoute` render the LiveKit media ports. The
  chart creates no `Gateway` or `GatewayClass` - `parentRefs` name the Gateway you run, and a
  render without them fails instead of emitting a route nothing would attach to.
- Online database backups: `backup.*` gives the backup repository its own volume, renders
  `database_backup_path` and `database_backups_to_keep`, and with `backup.scheduled: true` adds a
  cron sidecar that triggers `!admin server backup-database` through SIGUSR2
  (`shareProcessNamespace` plus a crontab ConfigMap). `args` carries the documented restore recipe
  (`--restore-backup`, `--maintenance`, `--execute`).
- `helm test` hook: a busybox pod that fetches `/_tuwunel/server_version` from inside the cluster,
  the one check a rendered manifest cannot make.
- A `pod` network mode for LiveKit next to the `hostNetwork` default: media goes through the
  Service in `rtc.livekit.service` (new block with `type`, `externalTrafficPolicy`,
  `loadBalancerIP`, `loadBalancerSourceRanges`) on a single multiplexed `config.rtc.udp_port`.
- More pod configuration: `probes.startup`/`readiness`/`liveness` (enable, timings, thresholds),
  `podLabels`, `podAnnotations`, `priorityClassName`, `extraVolumes`, `extraVolumeMounts`,
  `pvcAnnotations`, `imagePullSecrets`, `busybox.*` and per-workload `nodeSelector`, `tolerations`,
  `affinity` and `podAnnotations` for the LiveKit and JWT pods.
- The chart derives the RTC wiring when those values are left empty: `LIVEKIT_URL` =
  `wss://<rtc.domain>`, `LIVEKIT_FULL_ACCESS_HOMESERVERS` = `server_name` (mandatory in
  lk-jwt-service 0.7.0, which used to default it to `*`), `LIVEKIT_JWT_BIND`, the LiveKit `keys`
  entry, `room.auto_create: false` with the `sfu_webhook` URL, and
  `config.global.well_known.livekit_url` = `https://<rtc.domain>`.
- `config.global.log` defaults to `info`, and the README documents the v1.9 config surface the
  chart passes through: media storage providers (local and S3 - `media_storage_providers`,
  `store_media_on_providers`, `storage_provider`), `ip_source` with `ip_source_trusted_subnets`
  for client IPs behind a proxy, and `livekit_url`.

### Changed

- tuwunel v1.9.2 (was v1.5.1), lk-jwt-service 0.7.0 (was 0.4.1) and LiveKit v1.13.7 (was v1.9.12).
  The chart needs tuwunel v1.9.0 or newer.
- Chart-managed environment variables use the `TUWUNEL_` prefix: `TUWUNEL_CONFIG`,
  `TUWUNEL_SERVER_NAME`, `TUWUNEL_DATABASE_PATH`, `TUWUNEL_PORT`, `TUWUNEL_ADDRESS` and
  `TUWUNEL_ROCKSDB_PARALLELISM_THREADS`. A legacy `CONDUWUIT_PORT` no longer wins over the chart's
  port, and `config.global.port` now has to equal `service.port` while
  `config.global.server_name` has to equal `server_name`, or the render fails.
- Every probe is an exec probe running `tuwunel --health-check`. The startup probe allows 30
  minutes (10 s x 180) for the one-time database migration, and `terminationGracePeriodSeconds`
  defaults to 1800 s so a SIGKILL cannot interrupt it.
- Registration is disabled by default (`config.global.allow_registration: false`).
- Editing `config` or the environment rolls the pod: the StatefulSet template carries a
  `checksum/config` annotation over the rendered configuration and `env`/`envRaw`/`envFromSecret`.
- The CPU limit derives `TOKIO_WORKER_THREADS` and `TUWUNEL_ROCKSDB_PARALLELISM_THREADS`.
- `Chart.yaml` declares `kubeVersion: '>=1.31.0-0'`.
- The chart README gained an upgrade section for this release and a note on the array-of-tables
  shape (TOML `[[...]]`) for `config` keys upstream defines as tables, which a nested mapping
  renders as a single table and stops the server.

### Removed

- The published default `registration_token` (`supa-dupa-secret-token`) is gone; an install with
  registration enabled has to bring its own token or shared secret.
- `config.global.blurhashing` and `config.global.antispam` are gone from the defaults and from the
  documented config surface.
- `rtc.ingress.path` and `rtc.ingress.extraHosts` are rejected by the schema instead of being
  accepted and ignored: the RTC ingress always routes the JWT paths and `/`.

## [1.2.0] - 2026-09-23

### Changed

- `config.global.address` drives the address tuwunel listens on. It defaults to `::`, one
  dual-stack socket that also serves IPv4-mapped clients, where the chart previously hardcoded
  `0.0.0.0`; set it to `0.0.0.0` on a pod network without a usable IPv6 stack.
  `values.schema.json` pins the address shape and `config.global.allow_registration` /
  `config.global.allow_federation` to booleans, so a quoted `"false"` is rejected at render time
  instead of stopping tuwunel at startup.

### Fixed

- The readiness probe requests `/_tuwunel/server_version` instead of
  `/_matrix/federation/v1/version`, which answers 403 as soon as federation is disabled (the chart
  default) and left the pod NotReady while the server itself was running.

## [1.1.0] - 2026-09-23

### Added

- `values.schema.json`: values are validated on every `helm lint`, `helm template` and install, so
  a typo like `ingres:` or an impossible value is rejected instead of being silently ignored by
  Helm.

### Fixed

- `extraLabels` rendered invalid YAML: with extra labels set they were appended to the
  `helm.sh/chart` line and the manifest failed to parse. The block is emitted on its own line now.

### Changed

- Chart metadata: `home`, `maintainers` and `sources` point at the canonical `Arsolitt` repository
  casing, with the upstream homeserver repository listed as a source.

## [1.0.3] - 2026-03-15

### Changed

- The configuration reference and the RTC documentation moved from the repository README into the
  chart README, so they ship inside the packaged chart (`helm show readme`).

## [1.0.2] - 2026-03-11

### Added

- Security contexts on every pod the chart creates: `runAsNonRoot` with fixed user and group IDs,
  a read-only root filesystem with tmp volumes for the writable directories, all capabilities
  dropped, `allowPrivilegeEscalation: false` and the `RuntimeDefault` seccomp profile.
- `rtc.jwt.resources` and `rtc.livekit.resources`.

### Changed

- `service.port` defaults to 8080 instead of 80, so the homeserver container no longer binds a
  privileged port.
- tuwunel v1.5.1 (was v1.5.0) and LiveKit v1.9.12 (was v1.9.11).

## [1.0.1] - 2026-03-07

### Changed

- `env`, `envRaw` and `envFromSecret` moved from `config.global` to the top level of the values
  file, where they belong to the chart rather than to the tuwunel configuration. An existing values
  file has to move these keys.

## [1.0.0] - 2026-03-05

### Added

- Initial release: the tuwunel homeserver (v1.5.0) as a StatefulSet with `config` rendered into
  `config.toml` by an `envsubst` init container, a PersistentVolumeClaim for `/data`, a headless
  Service and an optional Ingress with TLS.
- `env`, `envRaw` and `envFromSecret` for environment variables, plus `extraEnv`, `extraLabels`,
  `statefulsetAnnotations`, `resources`, `nodeSelector`, `tolerations` and `affinity`.
- Optional Matrix RTC support under `rtc.*`: lk-jwt-service 0.4.1 and LiveKit v1.9.11 on the node's
  network namespace (`hostNetwork`), with their Deployments, Services, ConfigMaps and an Ingress
  that routes the JWT paths to the JWT service and everything else to LiveKit. Media ports are node
  ports: `7880/tcp`, `7881/tcp` and `50100-50200/udp`.
- `initContainer.*` for the envsubst image, and the `Recreate` strategy on the LiveKit Deployment
  so the `hostNetwork` pod can be replaced.
