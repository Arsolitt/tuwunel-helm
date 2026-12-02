#!/usr/bin/env bash
#
# Run the chart's scenarios against the real image, exactly like the `runtime`
# job in .github/workflows/ci.yaml (that job just calls this script).
#
# The other gates only prove the manifests have the right *shape*: `helm lint`,
# `kubeconform` and values.schema.json never read the rendered config.toml, and
# no schema says anything about the readiness path - yet both decide whether
# tuwunel starts at all. The *types* in the rendered config.toml decide it: a
# value like `allow_federation = "false"` (a TOML string where tuwunel wants a
# boolean) makes the process exit 1 at startup instead of failing a render, and
# a readiness path that answers 403 while federation is disabled leaves the pod
# permanently NotReady.
#
# So every fixture is rendered, then driven by what that render *says* - the
# script's only fixed values are four fallbacks a render may not supply: the
# LIVEKIT_KEY / LIVEKIT_SECRET credential names it must fake to prove they reach
# envsubst, /data/db when the render names no database path, and busybox:1.37 for
# the crontab signal fallback:
#
#   1. `helm template` the fixture and parse the manifests (python3 + PyYAML);
#   2. read the `tuwunel` container (image, command, args, env, ports, probes),
#      the init container that feeds the rendered config.toml through
#      `envsubst`, and the `helm.sh/hook: test` pod - its URL is the readiness
#      surface `helm test` talks to;
#   3. run that init container as rendered (same image, command, args and env,
#      every secretKeyRef faked with a non-empty per-key placeholder) so the
#      config the server really reads is produced by the chart's own mechanism,
#      not by a copy of its assumptions held in this file;
#   4. start the image with the rendered env, that substituted config mounted
#      where the manifest reads it, and a tmpfs at the rendered database path;
#   5. assert, in this order: the container is still running, the *rendered*
#      probe command exits 0, and the rendered readiness URL answers 200. The
#      URL's own scheme is kept: https keeps certificate verification unless
#      RUNTIME_CHECK_INSECURE=1 asks for a self-signed test endpoint;
#   6. when the render carries the LiveKit Deployment, drive the RTC pods the
#      same way: run their config init container (its image, command, args and
#      env, the credential refs faked with non-empty placeholders), refuse a
#      substituted livekit.yaml that still contains a ${...} placeholder (or a
#      key/secret the render left empty), then start LiveKit and the JWT
#      service as those Deployments describe - host networking for a
#      hostNetwork pod, one published TCP port per rendered port otherwise -
#      and require their rendered readiness probes to answer 200;
#   7. when the substituted config asks for online backups
#      (database_backup_path + admin_signal_execute), drive the backup path the
#      render describes: with a sidecar whose crontab fires inside the wait
#      window, start *that* sidecar the way the manifest says - its image,
#      command and args, its root user, its added capabilities and the crontab
#      ConfigMap at its own mount path, sharing the server's PID namespace - and
#      let crond fire the job on its own. Running the crontab's command by hand,
#      which is all this gate used to do, is exactly what hides a sidecar that
#      cannot start its own job. A schedule that cannot fire in time (say
#      `0 3 * * *`) falls back to that single hand-run signal, and says so.
#   8. once that backup repository exists, run the documented restore drill on
#      it: the same rendered image, entrypoint, user, env and config, the backup
#      volume read-write, and a *fresh* database path in place of the live
#      tmpfs. The one-shot server has to exit 0 and log `Restored database
#      backup`; then a normal server starts on the restored files and has to
#      pass the rendered probe and readiness URL. A fixture without backups
#      never enters this leg.
#
# A container that exits on its own is a failure of that fixture, never a slow
# start.
#
# usage: hack/runtime-check.sh [chart-dir]     (default: charts/tuwunel)
#        RUNTIME_CHECK_TIMEOUT=<seconds>       (ready budget per fixture, default 180)
#        RUNTIME_CHECK_INSECURE=1              (accept a self-signed https endpoint)
#
# Scenarios are <chart-dir>/ci/*-values.yaml. Needs docker with a running
# daemon, helm and python3 with pyyaml. Exits non-zero on
# the first failing scenario; every container this starts is removed again, on
# success, on failure and on interrupt.
set -euo pipefail

if [ "$#" -gt 1 ]; then
  echo "usage: hack/runtime-check.sh [chart-dir]" >&2
  exit 2
fi
chart_dir="${1:-charts/tuwunel}"

# `::group::`/`::endgroup::` collapse the per-fixture output in the Actions log
# and are pure noise in a terminal; `::error::` stays, it is a single line.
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

# A failing fixture aborts the run: it prints the fixture, the image, the
# assertion that failed and the server's own stderr, which is where a config
# value of the wrong type or a failed bind shows up. A sidecar or RTC container
# this run started is part of the verdict too, so its logs are printed as well.
fail() {
  echo "::error file=$values::$values: $1"
  echo "FAIL $values $image -> $1"
  if [ -n "$container" ] && docker inspect "$container" >/dev/null 2>&1; then
    echo "--- $container (exit code $(docker inspect -f '{{.State.ExitCode}}' "$container")) ---"
    docker logs "$container" 2>&1 | tail -30 || true
  fi
  if [ -n "$backup_container" ] && docker inspect "$backup_container" >/dev/null 2>&1; then
    echo "--- $backup_container (running: $(docker inspect -f '{{.State.Running}}' "$backup_container"), exit code $(docker inspect -f '{{.State.ExitCode}}' "$backup_container")) ---"
    docker logs "$backup_container" 2>&1 | tail -20 || true
  fi
  for extra in "$restore_container" "$restored_container" "$livekit_container" "$jwt_container"; do
    [ -n "$extra" ] || continue
    docker inspect "$extra" >/dev/null 2>&1 || continue
    echo "--- $extra (running: $(docker inspect -f '{{.State.Running}}' "$extra"), exit code $(docker inspect -f '{{.State.ExitCode}}' "$extra")) ---"
    docker logs "$extra" 2>&1 | tail -40 || true
  done
  exit 1
}

# Without nullglob an unmatched fixture glob is passed to helm
# verbatim; with it the loop below is skipped and the fixture-count
# guard fails the job instead of checking nothing.
shopt -s nullglob

container=""
backup_container=""
restore_container=""
restored_container=""
livekit_container=""
jwt_container=""
cleanup() {
  # The restore one-shot and the server started on its output are independent of
  # the live server's namespace; remove them before it. Leaving a restore
  # container behind would keep a restore loop alive, which is the documented
  # danger.
  for restore_extra in "$restore_container" "$restored_container"; do
    [ -n "$restore_extra" ] || continue
    docker rm -f "$restore_extra" >/dev/null 2>&1 || true
  done
  # The RTC pods are independent of the server's namespace; remove them first so
  # a failed RTC leg never leaves a listener behind.
  for rtc_container in "$jwt_container" "$livekit_container"; do
    [ -n "$rtc_container" ] || continue
    docker rm -f "$rtc_container" >/dev/null 2>&1 || true
  done
  # The backup sidecar joins the server's PID namespace, so it is removed first
  # (removing the server takes its dependents with it, but an explicit removal
  # keeps this path free of daemon complaints).
  if [ -n "$backup_container" ]; then
    docker rm -f "$backup_container" >/dev/null 2>&1 || true
  fi
  if [ -n "$container" ]; then
    docker rm -f "$container" >/dev/null 2>&1 || true
  fi
}
trap cleanup EXIT

for tool in docker helm python3; do
  command -v "$tool" >/dev/null 2>&1 \
    || { echo "::error::$tool is not on PATH, but this gate drives the rendered manifests with it"; exit 2; }
done
docker info >/dev/null 2>&1 \
  || { echo "::error::the docker daemon is not reachable"; exit 2; }
python3 -c 'import yaml' >/dev/null 2>&1 \
  || { echo "::error::python3 needs pyyaml to read the rendered manifests"; exit 2; }
[ -d "$chart_dir" ] || { echo "::error::$chart_dir is not a directory"; exit 2; }

# The init image the chart pins (dibi/envsubst) is published for linux/amd64
# only, so a non-amd64 daemon has to be told which variant to run; a native
# amd64 runner must not be forced through emulation. The tuwunel image itself is
# multi-arch and is left to the daemon, which is what a real node does too.
platform_args=()
daemon_arch=$(docker info --format '{{.Architecture}}' 2>/dev/null || uname -m)
case "$daemon_arch" in
  x86_64 | amd64) ;;
  *) platform_args=(--platform linux/amd64) ;;
esac

