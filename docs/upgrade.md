# Upgrading

> How to move an existing release onto a newer chart version: the version numbers you are agreeing to, the values migrations for 2.0.0, the database migration window, and the checks that prove the result.

## Table of Contents

- [The version contract](#the-version-contract)
- [Before you upgrade](#before-you-upgrade)
- [Upgrading from 1.x to 2.0.0](#upgrading-from-1x-to-200)
- [Upgrading from 2.0.1 or older](#upgrading-from-201-or-older)
- [Immutable fields and retained claims](#immutable-fields-and-retained-claims)
- [Upgrading the image to tuwunel 2.1.0](#upgrading-the-image-to-tuwunel-210)
- [Upgrading to LiveKit v1.14](#upgrading-to-livekit-v114)
- [The database migration window](#the-database-migration-window)
- [Upgrade procedure](#upgrade-procedure)
- [After the upgrade](#after-the-upgrade)
- [Rolling back](#rolling-back)
- [Changes that publish nothing](#changes-that-publish-nothing)

---

## The version contract

`charts/tuwunel/Chart.yaml` carries three version numbers, and each one gates something different:

| Field | Value | What it decides |
| --- | --- | --- |
| `version` | written by the release job | The chart release. `hack/release.sh` cuts a `v<version>` tag, the release job packages that tag and records its version here afterwards, and the published index entry points at the release; the 2.1.0-2.2.0 releases keep the `release-<version>` tag, and the releases up to 2.0.2 the `tuwunel-<version>` tag the tooling of the time created. |
| `appVersion` | `v2.1.0` | Metadata only: the tuwunel release the defaults target. The image the pod runs comes from `image.tag` (default `v2.1.0`) — no template reads `appVersion`. |
| `kubeVersion` | `>=1.31.0-0` | Enforced by Helm before anything is rendered. A cluster below 1.31 cannot take the chart at all. `kubeVersion` was introduced by 2.0.0. |

The chart supports **Helm 3.22.1+ and Helm 4.3.0**. CI lints and renders the scenarios under Helm
3.22.1 as well as Helm 4.3.0 (the runtime job uses Helm 4). There is no `helmVersion` field in
`Chart.yaml` to enforce it — Helm cannot express a minimum client version there — so the contract
lives here and in CI. A renderer older than 3.22.1 may not implement the functions the templates use,
and its error text can differ from what this page quotes.

Separate from all three is the application floor: **the chart requires tuwunel v1.9.0 or newer**.
That release introduced the `TUWUNEL_*` environment prefix and `tuwunel --health-check`, and the chart
configures and probes the server through exactly those two things. An older image still renders and
starts, but it ignores the chart-managed environment variables and cannot answer the exec probe, so
the pod never becomes Ready. Nothing in `helm lint`, a schema check or a manifest diff catches this.

A packaged version comes from the chart repository, which the release job rewrites on every release:
it packages `charts/tuwunel` at the version the tag names and updates the `index.yaml` served from the
`gh-pages` branch.

```console
$ helm repo add tuwunel https://arsolitt.github.io/tuwunel-helm
$ helm repo update
$ helm search repo tuwunel/tuwunel -l
NAME           	CHART VERSION	APP VERSION	DESCRIPTION
tuwunel/tuwunel	2.0.0        	v1.9.2     	Helm chart for tuwunel - a Matrix homeserver ba...
tuwunel/tuwunel	1.2.0        	v1.5.1     	Helm chart for tuwunel - a Matrix homeserver ba...
tuwunel/tuwunel	1.1.0        	v1.5.1     	Helm chart for tuwunel - a Matrix homeserver ba...
tuwunel/tuwunel	1.0.3        	v1.5.1     	Helm chart for tuwunel - a Matrix homeserver ba...
tuwunel/tuwunel	1.0.2        	v1.5.1     	Helm chart for tuwunel - a Matrix homeserver ba...
tuwunel/tuwunel	1.0.1        	v1.5.0     	Helm chart for tuwunel - a Matrix homeserver ba...
tuwunel/tuwunel	1.0.0        	v1.5.0     	Helm chart for tuwunel - a Matrix homeserver ba...
```

Read the `APP VERSION` column, not just the chart version: an operator on chart 1.2.0 moving to 2.0.0
takes the application from tuwunel v1.5.1 to v1.9.2 in the same step, which is where the one-time
database migration below comes from. (The list above is what the repository served at the time of
writing; `helm search repo` is always the current answer.)

> **Note:** Read the published set from the chart repository URL — `helm repo update` then
> `helm search repo`, as in the commands above — never from a local checkout: a checkout's
> remote-tracking `origin/gh-pages` ref is only as fresh as your last fetch and can lag behind what
> the repository actually serves, so fetch before reading the branch at all.

The value reference for the version you are moving to ships inside the package, so read it from the
package rather than from a checkout:

```console
$ helm show readme tuwunel/tuwunel
```

That output is `charts/tuwunel/README.md`, including its
[chart README § Upgrading to 2.0.0](../charts/tuwunel/README.md#upgrading-to-200) section. For a
first install instead of an upgrade, see [Installing the chart](./installation.md).

## Before you upgrade

Work through these before you touch the release. Each one either prevents or explains the failures
that the rest of this page deals with.

1. **Take a backup.** The managed backup feature takes the whole database, not media; the chart's own
   backup surface is described in [Backups and restore](./backups.md) and
   [chart README § Backups and Recovery](../charts/tuwunel/README.md#backups-and-recovery). Upstream's
   migration documentation states the caution plainly: "Always back up your database before
   migrating." This repository does not itself instruct you to back up before an upgrade — the advice
   is upstream's, and the chart only provides the mechanism.
2. **Read the target version's notes.** For the 2.0.x line that is the chart README's own upgrade
   section (shipped in the package, readable with `helm show readme` as shown above) plus the release
   body. The repository changelog is [`../CHANGELOG.md`](../CHANGELOG.md).
3. **Check that the released version has a `## [<version>]` section in `CHANGELOG.md`.** The `release`
   job takes that section as the GitHub release body, and the release is refused *before* it is
   published when the section is missing: `hack/release.sh` will not cut the tag, and the
   `release-tag` job fails the run. The match is literal: `## [<version>]` must be followed by a space
   or the end of the line, so `## [2.0.0]-x` is invisible to the extractor while a `## [1.2.0-rc1]`
   heading above `## [1.2.0]` is not mistaken for it. If you are the maintainer, write the section
   before cutting the tag; a candidate publishes the section of the version it is a candidate of.
4. **Render your values against the target chart, client-side.** `values.schema.json` runs on every
   `helm lint`, `helm template` and install:

   ```console
   $ helm template my-release tuwunel/tuwunel -f values.yaml > /dev/null
   ```

   Exit 0 means the schema accepted the values and both cross-value template guards passed; anything
   else prints the refusal and nothing has touched the cluster. `helm lint` needs a local chart
   directory (it fails on a repo reference with `stat tuwunel/tuwunel/Chart.yaml: no such file or
   directory`), so pull the chart first if you want lint's full report:
   `helm pull tuwunel/tuwunel --untar`.
5. **Check the cluster against `kubeVersion`.** `>=1.31.0-0` is a hard gate applied before the render,
   and the failure looks like a chart error rather than an unsupported-cluster error.
6. **Audit the overrides that interact with the migration.** A pinned `image.tag` older than v1.9.0, a
   shortened `terminationGracePeriodSeconds`, or a reduced `probes.startup` budget are the three
   values that turn an upgrade into an incident.

> **Tip:** Helm 4 deprecates `helm template --validate` ("Flag --validate has been deprecated, use
> '--dry-run=server' instead"). The client-side render in step 4 catches the schema and cross-value
> refusals; add `--dry-run=server` when you also want the API server to validate the rendered objects.

> **Note:** A chart-only upgrade that renders the same pod template — a newer chart with the same
> values, no changed default images and no changed default configuration — no longer restarts the
> homeserver. `helm.sh/chart` is kept off every pod template, and the StatefulSet's `checksum/config`
> covers the rendered configuration and environment rather than chart metadata; LiveKit's rollout
> hash covers only the rendered `livekit.yaml`. `helm upgrade` updates the objects and leaves the
> pods running. Enabling or disabling `metrics.serviceMonitor` is the exception on the RTC side:
> it rewrites `livekit.yaml` (injecting `prometheus.port`) and the LiveKit pod template (the
> `metrics` container port and the config checksum), so the LiveKit pod rolls once. A chart release
> that changes a default image tag or configuration, or any values change that alters the pod
> template (`config.*`, `env*`, resources, probes, `args`), still rolls the affected workload. The first upgrade from chart 2.2.4 or earlier is the one-time exception:
> those pod templates carried `helm.sh/chart` (and LiveKit's checksum covered the ConfigMap's
> labels), so removing it replaces every workload once even with unchanged values.

> **Warning:** When a pod does need replacing, the homeserver runs as a single replica with no surge
> pod: the old pod is deleted before the new one is created. The installed notes say it directly —
> "Scaling the StatefulSet will probably cause failures and quiet data corruption." There is nothing
> to fail over to, so plan downtime for those changes rather than expecting a rolling upgrade.

## Upgrading from 1.x to 2.0.0

The 2.0.0 section of [`../CHANGELOG.md`](../CHANGELOG.md) is the authoritative list; this is it as a
checklist. Rows in the first table require an edit to your values file.

| Breaking change | Action required | Where it fails |
| --- | --- | --- |
| `env`, `envRaw` and `envFromSecret` live at the **top level**, not under `config.global` (moved in chart 1.0.1) | Move the three keys out of `config.global` to the top level of your values file | Silent: the render succeeds. `config.global` accepts additional properties, so the stray keys land in `config.toml` as an unknown `[global.env]` table (and an unknown `[[global.envRaw]]` array-of-tables) and the chart never sets them as environment variables — nothing fails, the variables simply do not exist |
| Chart-managed environment variables use the `TUWUNEL_` prefix; precedence upstream is `CONDUIT_` < `CONDUWUIT_` < `TUWUNEL_` | Delete legacy `CONDUIT_*`/`CONDUWUIT_*` variables. A leftover `CONDUWUIT_PORT` no longer decides the port — the chart renders `TUWUNEL_PORT` from `service.port` (verified against v1.9.2: the server logs `Listening on ["tcp:[::]:8080"]`, the chart's port) | Silent: the legacy variable loses without an error |
| `config.global.port` must equal `service.port` | Delete `config.global.port` from your values (the chart owns the listener) or set it to the same number as `service.port` | Template guard: `Error: execution error at (tuwunel/templates/tuwunnel/statefulset.yaml:24:4): config.global.port (8008) must equal service.port (8080): the chart sets TUWUNEL_PORT from service.port` |
| `config.global.server_name` must equal `server_name` | Delete `config.global.server_name` or align it with `server_name` | Template guard: `Error: execution error at (tuwunel/templates/tuwunnel/statefulset.yaml:28:4): config.global.server_name (other.example) must equal server_name (matrix.ci.example): the chart sets TUWUNEL_SERVER_NAME from server_name` |
| The published default `registration_token` (`supa-dupa-secret-token`) is gone, and registration is disabled by default (`config.global.allow_registration: false`) | Bring your own token or shared secret: an `envFromSecret` entry (`REGISTRATION_TOKEN: <secret-name>/<key-name>`) plus `registration_token: "${REGISTRATION_TOKEN}"` under `config.global`; see [Secrets and hardening](./security.md) | Closed: `POST https://<server_name>/_matrix/client/v3/register` answers `403 M_FORBIDDEN: Registration has been disabled.` Broken secret: the server refuses to start with `Registration token was specified but is empty ("")` and `There was a problem with the 'registration_token' directive in your configuration` |
| `config.global.blurhashing` and `config.global.antispam` were removed | Delete both keys | Quiet: v1.9.2 starts but logs `Config parameter "blurhashing" is unknown to tuwunel, ignoring.` on every start |
| `rtc.ingress.path` and `rtc.ingress.extraHosts` are rejected instead of ignored | Delete both keys; the RTC ingress always routes the JWT paths and `/` | Schema: `Error: values don't meet the specifications of the schema(s) in the following chart(s): tuwunel: - at '/rtc/ingress': additional properties 'path' not allowed` |
| Image bumps: tuwunel v1.9.2 (was v1.5.1), lk-jwt-service 0.10.0 (the chart's current pin; 1.x shipped `0.4.1`), LiveKit `v1.13.7` (was `v1.9.12`) | If you pin `image.tag`, raise it to v1.9.0 or newer. If RTC is enabled, review [Matrix RTC with LiveKit](./rtc.md): lk-jwt-service 0.10.0 has the `/get_token` contract, requires `LIVEKIT_FULL_ACCESS_HOMESERVERS` and deprecates `LIVEKIT_JWT_PORT` in favour of `LIVEKIT_JWT_BIND` (still read, but the chart refuses it next to the bind it derives; see [RTC images and native minting](#rtc-images-and-native-minting)) | Pinned old tag: the pod never becomes Ready. RTC: signalling breaks while the paths still answer |

The second table is behaviour and config shape you have to plan for or check rather than mechanically
edit.

| Change | What it means for the upgrade |
| --- | --- |
| `config.global.log` defaults to `info` (documented as part of the v1.9 config surface in 2.0.0) | The log level is a config key, not an environment variable — tuwunel has no `RUST_LOG` knob, so a `RUST_LOG` entry in `env` never controlled it. Set `config.global.log` to a named level (`trace`, `debug`, `info`, `warn`, `error`) or a tracing-subscriber directive list such as `info,tuwunel=debug`. Directive support is a relaxation of the earlier level-only rule: existing values keep working |
| Array-of-tables keys have to keep the list shape: `identity_provider` and `well_known.rtc_transports` written as a nested mapping render as a single TOML table and stop the server | Check those keys in your values file; the chart cannot catch this for you, because `config` is an unvalidated passthrough. v1.9.2 exits with `invalid type: found string "Authentik", expected struct IdentityProvider for key "global.identity_provider.brand"`. See [Tuwunel Configuration](../charts/tuwunel/README.md#tuwunel-configuration) |
| Every probe is now an exec probe running `tuwunel --health-check`; the readiness probe no longer uses `httpGet /_tuwunel/server_version` | With the defaults there is nothing to do, and the [Probes and database migrations](../charts/tuwunel/README.md#probes-and-database-migrations) budget is in place. Do not disable `probes.startup`: it is the only thing protecting the migration. If external monitoring scraped the old readiness path, point it at `/_tuwunel/server_version` or `/_matrix/client/versions` instead |
| The startup probe allows 30 minutes (10s x 180) and `terminationGracePeriodSeconds` defaults to 1800 | Keep both at least as long as your database needs to migrate; Kubernetes' own grace-period default of 30 seconds would SIGKILL the migration. See the next section |
| `Chart.yaml` declares `kubeVersion: '>=1.31.0-0'` | Clusters below 1.31 cannot take chart 2.0.0 at all — see step 5 above |
| Editing `config` or any `env`/`envRaw`/`envFromSecret` value now rolls the pod (`checksum/config` covers the rendered ConfigMap plus the environment) | Any edit that changes the rendered configuration or environment is a full server restart, and a restart is when the migration runs. Remember that rotating a Secret's *contents* does not roll the pod — only the reference is hashed |
| The CPU limit derives `TOKIO_WORKER_THREADS` and `TUWUNEL_ROCKSDB_PARALLELISM_THREADS` | On a node with many cores, upstream's `db_pool_max_workers` default of 2048 can exceed the pod's task limit and fail startup with `EAGAIN`; setting `config.global.db_pool_max_workers` to roughly the CPU limit (for example `64`) removes that failure mode |

If your values file predates 1.2.0 rather than 1.1.0, these older changes are still in your path:

| Carried over from 1.x | Action |
| --- | --- |
| `values.schema.json` exists since chart 1.1.0: unknown top-level keys and impossible values are rejected (a typo like `ingres:` no longer passes silently) | Expect render failures you did not see before; the error names the offending path |
| `service.port` defaults to `8080`, not `80`, since 1.0.2 | Drop stale port assumptions from values and probes |
| `config.global.address` defaults to `::` (one dual-stack socket) since 1.2.0 | On a pod network without a usable IPv6 stack set it to `0.0.0.0` |
| Quoted booleans in `config` are rejected since 1.2.0, and values files that still carry them have to be fixed before upgrading | The quoted form is refused by the schema at render time; if such a value reaches the server it exits with `invalid type: found string "false", expected a boolean for key "global.allow_federation"` |
| The readiness path changed from `/_matrix/federation/v1/version` to `/_tuwunel/server_version` in 1.2.0, and to the exec probe in 2.0.0 | Do not keep a federation path as a health check: it answers 403 as soon as federation is disabled, which is the chart default |

## Upgrading from 2.0.1 or older

Chart 2.0.2 changes what `spec.selector.matchLabels` of the StatefulSet and of the two RTC Deployments
is rendered from. Up to 2.0.1 the selector was the whole label set, which carries
`helm.sh/chart: tuwunel-<chart version>` - a value that moves on every chart release. A workload's
selector is **immutable**, so the first upgrade of a release created by 2.0.1 or older is refused by
the API server, naming all three objects when RTC is enabled:

```text
Error: UPGRADE FAILED: server-side apply failed for object <namespace>/<fullname>-jwt apps/v1, Kind=Deployment:
Deployment.apps "<fullname>-jwt" is invalid: spec.selector: Invalid value:
{"matchLabels":{"app.kubernetes.io/component":"rtc-jwt",…,"helm.sh/chart":"tuwunel-2.0.2"}}: field is immutable
```

From 2.0.2 the render reads the live objects and refuses the upgrade itself, printing the commands for
your release instead of leaving you with the API server error. The check fires only while a live
object still carries the old selector, so it disappears for good once the commands below have run.

### Run this once

```console
$ kubectl -n <namespace> delete statefulset <fullname> --cascade=orphan
$ kubectl -n <namespace> delete deployment <fullname>-jwt <fullname>-livekit    # only with rtc.enabled
```

then repeat the upgrade - `helm upgrade` as usual, `flux reconcile helmrelease <name> -n <namespace>`
for a Flux-managed release (a HelmRelease that failed on the API error converges on its own once the
objects are gone).

What the two commands do, measured on chart 2.0.2 against Kubernetes 1.35:

| Command | Effect |
| --- | --- |
| `delete statefulset <fullname> --cascade=orphan` | The homeserver pod is **not** restarted: `--cascade=orphan` leaves it running under the same name, and the StatefulSet the upgrade recreates adopts it - same pod UID, `restartCount` still 0, the database on the PersistentVolumeClaim is never touched |
| `delete deployment <fullname>-jwt <fullname>-livekit` | Their pods are deleted and recreated by the upgraded release: a couple of seconds without RTC media forwarding. Plain `delete` rather than `--cascade=orphan` is deliberate here - an orphaned Deployment pod has no controller left to clean it up and would keep running forever |
| Every other object | Untouched. PersistentVolumeClaims, ConfigMaps, Secrets, Services and the Ingress/HTTPRoute are not affected, and no stored data moves |

`helm upgrade --force` does not get past the refusal: the check runs at render time, before Helm
contacts the cluster. The two commands above are the shorter path anyway - they avoid the pod restart
a replacement of the StatefulSet would cost.

Whether it applies to your release, before you upgrade (prints the old selector for a release that
needs the migration, and the new one for a release that does not):

```console
$ kubectl -n <namespace> get statefulset <fullname> -o jsonpath='{.spec.selector.matchLabels}'
```

**Fresh installs are not affected**, and neither is any release created by 2.0.2 or later: their
selectors carry `app.kubernetes.io/name`, `app.kubernetes.io/instance` and the component only, and
they stay the same through every future chart release.

## Immutable fields and retained claims

Two object families can refuse an upgrade even though the values are valid, because the API server
cannot change them in place. Neither is fixed by retrying the same values; both need a deliberate
step first.

### Service: headless ↔ VIP

`service.type` is mutable on its own, but `service.clusterIP` is not. The chart's default is
headless (`type: ClusterIP`, `clusterIP: None`); `NodePort`/`LoadBalancer`, or an explicit VIP,
changes the `clusterIP` field. On a cluster-connected upgrade the chart reads the live Service and
fails the render with the delete/recreate command, rather than letting the API reject the release
halfway:

```text
Error: execution error at (...): service.type="NodePort"/service.clusterIP="None" cannot replace the live headless Service "my-release-tuwunel": a Service's clusterIP is immutable, so the Service must be deleted and recreated. Run:

  kubectl -n <namespace> delete service my-release-tuwunel
```

Run the printed command, then repeat `helm upgrade`. The replacement Service is not headless, so the
StatefulSet loses its stable per-pod DNS name (`<pod>.<fullname>.<namespace>.svc`); move anything
that used it to the Service address. The chart never deletes the Service for you.

`spec.loadBalancerClass` is immutable, too, but only while both the live and the rendered Service
are `LoadBalancer`s: adding it, changing it or removing it then is refused by the API server. The
same guard catches it first and prints the same delete/recreate command. Changing `service.type`
away from `LoadBalancer` - or to it from another type - is allowed by the API and is not guarded.
It is upgrade-only by nature - `lookup` returns nothing under `helm template`, and the kind
fixtures set no `loadBalancerClass`, so neither a render nor the kind job exercises the class
branch.

### PVC: access mode, storage class and size

`accessModes`, `storageClassName` and `volumeMode` are immutable on an existing
PersistentVolumeClaim. A values edit that changes `persistence.data.accessMode` or
`storageClass` (or the equivalent `backup.*` keys) fails at the API — with `--atomic` Helm rolls the
upgrade back, otherwise the release is left failed. Retrying the same values cannot succeed: revert
the value and re-run `helm upgrade` if the change was accidental, or replace the claim:

1. create a claim with the wanted class/mode and copy the data across (a volume snapshot or a
   separate pod mounting both claims);
2. point the release at it with `persistence.data.existingClaim` (or `backup.existingClaim`);
3. keep the old claim until the new one is verified, then delete it deliberately.

`size` is different: growth is allowed when the StorageClass permits volume expansion, and
`helm upgrade` with a larger `persistence.data.size`/`backup.size` patches the claim in place. A
**smaller** request is rejected by the API — the chart cannot shrink a claim, and a client-side
render does not catch it. Size shrink needs the same new-claim-and-copy path.

### Retention on upgrade and uninstall

`persistence.data.retain` and `backup.retain` default to `true` and put
`helm.sh/resource-policy: keep` on the claims the chart creates. During an upgrade that still renders
the claim this changes nothing — the PVC is kept and patched. It matters when the claim would
otherwise be removed: `helm uninstall`, `enabled: false`, switching to an `existingClaim`, or a
`fullnameOverride`/`nameOverride` that changes the claim name. Helm then leaves the old PVC behind
instead of deleting it, but it does **not** move the data: the new claim starts empty and the old
data stays on the orphaned claim.

The annotation is not a storage guarantee. The PersistentVolume's own
`persistentVolumeReclaimPolicy` decides what happens once the claim is deleted: `Delete` destroys
the volume, `Retain` keeps the PV. Verify both layers before relying on a claim surviving a rename
or uninstall; [Storage and media](./storage-and-media.md#claim-lifecycle-and-retention) has the
trigger table and the recovery steps.

## Upgrading the image to tuwunel 2.1.0

Chart 2.2.4 raises the default image from v1.9.4 to v2.1.0. It is a two-minor jump - 2.0 and 2.1 -
so the notes for both releases apply at once. The table is what an operator has to act on; upstream's
release notes remain the authority on the rest.

| Change | What it means for the upgrade |
| --- | --- |
| The SSO callback moved to `/_tuwunel/sso/callback/<client_id>` | With `callback_url` unset, the server derives the URL from `config.global.well_known.client` plus that path. Register it with the IdP **before** upgrading. Pinning the old `callback_url` keeps working through 2.x, with a startup warning; a reverse proxy also has to forward `/_tuwunel/`, and the chart's widened apex rule now carries that prefix too. |
| Access tokens in the query string are refused (MSC4127) | Clients, bridges and scripts must send `Authorization: Bearer …`; a request that carried `?access_token=` no longer authenticates. |
| Room policy servers are enabled by default and fail closed (MSC4284) | A room whose policy server cannot be reached refuses the action. Opt out with `config.global.rooms.policy_server.enable: false`; `fail_open: true` keeps the checks but lets an unreachable server through. |
| `/_matrix/client/v1/auth_issuer` is removed | Use `/_matrix/client/v1/auth_metadata`; anything that advertised or read the issuer endpoint has to move. |
| Config is organized into tables | Flat names still work through 2.x, and the chart keeps its legacy `address`/`port` contract, so a values file does not have to be rewritten for this jump. |
| The first start on a 1.x database rebuilds the thread activity index once | That runs before the server listens, inside the startup probe's 30-minute budget; raise `probes.startup.failureThreshold` on a large database ([The database migration window](#the-database-migration-window)). |
| `media.upload_min_free_space` defaults to 1 GiB | Uploads are refused while the data volume has less free space; set the key under `config.global` if that is not the behaviour you want. |
| RTC discovery endpoints require an access token | `/_matrix/client/unstable/org.matrix.msc4143/rtc/transports` answers 401 without `Authorization`. A health check on that path has to authenticate or move to `/_tuwunel/server_version`. |
| Release artifacts and build features are renamed | Only packaging outside the chart is affected; the chart's image reference and values are unchanged by it. |
| The database schema is version 17 in both 1.9.4 and 2.1.0 | No schema migration runs for this jump. A rollback is still a restore, not a downgrade ([Rolling back](#rolling-back)). |
| The apt repository moved | Affects non-container installs only; the chart runs the container image. |

### RTC images and native minting

The chart pins **lk-jwt-service 0.10.0**. That release carries the fix for
**GHSA-rq24-fh66-rq7x**, an advisory that affects the earlier 0.x line, and it changed two
environment settings:

- `LIVEKIT_JWT_PORT` is deprecated in favour of `LIVEKIT_JWT_BIND`, and still read by the service.
  The chart derives `LIVEKIT_JWT_BIND` itself (`:8080`) and refuses a render that also sets
  `LIVEKIT_JWT_PORT`: `lk-jwt-service` refuses to start with both, so remove the old name and keep
  the derived bind.
- `LIVEKIT_FULL_ACCESS_HOMESERVERS` no longer defaults to `*`; without it every token request fails.
  The chart derives it from `server_name`, so leave it unset unless you need a different set.

The JWT service and LiveKit read the same `LIVEKIT_KEY`/`LIVEKIT_SECRET` map, and the render refuses
two different maps — a migrated release must point `rtc.jwt.envFromSecret` and
`rtc.livekit.envFromSecret` at the same secret/keys.

Native token minting (`rtc.native.enabled`) is an alternative, not a migration: it drops
`lk-jwt-service` and has tuwunel mint LiveKit tokens itself (MSC4195). Compatibility with that
transport is client-dependent:

| Client | Native MSC4195 |
| --- | --- |
| Element Call 0.29 and newer | direct; reads the `m.livekit` focus |
| Element Call 0.28.1/0.28.2, Element X 26.11 | works through the compatibility transport the chart injects into `well_known` |
| Older clients | cannot use native minting; no media |

Keep `rtc.native.enabled: false` (the JWT service) if you still have older clients, and read
[Matrix RTC with LiveKit](./rtc.md#native-token-minting-rtcnativeenabled) before switching.

## Upgrading to LiveKit v1.14

Chart 2.3.1 defaults to `livekit/livekit-server:v1.14.1`. The chart's `livekit.yaml` keys are unchanged. If you run RTC, check custom clients, token issuers and webhook receivers against the [v1.14.0 security release](https://github.com/livekit/livekit/releases/tag/v1.14.0) and [v1.14.1 patch](https://github.com/livekit/livekit/releases/tag/v1.14.1).

| Integration | What to check |
| --- | --- |
| Signalling | `/rtc` returns HTTP 400 for `publish=<suffix>`. Issue a token for the intended identity instead. Current SDKs and the CLI do not send this parameter. |
| Data blobs | Storing a blob now requires the `canUpdateOwnMetadata` grant. Check tokens for clients that store blobs. |
| Agent workers | A room-bound token cannot register a worker even with `agent: true`. Use a separate worker token without a room restriction. `UpdateParticipant` can no longer set the `agent` grant. |
| Tracks | `AddTrack` rejects a source that does not match the track kind. Send a matching source or `UNKNOWN`. |
| WHIP | With the chart's `room.auto_create: false`, publishing to a missing room returns HTTP 404. Create the room first. Tokens with `roomCreate` still work as before. |
| Webhooks | Each delivery attempt times out after 10 seconds and LiveKit caps `Retry-After`. Acknowledge deliveries promptly and queue slow work. |
| Room counts | `NumParticipants` and `NumPublishers` now exclude hidden participants. Adjust any totals derived from `ListRooms` or webhooks. |
| Resource limits | The new `limit.*` and `turn.*` settings have high defaults. Review them if you need tighter limits. |

The default `initContainer.image` also changes to `nginx:1.31-alpine-slim`. Existing overrides still work, but arm64 nodes no longer need an override or mirror: the new image is multi-arch.

## The database migration window

The first start after a homeserver upgrade runs a **one-time blocking database migration before the
server listens**. `tuwunel --health-check` exits non-zero while the server is still migrating or
already unhealthy, so the pod reports `Running` with `0/1` Ready for the whole migration and
`kubectl describe pod` shows the startup probe failing.

Two settings exist so the migration can finish, and they are one mechanism split in two:

| Setting | Default | What it protects |
| --- | --- | --- |
| `probes.startup` | `enabled: true`, `periodSeconds: 10`, `failureThreshold: 180` (= 30 minutes) | The migration budget. The startup probe is the only probe counted until the server answers; the readiness probe stays out of the way so a slow first start is not read as a broken server |
| `probes.readiness` / `probes.liveness` | `enabled: true`, `periodSeconds: 10`, `failureThreshold: 3` | Take over once the server is up; not the probes that report a migration |
| `terminationGracePeriodSeconds` | `1800` | Bounds SIGTERM to SIGKILL on shutdown. A SIGKILL in the middle of the migration leaves the database half-migrated, not merely slow to start, which is why the default is 60x Kubernetes' own |

What interrupting it costs:

| Interruption | Cost |
| --- | --- |
| `kubectl delete pod --force`, an eviction, a node drain, an OOM kill, or a shortened `terminationGracePeriodSeconds` | The migration dies mid-flight; the database is left half-migrated rather than unchanged |
| The startup probe exhausting its 180 failures | The kubelet kills the container and the migration resumes from the last recorded step — a stop is honoured between steps, and every step that finished is recorded, so it does not start over. `terminationGracePeriodSeconds` bounds the SIGTERM-to-SIGKILL wait only; it does not extend the probe budget, so raise `probes.startup.periodSeconds` or `failureThreshold` if you know a database needs more than 30 minutes |

> **Warning:** The repository states the budget, not the recovery: nothing in it documents what to do
> if a migration legitimately exceeds the 30-minute startup budget, and there is no stated migration
> time limit or measurement guidance. Treat the budget as the line you must plan around, and keep the
> backup from [Before you upgrade](#before-you-upgrade) as the way out.

> **Note:** The 1.9.4 → 2.1.0 jump does not change the database schema version - it is 17 in both -
> so no schema migration runs. The first start still rebuilds the thread activity index once, which
> is a blocking pass before the server listens, and that is why the same startup budget applies.

> **Note:** The chart's `db_pool_max_workers` advice applies at exactly this moment, because the pool
> is opened during startup: on a many-core node set `config.global.db_pool_max_workers` to roughly the
> CPU limit to avoid a startup failure with `EAGAIN` that looks like a migration fault.

## Upgrade procedure

The chart ships no upgrade script, and the repository's only `helm upgrade` examples are the restore
recipe; this is the standard sequence in the order that matters.

1. **Back up** ([Backups and restore](./backups.md)). Nothing later in this list undoes a migration.
2. **See what the repository serves** and re-check the target version's notes:

   ```console
   $ helm repo update
   $ helm search repo tuwunel/tuwunel -l
   ```

3. **Pre-flight the render** with your own values, so a schema or cross-value refusal happens here
   instead of in the middle of the rollout:

   ```console
   $ helm template my-release tuwunel/tuwunel -f values.yaml > /dev/null
   ```

4. **Upgrade the release.** The release name and values file are the only inputs the chart needs:

   ```console
   $ helm upgrade my-release tuwunel/tuwunel -f values.yaml
   ```

   > **Tip:** If you add `--wait`, remember that Helm then waits for the pod to become Ready — which
   > happens only after the migration. A Helm timeout shorter than the migration budget reports a
   > failed release while the pod is still migrating; the pod itself is unaffected.

5. **Watch the init container first, then the server.** The init container (`config-processor`) only
   substitutes `${VAR}` placeholders into the config template:

   ```console
   $ kubectl get pods -l app.kubernetes.io/name=tuwunel -w
   $ kubectl logs -f my-release-tuwunel-0 -c config-processor
   $ kubectl logs -f statefulset/my-release-tuwunel
   ```

6. **Wait for Ready.** When the values change the pod template, the one replica is recreated; a
   chart-only bump leaves it running (the first upgrade from 2.2.4 or earlier is the one-time
   exception noted above). Readiness only arrives when the migration has finished and the server
   accepted its configuration:

   ```console
   $ kubectl rollout status statefulset/my-release-tuwunel --timeout=35m
   ```

7. **Run the chart's own smoke test.** The `helm test` hook proves the Service answers where the chart
   rendered it, from inside the cluster:

   ```console
   $ helm test my-release --logs
   ```

   The hook pod runs `wget -q --spider http://my-release-tuwunel.<namespace>.svc:8080/_tuwunel/server_version`
   (8080 is the default `service.port`) and exits non-zero on any non-2xx answer, so a failure is a
   real one. Its delete policy is `before-hook-creation,hook-succeeded`: a successful run removes
   the pod after Helm has collected the logs (`helm test --logs`), while a failed pod stays until
   the next hook creation, where `kubectl logs <fullname>-test-connection` works.

Lines worth recognising in the output:

| Line | Meaning |
| --- | --- |
| `Listening on ["tcp:[::]:8080"]` | The migration finished and the server bound its listener; the address comes from `config.global.address` and the port from `service.port` (the chart README records this line for v1.9.2) |
| `Config parameter "blurhashing" is unknown to tuwunel, ignoring.` | A removed key is still in your values; delete it (the same applies to `antispam`) |
| `Registration token was specified but is empty ("")` followed by `There was a problem with the 'registration_token' directive in your configuration` | An enabled registration token resolved to an empty string — the pod will not start. Fix the secret reference; this message is the loud failure, not an open server |
| `ip_source is set to RightmostXForwardedFor, a header-based source. Ensure a trusted reverse proxy populates this header for every request; otherwise clients can spoof their IP address.` | Only if you set `config.global.ip_source`; the warning is about proxy configuration, not about the upgrade |

> **Note:** The migration does announce itself in the log: `tuwunel_service::migrations` lines — the
> schema version, the injectivity scan — appear ahead of `Listening on [...]`, so a pod that keeps
> printing migration lines is working rather than hung, and a stop is honoured between steps with
> every finished step recorded, so a restarted migration resumes from the last recorded step rather
> than from the beginning. The pod's `0/1` Ready state and the failing startup probe are the other
> signal, not the only one: the server binds its listener only once the migration returns. See
> [Day-2 operations](./operations.md#the-migration-budget) for a reproduced log.

## After the upgrade

| Check | Command | What it proves |
| --- | --- | --- |
| The pod is Ready | `kubectl get pods -l app.kubernetes.io/name=tuwunel` | The readiness probe is the exec `tuwunel --health-check`: Ready means the running server accepted *this* configuration, not merely that a port is open |
| The Service answers on the rendered port | `helm test my-release --logs` | The in-cluster fetch of `/_tuwunel/server_version` succeeded against the Service the chart rendered |
| The version endpoint from outside | `curl https://<server_name>/_tuwunel/server_version` | Upstream's own health check for a deployment. The path needs no client IP, so it also answers while a header-based `ip_source` is misconfigured |
| The image actually running | `kubectl get pod -l app.kubernetes.io/name=tuwunel -o jsonpath='{.items[0].spec.containers[0].image}'` | The whole contract depends on a v1.9.0-or-newer image; this shows the tag in use rather than the one you meant to set |
| Registration state | `POST https://<server_name>/_matrix/client/v3/register` | `403 M_FORBIDDEN: Registration has been disabled.` is the expected answer while registration is closed; an enabled token flow answers `401` with `m.login.registration_token` and no token supplied |
| Probe and log noise | `kubectl logs statefulset/my-release-tuwunel` | Unknown-parameter warnings tell you a removed key survived the migration |
| Exposure | your existing Ingress or Gateway routes | The upgrade re-renders them from your values. Gateway API exposure is opt-in since 2.0.0 (`gateway.enabled` is `false` by default), so an Ingress install is not moved onto a Gateway by upgrading — see [Exposing the homeserver with Gateway API](./gateway-api.md) |
| RTC, if enabled | `curl -H "Authorization: Bearer <access_token>" https://<server_name>/_matrix/client/unstable/org.matrix.msc4143/rtc/transports` (the endpoint answers 401 anonymously), plus `kubectl logs -l app.kubernetes.io/component=rtc-jwt` for a JWT service or the homeserver log with `rtc.native.enabled` | An empty `rtc_transports` list means the transport configuration is missing from the rendered config, not that LiveKit is down |
| Backups, if enabled | `!admin server list-backups`, or an ad-hoc signal - `kubectl exec my-release-tuwunel-0 -c backup -- pkill -USR2 -x tuwunel` | The evidence is the server's `Created database backup...` line and the repository under the backup path; the sidecar's own log stays empty either way, because crond logs to a syslog the pod does not run - see [Backups and restore](./backups.md#the-scheduled-sidecar) |

## Rolling back

The repository contains no rollback or downgrade procedure: no `helm rollback` recipe, no downgrade
notes, and no statement that an older chart may be pointed at a database the new version has already
migrated. Upstream's position is the only guidance there is (tuwunel README, "Upgrading & Downgrading
Tuwunel"):

> We strive to make moving between versions of Tuwunel safe and easy. Downgrading Tuwunel is always
> safe but often prevented by a guard. An error will indicate the downgrade is not possible and a
> newer version which does not error must be sought.

Three consequences for an upgrade that has gone wrong:

- **A chart downgrade is not a data rollback.** Rolling the release back re-renders the earlier
  templates and image tag; it does not undo the schema migration the new server performed.
- **The two halves have to move together, one chart version excepted.** A chart *older than 1.2.0*
  probes `/_matrix/federation/v1/version` with `httpGet`, and that path answers
  `403 M_FORBIDDEN` as soon as federation is disabled — the chart default — so under that default it
  never reports Ready, whatever image runs beneath it. Under chart 2.0.0 the reverse holds with the
  two other values: an image older than v1.9.0 ignores the `TUWUNEL_*` environment and never answers
  the exec probe. A rollback to **chart 1.2.0** with the v1.9.2 image is the case that does work: it
  probes `/_tuwunel/server_version` and configures the server through the legacy `CONDUWUIT_*` names,
  which v1.9.2 still accepts (precedence `CONDUIT_` < `CONDUWUIT_` < `TUWUNEL_`). It still points at a
  database v1.9.2 has already migrated, which the first bullet governs.
- **The forward direction is the supported one.** When the guard refuses a downgrade, upstream's
  instruction is to seek a newer version that does not error rather than to force an older one.

If you need the previous state of the database, restore it instead of downgrading: the restore is a
forward operation driven through the release's `args`
(`--restore-backup`, `--maintenance`, `--execute`), and
[Backups and restore](./backups.md) has the procedure.

> **Warning:** A restore replaces the RocksDB files in `database_path`; anything written after the
> newest backup is gone, media is not part of the managed backup, and the restore must be taken back
> out of the release when it finishes. The container exits after `--execute` and the pod template sets
> no `restartPolicy` of its own, so leaving the restore `args` in place turns the one-shot restore into
> a restore loop on every pod restart — and the next unrelated `helm upgrade` re-asserts
> `replicas: 1` and can resurrect it.

## Changes that publish nothing

Only a pushed tag publishes. The release jobs run on a `v<version>` tag and nowhere else (`release-tag`
resolves it, `lint`, `schema` and `runtime` gate it, then `release` publishes), so a merge publishes
nothing - documentation, CI, and even a chart change - until a tag is cut with
`hack/release.sh <version>`. There is no unreleased version for the pipeline to find and no `version`
in `Chart.yaml` to bump: the tag names the version. Check what the repository actually serves before
assuming an upgrade is available:

```console
$ helm repo update
$ helm search repo tuwunel/tuwunel -l
```

A release candidate is invisible to that command, and that is deliberate: it is an ordinary Helm
pre-release, so an unqualified `helm install` keeps resolving the newest stable. Opt in explicitly:

```console
$ helm search repo tuwunel/tuwunel --versions --devel
$ helm install my-release tuwunel/tuwunel --version 2.1.0-rc.1
```

> **Note:** The CHANGELOG section is checked before the release is created, not after: `hack/release.sh`
> refuses to cut a tag whose `## [<version>]` section is missing, and the `release-tag` job checks the
> same rule again before the gates, so a version with no section fails without publishing anything.
> The release body is that section - a candidate publishes the section of the version it is a candidate
> of, so `2.1.0-rc.1` publishes `## [2.1.0]`.

See [Development and releases](./development.md) for the pipeline itself, and
[Day-2 operations](./operations.md) for the ongoing checks after the upgrade settles.
