{{/*
  The corporate proxy's login renders only into a Secret: the built-in `view` role
  reads ConfigMaps and pod specs. A proxy with no login renders inline, with no
  Secret. tests/proxy_password_secret_only_test.yaml holds every rendered object.
*/}}

{{- define "tracebloc.proxySecretName" -}}
{{ include "tracebloc.fullname" . }}-proxy-login
{{- end }}

{{/*
  The proxy URL built from env.HTTP_PROXY_*; empty when HTTP_PROXY_HOST is unset.
  The login goes in as given: it is URL-encoded in the values
  (tracebloc.assertProxyLoginEncoded).
*/}}
{{- define "tracebloc.proxyUrl" -}}
{{- $env := default dict .Values.env -}}
{{- if $env.HTTP_PROXY_HOST -}}
http://
{{- with $env.HTTP_PROXY_USERNAME }}{{ printf "%s:%s@" . ($env.HTTP_PROXY_PASSWORD | default "") }}{{ end -}}
{{- $env.HTTP_PROXY_HOST -}}
{{- with $env.HTTP_PROXY_PORT }}{{ printf ":%v" . }}{{ end -}}
{{- end -}}
{{- end }}

{{/* "true" when tracebloc.proxyUrl carries a login, else empty. */}}
{{- define "tracebloc.proxyUrlHasLogin" -}}
{{- if contains "@" (include "tracebloc.proxyUrl" .) -}}true{{- end -}}
{{- end }}

{{/*
  "true" when an `env.` key the passthrough hands on carries a proxy login: a
  split password, or a proxy address with a login in it. Takes (dict "key" "value").
*/}}
{{- define "tracebloc.proxyLoginEntry" -}}
{{- $value := toString (.value | default "") -}}
{{- if and $value (or (regexMatch "(?i)PROXY_PASSWORD$" .key) (and (regexMatch "(?i)PROXY(_HOST|_URL)?$" .key) (contains "@" $value))) -}}true{{- end -}}
{{- end }}

{{/* squid's line for the corporate proxy it forwards to. */}}
{{- define "tracebloc.squidPeer" -}}
cache_peer {{ .Values.env.HTTP_PROXY_HOST }} parent {{ .Values.env.HTTP_PROXY_PORT | default 8080 }} 0 no-query default{{ if .Values.env.HTTP_PROXY_USERNAME }} login={{ .Values.env.HTTP_PROXY_USERNAME }}:{{ .Values.env.HTTP_PROXY_PASSWORD }}{{ end }}
{{- end }}

{{/*
  The Secret's entries, as JSON; `{}` when no login is configured. `proxy-url` and
  `squid-peer.conf` come from env.HTTP_PROXY_*; the rest are passthrough keys, each
  under the name it has in the values. With HTTP_PROXY_HOST set the passthrough
  drops the legacy names (jobs-manager-deployment.yaml, $proxyKeys), so they get
  no entry.
*/}}
{{- define "tracebloc.proxySecretData" -}}
{{- $env := default dict .Values.env -}}
{{- $data := dict -}}
{{- if include "tracebloc.proxyUrlHasLogin" . -}}
{{- $_ := set $data "proxy-url" (include "tracebloc.proxyUrl" .) -}}
{{- $_ := set $data "squid-peer.conf" (printf "%s\n" (include "tracebloc.squidPeer" .)) -}}
{{- end -}}
{{- $owned := list -}}
{{- if $env.HTTP_PROXY_HOST -}}
{{- $owned = list "HTTP_PROXY_HOST" "HTTP_PROXY_PASSWORD" "HTTP_PROXY" "HTTPS_PROXY" "http_proxy" "https_proxy" -}}
{{- end -}}
{{- range $key, $value := $env -}}
{{- if and (not (has $key $owned)) (include "tracebloc.proxyLoginEntry" (dict "key" $key "value" $value)) -}}
{{- $_ := set $data $key (toString $value) -}}
{{- end -}}
{{- end -}}
{{- toJson $data -}}
{{- end }}

{{/*
  The pod-template annotation that restarts a workload when the login changes;
  empty with no login. Anyone who reads the pod spec reads it, and a plain sha256
  of a short password can be guessed offline, so derivePassword (scrypt) runs first.
*/}}
{{- define "tracebloc.proxyLoginAnnotation" -}}
{{- $data := include "tracebloc.proxySecretData" . -}}
{{- if ne $data "{}" -}}
checksum/proxy-login: {{ derivePassword 1 "maximum" $data .Release.Name "proxy-login" | sha256sum }}
{{- end -}}
{{- end }}

{{/* Where one of the four URL variables of tracebloc.proxyEnv gets its value. */}}
{{- define "tracebloc.proxyUrlSource" -}}
{{- if include "tracebloc.proxyUrlHasLogin" . -}}
{{ include "tracebloc.proxySecretRef" (dict "root" . "key" "proxy-url") }}
{{- else -}}
value: {{ include "tracebloc.proxyUrl" . | quote }}
{{- end -}}
{{- end }}

{{/* Where a tracebloc.envPassthroughEntry gets its value: that entry's own dict. */}}
{{- define "tracebloc.passthroughSource" -}}
{{- if include "tracebloc.proxyLoginEntry" . -}}
{{ include "tracebloc.proxySecretRef" . }}
{{- else -}}
value: {{ .value | quote }}
{{- end -}}
{{- end }}

{{- define "tracebloc.proxySecretRef" -}}
valueFrom:
  secretKeyRef:
    name: {{ include "tracebloc.proxySecretName" .root }}
    key: {{ .key }}
{{- end }}
