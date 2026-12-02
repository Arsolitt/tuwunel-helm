#!/usr/bin/env bash
#
# Apply the chart to a real API server and upgrade it there: the one gate that
# sees what a render cannot. It installs the previous release into a kind
# cluster, upgrades it to the tree in this checkout, proves the headless ->
# NodePort guard refuses the Service transition with the delete/recreate
# message, and installs a fresh NodePort release.
#
# Every object is located by the release's labels, never by a composed name:
# the only names this script fixes are the release names (kind-prev,
# kind-nodeport) and the cluster/namespace, which the workflow does not vary.
#
# usage: hack/kind-check.sh [chart-dir]     (default: charts/tuwunel)
#
# Needs docker with a running daemon, kind, kubectl and helm on PATH. The
# previous chart comes from GHCR; if the package is private, the workflow logs
# in with GITHUB_TOKEN before calling this script - this script holds no
# credential. The cluster is deleted on EXIT, success or failure. Leave the
# fixtures' persistence disabled: kind ships no default StorageClass.
set -euo pipefail

if [ "$#" -gt 1 ]; then
  echo "usage: hack/kind-check.sh [chart-dir]" >&2
  exit 2
fi
chart_dir="${1:-charts/tuwunel}"

cluster="tuwunel-ci"
namespace="tuwunel-ci"
previous_release="kind-prev"
nodeport_release="kind-nodeport"
previous_chart="${PREVIOUS_CHART:-oci://ghcr.io/arsolitt/charts/tuwunel}"
previous_version="${PREVIOUS_VERSION:-2.2.4}"
current_version="${CURRENT_VERSION:-2.3.0}"
rollout_timeout="${KIND_ROLLOUT_TIMEOUT:-300s}"
test_timeout="${KIND_TEST_TIMEOUT:-5m}"

# The message `tuwunel.assertServiceTransition` fails with. Its define name is
# not part of the output, so the refusal is matched on the sentence and the
# command it prints instead.
guard_message="cannot replace the live headless Service"
guard_action="must be deleted and recreated"

# `::group::`/`::endgroup::` collapse the steps in the Actions log and are
# noise in a terminal; `::error::` stays, it is one line.
group() {
  if [ "${GITHUB_ACTIONS:-}" = "true" ]; then
    echo "::group::$1"
  fi
}
endgroup() {
  if [ "${GITHUB_ACTIONS:-}" = "true" ]; then
    echo "::endgroup::"
  fi
}

fail() {
  # stderr: some calls run inside a command substitution, where stdout would be
  # captured instead of reaching the Actions log.
  echo "::error::$1" >&2
  echo "FAIL: $1" >&2
  exit 1
}

# Run a command in a log group. On failure the command and the server's own
# message are printed before the script aborts on it.
run() {
  local title="$1"
  shift
  group "$title"
  local output status
  set +e
  output=$("$@" 2>&1)
  status=$?
  set -e
  if [ -n "$output" ]; then
    printf '%s\n' "$output"
  fi
  if [ "$status" -ne 0 ]; then
    endgroup
    fail "$title failed (exit ${status}): $*"
  fi
  endgroup
}

# One StatefulSet per release: the chart's fullname can move with
# fullnameOverride or a different release name, so the name is read back from
# the instance label instead of composed here.
statefulset_for() {
  local release="$1" names count
  names=$(kubectl -n "$namespace" get statefulset \
    -l "app.kubernetes.io/instance=$release" \
    -o jsonpath='{.items[*].metadata.name}')
  count=$(wc -w <<< "$names")
  if [ "$count" -eq 0 ]; then
    fail "no StatefulSet carries app.kubernetes.io/instance=$release"
  fi
  if [ "$count" -ne 1 ]; then
    fail "$count StatefulSets carry app.kubernetes.io/instance=$release (${names}); expected one"
  fi
  printf '%s\n' "$names"
}

wait_for_rollout() {
  local release="$1" name
  if ! name=$(statefulset_for "$release"); then
    exit 1
  fi
  run "Wait for the StatefulSet of $release ($name) to roll out" \
    kubectl -n "$namespace" rollout status "statefulset/$name" --timeout="$rollout_timeout"
}

tmp=""
cluster_created=""
cleanup() {
  local status=$?
  set +e
  if [ -n "$cluster_created" ]; then
    group "Delete the kind cluster $cluster"
    kind delete cluster --name "$cluster" \
      || echo "::warning::could not delete the kind cluster $cluster"
    endgroup
  fi
  if [ -n "$tmp" ] && [ -d "$tmp" ]; then
    rm -rf -- "$tmp"
  fi
  exit "$status"
}
trap cleanup EXIT