# A published port may still be in TIME_WAIT from the previous
# fixture; never fail a fixture over that.
free_port() {
  python3 - "$1" <<'PY'
import socket, sys
port = int(sys.argv[1])
while True:
    with socket.socket() as sock:
        try:
            sock.bind(("127.0.0.1", port))
        except OSError:
            port += 1
            continue
        print(port)
        break
PY
}

# Probe a rendered readiness surface the way the kubelet would: the container
# must still be running, and the path must answer 200 within the per-fixture
# budget. A container that exited is a failure with its own logs, never a slow
# start. https keeps certificate verification unless RUNTIME_CHECK_INSECURE=1
# asks for a self-signed endpoint.
wait_http() {
  local label="$1" target="$2" scheme="$3" port="$4" path="$5"
  local deadline=$((SECONDS + ${RUNTIME_CHECK_TIMEOUT:-180})) got="" hint=""
  local tls=()
  case "$scheme" in
    http | https) ;;
    *) fail "$label readiness probe names an unsupported scheme '$scheme'" ;;
  esac
  if [ "$scheme" = "https" ] && [ "${RUNTIME_CHECK_INSECURE:-0}" = "1" ]; then
    tls=(--insecure)
  fi
  while :; do
    if [ "$(docker inspect -f '{{.State.Running}}' "$target")" != "true" ]; then
      echo "--- $target (exit code $(docker inspect -f '{{.State.ExitCode}}' "$target")) ---"
      docker logs "$target" 2>&1 | tail -40 || true
      fail "$label exited on its own (exit code $(docker inspect -f '{{.State.ExitCode}}' "$target")) instead of serving"
    fi
    got=$(curl -fsS ${tls[@]+"${tls[@]}"} -o /dev/null -w '%{http_code}' --max-time 3 \
      "${scheme}://127.0.0.1:${port}${path}" 2>/dev/null || true)
    if [ "$got" = "200" ]; then
      return 0
    fi
    if [ "$SECONDS" -ge "$deadline" ]; then
      hint="$label readiness path $path never answered 200 within ${RUNTIME_CHECK_TIMEOUT:-180}s"
      if [ "$scheme" = "https" ] && [ "${RUNTIME_CHECK_INSECURE:-0}" != "1" ]; then
        hint="$hint (the URL scheme is https and RUNTIME_CHECK_INSECURE=1 is not set, so a self-signed test endpoint cannot be verified)"
      fi
      fail "$hint"
    fi
    sleep 1
  done
}

