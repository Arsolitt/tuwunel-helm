# Run — audit-followup

- Slug: `audit-followup`
- Base: `feat/audit-remediation` @ `35b6292`
- Branch: `feat/audit-remediation` (flow continues PR #17; no push)
- DAG: `specs/audit-followup/dag.yaml` (read-only during the run)
- Started: 2026-12-02
- Isolation: `task.isolation.apply=false`, `merge=patch`; every wave runs isolated worktrees from the branch HEAD, patches applied by the orchestrator, one signed commit per green wave so the next wave branches from it.
- Gate: `/tmp/flow-gate-followup.sh` — lint defaults, default render, scenario/render-only renders, schema refusals (schema error + named key, no template error), template refusals (`execution error at` + `# expect-error` substring), selector check, `rtc-metrics-check.py` when present, `py_compile`/`bash -n`, docs and secret gates.
- Worker names: `HelmNN` maps to task id `tuwunel-helm-NN`.

## Waves

| Wave | Tasks | Status |
|---|---|---|
| 1 | 01, 02, 03, 04, 06 | pending |
| 2 | 05 | pending |
| 3 | 07, 08 | pending |
| 4 | 09 (read-only verification) | pending |
| Review | business + code + security reviewers, reconcile | pending |

## Log

### Wave 1 — green — `f71c712`

- Tasks: 01 (schema rules/required blocks/value defaults), 02 (path+cron normalization, Service transition), 03 (Renovate), 04 (schema cache, release-latest), 06 (Gateway self-delegation, conditional host validation).
- Gate: PASS (lint, default render, 24 scenarios + 9 render-only renders, 41 schema refusals with named keys, 38 template refusals with substrings, selector check, docs/secret gates, script syntax).
- Targeted: `--set serviceAccount=null` → `missing property 'serviceAccount'`; cron fixture renders `0 3 * * * pkill -USR2 -x tuwunel`; backup fixture renders `database_backup_path = "/backups"` and `mountPath: /backups`; the IP-literal fixture renders with `matrix.ci.example` as the only `host:` and the literal only in `TUWUNEL_SERVER_NAME`; `renovate-config-validator` succeeds (RE2 warning only); release-latest cases 2.1.5 backfill `--latest=false`, 2.2.4/2.3.0 `--latest`, RC `--latest=false`.
- Deviations recorded: (1) PDB schema keeps an empty-string sentinel branch so the chart's `maxUnavailable: ""` default and the documented clearing method stay schema-valid; `-1`, `"half"`, `"101%"` are refused. (2) `release-latest.sh` adds a prerelease guard and uses `${1-}` so the documented exit-2 path is reachable; the workflow still never calls it for an RC. (3) Task 06's `! grep -F '2001:db8'` over the whole render is impossible because `TUWUNEL_SERVER_NAME` must carry the literal; the fixture is asserted on host fields instead, and its comment was corrected. (4) Task 02's configmap acceptance text shows `database_backup_path: /backups`, but the chart writes TOML (`database_backup_path = "/backups"`); verified the TOML form.

### Wave 2 — in progress

- Task: 05 (LiveKit metrics path, RTC collision guard, JWT wording).
- Orchestrator correction supplied to the worker: the kubeconform loop includes `ci/render-only/*.yaml`, so the new ServiceMonitor fixture would fail `-strict` on `monitoring.coreos.com`; the worker must exclude that one fixture from the loop explicitly, not add a schema and not weaken the whole gate.

### Wave 2 — green — `8efcd7a`

- Task: 05 (LiveKit metrics path, RTC collision guard, JWT wording), plus the orchestrator correction to the workflow's render-only claims.
- Gate: PASS (lint, renders, 42 schema refusals, 41 template refusals, selector check, `hack/rtc-metrics-check.py`, docs/secret gates, script syntax).
- Targeted: `rtc-metrics-check.py` prints the metrics path OK (6789 in livekit.yaml, Deployment container port, Service port, ServiceMonitor endpoint); collision/divergence/JWT/no-RTC/rtc-domain fixtures all fail with `execution error at` and their expected substrings; every `ci/rtc-*.yaml` fixture still renders.
- Deviation: kubeconform has no `monitoring.coreos.com` schema, so the new `rtc-metrics-values.yaml` is explicitly skipped in the kubeconform loop (commented `case` + notice) while every other fixture still validates with `Skipped: 0`. The orchestrator also qualified the workflow header and inventory summary; task 08 documents the exception.
- Fixture counts after this wave: 22 scenarios, 9 render-only, 42 schema-invalid, 41 template-invalid (114 total).

### Wave 3 — in progress

- Tasks: 07 (operations/internals/troubleshooting/backups/storage) and 08 (chart README, reference/security/development docs, AGENTS.md), run in parallel isolated worktrees.

### Wave 3 — green — `c5ff8e2`

- Tasks: 07 (operations/internals/troubleshooting/backups/storage), 08 (chart README, reference/security/development docs, AGENTS.md, root README L11 rows).
- Scope extension: the spec's task 08 touches omitted the repository-root README, but its L11 text cites it and no task owned it; the orchestrator authorized only the release-track table rows, and the extension is in the commit.
- Gate: PASS (lint, renders, 42 schema refusals, 41 template refusals, selector, rtc metrics, docs 302 headings, secret gate, script syntax).
- Targeted: task 07 stale grep clean; task 08 stale grep shows only legitimate "ignored" wording; counts 22/9/42/41 in `docs/development.md` and AGENTS.md match the tree; every new fixture has exactly one registry row; the kubeconform ServiceMonitor exception is documented; the `actions/cache` pin and Renovate pin pairs are in the pin table; release Latest is semver-gated in README/development/AGENTS.
- Orchestrator fix: `docs/development.md:82` still claimed every render-only fixture is schema-validated; corrected to name the one ServiceMonitor exception.
- Preflights on the joined manifests: kubeconform 1.31.0 + 1.37.0 over defaults, all scenarios and all render-only fixtures except the ServiceMonitor fixture — PASS (`Skipped: 0`); Helm 3.22.1 lint and every positive fixture render — PASS.

### Wave 4 — in progress

- Task: 09 (read-only full static release-readiness matrix).

### Wave 4 — green (read-only join) and post-join fix

- Task 09 reports no required failure: Helm 4 lint + 31 positive renders; 42/42 schema refusals with named keys and no template error; 41/41 template refusals naming `# expect-error`; selector self-test 6 cases and the defaults + 31 fixture loop clean; docs 18 files/302 headings; secret gate 144 YAML clean; rtc-metrics-check; script syntax; release-flag cases; Renovate validator; kubeconform 1.31.0 + 1.37.0 on 31 targets × 2 with equal counts, `Skipped: 0`; Helm 3.22.1 lint, 31 positive renders and both refusal loops; runtime 22/22 fixtures; package with LICENSE/icon/icon field.
- The join's own extra probe exposed a real contract gap: a hyphenated non-SemVer (`not-semver`) hit the prerelease branch and returned `--latest=false` instead of exit 2. Fixed in `hack/release-latest.sh` by validating the version with `semver-compare.py` before the prerelease guard. Re-tested: `2.3`/`abc`/`not-semver` exit 2; `2.3.0-rc.2` `--latest=false`; `2.1.5` backfill `--latest=false` with the warning; `2.2.4`/`2.3.0` `--latest`; no tags `--latest`.
- CI-only gaps: the actual GitHub Actions run, cache hit/miss behavior, the kind gate (cannot create a classed LoadBalancer; the `loadBalancerClass` guard is upgrade-only), keyless signing/attestation, and the scheduled Trivy scan.

### Review — complete

- Inputs: `specs/audit-followup/review/diff.patch` (59 files, base 35b6292..HEAD b2374d9, specs excluded), `stat.txt`, `commits.txt`.
- Reviewers (parallel, read-only): `AuditBizReview` (concept + task acceptance, 19 findings), `AuditCodeReview` (correctness/maintainability), `AuditSecReview` (exploitable/stability).

| Role | Blocking | Major | Minor | Info |
|---|---|---|---|---|
| Business | 0 | 0 | 1 | 0 |
| Code | 0 | 0 | 1 | 2 |
| Security | 0 | 0 | 1 | 2 |

Findings and dispositions:

- Business (minor): `docs/internals.md` still described `config.global.log` as an enum. Fixed: the schema-refusal row now shows the `oneOf` failure and the paragraph explains the level/directive-list split.
- Code (minor): `docs/security.md` claimed `minAvailable: null` was a schema error. Reproduced: null deletes the key and the render succeeds with `maxUnavailable`; fixed the wording to describe null and the empty-string sentinel.
- Code (info): `tuwunel.assertCron` had no callers. Deleted the wrapper and its troubleshooting mention; the crontab calls `tuwunel.cronNormalized` directly.
- Code (info): the ten new `ci/invalid/` fixtures carried `# expect-error:` markers while the docs said schema fixtures do not. Kept the markers (task 01 requires them) and updated `docs/troubleshooting.md`/`docs/development.md`: they are informational dotted keys, the schema job ignores them.
- Security (minor): the host-network Prometheus listener was undocumented. Added the node-level exposure note to `docs/security.md` and a pointer from the chart README metrics section.
- Security (info): the RTC collision guard narrowing is the recorded L3 decision; no change.
- Security (info): the docs claimed a two-expression cron block fails in the template, but the schema's five-field pattern refuses it first. Corrected in `docs/backups.md`, `docs/troubleshooting.md`, `docs/internals.md`; the template branch is now described as defense-in-depth.
- Orchestrator extra: `docs/development.md` said `hack/` holds eight scripts and its tree omitted the two new ones; now ten scripts with the full tree.
- Post-fix verification: `hack/docs-check.py` (302 headings), the wave gate, the cron fixture grep, PDB null/empty renders, and an `assertCron`-free grep all pass.

## Exit state

- Branch `feat/audit-remediation`: six signed commits over 35b6292 (including this run-log commit), not pushed; PR #17 untouched.
- Commits: `f71c712` schema/paths/cron/release guards, `8efcd7a` LiveKit metrics/RTC guard/JWT, `c5ff8e2` docs, `b2374d9` release-latest SemVer validation, `6e63a8d` review fixes, this run-log commit.
- Verified at HEAD: wave gate (lint, all positive renders, 42 schema refusals, 41 template refusals, selector, rtc metrics, docs, secret, script syntax); join matrix (Helm 4/3, kubeconform 1.31.0/1.37.0 `Skipped: 0`, release-flag cases, packaging, runtime 22/22); review fixes re-gated; `docs-check` 302 headings.
- CI-only or not run: the GitHub Actions run itself, the cache hit/miss path, the kind gate (cannot create a classed LoadBalancer; the `loadBalancerClass` guard is upgrade-only), keyless signing/attestation, and the scheduled Trivy scan.
- Working tree: the user's `.gitignore` edit and untracked `AUDIT.md` + `specs/` remain; chart version still 2.2.4, appVersion v2.1.0.
- Packaging note: `specs/audit-followup/run.md` and `specs/audit-followup/review/{diff.patch,stat.txt,commits.txt}` were committed by the flow as review evidence. Drop them before a code-only PR if the spec should not be published; no push has happened.
- Push, PR update, merge, tag, and release remain the user's explicit call.
