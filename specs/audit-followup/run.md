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
