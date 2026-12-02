# Development and releases

> Repository layout, the fixture contract, the local command set and the CI jobs behind this chart, and how a release tag becomes a published release.

## Table of Contents

- [Repository layout](#repository-layout)
- [Fixture categories](#fixture-categories)
- [Local validation](#local-validation)
- [The CI jobs](#the-ci-jobs)
- [Security and supply-chain gates](#security-and-supply-chain-gates)
- [Hardening defaults and the single-replica decision](#hardening-defaults-and-the-single-replica-decision)
- [The runtime check](#the-runtime-check)
- [Releasing](#releasing)
- [Adding or changing a value](#adding-or-changing-a-value)
- [Working in this repo](#working-in-this-repo)

---

## Repository layout

This is a single-chart repository: `charts/tuwunel` is the only chart, and `.github/workflows/ci.yaml` the only release pipeline. `.github/workflows/security.yaml` is a scheduled, read-only image scan that never publishes.

```text
tuwunel-helm/
├── .github/
│   ├── workflows/ci.yaml          # the pipeline: lint, lint-helm3, schema, runtime, kind, release-tag, release
│   ├── workflows/security.yaml    # weekly image CVE scan; reports, never releases
│   ├── ISSUE_TEMPLATE/            # bug_report.yml, feature_request.yml, config.yml
│   ├── CODEOWNERS                 # `* @Arsolitt`
│   ├── dependabot.yml             # weekly, grouped GitHub Actions (uses: SHA) updates
│   ├── renovate.json              # image tags and tool versions Dependabot does not own
│   └── PULL_REQUEST_TEMPLATE.md   # what changed / how it was verified / checklist
├── charts/tuwunel/                # the chart
│   ├── Chart.yaml                 # name tuwunel, version 2.2.4, appVersion v2.1.0, kubeVersion '>=1.31.0-0'
│   ├── values.yaml                # defaults (server_name: "" - required, image.tag: v2.1.0)
│   ├── values.schema.json         # applied by every helm command
│   ├── README.md                  # canonical value reference; ships inside the packaged chart
│   ├── LICENSE                    # GPL-3.0, shipped in the .tgz
│   ├── icon.svg                   # shipped in the .tgz and referenced by Chart.yaml
│   ├── .helmignore                # excludes ci/ - fixtures never ship
│   ├── ci/                        # 114 fixtures: 22 scenarios, 9 render-only, 42 invalid, 41 invalid-render
│   └── templates/
│       ├── _helpers.tpl           # named templates (labels, fullname, ...)
│       ├── NOTES.txt              # post-install notes
│       ├── backup-crontabs.yaml   # crontab ConfigMap for the scheduled-backup sidecar
│       ├── pvc-data.yaml          # data volume claim
│       ├── pvc-backup.yaml        # backup repository claim
│       ├── gateway/httproute.yaml # homeserver and apex HTTPRoutes (Gateway API exposure)
│       ├── rtc/                   # livekit + jwt workloads, configmap, services, ingress, http/udp/tcp routes
│       ├── tests/test-connection.yaml  # the `helm test` hook: the only file named *test*
│       └── tuwunnel/              # configmap, statefulset, service, ingress
├── docs/                          # this documentation tree
├── hack/
│   ├── docs-check.py              # docs gate: relative links, anchors and values snippets
│   ├── check-secrets.py           # secret gate: tracked plaintext Secrets and sops-less *.sops.yaml
│   ├── selector-check.py          # the selector gate - the `lint` job calls it per render
│   ├── runtime-check.sh           # the runtime gate: image, RTC pods, backup and restore
│   ├── rtc-metrics-check.py       # asserts the rendered LiveKit metrics path end to end
│   ├── kind-check.sh              # the kind gate: previous release, upgrade, guard, fresh NodePort
│   ├── semver-compare.py          # SemVer precedence for the record step
│   ├── release.sh                 # cuts a release tag; `--check` is what the `release-tag` job runs
│   ├── release-latest.sh          # decides the release --latest flag from the newest stable tag
│   └── release-notes.sh           # prints a CHANGELOG section as the GitHub release body
├── AGENTS.md                      # conventions: style, fixture rules, CI/release rules
├── CHANGELOG.md                   # Keep a Changelog; a released version's section is its release body
├── LICENSE                        # GPL-3.0
└── README.md                      # landing page, install instructions, the release flow
```

There is no test framework. `find . -name '*test*'` returns only `charts/tuwunel/templates/tests/test-connection.yaml` (the `helm test` hook), and `hack/` holds exactly ten scripts. Local build artifacts are gitignored: `.tmp`, `output`, `*.tgz`, `.cr-release-packages/`, `.cr-index/`.

## Fixture categories

Four folders, one meaning each. The folder is the contract: a fixture in the wrong folder makes the job that owns it fail, not pass.

| Folder | What the fixture must do | Owning job | Count |
|---|---|---|---|
| `charts/tuwunel/ci/*-values.yaml` | render `helm template` **and** start its image | `lint`, `lint-helm3`, `schema`, `runtime` | 22 |
| `charts/tuwunel/ci/render-only/*.yaml` | render `helm template`; its image is never started | `lint`, `lint-helm3` | 9 |
| `charts/tuwunel/ci/invalid/*.yaml` | be rejected by `values.schema.json` | `schema`, `lint-helm3` | 42 |
| `charts/tuwunel/ci/invalid-render/*.yaml` | be rejected by a template `fail`, naming the value in its `# expect-error:` line | `schema`, `lint-helm3` | 41 |

`runtime` starts only `ci/*-values.yaml`; every `ci/render-only/*.yaml` file is rendered but never started, because its volumes reference claims a Docker-only runner cannot mount (or its command exits instead of serving). `lint` schema-validates both positive categories, including the chart defaults, except `rtc-metrics-values.yaml`, whose ServiceMonitor has no schema in the pinned set and is covered by `hack/rtc-metrics-check.py` instead.

### Scenarios - `charts/tuwunel/ci/*-values.yaml`

| Fixture | What it exercises |
|---|---|
| `gateway-media-values.yaml` | RTC media routes on Gateway API with `gateway.enabled: false` (the UDP/TCP routes belong to `rtc.livekit`); LiveKit pod mode, single multiplexed `udp_port: 7882` next to the TCP port `7881` |
| `gateway-values.yaml` | Gateway API instead of Ingress: two `parentRefs` (one namespaced, one picking a listener by `sectionName`), an extra hostname, a delegated domain derived from `well_known.server` (port dropped), route annotations, and an RTC HTTPRoute that inherits `gateway.parentRefs` |
| `ingress-federation-values.yaml` | Ingress with a delegated domain, TLS, extra hosts, federation settings, the client-IP knobs behind a proxy, and the pod-level passthrough (annotations, extra volume/mount) |
| `ingress-tls-values.yaml` | Ingress TLS without a delegated domain, so the TLS host list has to hold `server_name` and the extra host and no empty entry; the previously broken combination |
| `ipv4-only-values.yaml` | `config.global.address: 0.0.0.0` for a netns without a usable IPv6 stack; no PVC |
| `minimal-values.yaml` | Smallest supported install: no Ingress, no RTC, `emptyDir` instead of a PVC |
| `overrides-values.yaml` | Values that worked before `values.schema.json` existed: numeric and string CPU quantities, a quoted service port, a numeric init-container tag, extra/untyped env values, scheduling knobs, labels and annotations |
| `rtc-native-values.yaml` | Native LiveKit token minting (`rtc.native.enabled: true`) with the credentials on `rtc.livekit.envFromSecret` only: no `<fullname>-jwt` objects, the compatibility `rtc_transports` entry in `config.toml`, and an RTC Ingress/HTTPRoute that carry only the `/` rule to LiveKit |
| `rtc-pod-network-values.yaml` | LiveKit in pod network mode through a LoadBalancer: single `udp_port` and `externalTrafficPolicy: Local` |
| `rtc-values.yaml` | RTC enabled with everything the chart derives left unset: no `well_known` block, no `LIVEKIT_URL` / `LIVEKIT_FULL_ACCESS_HOMESERVERS` / `LIVEKIT_JWT_BIND`, no `livekit.config.keys`, no `networkMode` |
| `scheduled-backup-values.yaml` | Online backups with a per-minute schedule (`* * * * *`), so the runtime job starts the rendered sidecar and lets `crond` fire the job inside its wait window |
| `server-name-excluded-values.yaml` | An apex served outside the cluster: `includeServerName: false` with a delegated domain and extra hosts on both exposure paths, so the Ingress rules, the `tls.hosts` list and the HTTPRoute hostnames carry the delegated domain and the extra hosts while the `server_name` rule and its host entries disappear |
| `server-name-well-known-only-values.yaml` | A delegated install that wants the apex to be a discovery endpoint only: `serverNameWellKnownOnly: true` on both exposure paths, so the Ingress apex rule keeps only `/.well-known/matrix` and the Gateway apex route drops `/_matrix` and `/_tuwunel`, while the delegated catch-all, the extra hosts, the TLS hosts and the homeserver route stay as they are |
| `server-name-with-port-values.yaml` | A Matrix server name that carries a port (`matrix.ci.example:8448`) on both exposure paths at once: the Ingress rules and TLS hosts plus the HTTPRoute hostnames are rendered without the port (the extra host `alias.ci.example:8443` and the gateway hostname `alt.ci.example` go through the same helper), while `TUWUNEL_SERVER_NAME` and `config.toml` keep the configured value |
| `service-loadbalancer-values.yaml` | The homeserver Service published by a cloud load balancer: `service.type: LoadBalancer` plus `loadBalancerSourceRanges`, which must render without the headless `clusterIP` |
| `storage-and-backup-values.yaml` | S3-backed media storage plus online backups on the default `0 3 * * *` schedule; the runtime job falls back to the crontab's own signal for this one and expects a backup repository under `backup.path` |
| `address-list-values.yaml` | `config.global.address` as a one-element list; the configmap keeps it a TOML array instead of collapsing it to a string, and the runtime image binds that address |
| `fullname-override-values.yaml` | `fullnameOverride` renames every object; the returned names are what users pin in DNS, monitoring and backup tooling, so a release that ignored the override or truncated it differently fails here |
| `image-pull-secrets-values.yaml` | `imagePullSecrets` carried on every pod spec; the Secret need not exist in CI because the runtime starts the image directly and pull secrets are a kubelet concern |
| `nodeport-values.yaml` | `service.type: NodePort` with an `emptyDir` data volume, a real applyable exposure rather than a render-only shape; the `kind` job also installs it fresh |
| `priority-class-values.yaml` | `priorityClassName` on the homeserver and `helm test` pod specs; the class is a cluster object the chart does not manage and the runtime starts the container directly |
| `probes-disabled-values.yaml` | all three probes disabled for a debug install; the render carries no probe at all, and the runtime still starts the image on the readiness URL the test hook names |

Two rules shape a scenario. It must render, and the `runtime` job starts its tuwunel container - which is why `overrides-values.yaml` pins `image.tag: v1.9.4` and the init-container tag: the runtime job starts that exact image. The backup sidecar is started only for a scenario whose rendered schedule can fire inside its wait window; an RTC scenario also has its LiveKit and JWT pods started the way their Deployments describe. Nothing in CI installs a Gateway controller or a Gateway: the media routes are rendered and schema-validated, not exercised.

### Render-only fixtures - `charts/tuwunel/ci/render-only/*.yaml`

| Fixture | What it exercises, and why it is not started |
|---|---|
| `backup-existing-claim-values.yaml` | `backup.existingClaim` replaces the claim the chart would create, so the backup volume and its config still render; there is no claim to mount in Docker, so `runtime` never starts it |
| `backup-path-trailing-slash-values.yaml` | `backup.path: "/backups/"` exercises the path normaliser: the mount and the injected `database_backup_path` both render as `/backups`; no claim exists to mount in Docker |
| `cron-whitespace-values.yaml` | `backup.schedule: "0  3 * * *"` (doubled spaces) must render; the crontab template writes the canonical `0 3 * * * pkill -USR2 -x tuwunel` spool line; the runtime does not wait for a daily schedule |
| `existing-claim-values.yaml` | `persistence.data.existingClaim` mounts a named claim instead of rendering one; the volume, mount and `persistence.data.enabled` interaction still have to render |
| `log-directive-values.yaml` | `config.global.log: "info,tuwunel=debug"` exercises the tracing-subscriber directive form the schema accepts; there is no runtime behaviour to start beyond the server itself, and the scenario set does not need another boot |
| `restore-args-values.yaml` | the restore recipe's `--restore-backup --maintenance --execute "server shutdown"` args render as a list, with the quoted command as one argument; `--restore-backup` makes the server restore and exit, so starting it would see a stopped container, not a serving one |
| `rtc-domain-excluded-host.yaml` | `rtc.domain` equals `server_name`, but `gateway.enabled` and `includeServerName` are both false, so the RTC HTTPRoute has nothing to collide with; proves the collision guard compares only rendered hostnames |
| `rtc-metrics-values.yaml` | the ServiceMonitor success path: RTC plus `metrics.serviceMonitor.enabled`, so `prometheus.port` is injected into `livekit.yaml` and the `metrics` container/Service port is rendered. kubeconform has no `monitoring.coreos.com` schema, so the fixture is rendered and linted but skipped by the kubeconform loop |
| `server-name-ip-literal-excluded.yaml` | `server_name: "[2001:db8::5]:8448"` with `includeServerName: false` and an Ingress derived from `ingress.extraHosts`; proves an excluded Matrix name that is not a DNS host is never validated as one |

### Schema-rejected fixtures - `charts/tuwunel/ci/invalid/`

| Fixture | Value it must be rejected for |
|---|---|
| `backup-keep-zero.yaml` | `backup.keep: 0` |
| `backup-null.yaml` | `backup: null` - a required top-level block the schema will not let disappear |
| `backup-schedule-bad.yaml` | four-field cron `0 3 * *` in `backup.schedule` |
| `config-log-invalid.yaml` | `config.global.log: verbose` - neither a named level nor a tracing-subscriber directive list, so it fails both arms of the schema's `oneOf` |
| `config-quoted-boolean.yaml` | `config.global.allow_federation: "false"` |
| `env-from-secret-without-key.yaml` | `envFromSecret` entry without the `secretName/key` form |
| `env-name-invalid.yaml` | `env` key `2FA_TOKEN` - a container env name Kubernetes refuses (`^[-._a-zA-Z][-._a-zA-Z0-9]*$`), which would otherwise reach the API server |
| `extra-env-without-value.yaml` | `extraEnv` entry lacking `value` |
| `gateway-hostnames-too-many.yaml` | more than 16 `gateway.hostnames` entries |
| `gateway-null.yaml` | `gateway: null` - a required top-level block |
| `image-digest-invalid.yaml` | `image.digest` that is not a full `sha256:` digest |
| `image-pull-policy.yaml` | `image.pullPolicy: Sometimes` |
| `image-repository-empty.yaml` | `image.repository: ""` - an empty repository renders `:v2.1.0`, which the kubelet refuses as `InvalidImageName` |
| `image-tag-empty.yaml` | `image.tag: ""` - the tag is rendered verbatim after the `:` separator, so an empty one renders `ghcr.io/matrix-construct/tuwunel:` |
| `image-tag-invalid.yaml` | `image.tag: "v1: bad"` - a colon or whitespace makes the image reference invalid |
| `ip-source-typo.yaml` | `config.global.ip_source: xforwarded_for` |
| `persistence-access-mode.yaml` | `persistence.data.accessMode: ReadWriteManyy` |
| `probes-null.yaml` | `probes: null` - a required top-level block; the templates would otherwise render pods with no health checks |
| `resources-limits-null.yaml` | `resources.limits: null` |
| `rtc-domain-with-scheme.yaml` | `rtc.domain: "https://rtc.ci.example"` - the value is prefixed into `https://`/`wss://` URLs and written into an Ingress/HTTPRoute host, so only a bare lowercase DNS name renders |
| `rtc-enabled-without-domain.yaml` | `rtc.enabled: true` without `rtc.domain` |
| `rtc-livekit-port-out-of-range.yaml` | `rtc.livekit.config.port: 70000` - outside the TCP port range |
| `rtc-network-mode-invalid.yaml` | `rtc.livekit.networkMode: bridge` |
| `server-name-empty.yaml` | `server_name: ""` - the chart has no usable Matrix identity without one |
| `service-clusterip-invalid.yaml` | `service.clusterIP` that is neither `None`, an empty string nor an IP literal |
| `service-external-ips-invalid.yaml` | a `service.externalIPs` entry that is not an IP address |
| `service-port-below-1024.yaml` | the string `service.port: "80"` - a privileged port the chart grants no capability to bind |
| `service-port-out-of-range.yaml` | the string `service.port: "99999"` - the string form has to enforce the same 1024-65535 range as the integer |
| `service-source-ranges-invalid.yaml` | a `loadBalancerSourceRanges` CIDR with a prefix longer than the address family allows |
| `service-type-externalname.yaml` | `service.type: ExternalName` - the chart renders no `externalName`, so the type leaves the schema enum |
| `unknown-top-level-key.yaml` | `ingres` (a typo'd top-level key) |
| `busybox-tag-templated.yaml` | `busybox.image.tag: "{{ .Chart.Version }}"` - only the main `image.tag` goes through `tpl()`, so a templated tag on the sidecar image is refused |
| `metrics-null.yaml` | `metrics: null` - a required top-level block |
| `metrics-port-out-of-range.yaml` | `metrics.serviceMonitor.port: 70000` - outside the TCP port range |
| `networkpolicy-null.yaml` | `networkPolicy: null` - a required top-level block |
| `pdb-min-available-negative.yaml` | `podDisruptionBudget.minAvailable: -1` - a PDB bound is a non-negative integer, the empty string, or a percentage |
| `pdb-min-available-not-percent.yaml` | `podDisruptionBudget.minAvailable: "half"` - neither an integer nor a `0-100%` string |
| `pdb-null.yaml` | `podDisruptionBudget: null` - a required top-level block |
| `rtc-native-null.yaml` | `rtc.native: null` - `native` is a required member of the `rtc` block |
| `rtc-security-context-removed.yaml` | `rtc.livekit.podSecurityContext: null` - both LiveKit security contexts are required, so nulling one cannot silently render an unhardened pod |
| `serviceaccount-name-invalid.yaml` | `serviceAccount.name: Bad_Name` - a non-empty name has to be a DNS-1123 subdomain |
| `serviceaccount-null.yaml` | `serviceAccount: null` - a required top-level block |

### Template-rejected fixtures - `charts/tuwunel/ci/invalid-render/`

Not every impossible value is a schema question. Rules that span two values belong to a template, and every fixture in this folder declares, in its first comment lines, the substring the refusal has to contain.

| Fixture | `# expect-error:` | Refused by |
|---|---|---|
| `backup-config-conflict.yaml` | `database_backup_path` | the configmap template - with backups enabled the chart renders `database_backup_path` from `backup.path`, and an explicit `config.global` key with a different value would silently override it |
| `backup-path-collision.yaml` | `backup.path` | the statefulset template - the backup volume is mounted at `backup.path`, and `/data` is already the chart-owned data volume |
| `backup-schedule-nonsense.yaml` | `backup.schedule` | the backup-crontabs template - the schema checks the five-field shape only; bounds, ranges and steps are validated where the crontab is written |
| `backup-scheduled-without-enabled.yaml` | `backup.enabled` | the statefulset template - the sidecar and its crontab volume are gated on `backup.scheduled`, but the ConfigMap they mount belongs to the backups-enabled render |
| `config-port-mismatch.yaml` | `config.global.port` | the statefulset template - it sets `TUWUNEL_PORT` from `service.port`, so an environment variable would win over the file and the server would listen on a port the values file does not name |
| `database-path-outside-data.yaml` | `database_path` | the statefulset template - a database path outside `/data` and outside every `extraVolumeMounts` mount would land on the read-only container layer |
| `extra-labels-managed-by.yaml` | `app.kubernetes.io/managed-by` | the labels helper - a second `managed-by` key would duplicate the label the chart renders on every object and pod template |
| `extra-labels-reserved.yaml` | `extraLabels` | the labels helper - a reserved key appended after the standard labels would appear twice, and selectors keep the chart's value while parsers keep the user's |
| `extra-volume-mount-collision.yaml` | `extraVolumeMounts` | the statefulset template - two mounts at the same path cannot coexist, here `/data` |
| `gateway-hostnames-rendered-too-many.yaml` | `16` | the gateway HTTPRoute template - `server_name` and the delegated domain join the schema-capped extra hostnames, so the union can exceed the 16 a Gateway exposure renders |
| `gateway-without-parentrefs.yaml` | `gateway.enabled needs gateway.parentRefs` | the gateway HTTPRoute template - the chart renders routes that attach to a Gateway you run, it never creates one |
| `host-with-scheme.yaml` | `must be a bare hostname` | the `tuwunel.host` helper - the host fields the chart renders (`server_name`, the delegated domain, `ingress.extraHosts`, `gateway.hostnames`) take a bare hostname, so a `://` in the value is refused rather than guessed away |
| `include-server-name-false-gateway.yaml` | `includeServerName=false leaves the HTTPRoute without a hostname` | the gateway HTTPRoute template - `includeServerName: false` with neither a delegated domain nor `gateway.hostnames` would leave an empty `hostnames` list, which Gateway API matches for every hostname the listener serves |
| `include-server-name-false-ingress.yaml` | `includeServerName=false leaves the Ingress without a hostname` | the ingress template - the apex rule is the only one unless the delegated domain or `ingress.extraHosts` supplies another, and an Ingress with no rules routes nothing |
| `ingress-without-class.yaml` | `ingress.class` | the ingress template - an absent class would silently mean the cluster's default ingress class |
| `metrics-without-rtc.yaml` | `metrics.serviceMonitor.enabled` | the ServiceMonitor template - it selects the LiveKit Service, which does not exist with `rtc.enabled: false` |
| `networkpolicy-hostnetwork.yaml` | `networkPolicy.enabled` | the NetworkPolicy template - a CNI policy does not govern hostNetwork pods, so it would look like a default-deny while every node port stayed reachable |
| `pdb-both-bounds.yaml` | `podDisruptionBudget.minAvailable` | the PodDisruptionBudget template - a PDB takes one bound, and `minAvailable: 1` with `maxUnavailable: 0` is contradictory |
| `pod-annotations-reserved.yaml` | `checksum/config` | the statefulset template - the chart's own rollout trigger, computed from the rendered configuration |
| `pod-labels-reserved.yaml` | `podLabels` | the podLabels helper - a reserved key merged after the standard pod labels would appear twice and break the selector superset |
| `rtc-credential-divergence.yaml` | `rtc.jwt.envFromSecret and rtc.livekit.envFromSecret` | the JWT Deployment - the two credential maps have to be the same mapping or every issued token is invalid |
| `rtc-credentials-missing.yaml` | `LIVEKIT_KEY` | the shared credential helper - RTC enabled with no `LIVEKIT_KEY`/`LIVEKIT_SECRET` anywhere |
| `rtc-domain-collides-with-homeserver.yaml` | `rtc.domain` | the gateway template - the RTC route and a homeserver route would claim the same hostname with different path sets |
| `rtc-jwt-port-conflict.yaml` | `LIVEKIT_JWT_PORT` | the JWT Deployment - the old port variable is deprecated but still read, and the chart refuses it because it derives `LIVEKIT_JWT_BIND` and the service refuses to start with both |
| `rtc-livekit-port-collision.yaml` | `rtc.livekit.config.port` | the livekit service template - the HTTP port and the RTC TCP port cannot be the same number |
| `rtc-livekit-port-empty.yaml` | `rtc.livekit.config.port` | the livekit service template - one value is the LiveKit container port, the Service port and the backend port of the RTC Ingress and the RTC HTTPRoute, and an empty one renders `port:`/`number:` (null) in all four |
| `rtc-media-route-without-pod-mode.yaml` | `networkMode=pod` | the udproute template - in hostNetwork mode the media ports are node ports no Service fronts |
| `rtc-native-without-secret.yaml` | `rtc.native.enabled needs LIVEKIT_KEY and LIVEKIT_SECRET` | the statefulset template - native minting reads the pair from `rtc.native.envFromSecret` (defaulting to `rtc.livekit.envFromSecret`) and fails a render that would leave the homeserver without the credentials |
| `rtc-pod-annotations-reserved.yaml` | `checksum/livekit-config` | the LiveKit Deployment - the chart's own rollout trigger, computed from the rendered LiveKit configuration |
| `rtc-pod-udp-range.yaml` | `rtc.livekit.config.rtc.udp_port` | the livekit service template - a Kubernetes Service cannot expose a UDP port range |
| `rtc-port-range-order.yaml` | `port_range` | the livekit service template - both halves are valid ports, but a reversed range binds no media ports |
| `rtc-tcp-udp-overlap.yaml` | `tcp_port` | the livekit service template - the RTC TCP port and the UDP media range cannot overlap |
| `server-name-ipv6.yaml` | `server_name` | the `tuwunel.host` helper - an IPv6 literal is a valid Matrix server name but not a Kubernetes host field |
| `server-name-well-known-only-gateway.yaml` | `serverNameWellKnownOnly=true needs config.global.well_known.server` | the gateway HTTPRoute template - the apex route carries the apex alone, so with no delegated domain to hand the rest of the paths to, narrowing it to `/.well-known/matrix` would leave every other path unroutable |
| `server-name-well-known-only-ingress.yaml` | `serverNameWellKnownOnly=true needs config.global.well_known.server` | the ingress template - the apex rule is the only rule there, so narrowing it to `/.well-known/matrix` would leave every other path unroutable |
| `well-known-server-with-scheme.yaml` | `config.global.well_known.server must be a bare host:port, not a URL` | the configmap template - the key is written into `config.toml` and served as `m.server`, so a URL is wrong however the release is exposed; the exposure templates refuse it only when they render it as a host field, and this fixture enables neither |
| `backup-path-inside-data.yaml` | `backup.path` | the statefulset path guard - `/data/db` is not the data mount itself but lies under it; the backup volume would shadow the database and would not survive losing `/data` |
| `backup-path-trailing-slash.yaml` | `backup.path` | the statefulset path guard - `"/data/"` normalizes to `/data`, so a trailing slash cannot hide the collision with the chart-owned data mount |
| `gateway-self-delegation-well-known-only.yaml` | `serverNameWellKnownOnly` | the gateway HTTPRoute template - `config.global.well_known.server` normalizes to `server_name`, so the catch-all would keep `/_matrix` on the only host and the narrowing would be a silent no-op; matches the Ingress refusal |
| `rtc-metrics-port-collision.yaml` | `metrics.serviceMonitor.port` | the livekit config helper - the metrics port equals `rtc.livekit.config.port`, so the LiveKit Service would declare two TCP ports with one number |
| `rtc-metrics-port-divergence.yaml` | `prometheus.port` | the livekit config helper - `rtc.livekit.config.prometheus.port` differs from `metrics.serviceMonitor.port`; the Service would expose one port while LiveKit listened on another |

### Adding a fixture

```bash
# a scenario: any combination of values the runtime job can start
# -> charts/tuwunel/ci/<name>-values.yaml

# a shape that must render but cannot be started (an existing claim, restore args)
# -> charts/tuwunel/ci/render-only/<name>-values.yaml

# a shape that values.schema.json must keep rejecting
# -> charts/tuwunel/ci/invalid/<name>.yaml

# a rule that spans two values, enforced by a template fail
# -> charts/tuwunel/ci/invalid-render/<name>.yaml, with the convention:
#
#   # expect-error: <substring the render must report>
```

The `# expect-error:` line is read with `sed -n 's/^# expect-error: //p'`, so it must start at column 1, and the job matches it with `grep -qF` against the combined render output - renaming a value inside a template's `fail` message therefore breaks the fixture loudly instead of silently. A `ci/invalid/` fixture may carry an informative `# expect-error:` comment with a dotted key (for example `serviceAccount.name`); the schema job ignores it and only requires the schema refusal. That dotted key is documentation - Helm prints a slash-separated path such as `/serviceAccount/name`.

Every check fails closed:

| Situation | Job result |
|---|---|
| A fixture in `ci/invalid-render/` carries no `# expect-error:` line | `::error file=<fixture>::<fixture> has no '# expect-error: <substring>' line naming the value the render must report` |
| Such a fixture renders instead of failing | `::error file=<fixture>::<fixture> rendered, but a template has to refuse it (<expected>)` |
| Such a fixture is refused by the schema instead of by a template | `::error file=<fixture>::<fixture> was rejected by values.schema.json, not by the template that owns the rule (<expected>)` |
| Such a fixture is refused, but the message does not contain the declared substring | `::error file=<fixture>::<fixture> was refused without naming '<expected>'` |
| A fixture in `ci/invalid/` renders successfully | `::error file=<fixture>::<fixture> was accepted, but it must be rejected by charts/tuwunel/values.schema.json` |
| A fixture in `ci/invalid/` fails for a reason that does not mention the schema | `::error file=<fixture>::<fixture> failed for an unexpected reason (not schema validation)` |
| All scenarios or render-only fixtures are deleted, renamed or moved out | `::error::no scenarios under charts/tuwunel/ci/ - this job would validate nothing`, or the same for `ci/render-only/` |
| All fixtures are deleted, renamed or moved out of `ci/invalid/` or `ci/invalid-render/` | `::error::no fixtures under charts/tuwunel/ci/invalid/ - this check would pass without validating anything` |

## Local validation

Run these from the repository root. Every one of them is also what CI runs.

| Command | Proves |
|---|---|
| `helm lint --strict charts/tuwunel --set server_name=matrix.ci.example` | template shape and value validation against `values.schema.json` for the defaults (`server_name` is required, so even the defaults render needs an explicit test value) |
| the scenario and render-only render loop | every supported shape still renders - scenarios and `ci/render-only/` alike |
| `helm template … \| kubeconform -strict -summary …` | rendered manifests are valid against a Kubernetes schema and every rendered kind has one (`Skipped: 0`) |
| the `ci/invalid/` loop | the schema still refuses these shapes |
| the `ci/invalid-render/` loop | the templates still refuse these combinations |
| the selector assertion (CI step `Selectors are immutable and select their own pods`) | no selector carries a label that moves with the chart version, and every workload's pod template carries what its selector asks for - on the defaults, every scenario and every render-only fixture |
| `python3 hack/docs-check.py` | relative documentation links resolve, heading anchors exist, and every `server_name:` YAML snippet still renders through the chart |
| `python3 hack/check-secrets.py` | no tracked YAML carries a plaintext Secret, and no tracked `*.sops.yaml` lacks `sops:` metadata |
| `hack/runtime-check.sh charts/tuwunel` | the real image starts per scenario, the rendered probe exits 0, the readiness URL answers 200, RTC pods start where rendered, and the backup plus restore drill works where the scenario enables backups |
| `hack/kind-check.sh charts/tuwunel` | the previous release installs and upgrades on a real API server, the headless to NodePort transition is refused, and a fresh NodePort release installs. It proves that refusal only: the `loadBalancerClass` guard is upgrade-only, and the kind fixtures set no class — the kind API server accepts a classed LoadBalancer, but no fixture uses one, so the class-transition branch is not exercised by this gate |
| the same lint and render loops with Helm 3.22.1 on `PATH` | the chart still renders on the oldest supported Helm line, as `lint-helm3` runs it |

```console
$ helm lint --strict charts/tuwunel --set server_name=matrix.ci.example
$ for f in charts/tuwunel/ci/*-values.yaml charts/tuwunel/ci/render-only/*.yaml; do helm template ci charts/tuwunel -f "$f" > /dev/null || exit 1; done
$ helm template ci charts/tuwunel --set server_name=matrix.ci.example | kubeconform -strict -summary -kubernetes-version 1.31.0
$ for f in charts/tuwunel/ci/invalid/*.yaml; do helm template ci charts/tuwunel -f "$f" > /dev/null && echo "unexpectedly accepted: $f"; done
$ for f in charts/tuwunel/ci/invalid-render/*.yaml; do helm template ci charts/tuwunel -f "$f" > /dev/null && echo "unexpectedly accepted: $f"; done
$ helm template ci charts/tuwunel --set server_name=matrix.ci.example > /tmp/render.yaml && python3 hack/selector-check.py /tmp/render.yaml
$ python3 hack/docs-check.py
$ python3 hack/check-secrets.py
$ hack/runtime-check.sh charts/tuwunel
$ hack/kind-check.sh charts/tuwunel
```

Read the output of the two negative loops: they only `echo "unexpectedly accepted: <file>"`, they do not exit non-zero. CI turns the same conditions into a red job. Failures look like this:

| Command | What a failure looks like |
|---|---|
| `helm lint --strict` | non-zero exit with the offending template path or schema violation |
| scenario and render-only render loop | `helm template` fails and the loop exits 1 |
| kubeconform | non-zero exit with per-resource errors; CI runs it on both pinned versions (`1.31.0` and `1.37.0`) and additionally asserts the summary reports exactly as many resources as the render has `kind:` lines and that it ends with `Skipped: 0` |
| the selector assertion | `::error::a selector breaks an upgrade - <fixture>: <object> selects on helm.sh/chart: …`, and the step exits 1; `hack/selector-check.py` exits 1 on the first render with a finding, and 2 when the render has no workload or no Service |
| docs check | `::error::<file>:<line>: …` for a missing relative link or anchor, or the failed `helm template` of a stale values snippet |
| secret check | `::error file=<path>::<field>: plaintext Secret stringData without sops metadata`, or `sops-suffixed file carries no sops metadata` |
| runtime check | `FAIL <values> <image> -> <assertion>` plus the container's last 30 log lines; the script exits 1 on the first failing scenario |
| kind check | `FAIL: <step> failed (exit <n>)` with the command; the cluster is deleted on the way out |

> **Warning:** `helm lint --strict` can exit 0 on values that `helm install`/`upgrade` refuse. The chart's cross-value guards surface as `level=INFO msg="funcMap fail"` during lint while the exit code stays 0, so verify those changes with `helm template` or `helm install --dry-run`, not with lint alone.

> **Note:** CI pins Helm 4.3.0 for `lint`, `schema`, `runtime`, `kind` and the release packaging, and Helm 3.22.1 for `lint-helm3`; a local Helm can be older, and lint output and template error text can differ between versions. The `env:` block is the reference for what each gate actually runs. The chart declares support for Helm 3.22.1 and newer.

> **Warning:** kubeconform ships no schema for `gateway.networking.k8s.io`, and `-strict` turns a missing schema into a failure, so a Gateway scenario needs the same extra schemas the workflow fetches - `httproute_v1.json`, `udproute_v1.json`, `tcproute_v1.json` from the pinned CRDs-catalog commit, passed as a second `-schema-location` next to `default`. The one-liner above renders the defaults, which carry no Gateway resources. `ci/render-only/rtc-metrics-values.yaml` is the other exception: its `monitoring.coreos.com` ServiceMonitor has no schema in the pinned set, so CI skips that fixture in the kubeconform loop while still linting it.

Other useful commands from the same list:

```console
$ helm template release-name charts/tuwunel --include-crds > output.yaml
$ helm dep up charts/tuwunel
$ helm install test-release charts/tuwunel --set server_name=test.example.com --dry-run
$ helm package charts/tuwunel
```

`helm dep up` is a no-op today (`Chart.yaml` declares no dependencies), `output` and `*.tgz` are gitignored, and `helm package` is how you confirm the `ci/` exclusion: the resulting `tuwunel-<version>.tgz` contains `.helmignore`, `Chart.yaml`, `LICENSE`, `icon.svg`, `README.md`, `values.yaml`, `values.schema.json` and `templates/*` only. The `lint` job reads the tarball back and fails if `LICENSE`, `icon.svg` or the `icon:` field is missing.

## The CI jobs

`.github/workflows/ci.yaml` is the release pipeline. It runs on every `pull_request`, on `push` to `main` and on a push of a `v<version>` tag; job ids double as status-check contexts, and the first five (`lint`, `lint-helm3`, `schema`, `runtime`, `kind`) are meant to be required on pull requests.

| Job | Name | Runs | Protects against |
|---|---|---|---|
| `lint` | Lint and validate manifests | `python3 hack/check-secrets.py`; `python3 hack/docs-check.py`; a fixture inventory; the pinned Gateway API and Kubernetes schemas, with the Kubernetes archive cached by schema commit and checksum; `helm lint --strict` for the defaults (`--set server_name=matrix.ci.example`), every scenario and every render-only fixture; `helm template` + `kubeconform -strict` for the **default values**, every scenario and every render-only fixture except `ci/render-only/rtc-metrics-values.yaml`, on each version in `KUBERNETES_VERSIONS`, asserting the resource count and `Skipped: 0`; `rtc-metrics-values.yaml` is rendered and linted but skipped by the kubeconform loop because `monitoring.coreos.com` has no schema in the pinned set; the render assertions `Service types render an applyable clusterIP`, `Rendered host lists carry no empty entries`, `The server_name host is rendered unless it is excluded`, `The apex serves only the well-known documents when it is narrowed` and `Selectors are immutable and select their own pods`; and a package read-back that `LICENSE`, `icon.svg` and the `icon:` field ship | docs rot and plaintext Secrets; a supported shape the schema now rejects; a non-applyable Service, an invalid host, an excluded apex or a moving selector; a changed kind with no schema; a package that lost its license or icon |
| `lint-helm3` | Helm 3 compatibility | Helm 3.22.1: `helm lint --strict` for the defaults (`--set server_name=matrix.ci.example`), renders every scenario and render-only fixture, and repeats both invalid loops with the same layer checks (schema vs template, `# expect-error:` substring) | a chart that only renders on Helm 4 - the release job packages with Helm 4, and a Helm 3 consumer would otherwise install a release it cannot render. kubeconform and the runtime gate stay on Helm 4 |
| `schema` | Value schema guardrails | every `ci/invalid/*.yaml` must be refused **by the schema**; every `ci/invalid-render/*.yaml` must be refused **by a template** and name the value in its `# expect-error:` line; every scenario must still render | a weakened `values.schema.json` or a dropped template guard |
| `runtime` | Runtime smoke test against the real image | checkout, the pinned Helm, then `hack/runtime-check.sh "$CHART_DIR"` (`timeout-minutes: 40`); only `ci/*-values.yaml` scenarios are started | a config value of the wrong TOML type, a readiness path that answers non-200, a LiveKit/JWT payload that no longer starts, and a backup or restore path that does not work - none of them visible to the shape-only jobs |
| `kind` | Apply and upgrade on a kind cluster | checkout, the pinned Helm and kind/kubectl (`helm/kind-action` with `install_only: true`), a GHCR login (warning-only so a fork can pull the public package anonymously), then `hack/kind-check.sh "$CHART_DIR"` (`timeout-minutes: 20`, `packages: read`); installs the previous release, upgrades it to the current tree, asserts the headless to NodePort transition is refused with the delete/recreate message, and installs a fresh NodePort release | a real API server rejecting the render, an upgrade path that only works on a clean install, and an immutable `clusterIP` transition that a single render cannot show; the fixtures disable persistence because kind has no default StorageClass |
| `release-tag` | Resolve the release tag | a `v<version>` tag push only; `hack/release.sh --check "$GITHUB_REF_NAME"` resolves `version`, `channel`, `section` and `tag` (the same script that cuts the tag, so the rules cannot drift), then the job refuses a tag that is not an ancestor of `origin/main` | a version that is neither `<major>.<minor>.<patch>` nor `<major>.<minor>.<patch>-rc.<n>`, a numeric component with a leading zero, a missing `## [<version>]` CHANGELOG section, and a tag not cut from `main` - each fails in seconds, before the expensive gates |
| `release` | Release chart | a `v<version>` tag push only, `needs: [release-tag, lint, lint-helm3, schema, runtime, kind]`, `concurrency: chart-release`, `permissions: contents: write`, `packages: write`, `id-token: write`, `attestations: write`; packages the tagged tree with `helm package --version` and reads it back; signs the `.tgz` keylessly with `cosign sign-blob` into a Sigstore bundle and attests its provenance; creates the GitHub release with `gh release create` and uploads the package plus bundle; runs `cr index --push`; pushes the same package to GHCR at `oci://ghcr.io/<owner>/charts` and signs the digest; records the released version on `main` | a package whose `Chart.yaml` lacks the tag's version; an unsigned or unattested release; a candidate that is born unflagged; a lost or misordered index entry; a private OCI artifact; a record commit that moves `main` backwards or races a concurrent merge |

An RTC scenario's rendered LiveKit and JWT Deployments are started by `runtime` too; a scenario whose render asks for online backups also has its backup sidecar and restore drill driven. See [The runtime check](#the-runtime-check).

Tool pins live in the workflow `env:` block - one pin per tool, no `@latest` anywhere; Dependabot rewrites the action `uses:` SHAs, Renovate watches the image tags and tool versions. Renovate's Helm 3 compatibility rule is a `packageRules` entry scoped by `matchCurrentValue: /^3\./` (the kubectl manager keeps its `v` prefix). Renovate has no CI job: validate config edits with `npx --yes --package renovate renovate-config-validator .github/renovate.json`.

| Pin | Value |
|---|---|
| `HELM_VERSION` | `4.3.0` |
| `HELM3_VERSION` | `3.22.1` |
| `KIND_VERSION` | `v0.33.0` |
| `KUBECTL_VERSION` | `v1.37.1` |
| `KUBECONFORM_VERSION` | `v0.8.0` |
| `KUBECONFORM_SHA256` | `9bc2bffbf71f261128533edaf912153948b7ff238f9a531ae6d34466ec287883` |
| `CRDS_CATALOG_SHA` | `ad3b08c5045129d7bb1eeffd8e61719b2c8dd1e2` |
| `HTTPROUTE_SCHEMA_SHA256` | `e5692e62edd9b8a14bd2527d0a732e174a649131aa4d47159737dc6527c59ca5` |
| `UDPROUTE_SCHEMA_SHA256` | `d624dc44db2eb4dfedcd02a137b7dd1ceabd11d9670335a90727b340b667e5d9` |
| `TCPROUTE_SCHEMA_SHA256` | `91b0188d2b7b0552c462e1fc7dd531b735013e8762d725fdc1e42e49e4bf4418` |
| `CHART_RELEASER_VERSION` | `v1.8.1` (the `cr` binary the action installs) |
| `KUBERNETES_SCHEMA_COMMIT` | `e62c03bd5a52fd34ff6ac28d083e2a300e0ae7c1` |
| `KUBERNETES_SCHEMA_SHA256` | `37999226422dc35c96c862ebdd2690bb66eb998eb0a6be4a586dc019574eca0b` |
| `KUBERNETES_VERSIONS` | `1.31.0 1.37.0` |
| `CHART_DIR` | `charts/tuwunel` |
| `actions/checkout` | `3d3c42e5aac5ba805825da76410c181273ba90b1` # v7.0.1 |
| `azure/setup-helm` | `2f5e7bc67f1f9972ab16657bb795f36d8f04de0e` # v5.1.0 |
| `helm/chart-releaser-action` | `92c6b97fa9f664492a2592e0d1d80bc6bf378957` # v1.9.0, used with `install_only: true` |
| `helm/kind-action` | `ea822c7bf1874f08e5a491df991c228edffc3376` # v1.15.2, `install_only: true` |
| `sigstore/cosign-installer` | `881c63bd87e38389154debd8331404ce7ca8a3ab` # v4.1.4, installing cosign v3.1.6 |
| `actions/cache` | `0057852bfaa89a56745cba8c7296529d2fc39830` # v4.3.0, caches the pinned Kubernetes schema archive |
| `actions/attest-build-provenance` | `4d101475d8b20a2381f78447822ac1eab6504dd8` # v4.2.2 |
| `aquasecurity/trivy-action` | `ed142fd0673e97e23eac54620cfb913e5ce36c25` # v0.36.0, in the scheduled `security.yaml` |

Bumping `KUBECONFORM_VERSION`, `CRDS_CATALOG_SHA`, `KUBERNETES_SCHEMA_COMMIT` or any schema checksum without updating its `sha256sum -c` partner fails the job before anything is validated; those pins travel together.

The Kubernetes schema tarball is cached with `actions/cache` under a key built from
`KUBERNETES_SCHEMA_COMMIT` and `KUBERNETES_SCHEMA_SHA256`, so a pin bump misses the cache. A
restore only saves the download: `sha256sum -c` runs on every run, hit or miss, and the job fails
before validating anything if the archive does not match the pinned checksum.

### Renovate pin pairs

Renovate proposes the version bumps, but it cannot compute a checksum; bumping one half of a pair
without the other fails the job at `sha256sum -c`. Every Renovate PR that touches these pins has to
update the partner by hand:

| Version pin | Hand-updated partner |
| --- | --- |
| `KUBECONFORM_VERSION` | `KUBECONFORM_SHA256` |
| `KUBERNETES_VERSIONS` | `KUBERNETES_SCHEMA_COMMIT` and `KUBERNETES_SCHEMA_SHA256` |
| `CRDS_CATALOG_SHA` | `HTTPROUTE_SCHEMA_SHA256`, `UDPROUTE_SCHEMA_SHA256` and `TCPROUTE_SCHEMA_SHA256` |

The Helm 3 pin is the one `allowedVersions` rule: it lives in `packageRules`, scoped by
`matchCurrentValue: /^3\./`, and keeps `helm/helm` below `4.0.0`. The kubectl manager keeps the `v`
prefix in its captured value. There is no Renovate CI job; validate a config edit by hand with

```console
$ npx --yes --package renovate renovate-config-validator .github/renovate.json
```

### Release gating

The five quality gates are ordered by `release-tag`: each of `lint`, `lint-helm3`, `schema`, `runtime` and `kind` declares `needs: [release-tag]` and `if: always() && (needs.release-tag.result == 'success' || needs.release-tag.result == 'skipped')`, so a tag with a bad shape fails in seconds and the gates never start, while a pull request or `main` push still runs them (the tag gate is skipped, the `always()` arm lets them through). The `release` job is gated four ways: it runs only on a tag push (`if: github.event_name == 'push' && startsWith(github.ref, 'refs/tags/')`), `needs: [release-tag, lint, lint-helm3, schema, runtime, kind]`, widens `permissions` (the workflow default is `contents: read`), and `concurrency: chart-release` serialises releases across refs - two tags pushed close together would otherwise race on the same branch. The workflow keeps its own group (`${{ github.workflow }}-${{ github.ref }}`, cancelling in progress only for pull requests).

> **Note:** There is deliberately no `paths:` filter on `pull_request`. A job skipped by a path filter never reports a status, so requiring it would block every merge that does not touch those paths - which is also why a docs-only pull request still runs all five quality gates and the tag-only jobs report their status as skipped.

## Security and supply-chain gates

| Gate | Where it runs | What it covers |
|---|---|---|
| Secret scan | `lint`, `python3 hack/check-secrets.py` | every **tracked** `.yaml`/`.yml` document: a `kind: Secret` with non-empty `stringData` and no top-level `sops:` mapping, and every `*.sops.yaml` without `sops:` metadata. `data:` (base64) is intentionally not a finding. Templates are stripped of `{{ ... }}` actions before parsing, so a literal Secret inside a template is still caught. `--path DIR` scans a tree locally and `--self-test` exercises the rules |
| Docs scan | `lint`, `python3 hack/docs-check.py` | relative links in `README.md`, `AGENTS.md`, `docs/*.md` and `charts/tuwunel/README.md`; heading anchors (GitHub slug rules); every fenced `yaml` block with a top-level `server_name:` rendered through the chart. External `http(s)` links are skipped unless `--check-external` is passed |
| Selector allowlist | `lint`, `python3 hack/selector-check.py <render> [label]` | no workload or Service selector carries `helm.sh/chart`, `app.kubernetes.io/version` or `app.kubernetes.io/managed-by`; both `matchLabels` and `matchExpressions[].key` are inspected (including a CronJob's `spec.jobTemplate.spec.selector` and a ReplicationController's map). Every workload's pod template carries the pairs its selector asks for, and every Service selector must be satisfied by a workload of its own `app.kubernetes.io/component`, so another component's pods cannot mask it. Exits 1 on the first finding, 2 on a render with no workload or Service; `--self-test` runs the synthetic verdicts |
| Kind gate | `kind`, `hack/kind-check.sh` | a real API server: previous release install and upgrade, the immutable headless to NodePort refusal, fresh NodePort install |
| Image scan | `.github/workflows/security.yaml`, Mondays 06:17 UTC and `workflow_dispatch` | the exact images pinned in `values.yaml` (tuwunel, `dibi/envsubst`, busybox, `lk-jwt-service`, `livekit-server`), failing on fixable CRITICAL/HIGH findings. Read-only: no SARIF upload |
| Dependency automation | Dependabot weekly (grouped `uses:` SHAs) plus Renovate (`custom.regex` for the image tags and tool versions) | action SHAs stay fresh; image tags and pinned tool versions get proposed bumps without a second hand-edited list. Renovate has no CI job: validate its config manually with `npx --yes --package renovate renovate-config-validator .github/renovate.json` |

The secret gate scans tracked files only. An ignored file such as `.tmp/*.sops.yaml` is invisible to it, and a plaintext Secret there is not caught by any pipeline - **the user must move it out of `.tmp` or encrypt it**; the gate is not a substitute for that action.

## Hardening defaults and the single-replica decision

The chart ships opt-in hardening objects; none changes the server's own behaviour, and the defaults are the safer side of each switch.

| Object | Default | What renders |
|---|---|---|
| ServiceAccount | `create: true`, `automountServiceAccountToken: false` | an identity with no RBAC and no API token; it points the StatefulSet, both RTC Deployments and the `helm test` pod at the account |
| PodDisruptionBudget | `enabled: false` | an opt-in PDB with one bound (`minAvailable` or `maxUnavailable`); both at once is a render failure |
| NetworkPolicy | `enabled: false` | opt-in raw ingress/egress rules; refused with `rtc.livekit.networkMode: hostNetwork`, because a CNI policy does not govern host-network pods |
| ServiceMonitor | `metrics.serviceMonitor.enabled: false` | opt-in LiveKit only; `metrics.serviceMonitor.port` drives the injected `prometheus.port` and the LiveKit `metrics` container/Service port, and enabling it rolls the RTC pod. The chart renders no homeserver metrics because tuwunel exposes no supported Prometheus endpoint |
| Image pull secrets / priority class | `[]` / `""` | carried on every pod spec the chart creates when set (the RTC Deployments have no priority class) |

The chart renders **no autoscaler**: no HPA and no VPA. Upstream tuwunel does not support horizontal scalability, so `replicas` is fixed at `1` on the StatefulSet and on both RTC Deployments, and two writers on one RocksDB directory risk quiet data corruption. **Single replica is the contract**, not a default to tune; the release notes warn about scaling the StatefulSet, and no value makes it multiply. High availability is out of scope for the same reason.

## The runtime check

`hack/runtime-check.sh` is the only gate that starts the real image. Per scenario it:

1. renders the fixture with `helm template` and parses the manifests (`python3` + PyYAML);
2. reads the `tuwunel` container (image, command, args, env, ports, probes), the init container that feeds the rendered `config.toml` through `envsubst`, and the `helm.sh/hook: test` pod;
3. runs that init container as rendered - same image, command, args and env, every `secretKeyRef` faked with a placeholder - so the config the server reads is produced by the chart's own mechanism;
4. starts the image with the rendered env, the substituted config mounted where the manifest reads it, and a tmpfs at the rendered database path;
5. asserts, in order: the container is still running, the *rendered* probe command exits 0, the rendered readiness URL answers 200 (an `https` URL keeps certificate verification unless `RUNTIME_CHECK_INSECURE=1` asks for a self-signed test endpoint);
6. when the render carries the LiveKit Deployment, drives the RTC pods the same way: runs their config init container (its image, command, args and env, credential refs faked with non-empty placeholders), refuses a substituted `livekit.yaml` that still contains a `${...}` placeholder or an empty key/secret, starts LiveKit and the JWT service as those Deployments describe - host networking for a `hostNetwork` pod, one published TCP port per rendered port otherwise - and requires both rendered readiness probes to answer 200;
7. for a config that asks for online backups (`database_backup_path` together with `admin_signal_execute`), drives the backup path the render describes: when the rendered schedule can fire inside a 90-second window it starts the *rendered* sidecar — the manifest's own image, command, args, user and capabilities, with the crontab ConfigMap projected into its spool — and lets `crond` fire the job on its own; a schedule that cannot (say `0 3 * * *`) falls back to running the crontab's command once in the server's PID namespace, and prints why. Either path has to leave a `meta/` entry under `backup.path`;
8. once that repository exists, runs the documented restore drill on it: the same rendered image, entrypoint, user, env and config, the backup volume read-write, and a *fresh* database path in place of the live tmpfs. The one-shot server has to exit 0 and log `Restored database backup`, then a normal server starts on the restored files and has to pass the rendered probe and readiness URL. A scenario without backups never enters this leg.

The rule that matters when you change a manifest: it reads images, env names, paths, probes and the
readiness URL out of the render. Four values are fixed in the script rather than read: the env names
`LIVEKIT_KEY`/`LIVEKIT_SECRET` whose rendered refs it fakes with non-empty placeholders, `/data/db`
as the fallback when the render names no database path, and `busybox:1.37` as the fallback image for
the crontab's manual signal. Everything else comes from the manifests. If the script needs to know
something the manifests do not say, that is a bug in the manifests. When the render stops naming
something, the script fails with an explicit message instead of guessing:

| Message | Cause |
|---|---|
| `the manifest names no config path (no *_CONFIG env var, no init container output)` | nothing in the render says where the server reads its config |
| `the helm test pod names no http URL to probe` | the `helm.sh/hook: test` pod no longer carries an http(s) URL |
| `cannot tell which config path the rendered init container writes (args: [...])` | the init container's args no longer name both TOML paths |

| Assertion | Failure message |
|---|---|
| container still running | `the container exited on its own (exit code <n>) instead of serving` |
| probe command and readiness URL | whichever deadline expires first: `the readiness path never answered 200 within 180s` while no 200 has been seen, otherwise `the rendered probe command never exited 0 within 180s` |
| backup sidecar start | the rendered sidecar could not be started from `<image>`, or its crontab could not be projected into the spool directory |
| backup signal (fallback path) | `the rendered crontab command (<cmd>) failed in the server's PID namespace` |
| backup repository | `no backup repository (meta/) appeared under <path> within 90s of` the path that was driven - the rendered sidecar's job, or the rendered crontab's signal |
| RTC config init | a substituted LiveKit config that still contains a `${...}` placeholder, or a key/secret the render left empty |
| RTC readiness | the rendered LiveKit or JWT probe never answered 200 within the ready budget |
| restore | the restore container did not exit 0, did not log `Restored database backup`, or the server started on the restored files did not pass the rendered probe and readiness URL |

```console
$ hack/runtime-check.sh charts/tuwunel
$ RUNTIME_CHECK_TIMEOUT=300 hack/runtime-check.sh charts/tuwunel
```

Usage is `hack/runtime-check.sh [chart-dir]`, defaulting to `charts/tuwunel`; `RUNTIME_CHECK_TIMEOUT` is the ready budget per fixture and defaults to 180 seconds. It needs a running Docker daemon (`docker`, `helm` and `python3` with `pyyaml` on `PATH`) and no cluster - this is the one gate that is local-reproducible through Docker alone, and in CI it runs as a single job with `timeout-minutes: 40`. Each missing prerequisite exits 2. It fails on the first failing scenario (exit 1) and prints the scenario, the image, the failed assertion and the server's last 30 log lines - plus, when the run started the backup sidecar or an RTC pod, that container's state and last log lines.

Every scenario gets a unique container name and scratch directory derived from `GITHUB_RUN_ID` or the shell PID, world-writable mounts (the pod's uid writes them), and a cleanup trap that removes the container on success, failure and interrupt. An empty scenario glob is a failure of the script itself:

```text
::error::no fixtures matched charts/tuwunel/ci/*-values.yaml - this job would pass without checking anything
```

> **Note:** The init image (`dibi/envsubst:1`, pinned by `initContainer.image`) is published for `linux/amd64` only, so on a non-amd64 daemon the script passes `--platform linux/amd64` to the init container and to nothing else; the tuwunel image is multi-arch and is left to the daemon. Overriding `initContainer.image` to a multi-arch or mirrored equivalent takes the same path.

## Releasing

A release is a tag push. Both tracks are cut from `main`, and nothing in the tree is bumped by hand:
the tag carries the version, the release job stamps it into the package, and the branch records it
afterwards.

| | stable track | release candidate track |
|---|---|---|
| version shape | `<major>.<minor>.<patch>` | `<major>.<minor>.<patch>-rc.<n>` |
| numeric components | `0` or a decimal without a leading zero (`1`, `10`, not `01`) | the same, in the version and in `rc.<n>` |
| tag | `v2.1.0` | `v2.1.0-rc.1` |
| CHANGELOG section | `## [2.1.0]` | `## [2.1.0]` - the version it is a candidate of |
| GitHub release | normal; marked "Latest" only when its version is >= the newest non-RC `v*` tag, otherwise `--latest=false` plus a `::warning::` backfill notice | `--prerelease --latest=false`, never "Latest" |

1. Write the section the release body comes from: `## [<version>]` in `CHANGELOG.md`, once per version and before the first tag of it. A candidate reuses the section of the version it is a candidate of, so `2.1.0-rc.1` publishes `## [2.1.0]`; the heading date is the day the section was opened.
2. Cut the tag with `hack/release.sh <version>` - the only thing that creates one. It refuses a version that is neither shape, a numeric component with a leading zero (`01` - `helm package --version` would refuse it, so the tag script does first), a missing CHANGELOG section (it runs `hack/release-notes.sh` as the check), a dirty working tree, a `HEAD` that is not the tip of `origin/main`, and a tag that already exists locally or on `origin`. The tag names the commit below the release job's own record commits, never the `chore(release): record <tag> [skip ci]` tip: a skip token makes GitHub create no run at all for a push, and a tag push is a push, so a tag on that tip would release nothing - 0 runs for the tag ref, no failure, no release, which is what tag `release-2.2.0` hit before it was re-cut one commit lower. The script prints `stepping past <sha> (<subject>)` for each record commit it walks back over, so the tag names the tree the release was cut from (which is also why a stable release of a candidate is identical to the candidate), and it refuses a commit whose skip token is there for any other reason (`[skip ci]`, `[ci skip]`, `[no ci]`, `[skip actions]`, `[actions skip]`, a `skip-checks:` trailer) rather than step over it, since that would leave its content out of the release. `hack/release.sh --check <version>` - the form the `release-tag` job runs - is unaffected: it validates only, printing the `version`, `channel`, `section` and `tag` it resolved, with no walk-back and no tag.
3. Pushing the tag starts the run. `release-tag` resolves it through the same script and refuses a tag that is not an ancestor of `origin/main`; all five quality gates (`lint`, `lint-helm3`, `schema`, `runtime`, `kind`) run and gate the release. On a pull request or `main` push the tag gate is skipped and those five still run; nothing is published.
4. The `release` job packages the tagged tree with `helm package --version` - the tag carries the version, and the tree still records the *previous* release because the recording commit lands only afterwards - then reads the package back to prove its `Chart.yaml` carries that version, and creates the GitHub release with `gh release create`: the body is the `## [<version>]` section from `hack/release-notes.sh "$VERSION" "$SECTION"`, the uploaded asset is the package this job built, and the track decides the flag - `--prerelease --latest=false` for a candidate; a stable release asks `hack/release-latest.sh`, which prints `--latest` when the version is >= the newest non-RC `v*` tag and `--latest=false` with a `::warning::` for a backfill, using `hack/semver-compare.py` for the precedence decision. The same computed flag is used for `gh release create` and for a `gh release edit` on a re-run, so a backfill cannot flip Latest back. The same `.tgz` is signed first: `cosign sign-blob --bundle <package>.sigstore.json` uses the workflow's OIDC identity (keyless Fulcio, no private key to store or rotate), `actions/attest-build-provenance` records its build provenance, and the bundle is uploaded next to the package as a release asset. The release has to be *born* with that flag: `cr` cannot create a pre-release, and a candidate that exists unflagged, even for the seconds between two steps, is one consumers see as stable. A re-run after a failed step finds the release and edits it (re-uploading the asset with `--clobber`), so the step is idempotent.
5. `cr index --release-name-template 'v{{ .Version }}' --push` rewrites `index.yaml` on the `gh-pages` branch (which holds `.nojekyll` and `index.yaml` only): it looks the release up by that tag, reads it and its asset back out of GitHub and writes the entry that points at `releases/download/<tag>/<package>`. `concurrency: chart-release` serialises releases, and `main` never moves backwards - a release cut from an older commit publishes and leaves the branch alone.
6. The packaged chart is pushed to GHCR as an OCI artifact (`helm push` to `oci://ghcr.io/<owner>/charts`, with `packages: write` on the job): the same `.tgz` the release asset came from, so `helm install oci://ghcr.io/arsolitt/charts/tuwunel --version <version>` works next to the repository index. The push output's manifest digest is parsed out, and `cosign sign` signs that immutable digest, so the OCI artifact carries the same keyless signature as the release asset. GHCR creates the package private on its first push; it is flipped public once (a repo setting, not a per-push concern).
7. The last step commits the released version to `main` as `chore(release): record <tag> [skip ci]`, writing `version` into `charts/tuwunel/Chart.yaml`. The decision to write is SemVer precedence, not the core version alone: `python3 hack/semver-compare.py <current> <released>` exits 0 when `current >= released`, and the step then warns and leaves `main` alone - so recording an RC over the stable line, or an older RC over a newer one, never happens (`2.2.4` beats `2.2.4-rc.2`, which beats `2.2.4-rc.1`). A push made with `GITHUB_TOKEN` starts no run by itself, and `[skip ci]` keeps the commit out of a pipeline if that ever changes - and it is why the tip a maintainer finds after a release is exactly the commit a tag must not name (step 2). If `main` moves between the checkout and the push, the commit is rebased onto `origin/main` and retried up to three times (never force-pushed); a conflict is reported instead of dropped.
8. Consumers pick the version up with `helm repo update`. A candidate is opt-in: an unqualified `helm install` keeps resolving the newest stable, and the candidate needs `helm search repo tuwunel/tuwunel --versions --devel` / `helm install … --version 2.1.0-rc.1`.

The release body is not the releaser's: `chart-releaser` carries no notes input (`cr upload` reads a notes file only from inside the packaged chart) and cannot create a pre-release at all, so the release itself is created with `gh release create` from what `hack/release-notes.sh` prints, and `cr` is left with the index. The version is never read out of the checkout either - `release-tag` resolves it from the tag, and the packaging step stamps it into the package.

`hack/release-notes.sh <version> [<section-version>]` prints the `## [<section-version>]` section of `CHANGELOG.md` (the second argument defaults to the first), from the heading up to (excluding) the next `## ` heading, plus a best-effort `**Full Changelog**: https://github.com/<repo>/compare/<previous-tag>...<tag>` line when the repository, the `v<version>` tag and a previous `v*` tag are all resolvable. The previous tag is track-aware: a candidate compares against whatever preceded it, a stable release against the previous *stable* one, so a stable body is the whole section rather than what changed since the last candidate. The tags of the earlier `release-*` and `tuwunel-*` conventions count too, so the first release under the `v` prefix compares against the newest tag of its own track in the newest of them. `hack/release.sh` runs the same script as its section check, so the rule that gates the tag is the rule the release job applies.

| Invocation | Result |
|---|---|
| `hack/release-notes.sh 2.0.0` | exit 0, the section plus the compare link on stdout - one argument means the section version is the released version |
| `hack/release-notes.sh 2.1.0-rc.1 2.1.0` | exit 0, the `## [2.1.0]` section - the form a candidate is published with, once that section exists |
| `hack/release-notes.sh 9.9.9` | exit 1, nothing on stdout, `no '## [9.9.9]' section in <...>/CHANGELOG.md: add it before releasing 9.9.9, the GitHub release body is taken from it` |
| `hack/release-notes.sh 2.1.0-rc.1 9.9.9` | exit 1, nothing on stdout, the same message naming `## [9.9.9]` as the missing section and `2.1.0-rc.1` as the version being released |
| `hack/release-notes.sh` (no argument) | exit 2, `usage: hack/release-notes.sh <version> [<section-version>]   (e.g. 2.0.0, or 2.1.0-rc.1 2.1.0 for a candidate)` |
| `CHANGELOG_FILE=<path> hack/release-notes.sh <version>` | reads that file instead of the repository changelog (the documented test hook); a missing file exits 1 with `no changelog file <path>: it holds the release body for <version>` |

The heading match is a literal prefix and requires a space or the end of the line after the closing bracket, so looking for `1.2.0` cannot pick up a `## [1.2.0-rc1]` heading above it. A heading written as `## [2.0.0]-something` matches nothing, so `hack/release.sh` refuses to create the tag and `release-tag` refuses it again in CI - a version whose section is missing cannot be published at all.

| Failure mode | What happens |
|---|---|
| No `## [<version>]` section for the tagged version | `hack/release.sh` refuses to cut the tag, and `release-tag` refuses the tag again in CI: the run fails before the gates and before anything is published - not after the release exists |
| A version of any other shape (`9.9`, `9.9.9-rc`, `9.9.9-rc.1.2`, `foo-9.9.9`) | `hack/release.sh` exits 2 without creating a tag; pushed anyway, the same check fails the run in `release-tag` |
| A numeric component with a leading zero (`2.01.0`, `2.2.4-rc.01`) | `hack/release.sh` exits 2 before a tag exists; pushed anyway, `release-tag` fails with the same shape check |
| Signing or attestation step fails | the release job fails before `gh release create`; a re-run signs the same package and retries the release, with no private key to restore |
| A tag that is not an ancestor of `origin/main` | `release-tag` fails the run in seconds; nothing is published |
| A tag cut at a commit that carries a workflow-skip token | GitHub creates no run for the tag ref at all - 0 runs, no failure, no release - so the tag has to be deleted and re-cut. `hack/release.sh` steps past the release job's own record commits (printing `stepping past <sha> (<subject>)`) and names the commit below them; a skip token that is there for any other reason is refused instead, with `<tag> would name <sha> (<subject>), which carries a workflow-skip token: GitHub creates no run for it, so the release would never happen`, since stepping over that commit would leave its content out of the release |
| A merge that only touches docs, CI or even the chart | nothing is published - a release needs a tag push, and there was none |
| A release candidate | supported: it publishes a GitHub pre-release (never "Latest") with the section of the version it is a candidate of, and consumers opt in with `--devel` / `--version` |
| A pin and its checksum updated separately | the job fails at `sha256sum -c` before validating anything |

> **Tip:** To see what is actually published, read `origin/gh-pages` (or the chart repository URL) rather than a local `gh-pages` branch - a checkout's local branch can lag the published `index.yaml`.

> **Note:** The recovery depends on whether anything was published. While the release was refused - a version of the wrong shape, a missing section, a tag that is not on `main`, a tag cut at a skip-token commit - nothing exists on the repository yet, so the tag can be deleted and re-pushed. Once the release exists the tag must not move: recover with `gh run rerun` (the release is edited rather than recreated, its asset is re-uploaded, and the index and the version record are retried), or, when the workflow itself is the defect, re-run the affected steps by hand.

## Adding or changing a value

Adding a value means touching three places:

| Place | What changes |
|---|---|
| `charts/tuwunel/values.yaml` | the value itself, with a comment and its default |
| `charts/tuwunel/values.schema.json` | the shape rule that keeps impossible values out |
| [`charts/tuwunel/README.md`](../charts/tuwunel/README.md) | the value tables (this file ships inside the packaged chart, so it is the reader's reference) |

Then decide the fixture:

| If the change | Put it |
|---|---|
| is a combination of values worth permanent coverage that the runtime job can start | a scenario in `charts/tuwunel/ci/<name>-values.yaml` |
| must render but cannot be started (an existing claim, restore arguments) | a fixture in `charts/tuwunel/ci/render-only/<name>-values.yaml` |
| has a shape that must be rejected | a fixture in `charts/tuwunel/ci/invalid/` |
| is a rule that spans two values and belongs to a template | a fixture in `charts/tuwunel/ci/invalid-render/` with the `# expect-error:` line |

The full procedure for a configuration key is: add it to `values.yaml` with a comment and default, reference it in a template, cover it in `values.schema.json`, update the chart README, then test with `helm template` (or add a scenario when the combination deserves permanent coverage).

Two packaging rules apply to everything under `ci/`:

- `charts/tuwunel/.helmignore` excludes `ci/`, so scenarios, render-only and negative fixtures never ship in the packaged chart. `helm package charts/tuwunel` is the check; the `lint` job also reads the tarball back for `LICENSE` and `icon.svg`.
- That file's last pattern (`ci/`) has no trailing newline. Add a newline before appending a pattern, or the new pattern merges into `ci/` and excludes the wrong path.

If a new value renders a kind that no earlier render produced, the `lint` job fails until that kind's schema is in the pinned set - a rendered resource kubeconform cannot find a schema for is a failure (`kubeconform skipped resources, so a kind has no schema (add it to the pinned set)`), never a silent pass. The Gateway API kinds are handled that way already; see [Configuring the server](./configuration.md) for the value-level reference and [How the chart renders a running server](./internals.md) for what the templates derive.

## Working in this repo

[`AGENTS.md`](../AGENTS.md) carries the conventions a change must follow.

| Area | Rule |
|---|---|
| Whitespace control | `{{-` trims before, `-}}` trims after; wrap optional resources in `{{- if .Values.x.enabled -}}` |
| Indentation | `nindent` for nested blocks, 4 spaces for labels under `labels:` |
| Naming | Templates `chartname.resourcetype` (e.g. `tuwunel.fullname`); component suffixes `-livekit`, `-jwt`, `-configmap`; helper templates live in `_helpers.tpl` with a doc comment |
| Labels | Every resource carries `{{- include "tuwunel.labels" . \| nindent 4 }}` plus `app.kubernetes.io/component: <component>` |
| Security contexts | Pod-level on every workload: `runAsNonRoot: true`, `runAsUser`/`runAsGroup`, `seccompProfile: RuntimeDefault` (LiveKit is the exception - only the seccomp profile); every container adds `readOnlyRootFilesystem: true`, `allowPrivilegeEscalation: false` and `capabilities.drop: [ALL]` |
| `values.yaml` style | `##` for section headers, `#` for inline comments, `enabled: false` for optional features |
| Env vars | three patterns: plain `{{- range $key, $val := .Values.env }}`, secret form `secretName/key` via `name: {{ (split "/" $val)._0 }}`, and raw sections via `{{- with .Values.envRaw }}{{- toYaml . \| nindent 12 }}{{- end }}` |
| Pins | Nothing uses `@latest`: the workflow `env:` block pins Helm 4.3.0 and 3.22.1, kind/kubectl, kubeconform (+ sha256), the Kubernetes schema commit (+ sha256) and versions, the Gateway CRDs-catalog commit (+ per-kind sha256), and the `cr` binary; `actions/cache` is pinned at `0057852bfaa89a56745cba8c7296529d2fc39830` (`v4.3.0`), and the schema tarball cache key includes the commit and checksum. Action `uses:` are commit SHAs with a version comment. Dependabot bumps the action SHAs; Renovate the image tags and tool versions, but every checksum partner is hand-updated. Renovate's config validator is run manually - there is no CI job for it |
| Version and tags | the tag carries the version: `hack/release.sh <version>` creates it, and the release job records it in `charts/tuwunel/Chart.yaml` on `main` afterwards; `appVersion` is updated in a pull request when the application version changes |
| Documentation | the repository's prose is English - `values.yaml` comments, `charts/tuwunel/README.md`, `CHANGELOG.md`, `ci/` fixture header comments - and every fixture header explains why the fixture exists |

The pull request template asks for what changed, how it was verified, and a six-item checklist: lint passes, every scenario renders, `hack/runtime-check.sh` passes, new or changed values are covered by `values.schema.json` and the chart README tables, nothing under `ci/invalid/` became acceptable to the schema, and `CHANGELOG.md` carries the section for the version the change ships in. CI additionally enforces the docs, secret, selector, Helm 3 and kind gates regardless of the checklist. `.github/CODEOWNERS` assigns every path to one owner; Dependabot opens weekly grouped action updates, and Renovate proposes the image-tag and tool-version bumps; its pin pairs and manual validator are covered in [Renovate pin pairs](#renovate-pin-pairs).

Related pages: [Upgrading](./upgrade.md) for what a published version change means to consumers, [Troubleshooting](./troubleshooting.md) for reading the render refusals and runtime failures, and [Installing the chart](./installation.md) for the consumer side of the published chart.
