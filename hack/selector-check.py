#!/usr/bin/env python3
"""Assert the selector properties a single render cannot show.

A selector that carries a label moving with the chart version renders exactly
like one that does not: `spec.selector` of a workload accepts `helm.sh/chart`,
and only the *next* chart release discovers that the API server refuses to
change it (`spec.selector: Invalid value: ...: field is immutable`). Chart 2.0.1
shipped that, so every upgrade of every release it created failed; the fix is a
fixed label subset, and this script is the gate that keeps it fixed.

It reads a rendered manifest and checks every workload and Service:

  * no selector key is `helm.sh/chart`, `app.kubernetes.io/version` or
    `app.kubernetes.io/managed-by` - values that are a function of the chart
    version or of the release, not of the workload's identity. Both
    `matchLabels` and `matchExpressions[].key` are inspected, including the
    Job selector a CronJob owns under `spec.jobTemplate.spec.selector` and the
    plain selector map of a ReplicationController. On a workload the selector
    is immutable, so such a key makes the next chart release unapplyable; on a
    Service the selector is mutable but the new one is applied before the new
    pods exist, so the old pods' endpoints are dropped for the whole rollout
    window.
  * every workload's own pod template carries the pairs its selector asks for
    (labels, and the expressions it can decide) - a selector its own pods do
    not match is a workload that never becomes available. A CronJob's pod
    template is `spec.jobTemplate.spec.template`; a ReplicationController's is
    `spec.template`.
  * every Service selector is matched against a workload of its own component:
    when the Service names `app.kubernetes.io/component` - in the selector or in
    its own metadata - only pod templates carrying that component may satisfy
    it, so another component's pods cannot mask a selector that only they
    happen to match.

usage: hack/selector-check.py <rendered-manifest.yaml> [<label>]
       hack/selector-check.py --self-test

Exits 0 when the render is clean, 1 on the first render with a finding (every
finding in that render is printed), and 2 when the input holds no workload or no
Service - an empty check is not a passed check. `--self-test` runs the synthetic
manifests below and exits 0 only when every expected verdict matches. The `lint`
job in .github/workflows/ci.yaml runs this over the chart defaults, every
ci/*-values.yaml scenario and every ci/render-only/*.yaml fixture.
"""

import os
import sys
import tempfile

import yaml

MOVING = (
    "helm.sh/chart",
    "app.kubernetes.io/version",
    "app.kubernetes.io/managed-by",
)
WORKLOAD_KINDS = (
    "Deployment",
    "StatefulSet",
    "DaemonSet",
    "ReplicaSet",
    "Job",
    "CronJob",
    "ReplicationController",
)
COMPONENT = "app.kubernetes.io/component"


def name_of(doc):
    return (doc.get("metadata") or {}).get("name") or "?"


def selector_parts(doc):
    """The pod template labels and selector of one workload.

    A CronJob has no `spec.selector`: the Job it owns carries the selector
    under `spec.jobTemplate.spec.selector`, and its pods come from
    `spec.jobTemplate.spec.template`. A ReplicationController's selector is a
    plain label map, not the `matchLabels`/`matchExpressions` shape.
    """
    kind, spec = doc.get("kind"), doc.get("spec") or {}
    if kind == "CronJob":
        job = (spec.get("jobTemplate") or {}).get("spec") or {}
        labels = ((job.get("template") or {}).get("metadata") or {}).get("labels") or {}
        selector = job.get("selector") or {}
        match_labels = selector.get("matchLabels") or {}
        expressions = selector.get("matchExpressions") or []
    else:
        labels = ((spec.get("template") or {}).get("metadata") or {}).get("labels") or {}
        selector = spec.get("selector") or {}
        if kind == "ReplicationController":
            match_labels = selector if isinstance(selector, dict) else {}
            expressions = []
        else:
            match_labels = selector.get("matchLabels") or {}
            expressions = selector.get("matchExpressions") or []
    return labels, match_labels, expressions