for tool in docker kind kubectl helm; do
  command -v "$tool" >/dev/null 2>&1 \
    || fail "$tool is not on PATH, but this gate drives a kind cluster with it"
done
docker info >/dev/null 2>&1 \
  || fail "the docker daemon is not reachable, so a kind cluster cannot be created"
[ -d "$chart_dir" ] || fail "$chart_dir is not a directory"
[ -f "$chart_dir/Chart.yaml" ] || fail "$chart_dir/Chart.yaml is missing"
for values in "$chart_dir/ci/minimal-values.yaml" "$chart_dir/ci/nodeport-values.yaml"; do
  [ -f "$values" ] || fail "$values is missing; the kind gate installs with it"
done

chart_name=$(awk '/^name:/ { print $2; exit }' "$chart_dir/Chart.yaml")
[ -n "$chart_name" ] || fail "$chart_dir/Chart.yaml has no name"

tmp=$(mktemp -d)
package="$tmp/${chart_name}-${current_version}.tgz"

# A partially created cluster is still a cluster; set the flag before the
# create so the trap cleans it up too.
cluster_created=1
run "Create the kind cluster $cluster" kind create cluster --name "$cluster" --wait 180s
run "Wait for the kind nodes to be Ready" \
  kubectl wait --for=condition=Ready nodes --all --timeout="$rollout_timeout"

run "Install the previous release ($previous_release) from $previous_chart:$previous_version" \
  helm install "$previous_release" "$previous_chart" \
  --version "$previous_version" \
  --namespace "$namespace" --create-namespace \
  -f "$chart_dir/ci/minimal-values.yaml"
wait_for_rollout "$previous_release"
run "helm test $previous_release" \
  helm test "$previous_release" -n "$namespace" --timeout "$test_timeout" --logs

# The negative transition below is only a guard test if the live Service really
# is headless; assert the premise instead of trusting the previous chart.
live_ip=$(kubectl -n "$namespace" get service \
  -l "app.kubernetes.io/instance=$previous_release" \
  -o jsonpath='{.items[0].spec.clusterIP}' 2>/dev/null || true)
if [ "$live_ip" != "None" ]; then
  fail "the live $previous_release Service is not headless (clusterIP=${live_ip:-<none>}), so the headless -> NodePort guard cannot fire"
fi

# The current tree is packaged under the version this gate tests, without
# touching Chart.yaml: the release job stamps the tag's version the same way.
run "Package the current tree at $current_version" \
  helm package "$chart_dir" --version "$current_version" --destination "$tmp"
[ -f "$package" ] || fail "helm package produced no ${chart_name}-${current_version}.tgz"

run "Upgrade $previous_release from $previous_version to the current tree" \
  helm upgrade "$previous_release" "$package" -n "$namespace" \
  -f "$chart_dir/ci/minimal-values.yaml"
wait_for_rollout "$previous_release"
run "helm test $previous_release after the upgrade" \
  helm test "$previous_release" -n "$namespace" --timeout "$test_timeout" --logs

# Negative transition: the live Service is headless and a NodePort Service is
# not, and a Service's clusterIP is immutable. The upgrade has to be refused at
# render time with the delete/recreate command, not applied and left broken.
group "The headless -> NodePort upgrade of $previous_release is refused"
set +e
negative_output=$(helm upgrade "$previous_release" "$package" -n "$namespace" \
  -f "$chart_dir/ci/minimal-values.yaml" --set service.type=NodePort 2>&1)
negative_status=$?
set -e
printf '%s\n' "$negative_output"
if [ "$negative_status" -eq 0 ]; then
  endgroup
  fail "the headless -> NodePort upgrade succeeded, but a Service's clusterIP is immutable and tuwunel.assertServiceTransition has to refuse it"
fi
if ! grep -qF "$guard_message" <<< "$negative_output"; then
  endgroup
  fail "the headless -> NodePort upgrade failed without the guard message '$guard_message'"
fi
if ! grep -qF "$guard_action" <<< "$negative_output"; then
  endgroup
  fail "the headless -> NodePort upgrade failed without the delete/recreate instruction '$guard_action'"
fi
endgroup

run "Install the fresh NodePort release ($nodeport_release)" \
  helm install "$nodeport_release" "$package" -n "$namespace" \
  -f "$chart_dir/ci/nodeport-values.yaml"
wait_for_rollout "$nodeport_release"
run "helm test $nodeport_release" \
  helm test "$nodeport_release" -n "$namespace" --timeout "$test_timeout" --logs

echo "::notice::kind gate passed: previous -> current upgrade, guard refusal and fresh NodePort install"