# Per-run id for container names and scratch dirs: leftovers from a
# killed run (or a concurrent invocation on a shared host) must not
# collide with this one and fail the check for the wrong reason.
run_id="${GITHUB_RUN_ID:-$$}"
scratch_root="${RUNNER_TEMP:-${TMPDIR:-/tmp}}"
scratch_root="${scratch_root%/}"
case "$scratch_root/" in
  /*) ;;
  *) echo "::error::refusing to use relative scratch root $scratch_root" >&2; exit 2 ;;
esac

fixtures=0
index=0
for values in "$chart_dir"/ci/*-values.yaml; do
  fixtures=$((fixtures + 1))
  index=$((index + 1))
  container="tuwunel-ci-${run_id}-${index}"
  backup_container=""
  restore_container=""
  restored_container=""
  livekit_container=""
  jwt_container=""
  host_port=$(free_port $((18080 + index - 1)))
  work="${scratch_root}/tuwunel-runtime-${run_id}-${index}"
  rm -rf "$work"
  mkdir -p "$work/config-template" "$work/substituted" "$work/backup"
  # The containers write into these mounts as the pod's uid (which is not the
  # runner's) and the cleanup below has to be able to delete what they leave,
  # so every scratch mount is world-writable - the same shape as the emptyDirs
  # and the fsGroup 2020 the pod gets in a cluster.
  chmod 777 "$work/config-template" "$work/substituted" "$work/backup"

  group "runtime check: $values"

  # Everything this fixture's pod is made of, read out of the render. The
  # output is a sourceable file of shell assignments plus the env files and the
  # config template the containers are started with.
  python3 - "$chart_dir" "$values" "$work" <<'PY'
import os, re, subprocess, sys
from shlex import quote
from urllib.parse import urlsplit
import yaml

chart, values, work = sys.argv[1:4]


def die(message):
    sys.exit(f"{values}: {message}")


try:
    manifest = subprocess.run(
        ["helm", "template", "ci", chart, "-f", values],
        capture_output=True, text=True, check=True).stdout
except subprocess.CalledProcessError as exc:
    die(f"helm template failed:\n{(exc.stderr or '').strip()}")

with open(os.path.join(work, "manifest.yaml"), "w") as handle:
    handle.write(manifest)

docs = [doc for doc in yaml.safe_load_all(manifest) if isinstance(doc, dict)]


def find(kind, pick, describe):
    for doc in docs:
        if doc.get("kind") == kind and pick(doc):
            return doc
    die(f"no {kind}{describe} was rendered")


sts = find("StatefulSet", lambda d: True, "")
pod = sts["spec"]["template"]["spec"]

main = next((c for c in pod.get("containers") or [] if c.get("name") == "tuwunel"), None)
if main is None:
    die("the rendered StatefulSet has no container named tuwunel")

volumes = {v["name"]: v for v in pod.get("volumes") or []}


def is_test_hook(doc):
    annotations = (doc.get("metadata") or {}).get("annotations") or {}
    return "test" in [h.strip() for h in str(annotations.get("helm.sh/hook", "")).split(",")]


# The ConfigMap mounted into an init container is the config template; the
# init container that mounts it is the one that has to run before the server.
init = None
config_map = None
config_key = template_dir = ""
for candidate in pod.get("initContainers") or []:
    for mount in candidate.get("volumeMounts") or []:
        volume = volumes.get(mount["name"]) or {}
        name = (volume.get("configMap") or {}).get("name")
        if not name:
            continue
        for doc in docs:
            if doc.get("kind") != "ConfigMap" or doc["metadata"]["name"] != name:
                continue
            keys = [k for k in (doc.get("data") or {}) if k.endswith(".toml")]
            if keys:
                init, config_map, config_key, template_dir = candidate, doc, keys[0], mount["mountPath"]
    if init:
        break

if config_map is None:
    config_map = find("ConfigMap",
                      lambda d: any(k.endswith(".toml") for k in (d.get("data") or {})),
                      " holding a .toml file")

# Where the init container reads its template from and writes the substituted
# config to - both are named by its own args, so a change there is picked up.
init_args = [str(a) for a in (init or {}).get("args") or []]
toml_paths = re.findall(r"/[^\s\"'<>|]*\.toml", " ".join(init_args))
init_input = init_output = ""
if len(toml_paths) >= 2:
    init_input, init_output = toml_paths[0], toml_paths[-1]
elif init is not None:
    die("cannot tell which config path the rendered init container writes "
        f"(args: {init_args})")


def env_pairs(container):
    """The rendered env; every valueFrom gets the value a cluster would supply.

    A secretKeyRef is faked per key (`ci-<key>`), not with one shared string: an
    envsubst run has to receive a real-looking, non-empty credential, or the
    substituted config proves nothing about the chart's own mapping.
    """
    pairs = []
    for entry in container.get("env") or []:
        if "value" in entry:
            value = entry["value"]
        else:
            ref = (entry.get("valueFrom") or {}).get("secretKeyRef") or {}
            key = ref.get("key") or ref.get("name")
            value = f"ci-{key}" if key else "ci-secret-value"
        pairs.append((entry["name"], "" if value is None else str(value)))
    return pairs


main_env = env_pairs(main)


def env_value(suffix, prefix="/"):
    for name, value in main_env:
        if name.endswith(suffix) and value.startswith(prefix):
            return value
    return ""


# Where the server reads the config: the path the manifest itself names, or the
# path the init container writes to when the manifest does not name one.
config_path = env_value("_CONFIG") or init_output
if not config_path:
    die("the manifest names no config path (no *_CONFIG env var, no init container output)")
if init_output and os.path.basename(init_output) != os.path.basename(config_path):
    die(f"the init container writes {init_output} but the server reads {config_path}: "
        "the file names differ, so the rendered pod cannot start")

# The database directory the server opens; its own default if nothing names one.
db_path = env_value("_DATABASE_PATH") or "/data/db"

ports = main.get("ports") or []
port = ports[0].get("containerPort") if ports else None
if port is None:
    die("the tuwunel container declares no containerPort")

probe_kind, probe_cmd = "", []
for kind in ("readinessProbe", "startupProbe", "livenessProbe"):
    command = ((main.get(kind) or {}).get("exec") or {}).get("command")
    if command:
        probe_kind, probe_cmd = kind, [str(part) for part in command]
        break

# The readiness URL `helm test` uses - the chart's only declared HTTP surface.
test_pod = find("Pod", is_test_hook, " with a `helm.sh/hook: test` annotation")
url = ""
for box in test_pod["spec"]["containers"]:
    for arg in list(box.get("command") or []) + list(box.get("args") or []):
        if isinstance(arg, str) and arg.startswith(("http://", "https://")):
            url = arg
if not url:
    die("the helm test pod names no http URL to probe")
parts = urlsplit(url)

security = pod.get("securityContext") or {}
run_as = ""
if security.get("runAsUser") is not None:
    run_as = str(security["runAsUser"])
    if security.get("runAsGroup") is not None:
        run_as = f"{run_as}:{security['runAsGroup']}"


def sh_array(name, items):
    return f"{name}=({ ' '.join(quote(str(item)) for item in items) })\n"


with open(os.path.join(work, "spec.sh"), "w") as handle:
    handle.write(f"IMAGE={quote(str(main.get('image', '')))}\n")
    handle.write(f"RUN_AS={quote(run_as)}\n")
    handle.write(f"MAIN_PORT={quote(str(port))}\n")
    handle.write(f"DB_PATH={quote(db_path)}\n")
    handle.write(f"CONFIG_DIR={quote(os.path.dirname(config_path))}\n")
    handle.write(f"CONFIG_FILE={quote(os.path.basename(config_path))}\n")
    handle.write(f"READY_PATH={quote(parts.path or '/')}\n")
    handle.write(f"READY_SCHEME={quote(parts.scheme or 'http')}\n")
    handle.write(f"READY_URL={quote(url)}\n")
    handle.write(f"SERVICE_PORT={quote(str(parts.port or ''))}\n")
    handle.write(f"PROBE_KIND={quote(probe_kind)}\n")
    handle.write(sh_array("PROBE_CMD", probe_cmd))
    handle.write(sh_array("MAIN_CMD", [str(c) for c in main.get("command") or []]))
    handle.write(sh_array("MAIN_ARGS", [str(a) for a in main.get("args") or []]))
    handle.write(f"HAVE_INIT={'1' if init is not None else '0'}\n")
    handle.write(f"INIT_IMAGE={quote(str((init or {}).get('image', '')))}\n")
    handle.write(f"INIT_TEMPLATE_DIR={quote(template_dir)}\n")
    handle.write(f"INIT_INPUT={quote(init_input)}\n")
    handle.write(f"INIT_OUT_DIR={quote(os.path.dirname(init_output))}\n")
    handle.write(sh_array("INIT_CMD", [str(c) for c in (init or {}).get("command") or []]))
    handle.write(sh_array("INIT_ARGS", init_args))

with open(os.path.join(work, "env.list"), "w") as handle:
    for name, value in main_env:
        handle.write(f"{name}={value}\n")

init_env = env_pairs(init or {})
with open(os.path.join(work, "init.env"), "w") as handle:
    for name, value in init_env:
        handle.write(f"{name}={value}\n")

# The template the init container substitutes into, under the key name it has
# in the ConfigMap - that is the file name a mounted ConfigMap produces.
if init is not None:
    if os.path.dirname(init_input) != template_dir:
        die(f"cannot line up the config template: args say {init_input}, "
            f"the mounted ConfigMap says {template_dir}")
    if os.path.basename(init_input) != config_key:
        die(f"the init container reads {init_input}, the ConfigMap key is {config_key}")
    with open(os.path.join(work, "config-template", config_key), "w") as handle:
        handle.write(config_map["data"][config_key])


# ---- RTC: the LiveKit Deployment and, when this render carries one, the JWT
# ---- service. Both are read from their own manifests, so an image, command,
# ---- port or mount change is picked up instead of assumed.
def deployment(suffix):
    for doc in docs:
        if doc.get("kind") == "Deployment" and \
                str((doc.get("metadata") or {}).get("name", "")).endswith(suffix):
            return doc
    return None


def first_container(spec, preferred):
    boxes = spec.get("containers") or []
    for box in boxes:
        if box.get("name") == preferred:
            return box
    if not boxes:
        die(f"the rendered {preferred} Deployment carries no container")
    return boxes[0]


def pod_user(pod_spec, box):
    """The uid the API server would run the container with."""
    merged = dict(pod_spec.get("securityContext") or {})
    merged.update(box.get("securityContext") or {})
    if merged.get("runAsUser") is None:
        return ""
    user = str(merged["runAsUser"])
    if merged.get("runAsGroup") is not None:
        user = f"{user}:{merged['runAsGroup']}"
    return user


def readiness(box, what):
    """The rendered http readiness probe: path, resolved port, scheme."""
    http = (box.get("readinessProbe") or {}).get("httpGet")
    if not http:
        die(f"{what} names no httpGet readinessProbe, so this gate cannot prove it serves")
    path = str(http.get("path") or "/")
    raw = http.get("port")
    resolved = None
    for entry in box.get("ports") or []:
        if raw == entry.get("containerPort") or raw == entry.get("name"):
            resolved = entry.get("containerPort")
            break
    if resolved is None:
        if isinstance(raw, int) or str(raw).isdigit():
            resolved = int(raw)
        else:
            die(f"{what}'s readinessProbe port {raw!r} matches no rendered container port")
    scheme = str(http.get("scheme") or "HTTP").lower()
    return path, int(resolved), scheme


def write_env(path, pairs):
    with open(path, "w") as handle:
        for name, value in pairs:
            handle.write(f"{name}={value}\n")


rtc_lines = []
livekit = deployment("-livekit")
jwt = deployment("-jwt")
lmain = jmain = None

if livekit is not None:
    lpod = livekit["spec"]["template"]["spec"]
    lvolumes = {v["name"]: v for v in lpod.get("volumes") or []}
    linit = lcm = lkey = ltemplate = None
    for candidate in lpod.get("initContainers") or []:
        for mount in candidate.get("volumeMounts") or []:
            cm_name = ((lvolumes.get(mount["name"]) or {}).get("configMap") or {}).get("name")
            if not cm_name:
                continue
            cm = next((d for d in docs if d.get("kind") == "ConfigMap"
                       and d["metadata"]["name"] == cm_name), None)
            keys = [k for k in ((cm or {}).get("data") or {}) if k.endswith((".yaml", ".yml"))]
            if keys:
                linit, lcm, lkey, ltemplate = candidate, cm, keys[0], mount["mountPath"]
                break
        if linit:
            break
    if linit is None:
        die("the rendered LiveKit Deployment has no init container that mounts "
            "the livekit.yaml ConfigMap: the pod would start without a config")

    largs = [str(a) for a in linit.get("args") or []]
    lpaths = re.findall(r"/[^\s\"'<>|]*\.ya?ml", " ".join(largs))
    if len(lpaths) < 2:
        die(f"cannot tell which config path the rendered LiveKit init container "
            f"writes (args: {largs})")
    linput, loutput = lpaths[0], lpaths[-1]
    if os.path.dirname(linput) != ltemplate:
        die(f"cannot line up the LiveKit config template: args say {linput}, "
            f"the mounted ConfigMap says {ltemplate}")
    if os.path.basename(linput) != lkey:
        die(f"the LiveKit init container reads {linput}, the ConfigMap key is {lkey}")
    if os.path.basename(loutput) != lkey:
        die(f"the LiveKit init container writes {loutput}, the ConfigMap key is {lkey}")

    lenv = env_pairs(linit)
    lnames = [name for name, _ in lenv]
    missing = [name for name in ("LIVEKIT_KEY", "LIVEKIT_SECRET") if name not in lnames]
    empty = [name for name, value in lenv
             if name in ("LIVEKIT_KEY", "LIVEKIT_SECRET") and not value]

    lmain = first_container(lpod, "livekit")
    lmain_args = [str(a) for a in lmain.get("args") or []]
    lconfig_path = ""
    for position, arg in enumerate(lmain_args):
        if arg == "--config" and position + 1 < len(lmain_args):
            lconfig_path = lmain_args[position + 1]
        elif arg.startswith("--config="):
            lconfig_path = arg.split("=", 1)[1]
    if not lconfig_path:
        die("the rendered LiveKit container names no --config path, so this gate "
            "cannot mount the substituted livekit.yaml where it is read")
    if lconfig_path != loutput:
        die(f"the LiveKit init container writes {loutput} but the server reads "
            f"{lconfig_path}: the rendered pod would not see its config")

    lready_path, lready_port, lready_scheme = readiness(lmain, "the LiveKit container")
    lports = []
    for entry in lmain.get("ports") or []:
        if entry.get("containerPort") is None:
            continue
        lports.append((str(entry.get("name") or ""), int(entry["containerPort"]),
                       str(entry.get("protocol") or "TCP").upper()))
    if lready_port not in [p[1] for p in lports]:
        die(f"the LiveKit readinessProbe names port {lready_port}, which is not "
            "a rendered container port")
    tcp_ports = [p[1] for p in lports if p[2] != "UDP"]
    if lready_port not in tcp_ports:
        die(f"the LiveKit readinessProbe names port {lready_port}, which is not "
            "a rendered TCP port")

    os.makedirs(os.path.join(work, "rtc-livekit-template"), exist_ok=True)
    write_env(os.path.join(work, "rtc-livekit-init.env"), lenv)
    write_env(os.path.join(work, "rtc-livekit.env"), env_pairs(lmain))
    with open(os.path.join(work, "rtc-livekit-template", lkey), "w") as handle:
        handle.write(lcm["data"][lkey])

    rtc_lines += [
        "HAVE_LIVEKIT=1\n",
        f"LIVEKIT_IMAGE={quote(str(lmain.get('image', '')))}\n",
        f"LIVEKIT_HOST_NETWORK={'1' if lpod.get('hostNetwork') else '0'}\n",
        f"LIVEKIT_READY_PATH={quote(lready_path)}\n",
        f"LIVEKIT_READY_PORT={quote(str(lready_port))}\n",
        f"LIVEKIT_READY_SCHEME={quote(lready_scheme)}\n",
        sh_array("LIVEKIT_TCP_PORTS", tcp_ports),
        sh_array("LIVEKIT_CMD", [str(c) for c in lmain.get("command") or []]),
        sh_array("LIVEKIT_ARGS", [str(a) for a in lmain.get("args") or []]),
        f"LIVEKIT_USER={quote(pod_user(lpod, lmain))}\n",
        f"LIVEKIT_CONFIG_DIR={quote(os.path.dirname(loutput))}\n",
        f"LIVEKIT_CONFIG_KEY={quote(os.path.basename(loutput))}\n",
        f"LIVEKIT_INIT_IMAGE={quote(str(linit.get('image', '')))}\n",
        f"LIVEKIT_INIT_TEMPLATE_DIR={quote(ltemplate)}\n",
        f"LIVEKIT_INIT_OUT_DIR={quote(os.path.dirname(loutput))}\n",
        f"LIVEKIT_INIT_USER={quote(pod_user(lpod, linit))}\n",
        sh_array("LIVEKIT_INIT_CMD", [str(c) for c in linit.get("command") or []]),
        sh_array("LIVEKIT_INIT_ARGS", largs),
        f"LIVEKIT_MISSING_ENV={quote(' '.join(missing))}\n",
        f"LIVEKIT_EMPTY_ENV={quote(' '.join(empty))}\n",
    ]
else:
    rtc_lines += [
        "HAVE_LIVEKIT=0\n",
        "LIVEKIT_IMAGE=''\n",
        "LIVEKIT_HOST_NETWORK=0\n",
        "LIVEKIT_READY_PATH='/'\n",
        "LIVEKIT_READY_PORT=''\n",
        "LIVEKIT_READY_SCHEME='http'\n",
        "LIVEKIT_TCP_PORTS=()\n",
        "LIVEKIT_CMD=()\n",
        "LIVEKIT_ARGS=()\n",
        "LIVEKIT_USER=''\n",
        "LIVEKIT_CONFIG_DIR=''\n",
        "LIVEKIT_CONFIG_KEY=''\n",
        "LIVEKIT_INIT_IMAGE=''\n",
        "LIVEKIT_INIT_TEMPLATE_DIR=''\n",
        "LIVEKIT_INIT_OUT_DIR=''\n",
        "LIVEKIT_INIT_USER=''\n",
        "LIVEKIT_INIT_CMD=()\n",
        "LIVEKIT_INIT_ARGS=()\n",
        "LIVEKIT_MISSING_ENV=''\n",
        "LIVEKIT_EMPTY_ENV=''\n",
    ]

if jwt is not None:
    jpod = jwt["spec"]["template"]["spec"]
    jmain = first_container(jpod, "jwt-service")
    jready_path, jready_port, jready_scheme = readiness(jmain, "the JWT service")
    write_env(os.path.join(work, "rtc-jwt.env"), env_pairs(jmain))
    rtc_lines += [
        "HAVE_JWT=1\n",
        f"JWT_IMAGE={quote(str(jmain.get('image', '')))}\n",
        f"JWT_READY_PATH={quote(jready_path)}\n",
        f"JWT_READY_PORT={quote(str(jready_port))}\n",
        f"JWT_READY_SCHEME={quote(jready_scheme)}\n",
        sh_array("JWT_CMD", [str(c) for c in jmain.get("command") or []]),
        sh_array("JWT_ARGS", [str(a) for a in jmain.get("args") or []]),
        f"JWT_USER={quote(pod_user(jpod, jmain))}\n",
    ]
else:
    rtc_lines += [
        "HAVE_JWT=0\n",
        "JWT_IMAGE=''\n",
        "JWT_READY_PATH='/healthz'\n",
        "JWT_READY_PORT=''\n",
        "JWT_READY_SCHEME='http'\n",
        "JWT_CMD=()\n",
        "JWT_ARGS=()\n",
        "JWT_USER=''\n",
    ]

with open(os.path.join(work, "rtc.sh"), "w") as handle:
    handle.write("".join(rtc_lines))

print(f"     image  {main.get('image')}  user={run_as or 'image default'} "
      f"port={port} db={db_path}")
print(f"     render config {config_path} (probe {probe_kind or 'none'}: "
      f"{' '.join(probe_cmd) or '-'}), ready {url}")
if lmain is not None:
    network = "host" if livekit["spec"]["template"]["spec"].get("hostNetwork") else "pod"
    print(f"     rtc    livekit {lmain.get('image')} ({network} network, ready "
          f"{lready_scheme} {lready_path}:{lready_port})"
          + (f", jwt {jmain.get('image')}" if jmain is not None else ", no jwt deployment"))
PY

  # shellcheck source=/dev/null
  . "$work/spec.sh"
  # shellcheck source=/dev/null
  . "$work/rtc.sh"
  image="$IMAGE"

  ready_scheme="${READY_SCHEME:-http}"
  case "$ready_scheme" in
    http | https) ;;
    *) fail "the helm test URL names an unsupported readiness scheme '$ready_scheme'" ;;
  esac

  # 1. The init container exactly as rendered: same image, same command, same
  #    args, same env. It is what turns the ConfigMap template into the config
  #    the server reads, so skipping it (as this gate used to) would test a
  #    file the pod never sees.
  if [ "$HAVE_INIT" = "1" ]; then
    echo "     init   $INIT_IMAGE ${INIT_CMD[*]:-} ${INIT_ARGS[*]:-}"

    init_entrypoint=()
    init_argv=()
    if [ "${#INIT_CMD[@]}" -gt 0 ]; then
      init_entrypoint=(--entrypoint "${INIT_CMD[0]}")
      i=1
      while [ "$i" -lt "${#INIT_CMD[@]}" ]; do
        init_argv+=("${INIT_CMD[$i]}")
        i=$((i + 1))
      done
    fi
    init_argv+=( ${INIT_ARGS[@]+"${INIT_ARGS[@]}"} )
    init_user=()
    if [ -n "$RUN_AS" ]; then
      init_user=(--user "$RUN_AS")
    fi

    docker run --rm ${platform_args[@]+"${platform_args[@]}"} \
      ${init_user[@]+"${init_user[@]}"} ${init_entrypoint[@]+"${init_entrypoint[@]}"} \
      -v "$work/config-template:${INIT_TEMPLATE_DIR}:ro" \
      -v "$work/substituted:${INIT_OUT_DIR}" \
      --env-file "$work/init.env" \
      "$INIT_IMAGE" ${init_argv[@]+"${init_argv[@]}"} \
      || fail "the rendered init container ($INIT_IMAGE) failed to produce the config"

    [ -f "$work/substituted/$CONFIG_FILE" ] \
      || fail "the rendered init container produced no $CONFIG_FILE under $INIT_OUT_DIR"
  else
    # A chart that mounts its ConfigMap straight into the server has no
    # substitution step; the rendered config is then the config, placeholders
    # and all, and the server has to cope with it.
    cp "$work/config-template"/*.toml "$work/substituted/$CONFIG_FILE"
    echo "     init   none rendered - starting from the rendered config as-is"
  fi

  # 2. The backup check is planned from the *substituted* config, so a
  #    ${VAR} placeholder that changes the path is honoured - and from the
  #    render, so the sidecar this step drives is the sidecar the chart ships,
  #    not a copy of its assumptions kept in this file.
  #
  #    crond only ever fires a job on a whole minute, so the window below has to
  #    outlast a minute boundary and still leave room for the backup itself; the
  #    same window decides whether the rendered schedule can produce evidence at
  #    all, because a sidecar that would just idle is no evidence.
  backup_window=90
  python3 - "$work" "$work/substituted/$CONFIG_FILE" "$backup_window" <<'PY'
import os, re, sys
from datetime import datetime, timedelta, timezone
from shlex import quote
import yaml

work, config_file, raw_window = sys.argv[1:4]
window = int(raw_window)

with open(config_file) as handle:
    text = handle.read()


def toml_values(source, key):
    """Every `key = value` line of the substituted config, at any table depth."""
    pattern = re.compile(r"^\s*" + re.escape(key) + r"\s*=\s*(.+?)\s*$")
    values = []
    for line in source.splitlines():
        match = pattern.match(line)
        if match:
            values.append(match.group(1))
    return values


def toml_value(raw):
    """A quoted string or an array of them - the shapes the chart renders."""
    if len(raw) >= 2 and raw.startswith('"') and raw.endswith('"'):
        return raw[1:-1]
    if raw.startswith("[") and raw.endswith("]"):
        return [toml_value(part.strip()) for part in raw[1:-1].split(",") if part.strip()]
    return raw


def config_value(key, default=None):
    for raw in toml_values(text, key):
        return toml_value(raw)
    return default


def cron_field(field, low, high):
    """A single cron field as the set of values it allows, or None if unparsable."""
    values = set()
    for part in field.split(","):
        step = 1
        if "/" in part:
            part, _, raw_step = part.partition("/")
            if not raw_step.isdigit() or int(raw_step) < 1:
                return None
            step = int(raw_step)
        if part in ("", "*"):
            start, end = low, high
        elif "-" in part:
            raw_start, _, raw_end = part.partition("-")
            if not (raw_start.isdigit() and raw_end.isdigit()):
                return None
            start, end = int(raw_start), int(raw_end)
        elif part.isdigit():
            start = end = int(part)
        else:
            return None
        if start < low or end > high or start > end:
            return None
        values.update(range(start, end + 1, step))
    return values


def cron_matches(fields, moment):
    """Whether a five-field crontab line fires in that minute."""
    minute = cron_field(fields[0], 0, 59)
    hour = cron_field(fields[1], 0, 23)
    day = cron_field(fields[2], 1, 31)
    month = cron_field(fields[3], 1, 12)
    weekday = cron_field(fields[4], 0, 7)
    if None in (minute, hour, day, month, weekday):
        return False
    if moment.minute not in minute or moment.hour not in hour or moment.month not in month:
        return False
    if 7 in weekday:  # cron takes 0 and 7 for Sunday
        weekday = weekday | {0}
    dom_set, dow_set = fields[2].strip() != "*", fields[4].strip() != "*"
    dom_hit, dow_hit = moment.day in day, (moment.isoweekday() % 7) in weekday
    if dom_set and dow_set:
        # Vixie cron: when both day fields are restricted, either may match.
        return dom_hit or dow_hit
    return dom_hit and dow_hit


def next_fire(now, schedule, window):
    """Seconds until the schedule's next firing, or None when the next one is
    further out than the window - crond only starts a job on a whole minute."""
    fields = str(schedule).split()
    if len(fields) != 5:
        return None
    candidate = now.replace(second=0, microsecond=0) + timedelta(minutes=1)
    for _ in range(0, window // 60 + 2):
        seconds = (candidate - now).total_seconds()
        if seconds > window:
            return None
        if cron_matches(fields, candidate):
            return seconds
        candidate += timedelta(minutes=1)
    return None


def crontab_job(content):
    """The (schedule fields, command) of a crontab's first job line, or None."""
    for raw in str(content).splitlines():
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        fields = line.split()
        if len(fields) < 6:
            return None
        return fields[:5], fields[5:]
    return None


def sh_array(name, items):
    """A sourceable bash array assignment."""
    return f"{name}=({' '.join(quote(str(item)) for item in items)})"


backup_path = config_value("database_backup_path")
signal_execute = config_value("admin_signal_execute")

lines = []
skip = "the substituted config sets no database_backup_path/admin_signal_execute pair"

if isinstance(backup_path, str) and backup_path.startswith("/") and signal_execute:
    with open(os.path.join(work, "manifest.yaml")) as handle:
        docs = [doc for doc in yaml.safe_load_all(handle) if isinstance(doc, dict)]

    # The sidecar is the container that mounts a ConfigMap holding a cron job
    # line, and that line names its spool file - everything out of the render,
    # so a sidecar that cannot start its own job is driven as it is instead of
    # as this script assumes it to be.
    pod = {}
    sidecar = crontab = None
    spool_dir = spool_file = schedule = ""
    signal = []
    for doc in docs:
        if doc.get("kind") != "StatefulSet":
            continue
        pod = doc["spec"]["template"]["spec"]
        volumes = {v["name"]: v for v in pod.get("volumes") or []}
        for box in pod.get("containers") or []:
            for mount in box.get("volumeMounts") or []:
                name = ((volumes.get(mount["name"]) or {}).get("configMap") or {}).get("name")
                if not name:
                    continue
                for candidate in docs:
                    if candidate.get("kind") != "ConfigMap":
                        continue
                    if candidate["metadata"]["name"] != name:
                        continue
                    for key, content in (candidate.get("data") or {}).items():
                        if key.endswith(".toml"):
                            continue
                        job = crontab_job(content)
                        if job is None:
                            continue
                        sidecar, crontab = box, candidate
                        spool_dir, spool_file = mount["mountPath"], key
                        schedule, signal = " ".join(job[0]), job[1]

    if not signal:
        # The crontab the chart renders for the sidecar; only used when the
        # render carries none (backup.scheduled off) but the config asks for
        # backups anyway.
        signal = ["pkill", "-USR2", "-x", "tuwunel"]

    # Identity and capabilities: the container's securityContext overrides the
    # pod's, exactly like the API server merges the two.
    security = dict(pod.get("securityContext") or {})
    security.update(((sidecar or {}).get("securityContext") or {}))
    user = ""
    if security.get("runAsUser") is not None:
        user = str(security["runAsUser"])
        if security.get("runAsGroup") is not None:
            user = f"{user}:{security['runAsGroup']}"
    caps = [str(cap) for cap in ((security.get("capabilities") or {}).get("add") or [])]

    # The manual signal the crontab's line runs is this check's fallback, and it
    # keeps the crontab's own image; the sidecar is only started when its
    # schedule can fire inside the window, because a sidecar that would idle
    # proves nothing about the schedule and would slow every other fixture down.
    image = str((sidecar or {}).get("image") or "busybox:1.37")
    fallback = ""
    if sidecar is None:
        fallback = ("the render carries no backup sidecar, so the crontab's own "
                    "command is run once")
    elif next_fire(datetime.now(timezone.utc), schedule, window) is None:
        # UTC because that is the clock the sidecar's own crond reads: the
        # busybox image carries no tzdata and the pod sets no TZ.
        fallback = (f"the rendered schedule '{schedule}' cannot fire within {window}s, "
                    "so the sidecar would only idle and the crontab's own command "
                    "is run once")
    else:
        # The crontab ConfigMap as a kubelet projects it: its keys as files in
        # the directory the sidecar mounts.
        source = os.path.join(work, "crontab-src")
        os.makedirs(source, exist_ok=True)
        with open(os.path.join(source, spool_file), "w") as handle:
            handle.write(str(crontab["data"][spool_file]))

    if isinstance(signal_execute, list):
        signal_execute = " ".join(str(part) for part in signal_execute)

    lines.append(f"BACKUP_PATH={quote(backup_path)}")
    lines.append("BACKUP_SKIP=")
    lines.append(f"BACKUP_FALLBACK={quote(fallback)}")
    lines.append(f"SIGNAL_IMAGE={quote(image)}")
    lines.append(f"SIGNAL_EXECUTE={quote(str(signal_execute))}")
    lines.append(sh_array("SIGNAL_CMD", signal))
    lines.append(f"SIDECAR_IMAGE={quote(str((sidecar or {}).get('image') or ''))}")
    lines.append(sh_array("SIDECAR_CMD", (sidecar or {}).get("command") or []))
    lines.append(sh_array("SIDECAR_ARGS", (sidecar or {}).get("args") or []))
    lines.append(f"SIDECAR_USER={quote(user)}")
    lines.append(sh_array("SIDECAR_CAPS", caps))
    lines.append(f"SIDECAR_SPOOL={quote(spool_dir)}")
    lines.append(f"SIDECAR_SCHEDULE={quote(schedule)}")
else:
    lines.append("BACKUP_PATH=")
    lines.append(f"BACKUP_SKIP={quote(skip)}")
    lines.append("BACKUP_FALLBACK=")
    lines.append("SIGNAL_IMAGE='busybox:1.37'")
    lines.append("SIGNAL_EXECUTE=''")
    lines.append("SIGNAL_CMD=()")
    lines.append("SIDECAR_IMAGE=''")
    lines.append("SIDECAR_CMD=()")
    lines.append("SIDECAR_ARGS=()")
    lines.append("SIDECAR_USER=''")
    lines.append("SIDECAR_CAPS=()")
    lines.append("SIDECAR_SPOOL=''")
    lines.append("SIDECAR_SCHEDULE=''")

with open(os.path.join(work, "backup.sh"), "w") as handle:
    handle.write("\n".join(lines) + "\n")
PY
  # shellcheck source=/dev/null
  . "$work/backup.sh"

  # 3. The server itself, with the rendered env, the substituted config on the
  #    path the manifest names, and the rendered database path on a tmpfs: the
  #    server writes RocksDB as its own uid, and a bind mount would leave files
  #    the runner cannot delete again (macOS bind mounts hide that; the Linux
  #    CI runner does not). Nothing has to survive the fixture anyway.
  main_entrypoint=()
  main_argv=()
  if [ "${#MAIN_CMD[@]}" -gt 0 ]; then
    main_entrypoint=(--entrypoint "${MAIN_CMD[0]}")
    i=1
    while [ "$i" -lt "${#MAIN_CMD[@]}" ]; do
      main_argv+=("${MAIN_CMD[$i]}")
      i=$((i + 1))
    done
  fi
  main_argv+=( ${MAIN_ARGS[@]+"${MAIN_ARGS[@]}"} )

  main_user=()
  if [ -n "$RUN_AS" ]; then
    main_user=(--user "$RUN_AS")
  fi

  backup_mount=()
  if [ -n "$BACKUP_PATH" ]; then
    backup_mount=(-v "$work/backup:${BACKUP_PATH}")
  fi

  # `--read-only` plus the tmpfs mirrors the pod's readOnlyRootFilesystem and
  # its emptyDir at /tmp; the only writable paths are the ones the chart gives
  # the container as well.
  #
  # The published port is picked before docker binds it, so a concurrent run on
  # a shared host can take it in between: retry on the next free port instead of
  # reporting that race as a chart failure, and report anything else as-is.
  started=""
  for _ in 1 2 3 4 5; do
    if run_err=$(docker run -d --name "$container" \
        ${main_entrypoint[@]+"${main_entrypoint[@]}"} \
        ${main_user[@]+"${main_user[@]}"} \
        --read-only --tmpfs /tmp:rw,mode=1777 \
        --tmpfs "${DB_PATH}:rw,mode=1777,size=512m" \
        --env-file "$work/env.list" \
        -v "$work/substituted:${CONFIG_DIR}:ro" \
        ${backup_mount[@]+"${backup_mount[@]}"} \
        -p "127.0.0.1:${host_port}:${MAIN_PORT}" \
        "$image" ${main_argv[@]+"${main_argv[@]}"} 2>&1 >/dev/null); then
      started=1
      break
    fi
    case "$run_err" in
      *"port is already allocated"* | *"address already in use"*)
        docker rm -f "$container" >/dev/null 2>&1 || true
        host_port=$(free_port $((host_port + 1)))
        ;;
      *) break ;;
    esac
  done
  if [ -z "$started" ]; then
    fail "the container could not be started: ${run_err:-docker run failed}"
  fi

  if [ -n "$SERVICE_PORT" ] && [ "$SERVICE_PORT" != "$MAIN_PORT" ]; then
    echo "     note   the helm test URL uses port $SERVICE_PORT while the container listens on $MAIN_PORT; probing $MAIN_PORT directly (no Service in docker)"
  fi

  # 4. Assert in order: still running, the rendered probe command, the rendered
  #    readiness URL. A container that has already exited is a failure, not a
  #    slow start.
  deadline=$((SECONDS + ${RUNTIME_CHECK_TIMEOUT:-180}))
  ready_tls=()
  if [ "$ready_scheme" = "https" ] && [ "${RUNTIME_CHECK_INSECURE:-0}" = "1" ]; then
    ready_tls=(--insecure)
  fi
  health=""
  code=""
  while :; do
    if [ "$(docker inspect -f '{{.State.Running}}' "$container")" != "true" ]; then
      fail "the container exited on its own (exit code $(docker inspect -f '{{.State.ExitCode}}' "$container")) instead of serving"
    fi
    if [ -z "$health" ] && [ "${#PROBE_CMD[@]}" -gt 0 ]; then
      if docker exec "$container" ${PROBE_CMD[@]+"${PROBE_CMD[@]}"} >/dev/null 2>&1; then
        health=1
      fi
    fi
    if [ -z "$code" ]; then
      got=$(curl -fsS ${ready_tls[@]+"${ready_tls[@]}"} -o /dev/null -w '%{http_code}' --max-time 3 \
        "${ready_scheme}://127.0.0.1:${host_port}${READY_PATH}" 2>/dev/null || true)
      if [ "$got" = "200" ]; then
        code="$got"
      fi
    fi
    if [ -n "$code" ] && { [ -n "$health" ] || [ "${#PROBE_CMD[@]}" -eq 0 ]; }; then
      break
    fi
    if [ "$SECONDS" -ge "$deadline" ]; then
      hint="the readiness path never answered 200"
      [ -n "$code" ] && hint="the rendered probe command never exited 0"
      if [ -z "$code" ] && [ "$ready_scheme" = "https" ] && [ "${RUNTIME_CHECK_INSECURE:-0}" != "1" ]; then
        hint="$hint (the URL scheme is https and RUNTIME_CHECK_INSECURE=1 is not set, so a self-signed test endpoint cannot be verified)"
      fi
      fail "$hint within ${RUNTIME_CHECK_TIMEOUT:-180}s"
    fi
    sleep 1
  done

  # 6. The RTC pods, only when this render carries them: the LiveKit config init
  #    container has to turn the ConfigMap template into a livekit.yaml with no
  #    placeholder and no empty credential left, and both RTC images have to
  #    serve their rendered readiness probes. This is the leg that sees a
  #    credential mapping the old gate never executed.
  if [ "$HAVE_LIVEKIT" = "1" ]; then
    if [ -n "$LIVEKIT_MISSING_ENV" ]; then
      fail "the rendered LiveKit init container env does not set $LIVEKIT_MISSING_ENV: the livekit.yaml credential placeholders would be substituted with nothing"
    fi
    if [ -n "$LIVEKIT_EMPTY_ENV" ]; then
      fail "the rendered LiveKit init container env leaves $LIVEKIT_EMPTY_ENV empty: the livekit.yaml credential placeholders would be substituted with nothing"
    fi

    mkdir -p "$work/rtc-livekit-config"
    chmod 777 "$work/rtc-livekit-config" "$work/rtc-livekit-template"

    echo "     rtc    init $LIVEKIT_INIT_IMAGE ${LIVEKIT_INIT_CMD[*]:-} ${LIVEKIT_INIT_ARGS[*]:-}"
    livekit_init_entrypoint=()
    livekit_init_argv=()
    if [ "${#LIVEKIT_INIT_CMD[@]}" -gt 0 ]; then
      livekit_init_entrypoint=(--entrypoint "${LIVEKIT_INIT_CMD[0]}")
      i=1
      while [ "$i" -lt "${#LIVEKIT_INIT_CMD[@]}" ]; do
        livekit_init_argv+=("${LIVEKIT_INIT_CMD[$i]}")
        i=$((i + 1))
      done
    fi
    livekit_init_argv+=( ${LIVEKIT_INIT_ARGS[@]+"${LIVEKIT_INIT_ARGS[@]}"} )
    livekit_init_user=()
    if [ -n "$LIVEKIT_INIT_USER" ]; then
      livekit_init_user=(--user "$LIVEKIT_INIT_USER")
    fi

    docker run --rm ${platform_args[@]+"${platform_args[@]}"} \
      ${livekit_init_user[@]+"${livekit_init_user[@]}"} \
      ${livekit_init_entrypoint[@]+"${livekit_init_entrypoint[@]}"} \
      -v "$work/rtc-livekit-template:${LIVEKIT_INIT_TEMPLATE_DIR}:ro" \
      -v "$work/rtc-livekit-config:${LIVEKIT_INIT_OUT_DIR}" \
      --env-file "$work/rtc-livekit-init.env" \
      "$LIVEKIT_INIT_IMAGE" ${livekit_init_argv[@]+"${livekit_init_argv[@]}"} \
      || fail "the rendered LiveKit config init container ($LIVEKIT_INIT_IMAGE) failed"

    livekit_config="$work/rtc-livekit-config/$LIVEKIT_CONFIG_KEY"
    [ -f "$livekit_config" ] \
      || fail "the rendered LiveKit init container produced no $LIVEKIT_CONFIG_KEY under $LIVEKIT_INIT_OUT_DIR"
    if grep -oE '\$\{[A-Za-z_][A-Za-z0-9_]*\}' "$livekit_config" \
        > "$work/rtc-livekit-placeholders"; then
      fail "the substituted livekit.yaml still contains unresolved placeholder(s): $(sort -u "$work/rtc-livekit-placeholders" | tr '\n' ' ')"
    fi

    # The pod-mode ports are published on loopback so the readiness probe can
    # talk to the container; UDP media is deliberately not published or probed.
    livekit_net=()
    livekit_publish=()
    livekit_probe_port=""
    if [ "$LIVEKIT_HOST_NETWORK" = "1" ]; then
      livekit_net=(--network host)
      livekit_probe_port="$LIVEKIT_READY_PORT"
    else
      next_rtc_port=$((19080 + index * 20))
      for rtc_port in ${LIVEKIT_TCP_PORTS[@]+"${LIVEKIT_TCP_PORTS[@]}"}; do
        host_rtc_port=$(free_port "$next_rtc_port")
        next_rtc_port=$((host_rtc_port + 1))
        livekit_publish+=(-p "127.0.0.1:${host_rtc_port}:${rtc_port}")
        if [ "$rtc_port" = "$LIVEKIT_READY_PORT" ]; then
          livekit_probe_port="$host_rtc_port"
        fi
      done
      [ -n "$livekit_probe_port" ] \
        || fail "the LiveKit readiness probe names port $LIVEKIT_READY_PORT, which is not a rendered TCP port"
    fi

    livekit_entrypoint=()
    livekit_argv=()
    if [ "${#LIVEKIT_CMD[@]}" -gt 0 ]; then
      livekit_entrypoint=(--entrypoint "${LIVEKIT_CMD[0]}")
      i=1
      while [ "$i" -lt "${#LIVEKIT_CMD[@]}" ]; do
        livekit_argv+=("${LIVEKIT_CMD[$i]}")
        i=$((i + 1))
      done
    fi
    livekit_argv+=( ${LIVEKIT_ARGS[@]+"${LIVEKIT_ARGS[@]}"} )
    livekit_user=()
    if [ -n "$LIVEKIT_USER" ]; then
      livekit_user=(--user "$LIVEKIT_USER")
    fi
    livekit_env_args=()
    if [ -s "$work/rtc-livekit.env" ]; then
      livekit_env_args=(--env-file "$work/rtc-livekit.env")
    fi

    livekit_container="${container}-livekit"
    docker run -d --name "$livekit_container" \
      ${platform_args[@]+"${platform_args[@]}"} \
      ${livekit_user[@]+"${livekit_user[@]}"} \
      ${livekit_net[@]+"${livekit_net[@]}"} \
      --read-only --tmpfs /tmp:rw,mode=1777 \
      -v "$work/rtc-livekit-config:${LIVEKIT_CONFIG_DIR}:ro" \
      ${livekit_publish[@]+"${livekit_publish[@]}"} \
      ${livekit_env_args[@]+"${livekit_env_args[@]}"} \
      ${livekit_entrypoint[@]+"${livekit_entrypoint[@]}"} \
      "$LIVEKIT_IMAGE" ${livekit_argv[@]+"${livekit_argv[@]}"} >/dev/null \
      || fail "the rendered LiveKit container could not be started from $LIVEKIT_IMAGE"

    echo "     rtc    livekit $LIVEKIT_IMAGE (ready ${LIVEKIT_READY_SCHEME}://127.0.0.1:${livekit_probe_port}${LIVEKIT_READY_PATH})"
    wait_http "the LiveKit server" "$livekit_container" \
      "$LIVEKIT_READY_SCHEME" "$livekit_probe_port" "$LIVEKIT_READY_PATH"

    # A host-network LiveKit holds a fixed node port; remove it now so the next
    # fixture can start its own.
    docker rm -f "$livekit_container" >/dev/null
    livekit_container=""
  fi

  if [ "$HAVE_JWT" = "1" ]; then
    jwt_entrypoint=()
    jwt_argv=()
    if [ "${#JWT_CMD[@]}" -gt 0 ]; then
      jwt_entrypoint=(--entrypoint "${JWT_CMD[0]}")
      i=1
      while [ "$i" -lt "${#JWT_CMD[@]}" ]; do
        jwt_argv+=("${JWT_CMD[$i]}")
        i=$((i + 1))
      done
    fi
    jwt_argv+=( ${JWT_ARGS[@]+"${JWT_ARGS[@]}"} )
    jwt_user=()
    if [ -n "$JWT_USER" ]; then
      jwt_user=(--user "$JWT_USER")
    fi
    jwt_env_args=()
    if [ -s "$work/rtc-jwt.env" ]; then
      jwt_env_args=(--env-file "$work/rtc-jwt.env")
    fi
    jwt_host_port=$(free_port $((21080 + index * 10)))

    jwt_container="${container}-jwt"
    docker run -d --name "$jwt_container" \
      ${platform_args[@]+"${platform_args[@]}"} \
      ${jwt_user[@]+"${jwt_user[@]}"} \
      --read-only --tmpfs /tmp:rw,mode=1777 \
      ${jwt_env_args[@]+"${jwt_env_args[@]}"} \
      -p "127.0.0.1:${jwt_host_port}:${JWT_READY_PORT}" \
      ${jwt_entrypoint[@]+"${jwt_entrypoint[@]}"} \
      "$JWT_IMAGE" ${jwt_argv[@]+"${jwt_argv[@]}"} >/dev/null \
      || fail "the rendered JWT container could not be started from $JWT_IMAGE"

    echo "     rtc    jwt $JWT_IMAGE (ready ${JWT_READY_SCHEME}://127.0.0.1:${jwt_host_port}${JWT_READY_PATH})"
    wait_http "the JWT service" "$jwt_container" \
      "$JWT_READY_SCHEME" "$jwt_host_port" "$JWT_READY_PATH"

    docker rm -f "$jwt_container" >/dev/null
    jwt_container=""
  fi

  # 7. The online-backup path, only for a config that turns it on: the rendered
  #    sidecar when its schedule fires inside the wait window, otherwise the
  #    crontab's own command once.
  backup_evidence=""
  backup_via=""
  if [ -n "$BACKUP_PATH" ]; then
    if [ -n "$BACKUP_FALLBACK" ]; then
      echo "     backup $BACKUP_PATH via admin_signal_execute=$SIGNAL_EXECUTE; $BACKUP_FALLBACK - running ${SIGNAL_CMD[*]:-} from $SIGNAL_IMAGE"
      docker run --rm --pid="container:$container" "$SIGNAL_IMAGE" \
        ${SIGNAL_CMD[@]+"${SIGNAL_CMD[@]}"} \
        || fail "the rendered crontab command (${SIGNAL_CMD[*]:-}) failed in the server's PID namespace"
      backup_via="the rendered crontab's signal"
    else
      # The crontab ConfigMap the way a kubelet projects it: its keys as files
      # in the directory the sidecar mounts. crond ignores a spool file that is
      # not owned by root, so the render's own image places them as root - a
      # file written by the runner would make this check look, not test.
      spool="$work/crontabs"
      mkdir -p "$spool"
      chmod 777 "$spool"
      docker run --rm --user 0:0 --entrypoint sh \
        -v "$work/crontab-src:/src:ro" -v "$spool:$SIDECAR_SPOOL" \
        "$SIDECAR_IMAGE" -c 'for f in /src/*; do cp "$f" "$1"/; done' sh "$SIDECAR_SPOOL" \
        || fail "the rendered crontab ConfigMap could not be projected into $SIDECAR_SPOOL"

      # Capabilities the same way round as the manifest: every one dropped, the
      # rendered few added back. Docker's default set has to go, or the sidecar
      # under test would hold more power than the pod's.
      cap_args=()
      caps_text=""
      for cap in ${SIDECAR_CAPS[@]+"${SIDECAR_CAPS[@]}"}; do
        cap_args+=(--cap-add "$cap")
        caps_text="${caps_text:+$caps_text }$cap"
      done

      sidecar_entrypoint=()
      sidecar_argv=()
      if [ "${#SIDECAR_CMD[@]}" -gt 0 ]; then
        sidecar_entrypoint=(--entrypoint "${SIDECAR_CMD[0]}")
        i=1
        while [ "$i" -lt "${#SIDECAR_CMD[@]}" ]; do
          sidecar_argv+=("${SIDECAR_CMD[$i]}")
          i=$((i + 1))
        done
      fi
      sidecar_argv+=( ${SIDECAR_ARGS[@]+"${SIDECAR_ARGS[@]}"} )

      sidecar_user=()
      if [ -n "$SIDECAR_USER" ]; then
        sidecar_user=(--user "$SIDECAR_USER")
      fi

      echo "     backup $BACKUP_PATH via admin_signal_execute=$SIGNAL_EXECUTE; starting the rendered sidecar ($SIDECAR_IMAGE ${SIDECAR_CMD[*]:-} ${SIDECAR_ARGS[*]:-}, user=${SIDECAR_USER:-image default}, caps=${caps_text:-none}), schedule '$SIDECAR_SCHEDULE'"
      backup_container="${container}-backup"
      docker run -d --name "$backup_container" --pid="container:$container" \
        ${sidecar_user[@]+"${sidecar_user[@]}"} \
        --cap-drop ALL ${cap_args[@]+"${cap_args[@]}"} --read-only \
        -v "$spool:$SIDECAR_SPOOL:ro" \
        ${sidecar_entrypoint[@]+"${sidecar_entrypoint[@]}"} \
        "$SIDECAR_IMAGE" ${sidecar_argv[@]+"${sidecar_argv[@]}"} >/dev/null \
        || fail "the rendered backup sidecar could not be started from $SIDECAR_IMAGE"
      backup_via="the rendered sidecar's job (schedule '$SIDECAR_SCHEDULE')"
    fi

    backup_start=$SECONDS
    while :; do
      # The mount starts empty (the scratch dir is recreated per fixture), so
      # anything under meta/ is a repository this signal created - the backup
      # engine names its entries <path>/meta/<id>. The nested form is accepted
      # too, so a layout change does not turn into a timeout.
      meta=("$work/backup"/meta/* "$work/backup"/*/meta/*)
      if [ "${#meta[@]}" -gt 0 ]; then
        break
      fi
      if [ "$(docker inspect -f '{{.State.Running}}' "$container")" != "true" ]; then
        fail "the server died while handling the backup signal"
      fi
      [ $((SECONDS - backup_start)) -lt "$backup_window" ] || fail "no backup repository (meta/) appeared under $BACKUP_PATH within ${backup_window}s of $backup_via"
      sleep 1
    done
    if [ -n "$backup_container" ]; then
      # The verdict is in; the sidecar itself is no longer needed.
      docker rm -f "$backup_container" >/dev/null
      backup_container=""
    fi
    backup_evidence=$(docker logs "$container" 2>&1 | grep -o 'Created database backup.*' | tail -1 || true)
    echo "     backup ok after $((SECONDS - backup_start))s: ${backup_evidence:-a backup repository exists under $BACKUP_PATH}"

    # 8. The documented restore drill, on the backup that just appeared: a
    #    one-shot server with the rendered image, entrypoint, user, env and
    #    config, the backup repository read-write, and a fresh database path in
    #    place of the live tmpfs. It restores the newest backup, exits because
    #    of `--execute`, and has to log `Restored database backup`.
    restore_db="$work/restore-db"
    mkdir -p "$restore_db"
    chmod 777 "$restore_db"
    restore_container="${container}-restore"
    echo "     restore $BACKUP_PATH -> $DB_PATH (fresh $restore_db; the live server keeps its own)"
    docker run -d --name "$restore_container" \
      ${main_entrypoint[@]+"${main_entrypoint[@]}"} \
      ${main_user[@]+"${main_user[@]}"} \
      --read-only --tmpfs /tmp:rw,mode=1777 \
      --env-file "$work/env.list" \
      -v "$work/substituted:${CONFIG_DIR}:ro" \
      -v "$restore_db:${DB_PATH}" \
      ${backup_mount[@]+"${backup_mount[@]}"} \
      "$image" --restore-backup --maintenance --execute "server shutdown" >/dev/null \
      || fail "the restore container could not be started from $image"

    restore_start=$SECONDS
    while [ "$(docker inspect -f '{{.State.Running}}' "$restore_container")" = "true" ]; do
      [ $((SECONDS - restore_start)) -lt "${RUNTIME_CHECK_TIMEOUT:-180}" ] \
        || fail "the restore container was still running after ${RUNTIME_CHECK_TIMEOUT:-180}s (a missing --execute leaves the server in maintenance mode)"
      sleep 1
    done
    restore_rc=$(docker inspect -f '{{.State.ExitCode}}' "$restore_container")
    [ "$restore_rc" = "0" ] \
      || fail "the restore container exited $restore_rc instead of 0"
    restore_evidence=$(docker logs "$restore_container" 2>&1 | grep -o 'Restored database backup.*' | tail -1 || true)
    [ -n "$restore_evidence" ] \
      || fail "the restore container exited 0 but logged no 'Restored database backup' line"
    docker rm -f "$restore_container" >/dev/null
    restore_container=""
    echo "     restore ok after $((SECONDS - restore_start))s: $restore_evidence"

    # The restored files have to be a readable database: a normal start with the
    # same image, entrypoint, user, env and config but $restore_db at the
    # database path must pass the rendered probe and readiness URL.
    restored_container="${container}-restored"
    restored_port=$(free_port $((host_port + 10)))
    restored_started=""
    for _ in 1 2 3 4 5; do
      if run_err=$(docker run -d --name "$restored_container" \
          ${main_entrypoint[@]+"${main_entrypoint[@]}"} \
          ${main_user[@]+"${main_user[@]}"} \
          --read-only --tmpfs /tmp:rw,mode=1777 \
          --env-file "$work/env.list" \
          -v "$work/substituted:${CONFIG_DIR}:ro" \
          -v "$restore_db:${DB_PATH}" \
          ${backup_mount[@]+"${backup_mount[@]}"} \
          -p "127.0.0.1:${restored_port}:${MAIN_PORT}" \
          "$image" ${main_argv[@]+"${main_argv[@]}"} 2>&1 >/dev/null); then
        restored_started=1
        break
      fi
      case "$run_err" in
        *"port is already allocated"* | *"address already in use"*)
          docker rm -f "$restored_container" >/dev/null 2>&1 || true
          restored_port=$(free_port $((restored_port + 1)))
          ;;
        *) break ;;
      esac
    done
    [ -n "$restored_started" ] \
      || fail "the restored server could not be started: ${run_err:-docker run failed}"

    if [ "${#PROBE_CMD[@]}" -gt 0 ]; then
      restored_deadline=$((SECONDS + ${RUNTIME_CHECK_TIMEOUT:-180}))
      while ! docker exec "$restored_container" ${PROBE_CMD[@]+"${PROBE_CMD[@]}"} >/dev/null 2>&1; do
        if [ "$(docker inspect -f '{{.State.Running}}' "$restored_container")" != "true" ]; then
          fail "the restored server exited on its own (exit code $(docker inspect -f '{{.State.ExitCode}}' "$restored_container")) instead of serving"
        fi
        [ "$SECONDS" -lt "$restored_deadline" ] \
          || fail "the rendered probe command never exited 0 on the restored server within ${RUNTIME_CHECK_TIMEOUT:-180}s"
        sleep 1
      done
    fi
    echo "     restored server serves $ready_scheme://127.0.0.1:${restored_port}${READY_PATH} (probe [${PROBE_CMD[*]:-none}])"
    wait_http "the restored server" "$restored_container" "$ready_scheme" "$restored_port" "$READY_PATH"
    docker rm -f "$restored_container" >/dev/null
    restored_container=""
  elif [ -n "$BACKUP_SKIP" ]; then
    echo "     backup skipped: $BACKUP_SKIP"
  fi

  echo "OK   $values $image ${PROBE_KIND:-no-probe}${PROBE_KIND:+:}[${PROBE_CMD[*]:-}] $READY_PATH -> $code${backup_evidence:+ | $backup_evidence}"
  if [ "${GITHUB_ACTIONS:-}" != "true" ]; then
    docker logs "$container" 2>&1 | grep -o 'Listening on .*' | tail -1 || true
  fi

  docker rm -f "$container" >/dev/null
  container=""
  # The backup repository is written by the pod's uid inside a bind mount, so on
  # a Linux runner some of it may survive as files the runner cannot unlink;
  # that is scratch space in the runner's temp dir, never a reason to fail.
  rm -rf "$work" 2>/dev/null || true
  endgroup
done

if [ "$fixtures" -eq 0 ]; then
  echo "::error::no fixtures matched $chart_dir/ci/*-values.yaml - this job would pass without checking anything"
  exit 1
fi
echo "runtime check passed for $fixtures fixture(s)"
