{{/* vim: set filetype=mustache: */}}
{{/*
Expand the name of the chart.
*/}}
{{- define "tuwunel.name" -}}
  {{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{/*
Create a default fully qualified app name.
We truncate at 63 chars because some Kubernetes name fields are limited to this (by the DNS naming spec).
If release name contains chart name it will be used as a full name.
*/}}
{{- define "tuwunel.fullname" -}}
  {{- if .Values.fullnameOverride -}}
    {{- .Values.fullnameOverride | trunc 63 | trimSuffix "-" -}}
  {{- else -}}
    {{- $name := default .Chart.Name .Values.nameOverride -}}
    {{- if contains $name .Release.Name -}}
      {{- .Release.Name | trunc 63 | trimSuffix "-" -}}
    {{- else -}}
      {{- printf "%s-%s" .Release.Name $name | trunc 63 | trimSuffix "-" -}}
    {{- end -}}
  {{- end -}}
{{- end -}}

{{/*
Create chart name and version as used by the chart label.
*/}}
{{- define "tuwunel.chart" -}}
  {{- printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{/*
Generate all the labels for chart-deployed resources
*/}}
{{- define "tuwunel.labels" -}}
{{- include "tuwunel.assertNoReservedLabels" (default (dict) .Values.extraLabels) -}}
app.kubernetes.io/name: {{ template "tuwunel.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
helm.sh/chart: {{ template "tuwunel.chart" . }}
{{ with .Values.extraLabels }}{{ toYaml . }}{{ end }}
{{- end -}}

{{/*
The labels a pod template may carry.

This is `tuwunel.selectorLabels` plus the metadata labels a pod may have, minus
`helm.sh/chart`: the chart version on a pod template changes the StatefulSet
revision and recreates the single homeserver pod on every chart release, while
the version is already covered by the release metadata on the object.
`extraLabels` is appended here, after the reserved-key guard, so a user label
can never duplicate a selector key. The guard also checks `podLabels`, the
per-workload map the pod templates merge themselves; the helper does not emit
it, because the same helper serves the RTC pods and they must not inherit the
homeserver's pod labels. Callers add their component label after this include.

Usage: {{ include "tuwunel.podLabels" . }}
*/}}
{{- define "tuwunel.podLabels" -}}
{{- include "tuwunel.assertNoReservedLabels" (default (dict) .Values.extraLabels) -}}
{{- include "tuwunel.assertNoReservedLabels" (default (dict) .Values.podLabels) -}}
app.kubernetes.io/name: {{ template "tuwunel.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
{{ with .Values.extraLabels }}{{ toYaml . }}{{ end }}
{{- end }}

{{/*
The labels that decide which pod a workload or a Service owns.

This set has to stay identical for the whole life of a release, so it is
deliberately smaller than `tuwunel.labels`: nothing here may come from the chart
version or from the release metadata. `spec.selector` is immutable on a
StatefulSet and on a Deployment, so `helm.sh/chart` in it - it carries the chart
version - turns the next `helm upgrade` into

    Deployment.apps "..." is invalid: spec.selector: Invalid value: ...: field is immutable

and a Service that selects on the chart version loses every endpoint between
the moment the new selector is applied and the moment its first new pod is
Ready. `extraLabels` is metadata as well and stays out, or changing it would
break the selector it was never meant to touch.

Metadata labels, pod template labels and every other label site keep using
`tuwunel.labels`, which is a superset of this (a pod template must carry at
least its own selector).

Usage: {{ include "tuwunel.selectorLabels" . }}, plus the component label the
resource belongs to.
*/}}
{{- define "tuwunel.selectorLabels" -}}
app.kubernetes.io/name: {{ template "tuwunel.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end -}}

{{/*
Render a value as a Kubernetes host field.

The values the chart builds host fields from are Matrix names, and a Matrix
server name may carry a port (`matrix.example.com:8448`) - but the fields that
consume it are not Matrix fields: `Ingress.spec.rules[].host`,
`Ingress.spec.tls[].hosts[]` and `HTTPRoute.spec.hostnames[]` take a bare
hostname, the API server refuses a port, and a port would end up in the
certificate's SNI name as well. So the port is dropped here, once, for every
host field the chart renders (the delegated domain used to be normalised in the
templates themselves).

A scheme is never part of a host field, and unlike a port there is nothing to
strip to turn one into a name: guessing which host the user meant behind
`https://` would put a name in the manifest that appears nowhere in the values,
and it would disagree with `TUWUNEL_SERVER_NAME`/`config.toml`, which keep the
configured value. So the render fails instead, naming the label and the value.

Usage: {{ include "tuwunel.host" (dict "value" .Values.server_name "label" "server_name") }}
*/}}
{{- define "tuwunel.host" -}}
  {{- $value := .value | toString -}}
  {{- $labelName := .label -}}
  {{- if contains "://" (lower $value) -}}
    {{- fail (printf "%s must be a bare hostname, not a URL: %q" $labelName $value) -}}
  {{- end -}}
  {{- $host := mustRegexReplaceAll ":[0-9]+$" $value "" | lower -}}
  {{- $name := $host -}}
  {{- if hasPrefix "*." $host -}}
    {{- if not .allowWildcard -}}
      {{- fail (printf "%s must not be a wildcard hostname: %q" $labelName $value) -}}
    {{- end -}}
    {{- $name = trimPrefix "*." $host -}}
  {{- end -}}
  {{- if or (eq $name "") (hasPrefix "[" $name) (hasSuffix "." $name) (gt (len $host) 253) -}}
    {{- fail (printf "%s must be a DNS hostname (lowercase RFC 1123 labels, no IP literal and no trailing dot): %q" $labelName $value) -}}
  {{- end -}}
  {{- if regexMatch "^([0-9]{1,3}\\.){3}[0-9]{1,3}$" $name -}}
    {{- fail (printf "%s must be a DNS hostname, not an IP address: %q" $labelName $value) -}}
  {{- end -}}
  {{- range $label := splitList "." $name -}}
    {{- if or (eq $label "") (gt (len $label) 63) (not (regexMatch "^[a-z0-9]([a-z0-9-]*[a-z0-9])?$" $label)) -}}
      {{- fail (printf "%s must be a DNS hostname (lowercase RFC 1123 labels, no IP literal and no trailing dot): %q" $labelName $value) -}}
    {{- end -}}
  {{- end -}}
  {{- $host -}}
{{- end }}

{{/*
Refuse the upgrade the API server would refuse, with the commands that fix it.

Charts at 2.0.1 and below selected pods with the full `tuwunel.labels` set, so
`spec.selector.matchLabels` of the live StatefulSet and of the two RTC
Deployments carries `helm.sh/chart: tuwunel-<chart version>`. That value changes
on every chart release and a workload's selector is immutable, so the first
upgrade of such a release fails at the API server with

    spec.selector: Invalid value: ...: field is immutable

which names neither the cause nor a way out. The state that produces it is
readable from the cluster before anything is applied, so the render reads it and
fails here instead, printing the one-time commands.

`lookup` returns an empty map whenever there is no cluster to ask (`helm
template` and `helm lint`, which is what CI runs, and `helm install`, where the
objects do not exist yet), so this only ever fires on an upgrade of a release
that still carries the old selector. Once the commands have run, the recreated
objects carry the new selector and the check stays silent for good.

Usage (rendered from a template that always renders, see statefulset.yaml):
{{ include "tuwunel.assert-selector-migration" . }}
*/}}
{{- define "tuwunel.assert-selector-migration" -}}
  {{- $fullname := include "tuwunel.fullname" . -}}
  {{- $candidates := list (dict "kind" "StatefulSet" "name" $fullname) -}}
  {{- if .Values.rtc.enabled -}}
    {{- $candidates = append $candidates (dict "kind" "Deployment" "name" (printf "%s-jwt" $fullname)) -}}
    {{- $candidates = append $candidates (dict "kind" "Deployment" "name" (printf "%s-livekit" $fullname)) -}}
  {{- end -}}
  {{- $commands := list -}}
  {{- range $candidate := $candidates -}}
    {{- $live := lookup "apps/v1" $candidate.kind $.Release.Namespace $candidate.name -}}
    {{- if hasKey (dig "spec" "selector" "matchLabels" (dict) $live) "helm.sh/chart" -}}
      {{- if eq $candidate.kind "StatefulSet" -}}
        {{- $commands = append $commands (printf "kubectl -n %s delete statefulset %s --cascade=orphan" $.Release.Namespace $candidate.name) -}}
      {{- else -}}
        {{- $commands = append $commands (printf "kubectl -n %s delete deployment %s" $.Release.Namespace $candidate.name) -}}
      {{- end -}}
    {{- end -}}
  {{- end -}}
  {{- if $commands -}}
    {{- fail (printf "the live release still selects its pods with the chart version in spec.selector.matchLabels, which chart 2.0.1 and older rendered from helm.sh/chart. A workload's selector is immutable, so the API server refuses this upgrade (\"spec.selector: Invalid value: ...: field is immutable\"). Run the commands below once and start the upgrade again.\n\n  %s\n\nThe StatefulSet keeps its pod: --cascade=orphan leaves it running under the same name and the recreated StatefulSet adopts it, so the database on the PersistentVolumeClaim is never touched. Deleting the Deployments recreates their pods, which is a couple of seconds without RTC media forwarding." (join "\n  " $commands)) -}}
  {{- end -}}
{{- end -}}

{{/*
Refuse a label map that would duplicate a label the chart renders itself.

`extraLabels` and `podLabels` are appended after the standard labels, so a key
the chart already emits would appear twice in the manifest: YAML parsers keep
the last value, the selector keeps the chart's value, and the result is either
a workload whose pod template no longer matches its immutable selector or a
metadata label that silently contradicts the release. The reserved set covers
both maps, so the message names them both.

Usage: {{ include "tuwunel.assertNoReservedLabels" (default (dict) .Values.extraLabels) }}
*/}}
{{- define "tuwunel.assertNoReservedLabels" -}}
  {{- $reserved := list "app.kubernetes.io/name" "app.kubernetes.io/instance" "app.kubernetes.io/component" "app.kubernetes.io/managed-by" "helm.sh/chart" -}}
  {{- range $key, $value := (default (dict) .) -}}
    {{- if has $key $reserved -}}
      {{- fail (printf "extraLabels and podLabels must not set the reserved label %q (value %q): the chart renders it from the release, and a second key would duplicate it" $key $value) -}}
    {{- end -}}
  {{- end -}}
{{- end -}}

{{/*
Refuse a pod annotation that would duplicate a chart-owned checksum.

The checksum annotations are rollout triggers: the chart computes them from the
rendered configuration, so a user-supplied duplicate either freezes a pod on an
old configuration or forces a restart on every render. The homeserver and the
LiveKit pod are the two annotation sites.

Usage: {{ include "tuwunel.assertNoReservedPodAnnotations" (default (dict) .Values.podAnnotations) }}
*/}}
{{- define "tuwunel.assertNoReservedPodAnnotations" -}}
  {{- $reserved := list "checksum/config" "checksum/livekit-config" -}}
  {{- range $key, $value := (default (dict) .) -}}
    {{- if has $key $reserved -}}
      {{- fail (printf "podAnnotations must not set the reserved annotation %q (value %q): the chart computes it to decide when the pod has to restart" $key $value) -}}
    {{- end -}}
  {{- end -}}
{{- end -}}

{{/*
Validate one five-field cron expression before it becomes a crontab line.

The values schema only checks the five-field shape; busybox crond accepts a
spool file whose fields are nonsense and simply never fires the job, so a typo
would silently disable scheduled backups. This parser accepts `*`, numeric
values, comma lists, `a-b` ranges, and `/step` on `*` or a range, checks each
field's bounds and rejects reversed ranges and zero steps. Month and weekday
names are not accepted: the chart documents numeric cron only.

The values schema accepts any whitespace between the fields (and a block scalar
adds a trailing newline), while busybox crond splits a spool line on single
spaces: `0  3 * * *` would reach the crontab as six fields and the job would
never fire. So every whitespace run is collapsed before validation, and the
caller writes the returned expression rather than the configured string.

Usage: {{ include "tuwunel.cronNormalized" .Values.backup.schedule }}
*/}}
{{- define "tuwunel.cronNormalized" -}}
  {{- $expr := . | toString -}}
  {{- $fields := splitList " " (regexReplaceAll "\\s+" (trim $expr) " ") -}}
  {{- if ne (len $fields) 5 -}}
    {{- fail (printf "backup.schedule must be a five-field cron expression, got %d fields: %q" (len $fields) $expr) -}}
  {{- end -}}
  {{- $bounds := list (list 0 59) (list 0 23) (list 1 31) (list 1 12) (list 0 7) -}}
  {{- $names := list "minute" "hour" "day-of-month" "month" "day-of-week" -}}
  {{- range $index, $field := $fields -}}
    {{- $low := index (index $bounds $index) 0 -}}
    {{- $high := index (index $bounds $index) 1 -}}
    {{- if eq $field "" -}}
      {{- fail (printf "backup.schedule has an empty %s field: %q" (index $names $index) $expr) -}}
    {{- end -}}
    {{- range $token := splitList "," $field -}}
      {{- if eq $token "" -}}
        {{- fail (printf "backup.schedule has an empty list item in the %s field: %q" (index $names $index) $expr) -}}
      {{- end -}}
      {{- $base := $token -}}
      {{- if contains "/" $token -}}
        {{- $stepParts := splitList "/" $token -}}
        {{- if ne (len $stepParts) 2 -}}
          {{- fail (printf "backup.schedule has a malformed step in the %s field (%q): %q" (index $names $index) $token $expr) -}}
        {{- end -}}
        {{- $base = index $stepParts 0 -}}
        {{- $step := index $stepParts 1 -}}
        {{- if not (regexMatch "^[0-9]+$" $step) -}}
          {{- fail (printf "backup.schedule has a non-numeric step in the %s field (%q): %q" (index $names $index) $token $expr) -}}
        {{- end -}}
        {{- if le (atoi $step) 0 -}}
          {{- fail (printf "backup.schedule has a zero step in the %s field (%q): %q" (index $names $index) $token $expr) -}}
        {{- end -}}
        {{- if and (ne $base "*") (not (regexMatch "^[0-9]+-[0-9]+$" $base)) -}}
          {{- fail (printf "backup.schedule uses a step on %q in the %s field; a step needs * or a range: %q" $base (index $names $index) $expr) -}}
        {{- end -}}
      {{- end -}}
      {{- if eq $base "*" -}}
      {{- else if regexMatch "^[0-9]+$" $base -}}
        {{- $value := atoi $base -}}
        {{- if or (lt $value $low) (gt $value $high) -}}
          {{- fail (printf "backup.schedule has %q out of range %d-%d in the %s field: %q" $base $low $high (index $names $index) $expr) -}}
        {{- end -}}
      {{- else if regexMatch "^[0-9]+-[0-9]+$" $base -}}
        {{- $rangeParts := splitList "-" $base -}}
        {{- $from := atoi (index $rangeParts 0) -}}
        {{- $to := atoi (index $rangeParts 1) -}}
        {{- if or (lt $from $low) (gt $to $high) -}}
          {{- fail (printf "backup.schedule has %q out of range %d-%d in the %s field: %q" $base $low $high (index $names $index) $expr) -}}
        {{- end -}}
        {{- if gt $from $to -}}
          {{- fail (printf "backup.schedule has a reversed range %q in the %s field: %q" $base (index $names $index) $expr) -}}
        {{- end -}}
      {{- else -}}
        {{- fail (printf "backup.schedule has a non-numeric token %q in the %s field: %q" $base (index $names $index) $expr) -}}
      {{- end -}}
    {{- end -}}
  {{- end -}}
  {{- join " " $fields -}}
{{- end }}

{{/*
Validate a cron expression without returning it (kept for callers that only
need the check; the crontab template uses `tuwunel.cronNormalized`).

Usage: {{ include "tuwunel.assertCron" .Values.backup.schedule }}
*/}}
{{- define "tuwunel.assertCron" -}}
  {{- $_ := include "tuwunel.cronNormalized" . -}}
{{- end }}

{{/*
Turn a CPU limit into a positive Tokio worker count.

The previous inline branch treated the string "2" as 2 millicores (1 thread)
and only rounded the `m` form; Kubernetes quantities are the opposite: a bare
number is cores and only the `m` suffix is millicores. Fractional cores round
up, so 1500m and 0.5 both get a thread. A limit of zero or an unparseable value
fails, because a zero-worker runtime cannot serve.

Usage: {{ include "tuwunel.tokioThreads" .Values.resources.limits.cpu }}
*/}}
{{- define "tuwunel.tokioThreads" -}}
  {{- $text := trim (toString .) -}}
  {{- $threads := 0 -}}
  {{- if hasSuffix "m" $text -}}
    {{- $millis := trimSuffix "m" $text -}}
    {{- if not (regexMatch "^[0-9]+(\\.[0-9]+)?$" $millis) -}}
      {{- fail (printf "resources.limits.cpu must be a positive CPU quantity such as \"1500m\" or \"2\": got %q" $text) -}}
    {{- end -}}
    {{- if le (float64 $millis) 0.0 -}}
      {{- fail (printf "resources.limits.cpu must be greater than zero: got %q" $text) -}}
    {{- end -}}
    {{- $threads = int64 (ceil (divf (float64 $millis) 1000.0)) -}}
  {{- else -}}
    {{- if not (regexMatch "^[0-9]+(\\.[0-9]+)?$" $text) -}}
      {{- fail (printf "resources.limits.cpu must be a positive CPU quantity such as \"1500m\" or \"2\": got %q" $text) -}}
    {{- end -}}
    {{- if le (float64 $text) 0.0 -}}
      {{- fail (printf "resources.limits.cpu must be greater than zero: got %q" $text) -}}
    {{- end -}}
    {{- $threads = int64 (ceil (float64 $text)) -}}
  {{- end -}}
  {{- if lt $threads 1 -}}
    {{- fail (printf "resources.limits.cpu must yield at least one worker thread: got %q" $text) -}}
  {{- end -}}
  {{- printf "%d" $threads -}}
{{- end -}}

{{/*
Render an image reference, preferring an immutable digest.

`digest` is optional; when set it wins over `tag`, because a digest cannot be
re-tagged underneath the release. A tag stays for the humans and for older
registries that do not expose one. Do not `tpl` the tag here: the main-image
caller applies its existing `tpl` before calling, and an image dict from values
is data, not a template.

Usage: {{ include "tuwunel.image" (dict "repository" .Values.image.repository "tag" .Values.image.tag "digest" .Values.image.digest) }}
*/}}
{{- define "tuwunel.image" -}}
  {{- $repository := toString .repository -}}
  {{- if .digest -}}
    {{- printf "%s@%s" $repository (toString .digest) -}}
  {{- else -}}
    {{- printf "%s:%s" $repository (toString .tag) -}}
  {{- end -}}
{{- end -}}

{{/*
Resolve the one LiveKit credential map both RTC pods read.

The homeserver substitutes its keys into [global.livekit] and the LiveKit pod
uses the same map for its own environment, so two different maps would make the
token issuer and the media server disagree. `rtc.native.envFromSecret` wins when
native tokens are enabled and it is set, otherwise the map falls back to
`rtc.livekit.envFromSecret` (the documented cutover keeps a native release on one
value). Both maps must match when both are set. The helper returns `toYaml` of
the map because a template can only return a string; callers take it back with
`fromYaml (include "tuwunel.livekitSecret" .)`.

Usage: {{ $secret := fromYaml (include "tuwunel.livekitSecret" .) }}
*/}}
{{- define "tuwunel.livekitSecret" -}}
  {{- $rtc := default (dict) .Values.rtc -}}
  {{- $nativeCfg := default (dict) (index $rtc "native") -}}
  {{- $livekitCfg := default (dict) (index $rtc "livekit") -}}
  {{- $native := default (dict) (index $nativeCfg "envFromSecret") -}}
  {{- $livekit := default (dict) (index $livekitCfg "envFromSecret") -}}
  {{- $nativeEnabled := default false (index $nativeCfg "enabled") -}}
  {{- if and $native $livekit (not (deepEqual $native $livekit)) -}}
    {{- fail (printf "rtc.native.envFromSecret (%s) and rtc.livekit.envFromSecret (%s) disagree: both RTC pods read one credential map, so set the same LIVEKIT_KEY/LIVEKIT_SECRET in both or in the one that is enabled" (toJson $native) (toJson $livekit)) -}}
  {{- end -}}
  {{- $resolved := $livekit -}}
  {{- if and $nativeEnabled $native -}}
    {{- $resolved = $native -}}
  {{- end -}}
  {{- if default false (index $rtc "enabled") -}}
    {{- if not (and (hasKey $resolved "LIVEKIT_KEY") (hasKey $resolved "LIVEKIT_SECRET")) -}}
      {{- if $nativeEnabled -}}
        {{- fail (printf "rtc.native.enabled needs LIVEKIT_KEY and LIVEKIT_SECRET: set both in rtc.native.envFromSecret (or rtc.livekit.envFromSecret) so the init container can substitute them into [global.livekit] (resolved credential map: %s)" (toJson $resolved)) -}}
      {{- else -}}
        {{- fail (printf "rtc.livekit.envFromSecret needs LIVEKIT_KEY and LIVEKIT_SECRET when rtc.enabled is true: the LiveKit server and the homeserver read the same map (resolved credential map: %s)" (toJson $resolved)) -}}
      {{- end -}}
    {{- end -}}
  {{- end -}}
  {{- toYaml $resolved -}}
{{- end -}}

{{/*
The ServiceAccount name the chart's pods should run as.

An explicit name wins; otherwise the chart's own account exists when
`serviceAccount.create` is set, and its name is the release's fullname. An
empty result means there is nothing to attach, so callers omit
`serviceAccountName` rather than emitting an empty string.

Usage: {{ $sa := include "tuwunel.serviceAccountName" . }}{{ if $sa }}serviceAccountName: {{ $sa | quote }}{{ end }}
*/}}
{{- define "tuwunel.serviceAccountName" -}}
  {{- $account := default (dict) (index .Values "serviceAccount") -}}
  {{- $name := default "" (index $account "name") -}}
  {{- if $name -}}
    {{- $name -}}
  {{- else if default false (index $account "create") -}}
    {{- include "tuwunel.fullname" . -}}
  {{- end -}}
{{- end -}}

{{/*
Refuse a Service transition the API server cannot apply.

A Service's clusterIP is immutable: a headless Service cannot gain a VIP and an
allocated VIP cannot turn into `None` or a different address without deleting
the Service first. The state that makes the upgrade impossible is readable from
the cluster, so the render reads it and prints the command instead of failing
halfway through the release. `lookup` is empty under `helm template` and
`helm lint`, so CI never sees this.

Usage: {{ include "tuwunel.assertServiceTransition" . }}
*/}}
{{- define "tuwunel.assertServiceTransition" -}}
  {{- $fullname := include "tuwunel.fullname" . -}}
  {{- $live := lookup "v1" "Service" .Release.Namespace $fullname -}}
  {{- if $live -}}
    {{- $liveIP := dig "spec" "clusterIP" "" $live -}}
    {{- $type := .Values.service.type | default "ClusterIP" | toString -}}
    {{- $wantedIP := .Values.service.clusterIP | default "" | toString -}}
    {{- $renderedIP := "" -}}
    {{- if eq $type "ClusterIP" -}}
      {{- $renderedIP = $wantedIP -}}
    {{- else if and $wantedIP (ne $wantedIP "None") -}}
      {{- $renderedIP = $wantedIP -}}
    {{- end -}}
    {{- /* Mirror what the Service template renders: only an explicit ClusterIP
           None is headless. An empty clusterIP on a ClusterIP Service asks the
           cluster for a VIP, and the other types omit the field entirely. */ -}}
    {{- $headlessRender := eq $renderedIP "None" -}}
    {{- $liveHeadless := eq $liveIP "None" -}}
    {{- $liveVIP := and $liveIP (ne $liveIP "None") -}}
    {{- if and $liveHeadless (not $headlessRender) -}}
      {{- fail (printf "service.type=%q/service.clusterIP=%q cannot replace the live headless Service %q: a Service's clusterIP is immutable, so the Service must be deleted and recreated. Run:\n\n  kubectl -n %s delete service %s" $type $wantedIP $fullname .Release.Namespace $fullname) -}}
    {{- end -}}
    {{- if and $liveVIP (or (eq $renderedIP "None") (and $renderedIP (ne $renderedIP $liveIP))) -}}
      {{- fail (printf "service.type=%q/service.clusterIP=%q cannot replace the live Service %q (clusterIP %q): a Service's clusterIP is immutable, so the Service must be deleted and recreated. Run:\n\n  kubectl -n %s delete service %s" $type $wantedIP $fullname $liveIP .Release.Namespace $fullname) -}}
    {{- end -}}
    {{- /* loadBalancerClass is immutable once set as well: adding it, removing
           it or pointing it at another controller changes who programs the
           Service, and the API server refuses the update once the type has
           been a LoadBalancer (`may not change once set`). The rendered value
           mirrors the template: empty unless the Service is a LoadBalancer
           with an explicit class. */ -}}
    {{- $liveLBC := dig "spec" "loadBalancerClass" "" $live | toString -}}
    {{- $wantedLBC := "" -}}
    {{- if and (eq $type "LoadBalancer") .Values.service.loadBalancerClass -}}
      {{- $wantedLBC = .Values.service.loadBalancerClass | toString -}}
    {{- end -}}
    {{- $liveType := dig "spec" "type" "" $live | toString -}}
    {{- if and (or (eq $liveType "LoadBalancer") (eq $type "LoadBalancer")) (ne $liveLBC $wantedLBC) -}}
      {{- fail (printf "service.type=%q/service.loadBalancerClass=%q cannot replace the live Service %q (loadBalancerClass %q): a LoadBalancer Service's spec.loadBalancerClass is immutable once set, so the Service must be deleted and recreated. Run:\n\n  kubectl -n %s delete service %s" $type $wantedLBC $fullname $liveLBC .Release.Namespace $fullname) -}}
    {{- end -}}
  {{- end -}}
{{- end -}}

{{/*
Normalize one container path before the chart compares it or renders it.

The same directory can be written several ways (`/data/`, `/data/./db`,
`/data//db`), and a raw string comparison would both miss a collision and let
the mount path and the path the server writes to disagree. Canonical form:
trim the surrounding whitespace, refuse an empty or relative path, a doubled
slash and a `.` or `..` segment (the kubelet cleans those, which would change
what a prefix test means), then drop one trailing slash. `/` stays `/`. The
values are never rewritten; the callers render the returned value.

Usage: {{ include "tuwunel.normalizePath" .Values.backup.path }}
*/}}
{{- define "tuwunel.normalizePath" -}}
  {{- $path := trim (toString .) -}}
  {{- if eq $path "" -}}
    {{- fail "a container path must not be empty; set an absolute path such as /backups" -}}
  {{- end -}}
  {{- if not (hasPrefix "/" $path) -}}
    {{- fail (printf "path %q must be absolute: it is mounted inside the container" $path) -}}
  {{- end -}}
  {{- if contains "//" $path -}}
    {{- fail (printf "path %q must not contain a doubled slash" $path) -}}
  {{- end -}}
  {{- if regexMatch "(^|/)\\.\\.?($|/)" $path -}}
    {{- fail (printf "path %q must not contain a . or .. segment: the kubelet and the chart's prefix tests would disagree about where it points" $path) -}}
  {{- end -}}
  {{- if and (ne $path "/") (hasSuffix "/" $path) -}}
    {{- $path = trimSuffix "/" $path -}}
  {{- end -}}
  {{- $path -}}
{{- end -}}

{{/*
Refuse volume mounts that would land on top of a chart-owned mount.

The tuwunel container already mounts /data, /tmp/config and /tmp; a backup path
or an extraVolumeMount at one of those paths silently hides the chart's volume
(the last mount wins), and two mounts on one path are rejected by the API server
with a message that names neither value. A backup path at or under /data would
also shadow the database on the data volume, so the backup has to live on a
directory of its own; a backup path that equals the database path or contains
it, and an extra mount that overlaps the backup path, would hide what the
server writes there. Every path is normalized first, so `/data/` and `/data/db`
are refused like their canonical forms. This runs before the mounts render.

Usage: {{ include "tuwunel.assertMountPaths" (dict "backupPath" .Values.backup.path "databasePath" $databasePath "extraMounts" .Values.extraVolumeMounts) }}
*/}}
{{- define "tuwunel.assertMountPaths" -}}
  {{- $backupPath := "" -}}
  {{- if .backupPath -}}
    {{- $backupPath = include "tuwunel.normalizePath" (toString .backupPath) -}}
  {{- end -}}
  {{- $databasePath := "" -}}
  {{- if .databasePath -}}
    {{- $databasePath = include "tuwunel.normalizePath" (toString .databasePath) -}}
  {{- end -}}
  {{- $extraMounts := default (list) .extraMounts -}}
  {{- $owned := list "/data" "/tmp" "/tmp/config" -}}
  {{- if eq $backupPath "/" -}}
    {{- fail (printf "backup.path %q would mount the container root; choose a directory on its own volume" $backupPath) -}}
  {{- else if has $backupPath $owned -}}
    {{- fail (printf "backup.path %q collides with the chart-owned mount at that path; choose a directory outside /data, /tmp and /tmp/config" $backupPath) -}}
  {{- else if hasPrefix "/data/" $backupPath -}}
    {{- fail (printf "backup.path %q is inside the chart-owned data mount /data; the backup volume must not shadow the data volume or the database, so choose a directory outside /data" $backupPath) -}}
  {{- end -}}
  {{- if and $backupPath $databasePath (eq $backupPath $databasePath) -}}
    {{- fail (printf "backup.path %q is also config.global.database_path; the backup volume would cover the database, so choose a separate directory" $backupPath) -}}
  {{- else if and $backupPath $databasePath (hasPrefix (printf "%s/" $backupPath) $databasePath) -}}
    {{- fail (printf "config.global.database_path %q is inside backup.path %q; the backup volume would cover the database, so choose a separate directory" $databasePath $backupPath) -}}
  {{- end -}}
  {{- $seen := dict -}}
  {{- range $index, $mount := $extraMounts -}}
    {{- $path := "" -}}
    {{- if $mount }}{{ $path = default "" (index $mount "mountPath") | toString }}{{ end -}}
    {{- if $path }}{{ $path = include "tuwunel.normalizePath" $path }}{{ end -}}
    {{- if has $path $owned -}}
      {{- fail (printf "extraVolumeMounts[%d].mountPath %q collides with the chart-owned mount at that path" $index $path) -}}
    {{- else if and $backupPath (eq $path $backupPath) -}}
      {{- fail (printf "extraVolumeMounts[%d].mountPath %q collides with backup.path %q" $index $path $backupPath) -}}
    {{- else if hasKey $seen $path -}}
      {{- fail (printf "extraVolumeMounts[%d].mountPath %q is also used by extraVolumeMounts[%d]; every mountPath must be unique" $index $path (index $seen $path)) -}}
    {{- else if and $backupPath $path (or (hasPrefix (printf "%s/" $backupPath) $path) (hasPrefix (printf "%s/" $path) $backupPath)) -}}
      {{- fail (printf "extraVolumeMounts[%d].mountPath %q overlaps backup.path %q by prefix; the backup volume must not cover another mount" $index $path $backupPath) -}}
    {{- end -}}
    {{- $_ := set $seen $path $index -}}
  {{- end -}}
{{- end -}}

{{/*
Refuse a database path that no mounted volume contains.

The container root is read-only, so a database path outside /data or one of the
extra mounts makes tuwunel fail at startup - or, without
`readOnlyRootFilesystem`, writes the database into the container layer where the
next restart loses it. The default `/data/db` stays valid.

Usage: {{ include "tuwunel.assertDatabasePath" (dict "databasePath" $databasePath "extraMounts" .Values.extraVolumeMounts) }}
*/}}
{{- define "tuwunel.assertDatabasePath" -}}
  {{- $db := include "tuwunel.normalizePath" (default "" .databasePath | toString) -}}
  {{- $mounts := list "/data" -}}
  {{- range $mount := (default (list) .extraMounts) -}}
    {{- $path := "" -}}
    {{- if $mount }}{{ $path = default "" (index $mount "mountPath") | toString }}{{ end -}}
    {{- if $path -}}
      {{- $path = include "tuwunel.normalizePath" $path -}}
      {{- $mounts = append $mounts $path -}}
    {{- end -}}
  {{- end -}}
  {{- $ok := false -}}
  {{- range $mount := $mounts -}}
    {{- if and $mount (or (eq $db $mount) (hasPrefix (printf "%s/" $mount) $db)) -}}
      {{- $ok = true -}}
    {{- end -}}
  {{- end -}}
  {{- if not $ok -}}
    {{- fail (printf "config.global.database_path %q must be under /data or under one of the extraVolumeMounts mount paths (%s); otherwise the database is not on a mounted volume and is lost with the container" $db (join ", " $mounts)) -}}
  {{- end -}}
{{- end -}}

