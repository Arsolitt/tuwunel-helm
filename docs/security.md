# Secrets and hardening

> How secrets reach the server without landing in `values.yaml` or the ConfigMap, the security contexts each pod gets, and the hardening the chart leaves to you.

## Table of Contents

- [Secrets as environment variables](#secrets-as-environment-variables)
- [Secrets inside `config.toml`](#secrets-inside-configtoml)
- [Registration](#registration)
- [Client IP behind a proxy](#client-ip-behind-a-proxy)
- [Pod hardening](#pod-hardening)
- [Image pull secrets and scheduling](#image-pull-secrets-and-scheduling)
- [ServiceAccount, PDB, NetworkPolicy and metrics](#serviceaccount-pdb-networkpolicy-and-metrics)
- [What the chart does not protect](#what-the-chart-does-not-protect)
- [Checklist](#checklist)

---

## Secrets as environment variables

The chart exposes four environment-variable values, all listed below. Only `envFromSecret` is a
supported secret channel - it renders a `secretKeyRef`. `envRaw` is a raw `EnvVar` list, so it can
carry a `secretKeyRef` you write yourself, and `extraEnv` cannot reference a Secret at all. `env` and
`extraEnv` therefore take literal values only. The value-level reference is
[Configuring the server](./configuration.md), and
[chart README § Environment Variables](../charts/tuwunel/README.md#environment-variables) has the
full wording of each value.

| Value | Default | Shape | Which containers get it |
| --- | --- | --- | --- |
| `envFromSecret` | `{}` | `VARIABLE: secret-name/key` | init container **and** tuwunel container |
| `env` | `{}` | `VARIABLE: value` literals | init container **and** tuwunel container |
| `envRaw` | `[]` | raw `EnvVar` list, passed through with `toYaml` | init container **and** tuwunel container |
| `extraEnv` | `[]` | `- name:` / `- value:` pairs | tuwunel container only, appended last |

`envFromSecret` is the one to use for credentials. The chart splits the value on `/` and renders a
`secretKeyRef`:

```yaml
envFromSecret:
  REGISTRATION_TOKEN: tuwunel-secrets/REGISTRATION_TOKEN
```

```yaml
# rendered into the container spec
- name: REGISTRATION_TOKEN
  valueFrom:
    secretKeyRef:
      name: tuwunel-secrets
      key: REGISTRATION_TOKEN
```

`secretKeyRef` carries no namespace field, so the Secret has to live in the release namespace:

```console
$ kubectl create secret generic tuwunel-secrets \
    --from-literal=REGISTRATION_TOKEN=<token>
```

A reference without the key part is rejected before anything is applied. `values.schema.json`
requires `^[^/]+/[^/]+$` for every `envFromSecret` entry:

```text
Error: values don't meet the specifications of the schema(s) in the following chart(s):
tuwunel:
- at '/envFromSecret/LIVEKIT_KEY': 'livekit-secrets' does not match pattern '^[^/]+/[^/]+$'
```

`extraEnv` is checked too - both `name` and `value` are required, and no other property is allowed:

```text
Error: values don't meet the specifications of the schema(s) in the following chart(s):
tuwunel:
- at '/extraEnv/0': missing property 'value'
```

`extraEnv` cannot reference a Secret at all: its items are `{name, value}` only, with
`additionalProperties: false`, so there is no `valueFrom`. Use `envFromSecret` - or `envRaw`, which
is a raw `EnvVar` list and can carry a `secretKeyRef` you write yourself.

> **Warning:** The schema only validates the *shape* of an `envFromSecret` entry. A Secret name or
> key that does not exist still renders: `helm template` with `tuwunel-secrets/REGISTRATION_TOKEN`
> against a namespace without that Secret succeeds, and the failure surfaces at pod start - the repo
> does not document which form it takes.

The same channel exists per RTC workload as `rtc.jwt.envFromSecret` and `rtc.livekit.envFromSecret`
(both `{}` by default); see [Matrix RTC with LiveKit](./rtc.md) for the LiveKit key material.

## Secrets inside `config.toml`

`config` is written into the ConfigMap as a template. A `${VAR}` placeholder survives into the
rendered `config.toml`, and the `config-processor` init container (image `nginx:1.31-alpine-slim`) performs
the substitution at pod start:

```yaml
envFromSecret:
  EMERGENCY_PASSWORD: my-secret/emergency-password

config:
  global:
    emergency_password: "${EMERGENCY_PASSWORD}"
```

```console
# what the init container runs
envsubst < /tmp/config-template/config.toml > /tmp/config/config.toml
```

The ConfigMap holds the placeholder, not the secret, and the substituted file is written to the
`config` emptyDir mounted at `/tmp/config` in the tuwunel container. The variable itself is exported
on the init container from `envFromSecret` (or `env`/`envRaw`), so `envsubst` can expand it.

There is no fallback and no error for a variable the environment does not define: it expands to the
empty string, and the rendered value becomes empty.

> **Warning:** A missing or misnamed Secret is not loud for every key. For `registration_token`
> tuwunel v1.9.2 refuses to start with `Registration token was specified but is empty ("")` followed
> by `There was a problem with the 'registration_token' directive in your configuration` - a broken
> secret is loud rather than an open server. For other keys, such as an S3 credential, an empty
> value is the failure mode: the server starts with an empty credential.

Two details that follow from the same mechanism:

- Only `env`, `envRaw` and `envFromSecret` are exported for `envsubst`. The chart's own
  `TUWUNEL_*` variables and everything in `extraEnv` are absent from the init container, so a
  `${TUWUNEL_PORT}` placeholder renders as an empty string.
- `envsubst` rewrites only the two reference forms `$name` and `${name}`. Everything else is copied
  verbatim: a bare `$`, a digit reference such as `$1` and a `${1}`-shaped token all pass through
  unchanged, and `$$` is not an escape - the first `$` stays literal and the second starts a new
  reference, so `$$HOME` renders as `$/root`. Probed against the chart's pinned `nginx:1.31-alpine-slim`
  image; no test in this repo covers it, so treat it as a caution rather than a documented rule.

The LiveKit configuration goes through the same substitution step (its own `config-processor` reads
`livekit.yaml`); see [Matrix RTC with LiveKit](./rtc.md).

## Registration

Registration is closed by default and the chart ships no token:

```yaml
config:
  global:
    allow_registration: false
```

A registration attempt against a closed server is answered
`403 M_FORBIDDEN: Registration has been disabled.` Chart 2.0.0 removed the previously published
default token (`supa-dupa-secret-token`), so an install with registration enabled has to bring its
own - see [Upgrading](./upgrade.md).

Federation is off in the same way: the packaged `values.yaml` sets
`config.global.allow_federation: false`, so a fresh install neither registers new accounts nor talks
to other homeservers until you turn those on - registration needs `allow_registration: true` plus a
token or the explicit opt-in below, federation needs its own key - see
[Federation and delegation](./federation.md) for what turning it on involves.

| Key | Effect | Set by the chart |
| --- | --- | --- |
| `config.global.registration_token` | UIAA token (`m.login.registration_token`) | no (unset) |
| `config.global.registration_token_file` | one or more whitespace-separated tokens from a file on the pod | no (unset) |
| `config.global.registration_shared_secret` (+ `_file`) | Synapse-style `/_synapse/admin/v1/register`, HMAC-SHA1 authenticated; equivalent to an admin access token | no (unset) |
| `allow_registration: true` **and** `yes_i_am_very_very_sure_i_want_an_open_registration_server_prone_to_abuse: true` | open registration without a token | no |

The recommended flow keeps the token in a Secret and never in a values file:

```yaml
envFromSecret:
  REGISTRATION_TOKEN: tuwunel-secrets/REGISTRATION_TOKEN

config:
  global:
    allow_registration: true
    registration_token: "${REGISTRATION_TOKEN}"
```

```console
$ kubectl create secret generic tuwunel-secrets \
    --from-literal=REGISTRATION_TOKEN=<token>
$ helm upgrade my-release tuwunel/tuwunel -f values.yaml
```

Registration is the standard Matrix UIAA exchange: `POST /_matrix/client/v3/register` without a
token answers `401` with `{"flows":[{"stages":["m.login.registration_token"]}], "session": "..."}`,
and the same request with `"auth": {"type": "m.login.registration_token", "token": "..."}` creates
the account and returns an access token. Once the accounts you need exist, set
`allow_registration` back to `false` and upgrade again.

## Client IP behind a proxy

`config.global.ip_source` decides where tuwunel reads the client IP from (unset by default, which
means `connect_info`: the address of whoever opened the TCP connection). Rate limiting, invites and
moderation all read that address.

Behind an ingress every client looks like the proxy, so per-client abuse control silently degrades.
The fix is to set `ip_source` to the header your proxy actually sets, and to keep the in-cluster pod
CIDR in `ip_source_trusted_subnets`:

```yaml
config:
  global:
    ip_source: rightmost_x_forwarded_for
    ip_source_trusted_subnets:
      - 10.42.0.0/16
```

The accepted set is pinned by `values.schema.json`, so a typo fails the render instead of
mis-attributing every address:

| Accepted value |
| --- |
| `connect_info`, `rightmost_x_forwarded_for`, `rightmost_forwarded`, `x_real_ip` |
| `cf_connecting_ip`, `true_client_ip`, `fly_client_ip`, `cloudfront_viewer_address` |

```text
Error: values don't meet the specifications of the schema(s) in the following chart(s):
tuwunel:
- at '/config/global/ip_source': value must be one of 'connect_info', 'rightmost_x_forwarded_for', 'rightmost_forwarded', 'x_real_ip', 'cf_connecting_ip', 'true_client_ip', 'fly_client_ip', 'cloudfront_viewer_address'
```

`ip_source_trusted_subnets` (unset by default; an array of non-empty strings) bypasses `ip_source`
entirely for peers whose connection address is already trusted - probes and in-cluster calls then do
not depend on a header. The reverse side: any peer inside those subnets can forge the client IP
through headers, so only list networks you control end to end, and note the list is read at startup
(`Changing the list requires a restart.`).

> **Danger:** A header-based `ip_source` is only correct when the proxy sets that header on
> **every** request. On v1.9.2 a request that needs the client IP and arrives without the header is
> answered `500 M_UNKNOWN` / `Can't extract client IP from configured ip_source` (checked against
> `POST /_matrix/client/v3/register` and `/_matrix/client/v3/login`), while paths that do not need
> it still answer `200` - which hides the cause.

To see which value the server is running with:

```console
# the ConfigMap holds the unresolved template (key: config.toml, ${VAR} placeholders intact)
$ kubectl get configmap my-release-tuwunel-configmap -o yaml
# the server reads the substituted copy at /tmp/config/config.toml; -c tuwunel is required
# because backup.scheduled adds the backup sidecar to the same pod
$ kubectl logs -f statefulset/my-release-tuwunel -c tuwunel | grep ip_source
```

`ip_source` and `ip_source_trusted_subnets` are rendered inside the `[global]` table of that file;
the remaining core keys are in
[chart README § Client IP behind a proxy](../charts/tuwunel/README.md#client-ip-behind-a-proxy).
A header-based source logs the spoofing warning at startup
(`ip_source is set to RightmostXForwardedFor, a header-based source. Ensure a trusted reverse proxy
populates this header for every request; otherwise clients can spoof their IP address.`);
`connect_info` logs no such line.

## Pod hardening

Most workloads get a fixed pod-level identity plus fixed container-level restrictions. The
homeserver, RTC JWT and test-hook blocks have no values override; only the LiveKit pair is exposed
as `rtc.livekit.podSecurityContext` / `rtc.livekit.securityContext`.

| Workload (name) | Pod securityContext | Container securityContext | Pod Security admission | Writable paths |
| --- | --- | --- | --- | --- |
| tuwunel StatefulSet (`<fullname>`) | `runAsNonRoot: true`, `runAsUser: 2020`, `runAsGroup: 2020`, `fsGroup: 2020`, `fsGroupChangePolicy: OnRootMismatch`, `seccompProfile: RuntimeDefault` | `tuwunel`: `readOnlyRootFilesystem: true`, `allowPrivilegeEscalation: false`, `capabilities.drop: [ALL]`. `backup` (only with `backup.scheduled`): the same three, plus `runAsUser: 0`, `runAsGroup: 0`, `runAsNonRoot: false` and `capabilities.add: [SETGID, SETUID, KILL]` - see below | `restricted` with the chart's containers alone; `restricted` fails when `backup.scheduled` adds the root `backup` sidecar (the three added capabilities are all in the `baseline` default set, so it still passes `baseline`) | `/data` (PVC or emptyDir), `/tmp` and `/tmp/config` (emptyDir) |
| init container `config-processor` (same pod) | inherits the pod block above (`runAsNonRoot`, uid/gid 2020, `seccompProfile: RuntimeDefault`) | `readOnlyRootFilesystem: true`, `allowPrivilegeEscalation: false`, `capabilities.drop: [ALL]` | `restricted` passes: the pod-level identity and seccomp profile fill what the container block leaves implicit | `/tmp/config-template` (read-only ConfigMap), `/tmp/config`, `/tmp` |
| RTC JWT Deployment (`<fullname>-jwt`) | `runAsNonRoot: true`, `runAsUser: 1000`, `runAsGroup: 1000`, `seccompProfile: RuntimeDefault` | `jwt-service`: `readOnlyRootFilesystem: true`, `allowPrivilegeEscalation: false`, `capabilities.drop: [ALL]` | `restricted` | `/tmp` (emptyDir) |
| LiveKit Deployment (`<fullname>-livekit`) | `rtc.livekit.podSecurityContext`, default `runAsNonRoot: true`, `runAsUser: 1000`, `runAsGroup: 1000`, `seccompProfile: RuntimeDefault` | `rtc.livekit.securityContext`, default `readOnlyRootFilesystem: true`, `allowPrivilegeEscalation: false`, `capabilities.drop: [ALL]`, on both `config-processor` and `livekit` | `restricted` in `pod` mode; `baseline` and `restricted` fail with the default `hostNetwork: true` (a host-network pod is outside both levels) | `/tmp/config` and `/tmp` (emptyDir) |
| `helm test` pod (`<fullname>-test-connection`) | `runAsNonRoot: true`, `runAsUser: 65534`, `runAsGroup: 65534`, `seccompProfile: RuntimeDefault` | `wget`: `readOnlyRootFilesystem: true`, `allowPrivilegeEscalation: false`, `capabilities.drop: [ALL]` | `restricted` | none declared |

The emptyDir mounts exist because the root filesystem is read-only: `/tmp` and `/tmp/config` are
where the init container writes the substituted configuration and where the server and sidecar keep
scratch state. `/data` is the mount the database lives on.

The `config-processor` init container now carries its own container-level block instead of
inheriting nothing: `readOnlyRootFilesystem: true`, `allowPrivilegeEscalation: false` and
`capabilities.drop: [ALL]`. Together with the pod-level `runAsNonRoot`/uid 2020/`seccompProfile` that
is what makes the StatefulSet pass `restricted` without the backup sidecar.

> **Note:** The `backup` sidecar is the one privileged container the chart renders, and only under
> `backup.scheduled: true`. busybox `crond` runs a spool file as the user the file is *named* after
> — the chart names it `root` — so the job cannot start without `SETGID`/`SETUID`; signalling the
> server, which runs as uid 2020, needs `KILL`; and an OCI runtime grants capabilities to a root
> process only, so the container starts as root to hold them. Everything else about it is the same
> as the server container: `readOnlyRootFilesystem: true`, `allowPrivilegeEscalation: false`, all
> other capabilities dropped, no Secret and no writable mount — its only mount is the read-only
> crontab ConfigMap, and it never sees `data` or the backup volume. The reasoning in full is in
> [Backups and restore](./backups.md#the-scheduled-sidecar). It is why a `restricted` namespace and
> `backup.scheduled: true` are mutually exclusive.

The LiveKit contexts are values, not hardcoded: `rtc.livekit.podSecurityContext` and
`rtc.livekit.securityContext` default to the non-root, no-capability pair in the table. Overriding
them to bind a privileged port - LiveKit's own TURN wants 53/3478/5349 - necessarily makes the pod
fail `restricted`; the values schema accepts the extra fields, so the admission check is yours.

Two more pod-spec facts worth knowing:

- With the default `rtc.livekit.networkMode` (`hostNetwork`) the LiveKit pod runs
  `hostNetwork: true` with `dnsPolicy: ClusterFirstWithHostNet`, and its media ports are node ports.
  A `hostNetwork` pod cannot satisfy `baseline` or `restricted`, no matter how its user and
  capabilities are set; use `pod` mode when the namespace enforces either level. See
  [Matrix RTC with LiveKit](./rtc.md).
- When `backup.scheduled` is on, the pod sets `shareProcessNamespace: true` so the sidecar can
  signal the server by name (`pkill -USR2 -x tuwunel`). See [Backups and restore](./backups.md).

## Image pull secrets and scheduling

| Value | Default | Applied to |
| --- | --- | --- |
| `imagePullSecrets` | `[]` | every pod the chart creates: the tuwunel StatefulSet, both RTC Deployments and the `helm test` pod |
| `priorityClassName` | `""` | the tuwunel StatefulSet pod and the `helm test` pod (rendered when non-empty; the RTC Deployments have no priority class) |

```yaml
imagePullSecrets:
  - name: registry-credentials
priorityClassName: system-cluster-critical
```

The scope now matches the values comment: an install whose images come from a private registry
needs no node-level workaround and no `imagePullSecrets` on the namespace's default ServiceAccount.

Scheduling fields exist per workload - `nodeSelector`, `tolerations` and `affinity` on the
homeserver pod and, as the same top-level values, on the `helm test` pod, while the RTC workloads
carry their own under `rtc.jwt.*` / `rtc.livekit.*`. `priorityClassName` reaches the homeserver and
the test hook only. See
[chart README § Pod Configuration](../charts/tuwunel/README.md#pod-configuration).

## ServiceAccount, PDB, NetworkPolicy and metrics

These are opt-in hardening objects; none of them changes the server's own behaviour. The chart
renders no RBAC objects, no homeserver ServiceMonitor and no autoscaler - the reasons are below.

### ServiceAccount

| Value | Default | Effect |
| --- | --- | --- |
| `serviceAccount.create` | `true` | render a ServiceAccount named `serviceAccount.name`, or `<fullname>` when that is empty, and point the StatefulSet, both RTC Deployments and the `helm test` pod at it |
| `serviceAccount.name` | `""` | the account to create, or - with `create: false` - the existing account to attach. A non-empty name must be a DNS-1123 subdomain |
| `serviceAccount.automountServiceAccountToken` | `false` | rendered on the created ServiceAccount, so no pod gets an API token |

The ServiceAccount has no permissions because the chart renders no `Role`, `RoleBinding`,
`ClusterRole` or `ClusterRoleBinding`: it is an identity, not an authorization. The token is not
mounted by default, which removes the credential an attacker who lands in a pod would otherwise
inherit. `automountServiceAccountToken` is set on the created account only - with
`serviceAccount.create: false` and a non-empty `name`, the pods run as your account and the pod
template does not set the field, so that account's own `automountServiceAccountToken` decides.

The name has to be a DNS-1123 subdomain (at most 253 characters, lowercase labels, no
underscores), and the schema enforces it: `serviceAccount.name: Bad_Name` is refused before the
ServiceAccount is rendered, instead of the API server rejecting the object.

### PodDisruptionBudget

`podDisruptionBudget.enabled` (default `false`) renders a `policy/v1` PDB named `<fullname>` that
selects the homeserver pods (`app.kubernetes.io/component: tuwunel`). Each bound is a non-negative
integer, the empty string (unset), or a `0-100%` string; a negative integer, `"half"`, or a
percentage outside that range is a schema error before the template runs. Set exactly one of
`minAvailable` and `maxUnavailable`; setting both, or neither, fails the render:

```text
podDisruptionBudget.minAvailable (1) and podDisruptionBudget.maxUnavailable (0) are both set: set exactly one of the two bounds
podDisruptionBudget.minAvailable and podDisruptionBudget.maxUnavailable are both empty: set exactly one of the two bounds
```

The chart hardcodes `replicas: 1`, so `minAvailable: 1` makes every node drain and every voluntary
eviction wait for a replacement that cannot run beside the existing pod - the drain blocks instead
of the database being at risk. `maxUnavailable: 1` (or leaving the PDB disabled) is the realistic
choice for the single-writer StatefulSet — but `minAvailable` defaults to `1`, so clear it when you
switch to `maxUnavailable`: `--set podDisruptionBudget.minAvailable=null` deletes the key, and
`--set podDisruptionBudget.minAvailable=` or `""` in a values file sets the chart's empty-string
sentinel. Otherwise both bounds are set and the render refuses the release with the both-set
message above.

### NetworkPolicy

`networkPolicy.enabled` (default `false`) renders one `networking.k8s.io/v1` NetworkPolicy named
`<fullname>` selecting every pod of the release (`app.kubernetes.io/name` plus
`app.kubernetes.io/instance`, no component label, so the homeserver, both RTC pods and the test hook
are covered). Both directions are default-deny with an explicit allow list:

- **Ingress:** pods of the same release; plus whatever you put in `networkPolicy.ingress`.
- **Egress:** DNS to `kube-system` (UDP and TCP 53) and pods of the same release; plus
  `networkPolicy.egress`.

The lists are raw NetworkPolicy rule objects passed through `toYaml`, so selectors, ports and
`ipBlock`s are yours. Enforcement is the CNI's job: a CNI that ignores NetworkPolicy accepts this
object and leaves the traffic open. Two limitations are explicit:

- **hostNetwork is outside the policy.** A NetworkPolicy applies to pod networking, not the node's
  network namespace, so the default LiveKit `hostNetwork` pod would keep all host traffic. The
  render therefore refuses the combination:

  ```text
  networkPolicy.enabled cannot govern rtc.livekit.networkMode=hostNetwork: a CNI NetworkPolicy does not apply to hostNetwork pods, so the policy would look effective while all host traffic stayed open; set rtc.livekit.networkMode=pod or disable networkPolicy.enabled
  ```

- **External reachability still needs an allow rule.** Enabling the policy without an ingress entry
  for your Ingress controller's namespace/pods leaves the Service reachable only from inside the
  release; add the controller (or the namespace it runs in) to `networkPolicy.ingress`.

### LiveKit ServiceMonitor and missing homeserver metrics

`metrics.serviceMonitor.enabled` (default `false`) renders a Prometheus Operator `ServiceMonitor`
named `<fullname>-livekit`, selecting the LiveKit Service (`app.kubernetes.io/component: rtc-livekit`)
and scraping endpoint `metrics` at path `/metrics`, at `metrics.serviceMonitor.interval` (default
`30s`) with `scrapeTimeout` (default `10s`). `metrics.serviceMonitor.labels` are merged onto the
object for your Prometheus selector.

The chart owns the whole chain from one value. `metrics.serviceMonitor.port` (default `6789`) is
injected as `rtc.livekit.config.prometheus.port` in `livekit.yaml`, rendered as the LiveKit
container port named `metrics`, and exposed with that name on the `<fullname>-livekit` Service.
With the ServiceMonitor enabled, two contradictions fail closed instead of leaving a permanently down target:

- `rtc.livekit.config.prometheus.port` set to a different value than
  `metrics.serviceMonitor.port`;
- a metrics port equal to `rtc.livekit.config.port` or `rtc.livekit.config.rtc.tcp_port`.

Two preconditions also fail closed:

- the `monitoring.coreos.com` CRDs have to be installed;
- `rtc.enabled` has to be true, because there is no LiveKit Service otherwise:

  ```text
  metrics.serviceMonitor.enabled is true but rtc.enabled is false: there is no LiveKit Service to scrape; enable rtc or disable metrics.serviceMonitor.enabled
  ```

Enabling or disabling the ServiceMonitor changes `livekit.yaml` and the LiveKit pod template, so it
rolls the RTC pod. With `rtc.livekit.networkMode: hostNetwork` (the default) the listener binds on
the node's interfaces, so the metrics endpoint is reachable by anything that can address the node
IP, and a NetworkPolicy cannot restrict a hostNetwork pod. The payload is LiveKit operational
metrics, not credentials or a write path; use `networkMode: pod` when node-level exposure is not
acceptable. There is deliberately no homeserver ServiceMonitor or PodMonitor. tuwunel does
not expose a supported Prometheus metrics endpoint, so there is nothing for the chart to scrape;
the LiveKit ServiceMonitor is the only metrics object. For the same reason the chart renders no HPA: upstream
does not support horizontal scalability, `replicas` is fixed at `1` on all workloads, and nothing in
the chart makes two writers on one RocksDB directory safe.

## What the chart does not protect

- **Plaintext values.** `env` and `extraEnv` entries land in the pod spec as-is, literal values
  under `config` land in the ConfigMap as-is, and all three stay readable in the release's stored
  values (`helm get values my-release`). Only `envFromSecret` + `${VAR}` keeps material out of both.
- **The checksum annotation does not cover `extraEnv`.** It is built from the rendered ConfigMap and
  from `env`, `envRaw` and `envFromSecret` - rendering with and without an `extraEnv` entry produces
  the same annotation value. The README's "over the rendered configuration and the environment"
  wording is therefore wider than what the annotation hashes. An `extraEnv`-only edit still restarts
  the pod, because the entry lands in the pod template itself; the genuinely silent case is a Secret
  whose **contents** changed.
- **Secret rotation needs a rollout.** Because the annotation hashes the environment *references*
  and not the Secret data, rotating a token, an S3 key or the RTC secrets does not roll the pod, and
  the new value reaches the containers only on the next restart:

  ```console
  $ kubectl rollout restart statefulset/my-release-tuwunel
  ```

- **No RBAC.** The chart renders a ServiceAccount (no token mount) but no `Role`, `RoleBinding`,
  `ClusterRole` or `ClusterRoleBinding`, so the identity it creates has no permissions at all. If
  your own ServiceAccount points the pods at permissions, that grant is outside the chart.
- **No PodSecurity admission configuration.** The chart writes no namespace labels and no Pod
  Security fields, so enforcement is whatever the namespace already carries. The objects are now
  hardened for it: the StatefulSet (without the backup sidecar), the RTC JWT Deployment and the test
  pod pass `restricted`, and the LiveKit pod passes `restricted` in `pod` mode. Two exceptions
  remain: the default `hostNetwork` LiveKit pod cannot pass `baseline`/`restricted`, and
  `backup.scheduled: true` adds the root `backup` container with three added capabilities (both
  above).
- **Repository secret hygiene is manual.** The repository's tracked-secret gate
  (`hack/check-secrets.py`) looks at files git tracks, so a git-ignored `.tmp/*.sops.yaml` is
  outside it. Any such file must be encrypted with the repository's SOPS recipients or moved out of
  the tree; the gate cannot see the difference between an encrypted and a plaintext document it is
  never shown. This is a manual action, not a chart behaviour.
- **No exposure beyond the cluster by default.** The packaged Service is a headless `ClusterIP`
  (`clusterIP: "None"`), so the homeserver is reachable only in-cluster until you add an Ingress, a
  Gateway route or switch `service.type`; the container binds `service.port` (8080), never a
  privileged port.
- **Certificates.** The chart references an existing TLS Secret for the Ingress and RTC ingress
  (`ingress.tlsSecretName`, `rtc.ingress.tlsSecretName`) and passes `config.global.tls` through
  untouched; it creates and renews nothing. See [Exposing the homeserver with Ingress](./ingress.md).

## Checklist

- [ ] Credentials (registration token, S3 keys, `LIVEKIT_KEY`/`LIVEKIT_SECRET`,
      `emergency_password`) go through `envFromSecret` + a `${VAR}` placeholder - never a literal
      value in `values.yaml`.
- [ ] The Secret exists in the release namespace and its key names match the `secretKeyRef` keys.
- [ ] `allow_registration` is back to `false` once the accounts you need exist.
- [ ] `ip_source` matches the header your proxy sets, and `ip_source_trusted_subnets` is limited to
      the pod CIDR rather than a broad range.
- [ ] `imagePullSecrets` is set for private registries; it reaches every pod the chart creates.
- [ ] Decide on the opt-in hardening objects: `serviceAccount` (token mount off by default),
      `podDisruptionBudget` (one bound, and a single replica makes `minAvailable: 1` block drains),
      `networkPolicy` (default-deny plus your controller/DNS rules; refused with RTC `hostNetwork`)
      and `metrics.serviceMonitor` (LiveKit only, and needs `rtc.enabled`).
- [ ] Pod Security admission, if you use it, accepts the LiveKit pod - only in `pod` mode - and,
      with `backup.scheduled`, the root `backup` sidecar with its three capabilities; the other
      workloads pass `restricted`.
- [ ] You know that a rotated Secret needs a manual `kubectl rollout restart` (or a pod deletion) to
      take effect, while a `config`/`env` edit in the values file rolls the pod on its own, because
      `checksum/config` changes.
- [ ] TLS is terminated by something you manage, with the certificate Secret named by
      `ingress.tlsSecretName` ([Ingress](./ingress.md)) or `rtc.ingress.tlsSecretName`
      ([Matrix RTC with LiveKit](./rtc.md)).
