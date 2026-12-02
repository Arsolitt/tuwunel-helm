# AGENTS.md

Guidelines for agentic coding agents working in this repository.

## Project Overview

Helm chart for deploying [Tuwunel](https://github.com/matrix-construct/tuwunel), a Matrix homeserver based on Conduit, with optional LiveKit RTC support for Element Call.

## Build/Lint/Test Commands

```bash
# Lint the defaults (server_name is required, so even the defaults need a value);
# values.schema.json is applied by every helm command
helm lint --strict charts/tuwunel --set server_name=matrix.ci.example

# Helm 3 compatibility: with Helm 3.22.1 first on PATH, repeat the lint and the
# render loops below. CI runs this as the `lint-helm3` job (kubeconform and the
# runtime gate stay on Helm 4.3.0)
helm lint --strict charts/tuwunel --set server_name=matrix.ci.example

# Every supported scenario and render-only fixture must render - these are the
# files CI validates. ci/*-values.yaml is also started by the runtime job;
# ci/render-only/*.yaml is never started.
for f in charts/tuwunel/ci/*-values.yaml charts/tuwunel/ci/render-only/*.yaml; do helm template ci charts/tuwunel -f "$f" > /dev/null || exit 1; done

# The schema must reject these
for f in charts/tuwunel/ci/invalid/*.yaml; do helm template ci charts/tuwunel -f "$f" > /dev/null && echo "accepted: $f"; done

# Only a template can reject these (values.schema.json says nothing about a rule
# that spans two values) - each fixture declares the value its refusal must name
for f in charts/tuwunel/ci/invalid-render/*.yaml; do helm template ci charts/tuwunel -f "$f" > /dev/null && echo "accepted: $f"; done

# Docs gate: relative links, heading anchors and server_name: values snippets
python3 hack/docs-check.py

# Secret gate: tracked plaintext Secrets and sops-suffixed files without metadata
python3 hack/check-secrets.py

# Selector gate: no moving label in a selector, and every pod template carries
# the pairs its selector asks for (exits 1 on a finding, 2 on an empty render)
helm template ci charts/tuwunel --set server_name=matrix.ci.example > /tmp/render.yaml
python3 hack/selector-check.py /tmp/render.yaml

# The runtime gate: renders every ci/*-values.yaml scenario and starts its image,
# runs the rendered RTC pods, drives the backup sidecar and the restore drill
# (needs docker with a running daemon; CI-only in the sense that it needs Docker)
hack/runtime-check.sh charts/tuwunel

# The kind gate: installs the previous release, upgrades it to this tree, proves
# the headless -> NodePort guard refuses the transition, installs a fresh
# NodePort release (needs docker, kind, kubectl and helm)
hack/kind-check.sh charts/tuwunel

# Template charts (render YAML)
helm template release-name charts/tuwunel --include-crds > output.yaml

# Validate against Kubernetes schemas (CI checks 1.31.0 and 1.37.0 with the
# pinned schema archive and the pinned Gateway API schemas)
helm template x charts/tuwunel --set server_name=matrix.ci.example | kubeconform -summary -strict -kubernetes-version=1.31.0

# Update dependencies
helm dep up charts/tuwunel

# Install locally (dry-run)
helm install test-release charts/tuwunel --set server_name=test.example.com --dry-run

# Package chart
helm package charts/tuwunel
```

## CI and Releases

`.github/workflows/ci.yaml` is the release pipeline; job ids double as status-check contexts.
`.github/workflows/security.yaml` is a separate scheduled, read-only image scan (see the image-scan
rule below) and never publishes.

- `lint` - `python3 hack/check-secrets.py` (tracked plaintext Secrets, sops-less `*.sops.yaml`) and
  `python3 hack/docs-check.py` (relative links, anchors, `server_name:` snippets), then a fixture
  inventory, the pinned Gateway API and Kubernetes schema downloads, `helm lint --strict` for the
  chart defaults (`--set server_name=matrix.ci.example`), every `charts/tuwunel/ci/*-values.yaml`
  scenario and every `ci/render-only/*.yaml` fixture, and `helm template` + `kubeconform -strict`
  for the **default values**, each scenario and each render-only fixture on the Kubernetes versions
  in `env.KUBERNETES_VERSIONS` (the defaults are what the release job packages as-is, so they are
  validated too; `ci/render-only/rtc-metrics-values.yaml` is the one render-only fixture skipped by
  kubeconform, because `monitoring.coreos.com` has no schema in the pinned set - it is still linted).
  The Kubernetes schema tarball is cached with `actions/cache` under a key of the schema commit and
  checksum, and `sha256sum -c` still runs on every run, hit or miss. kubeconform has no built-in
  schema for `gateway.networking.k8s.io`, and `-strict` turns a missing schema into a failure, so
  the job downloads the `HTTPRoute`/`UDPRoute`/`TCPRoute`
  JSON schemas from a pinned `datreeio/CRDs-catalog` commit, checksum-verifies them, passes their
  directory as a second `-schema-location` next to the pinned Kubernetes archive, and fails whenever
  the summary is not `Skipped: 0` or the resource count differs from the render. The job also
  carries the render assertions no schema can express: an applyable `clusterIP` per Service type,
  host lists without empty entries, the `server_name` include/exclude direction, the
  `serverNameWellKnownOnly` path split, and the selector check (`hack/selector-check.py`, below)
  over the defaults, every scenario and every render-only fixture. Finally it packages the chart and
  proves the `.tgz` carries `LICENSE`, `icon.svg` and a non-empty `icon:` field.
- `lint-helm3` - repeats the lint, scenario/render-only render and both invalid loops on Helm
  **3.22.1**, the oldest supported line. The releases are packaged with Helm 4, so a chart that only
  renders on 4 must fail here; kubeconform and the runtime gate deliberately stay on Helm 4.
- `schema` - asserts that `charts/tuwunel/ci/invalid/*.yaml` is still rejected **by the schema**
  (not by an unrelated template error), that `charts/tuwunel/ci/invalid-render/*.yaml` is
  rejected **by a template** for the value its `# expect-error:` line names, and that every
  supported scenario still renders.
- `runtime` - renders each `charts/tuwunel/ci/*-values.yaml` scenario and drives the real image
  with what that render says: it runs the scenario's own init container (`dibi/envsubst`) to
  produce the config.toml the server reads, starts the server with the rendered env, config and
  database path, then requires the rendered probe command (`tuwunel --health-check`) to exit 0
  and the readiness URL from the `helm.sh/hook: test` pod to answer 200. A rendered LiveKit
  Deployment gets its config init container, LiveKit pod and JWT service started and their probes
  answered. A config that turns on online backups additionally gets the rendered sidecar (when its
  schedule can fire inside the wait window) or the crontab's SIGUSR2 from a container sharing the
  server's PID namespace, has to produce a backup repository, and is then restored into a fresh
  database path that a second server has to boot and serve from. `hack/runtime-check.sh` hardcodes
  only four fallbacks - the `LIVEKIT_KEY`/`LIVEKIT_SECRET` credential names, `/data/db` when the
  render names no database path, and `busybox:1.37` for the crontab signal fallback - and otherwise
  takes every env name, path and probe from the render; it is the only job that can see a config
  value written with the wrong TOML type (`allow_federation = "false"` makes tuwunel exit 1 at
  startup) or a readiness path that answers 403 in the default federation-disabled configuration;
  the other jobs check
  manifest shape only and never read the rendered config file. `ci/render-only/` is not started.
- `kind` - `helm/kind-action` with `install_only: true` (the script owns the cluster lifetime and
  its name), a warning-only GHCR login, then `hack/kind-check.sh "$CHART_DIR"`: installs the
  previous release (`oci://ghcr.io/arsolitt/charts/tuwunel`, version `2.2.4`) with
  `ci/minimal-values.yaml`, upgrades it to the tree in the checkout packaged at `2.3.0`, asserts the
  headless to NodePort upgrade is **refused** with the delete/recreate message
  (`cannot replace the live headless Service`, `must be deleted and recreated`), and installs a
  fresh NodePort release from `ci/nodeport-values.yaml`. That is the only transition it proves:
  the `loadBalancerClass` immutability guard is upgrade-only (`lookup` is empty under
  `helm template`), and the kind fixtures set no `loadBalancerClass`, so neither the kind job nor a
  plain render exercises the class branch. Both fixtures disable persistence: kind ships no default StorageClass.
  `timeout-minutes: 20`, `packages: read`.
- `release-tag` - a `push` of a `v<version>` tag only, and it runs before the gates. It resolves the
  release with `hack/release.sh --check "$GITHUB_REF_NAME"` - the same script that cuts the tag, so
  the shape rules cannot drift - and refuses a tag that is not an ancestor of `origin/main`. A
  version is either `<major>.<minor>.<patch>` (stable) or `<major>.<minor>.<patch>-rc.<n>` (release
  candidate), with every numeric component `0` or a decimal without a leading zero; anything else,
  and a missing `## [<version>]` CHANGELOG section, fails here in seconds instead of after the
  expensive gates. It publishes `version`, `channel`, `section` and `tag` as job outputs.
- `release` - a `push` of a `v<version>` tag only,
  `needs: [release-tag, lint, lint-helm3, schema, runtime, kind]`, `concurrency: chart-release`,
  and wider permissions (`contents: write`, `packages: write`, `id-token: write`,
  `attestations: write`). It packages the tagged tree itself with `helm package --version`
  (the tag carries the version; the tree still records the previous release), reads the package back
  to prove its `Chart.yaml` carries that version, signs it **keylessly** with
  `cosign sign-blob --bundle <package>.sigstore.json` (OIDC Fulcio identity, no private key),
  attests its build provenance with `actions/attest-build-provenance`, then creates the GitHub
  release with `gh release create`: the body is the `## [<version>]` section from
  `hack/release-notes.sh "$VERSION" "$SECTION"`, the package plus its Sigstore bundle are the
  uploaded assets, and the track is the flag - `--prerelease --latest=false` for a candidate; a
  stable release asks `hack/release-latest.sh`, which prints `--latest` when the version is at
  least the newest non-RC `v*` tag and `--latest=false` with a `::warning::` for a backfill (the
  precedence decision is `hack/semver-compare.py`); the same computed flag is passed to
  `gh release create` and to a `gh release edit` re-run. A pre-release has to be born one: `cr`
  cannot create it, and an unflagged candidate is one consumers see as stable. Then `cr index` - given
  `--release-name-template 'v{{ .Version }}'`, because that template is the tag it looks the
  release up by - `--push` rewrites `index.yaml` on `gh-pages`; the pinned `cr` comes from
  `helm/chart-releaser-action` (SHA pinned, `# v1.9.0`) with `install_only: true`, because the
  action's own release path packages "charts changed since the previous tag", which is not the
  contract. The same `.tgz` is pushed to GHCR
  (`oci://ghcr.io/<owner-lowercase>/charts/<chart>`), and the push digest is signed with
  `cosign sign`, so the OCI artifact carries the same keyless signature. Finally it commits
  `chore(release): record <tag> [skip ci]` to `main`, recording the released `version`. Nothing is
  published without a tag push: a merge publishes nothing.

Rules that keep this honest:

- Tool pins live in the workflow `env:` block: Helm `4.3.0` (`lint`, `schema`, `runtime`, `kind`,
  release) and `3.22.1` (`lint-helm3`), kind `v0.33.0`, kubectl `v1.37.1`, kubeconform `v0.8.0`
  plus its sha256, `KUBERNETES_SCHEMA_COMMIT` plus `KUBERNETES_SCHEMA_SHA256`, the pinned
  `datreeio/CRDs-catalog` commit with `HTTPROUTE_SCHEMA_SHA256`/`UDPROUTE_SCHEMA_SHA256`/
  `TCPROUTE_SCHEMA_SHA256`, the Kubernetes versions, and `CHART_RELEASER_VERSION` (`v1.8.1`, the
  `cr` binary). `actions/cache` is pinned at `0057852bfaa89a56745cba8c7296529d2fc39830` (`v4.3.0`).
  Action `uses:` are commit SHAs with a version comment. Nothing uses `@latest`; Dependabot bumps
  the actions, Renovate the image tags and tool versions. Renovate's Helm 3 rule is a `packageRules`
  entry scoped by `matchCurrentValue: /^3\./` (the kubectl manager keeps its `v` prefix), and its
  config validator is run manually - there is no CI job:
  `npx --yes --package renovate renovate-config-validator .github/renovate.json`.

  Renovate cannot compute a checksum, so its bump PRs pair a version with a hand-updated partner:
  `KUBECONFORM_VERSION` ↔ `KUBECONFORM_SHA256`; `KUBERNETES_VERSIONS` ↔
  `KUBERNETES_SCHEMA_COMMIT` and `KUBERNETES_SCHEMA_SHA256`; `CRDS_CATALOG_SHA` ↔
  `HTTPROUTE_SCHEMA_SHA256`, `UDPROUTE_SCHEMA_SHA256` and `TCPROUTE_SCHEMA_SHA256`. The
  `sha256sum -c` steps are the gate.
- Four fixture categories, one meaning each: `charts/tuwunel/ci/*-values.yaml` must render **and**
  have its image started (22 fixtures), `ci/render-only/*.yaml` must render but is never started
  (9), `ci/invalid/*.yaml` must be rejected by `values.schema.json` (42), and
  `ci/invalid-render/*.yaml` must be rejected by a template `fail`, naming the value in its
  `# expect-error:` line (41). `lint`/`lint-helm3` cover the positive categories, `runtime` starts
  only `ci/*-values.yaml`, and a fixture in the wrong folder makes the job that owns it fail, not
  pass.
- The chart defaults are a supported configuration, so `lint` renders and validates them next to
  the fixtures - the release job packages the tagged tree as-is, so the defaults are what users get.
- A release is a pushed tag of one of two shapes - `v<major>.<minor>.<patch>` (stable) or
  `v<major>.<minor>.<patch>-rc.<n>` (release candidate), every numeric component without a leading
  zero - and `hack/release.sh <version>` is the only thing that creates one. Releases before the
  `v` convention carry `release-*` tags (2.1.0 through 2.2.0, candidates included); releases up to
  2.0.2 carry `tuwunel-*` tags. Nothing in the tree is bumped to publish: the version is stamped
  into the package with `helm package --version` and recorded on `main` afterwards in a
  `chore(release): record <tag> [skip ci]` commit.
- Every gate waits on `release-tag` (`needs: [release-tag]` plus the `always()`/`skipped` arm), and
  `release` needs all six jobs (`release-tag`, `lint`, `lint-helm3`, `schema`, `runtime`, `kind`).
  A tag with a bad shape fails in seconds and the gates never start; a PR or `main` push runs the
  five quality gates with the tag job skipped. No tag push means no publish.
- The record step compares SemVer precedence with `python3 hack/semver-compare.py <current>
  <released>`: `current >= released` leaves `main` alone (so an RC never overwrites the stable line,
  and an older RC never overwrites a newer one), and a concurrent move of `main` is rebased onto
  `origin/main` and retried up to three times, never force-pushed.
- The tag names the commit below the release job's own record commits, never the record commit: a
  `chore(release): record <tag> [skip ci]` tip carries a skip token, and GitHub creates no run at
  all for a push whose head commit carries one - a tag cut there releases nothing, silently.
  `hack/release.sh` prints `stepping past <sha> (<subject>)` as it walks back to the commit the
  release was cut from, and refuses, exit 1, a commit whose skip token is there for any other
  reason (`[skip ci]`, `[ci skip]`, `[no ci]`, `[skip actions]`, `[actions skip]`, a `skip-checks:`
  trailer): stepping over it would leave its content out of the release.
- `hack/runtime-check.sh` reads its images, env, paths and probes out of the render, and it needs a
  running Docker daemon; it is the only gate that executes the image, the rendered RTC pods, the
  backup sidecar and the restore drill. Four values are fixed in the script rather than read: the
  env names `LIVEKIT_KEY`/`LIVEKIT_SECRET` whose refs it fakes, `/data/db` as the no-path fallback,
  and `busybox:1.37` as the fallback signal image. If it needs to know anything else the manifests
  do not say, that is a bug in the manifests.
- `hack/selector-check.py` is the gate that keeps `spec.selector` applyable: no selector, on a
  workload or on a Service, may carry `helm.sh/chart`, `app.kubernetes.io/version` or
  `app.kubernetes.io/managed-by` in either `matchLabels` or `matchExpressions[].key` (including a
  CronJob's `jobTemplate` selector and a ReplicationController's map). Every workload's own pod
  template has to carry the pairs its selector asks for, and every Service selector must be
  satisfied by a workload of its own `app.kubernetes.io/component` - another component's pods may
  not mask it. The first defect is invisible in a single render - the API server only refuses the
  *next* chart version - and chart 2.0.1 shipped it, which made every upgrade of every release it
  created fail with `spec.selector: Invalid value: …: field is immutable`.
- `hack/docs-check.py` covers `README.md`, `AGENTS.md`, `docs/*.md` and the chart README: relative
  links, heading anchors and every `server_name:` YAML snippet rendered through the chart. External
  http(s) links are skipped unless `--check-external` is passed.
- `hack/check-secrets.py` scans **tracked** YAML only: a plaintext Secret (`kind: Secret` with
  `stringData` and no `sops:` mapping) and a `*.sops.yaml` without `sops:` metadata fail the build.
  An ignored file such as `.tmp/*.sops.yaml` is invisible to it - the user must move or encrypt it;
  the gate is not a substitute for that manual action.
- `hack/kind-check.sh` is the only gate that talks to a real API server; it needs Docker, kind,
  kubectl and helm, installs the previous release from GHCR, upgrades it to the current tree,
  proves the immutable headless to NodePort refusal and installs a fresh NodePort release. Its
  fixtures disable persistence because kind ships no default StorageClass.
- The scheduled `security.yaml` scans the exact image tags pinned in `values.yaml` every Monday at
  06:17 UTC (and on `workflow_dispatch`), failing on fixable CRITICAL/HIGH findings with no SARIF
  upload. Renovate is what proposes the tag bumps; the scan only reports the exposure.
- The hardening objects are opt-in and off by default except the ServiceAccount: `serviceAccount`
  creates one with `automountServiceAccountToken: false` and no RBAC, while `podDisruptionBudget`,
  `networkPolicy` and `metrics.serviceMonitor` default to `enabled: false`. The ServiceMonitor is
  LiveKit-only - there is no homeserver metrics object.
- The chart renders no autoscaler: no HPA, no VPA, and `replicas` is fixed at `1` on the
  StatefulSet and both RTC Deployments. Upstream tuwunel does not support horizontal scalability,
  and two writers on one RocksDB directory risk quiet data corruption - **single replica is the
  contract**, not a tunable default. Do not add an autoscaling value or a multi-replica path.
- `dibi/envsubst` (the init image) is published for `linux/amd64` only; the runtime gate passes
  `--platform linux/amd64` to the init container on a non-amd64 daemon and nothing else, so a
  native amd64 runner needs no emulation. Overriding `initContainer.image` to a multi-arch or
  mirrored equivalent is supported and takes the same path.
- Adding a value means touching three places: `values.yaml`, `values.schema.json`, and the value
  tables in `charts/tuwunel/README.md`. Add a `ci/*-values.yaml` scenario when the runtime can
  start it, a `ci/render-only/*-values.yaml` fixture when it must render but cannot be started, a
  `ci/invalid/` fixture for a schema-rejected shape, or a `ci/invalid-render/` fixture with an
  `# expect-error:` line for a cross-value template rule.
- `charts/tuwunel/.helmignore` excludes `ci/`; scenario, render-only and invalid fixtures never
  ship. The packaged chart does carry `LICENSE` and `icon.svg`, and `lint` reads the tarball back to
  prove it.
- There is no `paths:` filter on `pull_request` - a job skipped by a filter never reports a
  status, which would deadlock a future required check.

## Code Style Guidelines

### Whitespace Control

Use `{{-` to trim before, `-}}` to trim after:

```yaml
{{- if .Values.ingress.enabled -}}
apiVersion: networking.k8s.io/v1
{{- end }}
```

### Indentation

Use `nindent` for nested blocks (2-space indent):

```yaml
labels:
  {{- include "tuwunel.labels" . | nindent 4 }}
```

### Conditionals

- Wrap optional resources in `{{- if .Values.xxx.enabled -}}`
- Use `{{- with .Values.xxx }}` for scoping
- Use `required` for mandatory values: `{{ required "error message" .Values.value | quote }}`

### Loops

```yaml
{{- range $key, $val := .Values.env }}
- name: {{ $key }}
  value: {{ $val | quote }}
{{- end }}
```

### Helper Templates (_helpers.tpl)

Define with chart name prefix and doc comments:

```yaml
{{/* Expand the name of the chart. */}}
{{- define "tuwunel.name" -}}
  {{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" -}}
{{- end -}}
```

### Standard Labels

Always include on all resources:

```yaml
labels:
  {{- include "tuwunel.labels" . | nindent 4 }}
  app.kubernetes.io/component: <component-name>
```

### Security Contexts

Apply to all containers:

```yaml
securityContext:
  runAsNonRoot: true
  runAsUser: <uid>
  readOnlyRootFilesystem: true
  allowPrivilegeEscalation: false
  seccompProfile:
    type: RuntimeDefault
  capabilities:
    drop:
      - ALL
```

### Values File (values.yaml)

- Use `##` for section headers, `#` for inline comments
- Group related values; set sensible defaults
- Use `enabled: false` for optional features

```yaml
## Ingress configuration
ingress:
  enabled: false
  class: ""
  annotations: {}
```

### Environment Variables

Three patterns:

1. Plain text: `{{- range $key, $val := .Values.env }}`
2. From secrets (`secretName/key`): `name: {{ (split "/" $val)._0 }}`
3. Raw sections: `{{- with .Values.envRaw }}{{- toYaml . | nindent 12 }}{{- end }}`

### File Organization

```
charts/tuwunel/
├── Chart.yaml              # Chart metadata
├── values.yaml             # Default configuration
├── values.schema.json      # Value validation, enforced by CI
├── README.md               # Documentation
├── ci/                     # CI fixtures (*-values.yaml, render-only/, invalid/, invalid-render/)
├── templates/
│   ├── _helpers.tpl        # Reusable functions
│   ├── NOTES.txt           # Post-install notes
│   ├── tuwunnel/           # Main components
│   └── rtc/                # Optional RTC components
└── .helmignore
```

### Naming Conventions

- Templates: `chartname.resourcetype` (e.g., `tuwunel.fullname`)
- Resources: `{{ template "tuwunel.fullname" . }}`
- Component suffixes: `-livekit`, `-jwt`, `-configmap`

### Version Updates

- No hand bump: a release is a pushed tag, and `version` in `charts/tuwunel/Chart.yaml` comes from it.
  The `release` job stamps the tag's version into the package with `helm package --version` and
  records it on `main` afterwards, in a `chore(release): record <tag> [skip ci]` commit. Do not edit
  the line to publish a release.
- Update `appVersion` in a pull request when the application version changes.
- `CHANGELOG.md` has to carry the section the release publishes (`## [<version>]`, or for a candidate
  the section of the version it is a candidate of) **before** `hack/release.sh <version>` cuts the
  tag - the release body is that section, and both the script and the `release-tag` job refuse a tag
  without one.

## Common Tasks

### Adding Configuration

1. Add to `values.yaml` with comment and default
2. Reference in template
3. Cover the key in `values.schema.json` (and add a `ci/invalid/` fixture if the key has a shape
   that must be rejected, or a `ci/invalid-render/` fixture if the refusal belongs to a template
   that has to compare two values)
4. Update `charts/tuwunel/README.md`
5. Test with `helm template`; add a `ci/*-values.yaml` scenario when the combination deserves
   permanent coverage and the runtime can start it, or a `ci/render-only/*-values.yaml` fixture
   when it must render but cannot be started (an existing claim, restore arguments)

### Adding Optional Component

1. Create template file in subdirectory
2. Wrap in `{{- if .Values.component.enabled -}}`
3. Add to `values.yaml` with `enabled: false`
4. Include labels and security contexts
5. Document in README