def expression_matches(expression, labels):
    """Whether a matchExpression accepts the pod template's labels."""
    key = expression.get("key")
    operator = expression.get("operator")
    values = expression.get("values") or []
    if operator == "In":
        return labels.get(key) in values
    if operator == "NotIn":
        return key in labels and labels.get(key) not in values
    if operator == "Exists":
        return key in labels
    if operator == "DoesNotExist":
        return key not in labels
    # An unknown operator is a schema/API problem, not a selector-key probe;
    # leave it alone so the check never invents a finding.
    return True


def check(path, label):
    docs = [doc for doc in yaml.safe_load_all(open(path)) if isinstance(doc, dict)]
    problems = []
    workloads = 0
    services = 0
    templates = []

    for doc in docs:
        kind = doc.get("kind")
        if kind in WORKLOAD_KINDS:
            workloads += 1
            labels, match_labels, expressions = selector_parts(doc)
            templates.append(labels)
            has_selector = bool(match_labels or expressions)
            # A CronJob normally lets its Job controller derive the selector,
            # so an absent one is not a finding there.
            if not has_selector and kind != "CronJob":
                problems.append(f"{kind}/{name_of(doc)} has no spec.selector")
            if has_selector:
                for key, value in match_labels.items():
                    if labels.get(key) != value:
                        problems.append(
                            f"{kind}/{name_of(doc)} selects {key}={value}, which its own pod "
                            f"template does not carry ({labels.get(key)!r})")
                for expression in expressions:
                    if not expression_matches(expression, labels):
                        problems.append(
                            f"{kind}/{name_of(doc)} selects {expression.get('operator')} "
                            f"{expression.get('key')}={expression.get('values')!r}, which its "
                            "own pod template does not match")
            for key in match_labels:
                if key in MOVING:
                    problems.append(
                        f"{kind}/{name_of(doc)} selects on {key}: it changes with every "
                        "chart release and spec.selector is immutable, so the next "
                        "upgrade cannot be applied")
            for expression in expressions:
                if expression.get("key") in MOVING:
                    problems.append(
                        f"{kind}/{name_of(doc)} matches {expression.get('operator')} on "
                        f"{expression.get('key')} in spec.selector: it changes with every "
                        "chart release and spec.selector is immutable, so the next "
                        "upgrade cannot be applied")
        elif kind == "Service":
            selector = (doc.get("spec") or {}).get("selector")
            if not selector:
                problems.append(f"Service/{name_of(doc)} renders no selector at all")
                continue
            services += 1
            for key in selector:
                if key in MOVING:
                    problems.append(
                        f"Service/{name_of(doc)} selects on {key}: the endpoints of every "
                        "pod that does not carry the new value are dropped as soon as "
                        "the chart is applied")

    for doc in docs:
        if doc.get("kind") != "Service":
            continue
        selector = (doc.get("spec") or {}).get("selector") or {}
        if not selector:
            continue
        component = selector.get(COMPONENT)
        if component is None:
            # A Service may name its component on its own metadata instead of
            # in the selector; that still declares which pods it belongs to.
            component = ((doc.get("metadata") or {}).get("labels") or {}).get(COMPONENT)
        if component is None:
            candidates = templates
            scope = "any component"
        else:
            candidates = [labels for labels in templates
                          if labels.get(COMPONENT) == component]
            scope = f"component {component!r}"
        if not any(all(labels.get(key) == value for key, value in selector.items())
                   for labels in candidates):
            problems.append(
                f"Service/{name_of(doc)} selects {selector}, which no pod template of "
                f"{scope} in this render matches")

    for entry in problems:
        print(f"::error::a selector breaks an upgrade - {label}: {entry}")
    if problems:
        return 1
    if workloads == 0 or services == 0:
        print(f"::error::{label}: the render has no workloads or no Services, so "
              "nothing was checked")
        return 2
    print(f"{label}: {workloads} workload selectors and {services} Service selectors "
          "are immutable and match their pods")
    return 0


