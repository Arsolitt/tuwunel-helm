#!/usr/bin/env python3
"""Assert the LiveKit metrics path renders end to end.

`metrics.serviceMonitor.enabled` has to make LiveKit's Prometheus server reach
the ServiceMonitor: LiveKit starts that server only when livekit.yaml carries
`prometheus.port`, and the scrape target is a named Service port. The three
manifests that carry the contract are rendered from the success fixture and
checked here:

  - the Deployment's `livekit` container has a named `metrics` port,
  - the Service has a matching `metrics` port with no duplicate TCP number,
  - the ConfigMap's livekit.yaml sets prometheus.port,
  - the ServiceMonitor scrapes the `metrics` port at /metrics.

Every check fails with the manifest value it saw, so a regression names the
broken link instead of only a diff.
"""

import pathlib
import subprocess
import sys

import yaml

REPO_ROOT = pathlib.Path(__file__).resolve().parent.parent
FIXTURE = "charts/tuwunel/ci/render-only/rtc-metrics-values.yaml"
EXPECTED_PORT = 6789
COMPONENT = "rtc-livekit"


def fail(message):
    print(f"FAIL: {message}", file=sys.stderr)
    sys.exit(1)


def component_of(doc):
    return (doc.get("metadata", {}).get("labels") or {}).get(
        "app.kubernetes.io/component"
    )


def find_one(docs, kind, what, labelled=True):
    selector = (
        f"kind={kind} labelled app.kubernetes.io/component={COMPONENT}"
        if labelled
        else f"kind={kind}"
    )
    matches = [
        doc
        for doc in docs
        if doc.get("kind") == kind and (not labelled or component_of(doc) == COMPONENT)
    ]
    if len(matches) != 1:
        fail(f"expected exactly one {selector}, found {len(matches)} while checking {what}")
    return matches[0]


def main():
    result = subprocess.run(
        ["helm", "template", "ci", "charts/tuwunel", "-f", FIXTURE],
        cwd=REPO_ROOT,
        capture_output=True,
        text=True,
    )
    if result.returncode != 0:
        fail(f"helm template failed for {FIXTURE}:\n{result.stderr}")

    docs = [doc for doc in yaml.safe_load_all(result.stdout) if doc]

    deployment = find_one(docs, "Deployment", "the LiveKit metrics container port")
    container = next(
        (c for c in deployment["spec"]["template"]["spec"]["containers"] if c.get("name") == "livekit"),
        None,
    )
    if container is None:
        fail("the LiveKit Deployment has no container named livekit")
    ports = {port.get("name"): port for port in container.get("ports") or []}
    metrics = ports.get("metrics")
    expected = {"name": "metrics", "containerPort": EXPECTED_PORT, "protocol": "TCP"}
    if metrics != expected:
        fail(f"LiveKit container metrics port is {metrics!r}, expected {expected!r}")

    service = find_one(docs, "Service", "the LiveKit metrics Service port")
    service_ports = service["spec"].get("ports") or []
    metrics = next((port for port in service_ports if port.get("name") == "metrics"), None)
    expected = {
        "name": "metrics",
        "port": EXPECTED_PORT,
        "targetPort": "metrics",
        "protocol": "TCP",
    }
    if metrics is None or any(metrics.get(key) != value for key, value in expected.items()):
        fail(f"LiveKit Service metrics port is {metrics!r}, expected {expected!r}")
    tcp = [port.get("port") for port in service_ports if port.get("protocol", "TCP") == "TCP"]
    duplicates = sorted({number for number in tcp if tcp.count(number) > 1})
    if duplicates:
        fail(f"LiveKit Service declares duplicate TCP port numbers: {duplicates}")

    config_map = find_one(docs, "ConfigMap", "the injected prometheus port")
    try:
        livekit_config = yaml.safe_load(config_map["data"]["livekit.yaml"])
    except (KeyError, TypeError, yaml.YAMLError) as error:
        fail(f"cannot parse the LiveKit ConfigMap's livekit.yaml: {error}")
    prometheus = (livekit_config or {}).get("prometheus") or {}
    if prometheus.get("port") != EXPECTED_PORT:
        fail(
            f"livekit.yaml prometheus.port is {prometheus.get('port')!r}, "
            f"expected {EXPECTED_PORT}"
        )

    # The ServiceMonitor carries only the chart's common labels; the RTC
    # component label is on its selector, not its own metadata.
    monitor = find_one(docs, "ServiceMonitor", "the ServiceMonitor endpoint", labelled=False)
    endpoints = monitor.get("spec", {}).get("endpoints") or []
    metrics = next((endpoint for endpoint in endpoints if endpoint.get("port") == "metrics"), None)
    if metrics is None:
        fail(f"ServiceMonitor endpoints {endpoints!r} do not scrape the metrics port")
    if metrics.get("path") != "/metrics":
        fail(f"ServiceMonitor metrics path is {metrics.get('path')!r}, expected '/metrics'")

    print(
        "LiveKit metrics path OK: prometheus.port, the metrics container/Service "
        f"port {EXPECTED_PORT} and the ServiceMonitor scrape target agree"
    )


if __name__ == "__main__":
    main()
