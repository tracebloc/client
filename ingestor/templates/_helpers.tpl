{{- /*
Shared template helpers for the tracebloc/ingestor chart.

Naming:
  {release}-config  — ConfigMap holding the ingest.yaml the post-install
                      hook reads + POSTs.
  {release}-submit  — Job that runs the helm post-install hook (the POST).
                      Resulting ingestor Job created by jobs-manager has
                      its own name (idempotency-key-derived) and is NOT
                      managed by this chart.
*/ -}}

{{- define "ingestor.fullname" -}}
{{ .Release.Name }}
{{- end -}}

{{- define "ingestor.configMapName" -}}
{{ .Release.Name }}-config
{{- end -}}

{{- define "ingestor.hookJobName" -}}
{{ .Release.Name }}-submit
{{- end -}}

{{- define "ingestor.serviceAccountName" -}}
{{- if .Values.serviceAccount.create -}}
{{ .Values.serviceAccount.name }}
{{- else -}}
{{ .Values.serviceAccount.name | required "serviceAccount.name is required when serviceAccount.create=false" }}
{{- end -}}
{{- end -}}

{{- /*
Resolved idempotency key.

Default behavior:
  - helm install, a reinstall under the same release name included: stamp
    a fresh "<release>-<unix-epoch>" key, so every install is a new run.
  - helm upgrade of the same release: REUSE the existing key by looking
    up the hook ConfigMap from the previous render. jobs-manager sees the
    same key and returns 200 (replay) when the table, image digest and
    ingest config are unchanged, 409 when one of them changed. Either
    way an upgrade never spawns a second run.

The reuse is gated on .Release.IsUpgrade, not on the ConfigMap existing:
the ConfigMap is a hook resource, and Helm does not delete those on
`helm uninstall`. The lookup alone would find the uninstalled release's
key, and the reinstall would replay the old run and report success. Do
not delete the ConfigMap after the hook instead: the upgrade would then
find no key and start a second run.

Earlier versions defaulted to `now | unixEpoch` on every render. That
worked for installs but accidentally created a NEW key on
`helm upgrade --reuse-values` (Helm preserves the stored value `""`,
not the previously-rendered key, so the template re-evaluates `now`).
The result: customers running `helm upgrade` thinking it was a no-op
got duplicate ingestion runs.

Helm template (no cluster connection) returns empty for lookup, so
local previews always re-stamp with a fresh key — matches the
in-cluster install path.

Explicit override is honored verbatim; set `idempotencyKey` to a
stable UUID when you want strict at-most-once semantics across
uninstall/reinstall cycles.
*/ -}}
{{- define "ingestor.idempotencyKey" -}}
{{- if .Values.idempotencyKey -}}
{{ .Values.idempotencyKey }}
{{- else -}}
{{- $existing := dict -}}
{{- if .Release.IsUpgrade -}}
{{- $existing = lookup "v1" "ConfigMap" .Release.Namespace (include "ingestor.configMapName" .) -}}
{{- end -}}
{{- /* The ConfigMap key is literally "body.json" (a single key with a dot in
       its name, not a nested path), so use `index` rather than dot-access.
       The fromJson call then parses the JSON body and we read its
       idempotency_key field. Guards against missing data map (e.g. an
       in-flight create) by defaulting through `dict`. */ -}}
{{- if and $existing (hasKey ($existing.data | default dict) "body.json") -}}
{{- (fromJson (index $existing.data "body.json")).idempotency_key -}}
{{- else -}}
{{ printf "%s-%s" .Release.Name (now | unixEpoch) }}
{{- end -}}
{{- end -}}
{{- end -}}

{{- define "ingestor.labels" -}}
app.kubernetes.io/name: ingestor
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
helm.sh/chart: {{ printf "%s-%s" .Chart.Name .Chart.Version | quote }}
{{- end -}}