def self_test():
    """Synthetic manifests for the cases a chart render cannot exercise."""
    base = {
        "app.kubernetes.io/name": "tuwunel",
        "app.kubernetes.io/instance": "ci",
    }
    tuwunel = {**base, COMPONENT: "tuwunel"}
    backup = {**base, COMPONENT: "backup"}

    def workload(kind, name, labels, selector):
        spec = {"template": {"metadata": {"labels": labels}}}
        if kind == "CronJob":
            job = {"template": {"metadata": {"labels": labels}}}
            if selector is not None:
                job["selector"] = selector
            spec = {"jobTemplate": {"spec": job}}
        elif kind == "ReplicationController":
            spec["selector"] = selector or {}
        else:
            spec["selector"] = selector
        return {"apiVersion": "apps/v1", "kind": kind,
                "metadata": {"name": name}, "spec": spec}

    def service(name, selector, labels=None):
        metadata = {"name": name}
        if labels:
            metadata["labels"] = labels
        return {"apiVersion": "v1", "kind": "Service",
                "metadata": metadata, "spec": {"selector": selector}}

    match = {"matchLabels": tuwunel}
    cases = [
        (
            "a CronJob without a selector and a component-scoped Service pass",
            [
                workload("StatefulSet", "ci-tuwunel", tuwunel, match),
                workload("CronJob", "ci-backup", backup, None),
                service("ci-tuwunel", tuwunel),
            ],
            0,
        ),
        (
            "a ReplicationController's plain selector map is checked",
            [
                workload("ReplicationController", "ci-rc", tuwunel, tuwunel),
                service("ci-rc", tuwunel),
            ],
            0,
        ),
        (
            "a CronJob Job selector with a moving matchExpression is rejected",
            [
                workload("CronJob", "ci-backup", backup,
                         {"matchExpressions": [{"key": "helm.sh/chart", "operator": "Exists"}]}),
                service("ci-backup", base),
            ],
            1,
        ),
        (
            "a Service whose component matches no pod template is rejected",
            [
                workload("StatefulSet", "ci-tuwunel", tuwunel, match),
                workload("CronJob", "ci-backup", backup, None),
                service("ci-rtc", {**base, COMPONENT: "rtc-jwt"}),
            ],
            1,
        ),
        (
            "another component's pods cannot mask a Service's broken selector",
            [
                workload("StatefulSet", "ci-tuwunel", tuwunel, match),
                service("ci-rtc", base, {COMPONENT: "rtc-jwt"}),
            ],
            1,
        ),
        (
            "an empty render is neither a pass nor a clean failure",
            [],
            2,
        ),
    ]

    failures = 0
    for description, manifests, expected in cases:
        with tempfile.NamedTemporaryFile("w", suffix=".yaml", delete=False,
                                         encoding="utf-8") as handle:
            yaml.safe_dump_all(manifests, handle)
            path = handle.name
        try:
            verdict = check(path, "self-test")
        finally:
            os.unlink(path)
        if verdict == expected:
            print(f"self-test ok: {description} (exit {verdict})")
        else:
            failures += 1
            print(f"::error::self-test failed: {description}: expected exit "
                  f"{expected}, got {verdict}", file=sys.stderr)
    if failures:
        print(f"::error::{failures} selector self-test case(s) failed", file=sys.stderr)
        return 1
    print(f"self-test passed: {len(cases)} cases")
    return 0


def main(argv):
    if len(argv) == 2 and argv[1] == "--self-test":
        return self_test()
    if len(argv) not in (2, 3):
        print("usage: hack/selector-check.py <rendered-manifest.yaml> [<label>] | --self-test",
              file=sys.stderr)
        return 2
    path = argv[1]
    label = argv[2] if len(argv) == 3 else path
    return check(path, label)


if __name__ == "__main__":
    sys.exit(main(sys.argv))
