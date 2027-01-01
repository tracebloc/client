{{- define "imagePullSecret" }}
{{- with .Values.dockerRegistry }}
{{- printf "{\"auths\":{\"%s\":{\"username\":\"%s\",\"password\":\"%s\",\"email\":\"%s\",\"auth\":\"%s\"}}}" .server .username .password .email (printf "%s:%s" .username .password | b64enc) | b64enc }}
{{- end }}
{{- end }}

{{- define "tracebloc.labels" -}}
app.kubernetes.io/name: {{ .Chart.Name }}
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
helm.sh/chart: {{ printf "%s-%s" .Chart.Name .Chart.Version }}
{{- end }}

{{- define "tracebloc.selectorLabels" -}}
app.kubernetes.io/name: {{ .Chart.Name }}
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end }}

{{/*
  tracebloc.fullname — the prefix every resource name this chart creates is built
  from.

  DEFAULTS TO `.Release.Name` VERBATIM, and verbatim is load-bearing: no `trunc`,
  no `trimSuffix`, no normalisation. Those are defensible in a fresh chart and
  wrong here, because the whole migration-safety argument is that an UNSET
  override renders byte-identical to the chart before this existed. A `trunc 63`
  firing only for release names over 63 characters is a behaviour change hiding
  behind a default nobody exercises until it breaks an install.

  WHAT MAY USE IT is not a style question -- an earlier use was reverted over
  exactly this. The release name appears ~174 times across these templates and is
  at least six different things:

    MAY follow the override -- names of resources THIS CHART CREATES, and
    anything referencing one of those names (an env naming a Deployment to
    restart; a log glob matching pod directories, because pod directories are
    named after the DaemonSet).

    MUST NOT follow it:
      * `app.kubernetes.io/instance`     Helm convention: it IS the release
                                         (on Helm's objects; the prepull Job
                                         a ConfigMap carries for the installer
                                         follows the override, see
                                         training-prepull-configmap.yaml)
      * `meta.helm.sh/release-name`      Helm's own ownership bookkeeping
      * `RELEASE_NAME` / `RELEASE` env   a HELM IDENTITY -- `helm status`,
                                         `helm rollback`. Rename it and
                                         auto-upgrade hunts a release that does
                                         not exist and fails every tick: that is
                                         a regression that has already happened twice.
      * on-disk paths                    a LOCATION, not a name. Renaming
                                         orphans a tenant's data.
      * `.Release.Namespace`             unrelated

  `scripts/tests/fullname-override-completeness.sh` keeps that table true: it
  renders with a distinctive override and fails on any resource name still
  carrying the release name, and in the same pass on any exception that STOPPED
  carrying it. Both halves are required -- without the second, the guard is
  satisfied by breaking auto-upgrade.
*/}}
{{- define "tracebloc.fullname" -}}
{{- default .Release.Name .Values.fullnameOverride -}}
{{- end -}}

{{- define "tracebloc.secretName" -}}
{{ include "tracebloc.fullname" . }}-secrets
{{- end }}

{{/*
  tracebloc.sealCheckLabels — the seal-check enumeration contract
  (consumed by the tracebloc CLI).

  Every runnable conformance check in this chart is a `helm.sh/hook: test` Job
  carrying these two labels, so tooling can enumerate the suite without
  hardcoding job names:

    tracebloc.io/seal-check: "true"        — membership marker
    tracebloc.io/seal-check-name: <check>  — stable per-check identifier

  Current check names: egress-enforcement, backend-reachability,
  storage-assertions.

  Enumerate without running anything:   helm get hooks <release>
  While a `helm test` run is live:      kubectl get jobs,pods -n <ns> \
                                          -l tracebloc.io/seal-check=true

  CONTRACT RULES — the label keys and existing check names are public API:
  never rename them; add new checks under new names. Apply this helper to the
  hook Job metadata AND its pod template (pod-level lets the CLI stream logs by
  label). Do NOT apply it to auxiliary hook resources (ServiceAccounts, RBAC) —
  only runnable checks are enumerable. See docs/SEAL-CHECK.md.

  Usage:
    {{- include "tracebloc.sealCheckLabels" (dict "name" "storage-assertions") | nindent 4 }}
*/}}
{{- define "tracebloc.sealCheckLabels" -}}
tracebloc.io/seal-check: "true"
tracebloc.io/seal-check-name: {{ .name | quote }}
{{- end }}

{{/*
  tracebloc.sealTimeout — the per-check seal budget annotation.

  Every runnable seal check (every `helm test` hook Job or Pod) declares, in
  whole seconds, the longest a healthy run of it may take end to end:
  scheduling, image pull, the check itself. The tracebloc CLI runs each check
  with `helm test --timeout` = max(its own --timeout, this value), so the CLI's
  budget can never be smaller than the chart's own declared worst case.

  The argument is the check's budget as an EXPRESSION derived from the bounds
  the check's own script uses (the storage check passes the same value its
  activeDeadlineSeconds reads) — never a number typed a second time.
  scripts/tests/seal-timeout-declared.sh fails any runnable test hook that
  renders without it.

  Usage:
    {{- include "tracebloc.sealTimeout" $budget | nindent 4 }}
*/}}
{{- define "tracebloc.sealTimeout" -}}
"tracebloc.io/seal-timeout": {{ int . | toString | quote }}
{{- end }}

{{- define "tracebloc.serviceAccountName" -}}
{{ include "tracebloc.fullname" . }}-jobs-manager
{{- end }}

{{/*
  Name of the shared ServiceAccount the parent chart creates for ingestor
  subchart releases. Single source of truth — used by:
    - templates/ingestor-serviceaccount.yaml (creates the SA)
    - templates/ingestion-authz-configmap.yaml (default authz entry)
  The ingestor subchart's post-install hook runs as this SA; jobs-manager
  validates its token via TokenReview against `ingestionAuthz.allowed`.
  Nil-guarded: older stored values from `--reuse-values` upgrades won't
  have `ingestionAuthz.serviceAccountName`, so default to "ingestor".
*/}}
{{- define "tracebloc.ingestorServiceAccountName" -}}
{{- (default dict .Values.ingestionAuthz).serviceAccountName | default "ingestor" -}}
{{- end }}

{{/*
  Release-scoped name for the resource-monitor DaemonSet, ServiceAccount,
  ClusterRoleBinding subject, and selector/pod labels. Multiple releases
  on the same cluster share the tracebloc-node-agents namespace; before
  this naming, two releases collided on the literal `tracebloc-resource-monitor`
  name and Helm refused the second install with "exists, not owned".
  See the v1.2.0 release notes / tenant-d-prod migration case study.
*/}}
{{- define "tracebloc.resourceMonitorName" -}}
{{ include "tracebloc.fullname" . }}-resource-monitor
{{- end }}

{{/*
  tracebloc.resourceMonitorEnabled — the SINGLE reader of "is the resource-monitor
  on", coalescing the two value shapes during the alias window
  (remove_by: 2027-06-30):

    legacy scalar   resourceMonitor: <bool>
    new object      resourceMonitor.enabled: <bool>   (D2: <component>.enabled)

  This is a bool→object rename, so a stored values.yaml or a bare
  `--set resourceMonitor=true` still arrives as a SCALAR. Reading
  `.Values.resourceMonitor.enabled` blindly would `fail` with "can't evaluate
  field enabled in interface {}" on the scalar and, on a `--reuse-values`
  upgrade that carries the scalar forward, silently drop the setting. So decide
  the shape with kindIs and prefer the new `.enabled` form:

    map     -> .enabled, defaulting to true when the key is absent
    bool    -> the scalar itself
    absent  -> enabled (the historical default: `ne <nil> false` was true)

  Effective behaviour is unchanged: resourceMonitor.enabled=true does exactly
  what resourceMonitor=true did. Emits "true" or nothing, so callers use
  `(include "tracebloc.resourceMonitorEnabled" .)` in an `and`/`or` and
  `not (include ...)` for the disabled case — the same idiom as
  tracebloc.nodeAgentsInUse.
*/}}
{{- define "tracebloc.resourceMonitorEnabled" -}}
{{- $rm := .Values.resourceMonitor -}}
{{- if kindIs "map" $rm -}}
{{- if ne (dig "enabled" true $rm) false -}}true{{- end -}}
{{- else if kindIs "invalid" $rm -}}
{{- "true" -}}
{{- else -}}
{{- if ne $rm false -}}true{{- end -}}
{{- end -}}
{{- end }}

{{/*
  The host path whose free/total space becomes the cockpit's Storage meter, defaulting to the node's root filesystem.

  A HELPER RATHER THAN AN INLINE LOOKUP, for the same reason
  tracebloc.resourceMonitorEnabled is one: `resourceMonitor` is still accepted
  in its legacy SCALAR form (`resourceMonitor: true`, alias window
  remove_by: 2027-06-30), and a bool has no fields. The obvious nil-guard,
  `(default dict .Values.resourceMonitor).hostStoragePath`, does NOT cover that
  case -- `default` substitutes only when a value is EMPTY, and `true` is not
  empty -- so it renders "can't evaluate field hostStoragePath in type bool" and
  fails templating for every operator still on the scalar form. Measured, not
  reasoned: that is the error the first version of this produced.

  The else branch also covers `kindIs "invalid"` (the key absent entirely),
  which is what `helm upgrade --reuse-values` hands us on an install whose
  stored values predate this key.
*/}}
{{- define "tracebloc.resourceMonitorHostStoragePath" -}}
{{- $rm := .Values.resourceMonitor -}}
{{- if kindIs "map" $rm -}}
{{- dig "hostStoragePath" "/" $rm -}}
{{- else -}}
{{- "/" -}}
{{- end -}}
{{- end }}

{{/*
  The SECOND filesystem the Storage meter measures, or empty.

  The meter reports the client's storage -- every filesystem this client stores
  on -- and `hostStoragePath` above can only name one. An install that relocated
  its datasets off the local tree therefore has a disk the meter cannot see, and
  that is not a narrow case: it is exactly the TRACEBLOC_HOST_DATASET_DIR flow,
  where the installer bind-mounts the customer's network volume at /tracebloc-data
  and points `hostPath.datasetPath` there, while mysql + logs stay local. Both are
  consumed client storage; measuring either alone reports a plausible wrong number.

  EMPTY UNLESS THE DATASET TREE ACTUALLY MOVED, and both halves of that matter:

  - `hostPath.enabled` false means dynamic CSI volumes and `datasetPath` is inert
    -- shared-images-pvc.yaml reads tracebloc.clientDataHostPath only under that
    flag -- so mounting it would measure a path holding no datasets.
  - `datasetPath` is NOT an "unset means no" key: values.yaml ships the historical
    local default /tracebloc, so a plain truth test renders this mount on EVERY
    install. That is not a cosmetic difference. The mount is `type: Directory`,
    the DaemonSet tolerates every taint, and /tracebloc need not exist on an
    AKS/EKS node -- so a truth test parks resource-monitor in ContainerCreating
    fleet-wide, with no probe to flag it. Comparing against the hostPath root
    (tracebloc.hostPathRoot, /tracebloc by default) is what keeps this to
    installs that moved the tree somewhere real: native k3s sets both to
    TRACEBLOC_HOST_DATA_DIR, and its datasets have not moved.

  The collector de-duplicates by backing device, so a datasetPath that turns out
  to share a disk with the root mount is measured once rather than doubled --
  this helper does not have to prove the two are distinct filesystems, only that
  an operator pointed datasets somewhere of their own choosing.

  `default dict` alone IS the right nil-guard here, unlike two helpers up: the
  trap there is `resourceMonitor`'s legacy SCALAR form, where `default` does not
  substitute because `true` is not empty and the field lookup then hits a bool.
  `hostPath` has no scalar form -- values.schema.json types it object-only, and
  shared-images-pvc.yaml has read `.enabled` through this same idiom since it
  shipped -- so the only case to cover is the key being absent entirely, which
  is what `default dict` covers.
*/}}
{{- define "tracebloc.resourceMonitorDatasetPath" -}}
{{- $hp := default dict .Values.hostPath -}}
{{- $jd := include "tracebloc.jobDataPath" . -}}
{{- if $jd -}}
{{- /* The macOS node: the job-data folder is on the Mac, a
       filesystem apart from the node's own disk, where MySQL is. */ -}}
{{- $jd -}}
{{- else if $hp.enabled -}}
{{- $root := include "tracebloc.hostPathRoot" . -}}
{{- $ds := $hp.datasetPath | default $root -}}
{{- if ne $ds $root -}}{{- $ds -}}{{- end -}}
{{- end -}}
{{- end }}

{{- define "tracebloc.rbacName" -}}
{{ include "tracebloc.fullname" . }}-jobs-manager-rbac
{{- end }}

{{- define "tracebloc.clientDataPvc" -}}
client-pvc
{{- end }}

{{- define "tracebloc.clientDataPvName" -}}
{{ include "tracebloc.fullname" . }}-data-pv
{{- end }}

{{/*
  The claim the mysql Deployment mounts as its datadir. Unset (the default) it is
  the chart's own `tracebloc.mysqlPvc`, so every existing install renders exactly
  as before.

  `mysqlClaimName` names a claim this release does NOT render — a datadir
  provisioned outside the chart, for example by an in-cluster engine migration
  that restores into a fresh volume. The Deployment then mounts that claim, and
  `tracebloc.mysqlPvc` keeps being rendered (and kept) alongside it. That is
  deliberate, not residue:
    - a `helm rollback` of a failed upgrade rebuilds the previous revision from
      its manifest, and fails on any object the release still has that the
      failed revision did not render — so a claim the chart stopped rendering
      would make the rollback back onto it impossible;
    - the root-password guards decide "this release already has MySQL data" by
      looking up `tracebloc.mysqlPvc` by name;
    - a claim that stopped being rendered and was then deleted would come back
      empty on the next apply, and on a WaitForFirstConsumer class stay Pending
      with no pod to bind it, failing every later `--atomic` apply.
  Never delete `tracebloc.mysqlPvc` while this is set; empty it in place instead.

  hostPath mode pre-binds its one static MySQL volume to `tracebloc.mysqlPvc`, so
  there is no second volume to mount there: that combination fails the render.
*/}}
{{- define "tracebloc.mysqlDataClaim" -}}
{{- $claim := .Values.mysqlClaimName | default "" -}}
{{- if and $claim (default dict .Values.hostPath).enabled -}}
{{- fail "mysqlClaimName is not supported with hostPath.enabled=true: hostPath mode pre-binds its one static MySQL volume to the claim the chart renders, so there is no second volume to mount." -}}
{{- end -}}
{{- $claim | default (include "tracebloc.mysqlPvc" .) -}}
{{- end }}

{{/*
  jobs-manager's replica count. It is a single-writer controller on ReadWriteOnce
  volumes (Recreate strategy), so the only meaningful values are 1 (the default)
  and 0 — scaled down through the release's values, so that a later `helm upgrade`
  keeps it at 0 instead of reverting live drift back to the template. Nil-guarded
  rather than `default 1`, because `default` treats 0 as unset and would turn a
  deliberate 0 back into 1.
*/}}
{{- define "tracebloc.jobsManagerReplicas" -}}
{{- $r := .Values.jobsManagerReplicas -}}
{{- if kindIs "invalid" $r -}}1{{- else -}}{{- int $r -}}{{- end -}}
{{- end }}

{{/*
  The port jobs-manager's ingestion server binds, resolved as the runtime's
  _ingestion_http_port does: TRACEBLOC_ name first, then the legacy one, then 8080.
*/}}
{{- define "tracebloc.ingestionHttpPort" -}}
{{- $env := default dict .Values.env -}}
{{- $env.TRACEBLOC_INGESTION_HTTP_PORT | default $env.INGESTION_HTTP_PORT | default 8080 | int -}}
{{- end -}}

{{/*
  "true" or "" for whether that server runs: any non-empty value of either
  disable spelling turns it off, as in the runtime's _ingestion_http_enabled.
*/}}
{{- define "tracebloc.ingestionHttpEnabled" -}}
{{- $env := default dict .Values.env -}}
{{- if not (or $env.TRACEBLOC_INGESTION_HTTP_DISABLED $env.INGESTION_HTTP_DISABLED) -}}true{{- end -}}
{{- end }}

{{- define "tracebloc.clientDataStorage" -}}
{{ .Values.pvc.data | default "50Gi" }}
{{- end }}

{{/*
  hostPath base for the DATASET (shared-images) PV ONLY. Defaults to the
  historical local path /tracebloc so installs without a network dataset mount
  render byte-identically. When the installer bind-mounts a customer network
  (NFS) dir at /tracebloc-data (TRACEBLOC_HOST_DATASET_DIR set), it passes
  hostPath.datasetPath=/tracebloc-data to relocate datasets onto that mount,
  while mysql + logs ALWAYS stay on the local /tracebloc tree (InnoDB over NFS
  is unsafe). The /<release>/data suffix is appended here.
  Nil-guarded (default dict) for `--reuse-values` upgrades predating this key.
*/}}
{{- define "tracebloc.clientDataHostPath" -}}
{{ printf "%s/%s/data" ((default dict .Values.hostPath).datasetPath | default (include "tracebloc.hostPathRoot" .)) .Release.Name }}
{{- end -}}

{{/*
  hostPath base for the mysql and logs PVs: <root>/<release>/{mysql,logs}. The
  historical /tracebloc by default, so a release that sets no root renders
  byte-identically. On native k3s the node IS the host, so the installer sets it
  to TRACEBLOC_HOST_DATA_DIR itself. It is also what an unset
  datasetPath falls back to, and what tracebloc.resourceMonitorDatasetPath
  compares datasetPath against: the dataset tree moved only if it left the root.
  Nil-guarded (default dict) for `--reuse-values` upgrades predating the key.
*/}}
{{- define "tracebloc.hostPathRoot" -}}
{{- (default dict .Values.hostPath).root | default "/tracebloc" -}}
{{- end -}}

{{/*
  The macOS node's job-data folder (jobData.path), or
  "". Nil-guarded (default dict) for `--reuse-values` upgrades predating the key.
*/}}
{{- define "tracebloc.jobDataPath" -}}
{{- (default dict .Values.jobData).path | default "" -}}
{{- end -}}

{{/*
  Where this release keeps its volumes, one of three words jobs-manager reports
  to the platform as the heartbeat's storage mode:
    hostpath       hostPath.enabled: every claim, MySQL's included, on a static
                   PV under hostPath.root.
    job-data       jobData.path: data, logs, resume and artifact-cache on the
                   Mac's folder, MySQL and the egress record on the storage
                   class.
    storage-class  neither: every claim on the storage class.
  The two settings are refused together (tracebloc.jobDataRefusal). Nil-guarded
  for `--reuse-values` upgrades predating either key.
*/}}
{{- define "tracebloc.storageMode" -}}
{{- if (default dict .Values.hostPath).enabled -}}
hostpath
{{- else if include "tracebloc.jobDataPath" . -}}
job-data
{{- else -}}
storage-class
{{- end -}}
{{- end -}}

{{/*
  The hostPath a release claim's chart PV names, or "" when the claim has no
  chart PV and is on the storage class. Called as
  (dict "root" $ "claim" "data|logs|resume|artifact-cache|mysql|egress-record");
  the claim's word is also its folder's name.
    hostPath.enabled  every claim: data on tracebloc.clientDataHostPath, the rest
                      on <hostPath.root>/<release>/<claim> (bare metal and
                      native k3s), as before.
    jobData.path      data, logs, resume and artifact-cache on
                      <jobData.path>/<release>/<claim> (the macOS node); mysql
                      and egress-record, each with one writer the chart owns,
                      stay on the storage class.
  The two are refused together (tracebloc.jobDataRefusal).
*/}}
{{- define "tracebloc.claimHostPath" -}}
{{- $r := .root -}}
{{- $jd := include "tracebloc.jobDataPath" $r -}}
{{- if (default dict $r.Values.hostPath).enabled -}}
{{- if eq .claim "data" -}}
{{- include "tracebloc.clientDataHostPath" $r -}}
{{- else -}}
{{- printf "%s/%s/%s" (include "tracebloc.hostPathRoot" $r) $r.Release.Name .claim -}}
{{- end -}}
{{- else if and $jd (not (has .claim (list "mysql" "egress-record"))) -}}
{{- printf "%s/%s/%s" $jd $r.Release.Name .claim -}}
{{- end -}}
{{- end -}}

{{/*
  jobData.path and hostPath.enabled together are refused: one keeps MySQL in the
  node, the other puts it on hostPath.root. Rendered by shared-images-pvc.yaml,
  which every release renders, so the refusal has one place.
*/}}
{{- define "tracebloc.jobDataRefusal" -}}
{{- if and (default dict .Values.hostPath).enabled (include "tracebloc.jobDataPath" .) -}}
{{- fail "jobData.path and hostPath.enabled cannot both be set: jobData.path keeps the dataset, logs and resume claims in a folder on the Mac and MySQL's on the storage class, while hostPath.enabled puts every claim under hostPath.root. Set one of them." -}}
{{- end -}}
{{- end -}}

{{/*
  The storageClassName a release claim and its chart PV carry, called as
  tracebloc.claimHostPath is. A claim on a jobData PV is bound to it statically,
  so both carry the empty class (""): on the storage class, k3s's local-path
  would provision the claim a volume inside the node instead. Every other claim
  is on tracebloc.storageClassName, as before.
*/}}
{{- define "tracebloc.claimStorageClass" -}}
{{- if and (include "tracebloc.jobDataPath" .root) (include "tracebloc.claimHostPath" .) -}}
""
{{- else -}}
{{- include "tracebloc.storageClassName" .root -}}
{{- end -}}
{{- end -}}

{{/*
  The access mode a release claim asks for, called as tracebloc.claimHostPath is.
  A claim on a chart PV (hostPath.enabled or jobData.path) asks for ReadWriteOnce,
  its PV's one mode, whatever pvcAccessMode says: a claim that asks for a mode its
  PV does not offer never binds and stays Pending (the installer writes
  pvcAccessMode: ReadWriteOnce, but a dev-mode values file or a direct helm install
  need not). A claim on a storage class takes pvcAccessMode, or ReadWriteMany.
*/}}
{{- define "tracebloc.claimAccessMode" -}}
{{- if include "tracebloc.claimHostPath" . -}}
ReadWriteOnce
{{- else -}}
{{- .root.Values.pvcAccessMode | default "ReadWriteMany" -}}
{{- end -}}
{{- end -}}

{{/*
  The egress gate's record: the gate's own claim, one writer.
  2Gi holds egress_record's cap (KEEP_BYTES, 1 GiB, kept to within one
  PART_BYTES part of 64 MiB) with room for the filesystem's own overhead.
*/}}
{{- define "tracebloc.egressRecordPvc" -}}
{{ include "tracebloc.fullname" . }}-egress-record
{{- end }}

{{- define "tracebloc.egressRecordPvName" -}}
{{ include "tracebloc.fullname" . }}-egress-record-pv
{{- end }}

{{- define "tracebloc.clientLogsPvc" -}}
client-logs-pvc
{{- end }}

{{- define "tracebloc.clientLogsPvName" -}}
{{ include "tracebloc.fullname" . }}-logs-pv
{{- end }}

{{- define "tracebloc.clientLogsStorage" -}}
{{ .Values.pvc.logs | default "10Gi" }}
{{- end }}

{{/*
  Durable pause/resume volume. Allowed with a 7-day
  retention and set per environment (on for dev, stg and prod):
  `trainingResume.enabled` true or false is the per-edge override and always
  wins; unset (null), the value is trainingResumeEnabledByEnv's for this
  install's environment (tracebloc.clientEnv). "true" or "" so callers can gate
  with `if (include ...)`.
*/}}
{{- define "tracebloc.trainingResumeEnabled" -}}
{{- $override := (default dict .Values.trainingResume).enabled -}}
{{- if not (kindIs "invalid" $override) -}}
{{- if $override }}true{{ end -}}
{{- else -}}
{{- $env := include "tracebloc.clientEnv" . -}}
{{- $byEnv := default dict .Values.trainingResumeEnabledByEnv -}}
{{- if get $byEnv $env }}true{{ end -}}
{{- end -}}
{{- end -}}

{{/*
  The claim jobs-manager names in TRACEBLOC_TRAINING_RESUME_PVC and mounts at
  /data/resume. A fixed literal like client-logs-pvc, unless the operator brings
  their own claim (`trainingResume.existingClaim`).
*/}}
{{- define "tracebloc.trainingResumePvc" -}}
{{- (default dict .Values.trainingResume).existingClaim | default "training-resume-pvc" -}}
{{- end -}}

{{/*
  Stop-kind signal: jobs-manager
  tells a training pod whether its SIGTERM is a pause or a stop, so a paused
  pod exits 0 and reads Completed instead of Error. It holds no weights, so it
  is ON by default, whatever trainingResume says. `stopKindSignal.enabled:
  false` turns it off; durable resume (trainingResume) always implies it.
  "true" or "" so callers can gate with `if (include ...)`.
*/}}
{{- define "tracebloc.stopKindSignalEnabled" -}}
{{- $on := (default dict .Values.stopKindSignal).enabled -}}
{{- if or (include "tracebloc.trainingResumeEnabled" .) (kindIs "invalid" $on) $on -}}true{{- end -}}
{{- end -}}

{{- define "tracebloc.trainingResumePvName" -}}
{{ include "tracebloc.fullname" . }}-training-resume-pv
{{- end -}}

{{/*
  Artifact cache volume: the model files, tokenizers and weights a training pod
  downloaded, kept by ETag across the experiment's cycles. Off by default, a
  plain boolean (no per-environment map yet). "true" or "" so callers can gate
  with `if (include ...)`.
*/}}
{{- define "tracebloc.artifactCacheEnabled" -}}
{{- if (default dict .Values.artifactCache).enabled }}true{{ end -}}
{{- end -}}

{{/*
  The claim jobs-manager names in TRACEBLOC_ARTIFACT_CACHE_PVC and mounts at
  /data/artifact-cache, unless the operator brings their own
  (`artifactCache.existingClaim`).
*/}}
{{- define "tracebloc.artifactCachePvc" -}}
{{- (default dict .Values.artifactCache).existingClaim | default "artifact-cache-pvc" -}}
{{- end -}}

{{- define "tracebloc.artifactCachePvName" -}}
{{ include "tracebloc.fullname" . }}-artifact-cache-pv
{{- end -}}

{{- define "tracebloc.mysqlPvc" -}}
mysql-pvc
{{- end }}

{{/*
  Name of the "this edge was born rotated" marker. A CONSTANT
  literal, deliberately NOT fullname/override-following -- like tracebloc.mysqlPvc
  and unlike tracebloc.secretName -- so tracebloc.bakedRootRotationOn may `lookup`
  it without tripping fullname-override-completeness.sh, which
  refuses only Secret lookups on the override-following secretName. See the marker
  template (mysql-root-rotated-marker.yaml) and bakedRootRotationOn for why it
  exists: the PVC alone cannot tell a born-rotated edge from an existing un-rotated
  one, and that ambiguity un-rotated a fresh stg/prod install on its next upgrade.
*/}}
{{- define "tracebloc.mysqlRootRotatedMarker" -}}
mysql-root-rotated
{{- end }}

{{/*
  Name of the Secret that holds the local MySQL passwords:
  MYSQL_ROOT_PASSWORD, DB_BOOTSTRAP_PASSWORD and TRACEBLOC_CREDMGR / _META /
  _INGEST_PASSWORD (under those names only; secrets.yaml says why). Rendered by
  secrets.yaml with
  helm.sh/resource-policy: keep, so it survives `helm uninstall` beside the
  `mysql-pvc` datadir those passwords open.

  A CONSTANT LITERAL, like tracebloc.mysqlPvc and tracebloc.mysqlRootRotatedMarker
  and unlike tracebloc.secretName: it lives and dies with the data, so it must not
  move when fullnameOverride does -- a rename or a reinstall under another name
  still finds it, and its `lookup` needs no rename refusal under
  fullname-override-completeness.sh. Two releases in one namespace already share
  `mysql-pvc`, so sharing this is no new constraint.

  It MUST NOT end in `-secrets`: docs/MIGRATIONS.md step 0 picks the release
  Secret out of the release's Secrets by that suffix, and a second match would
  make it back up the wrong one.
*/}}
{{- define "tracebloc.mysqlCredentialsSecret" -}}
mysql-credentials
{{- end }}

{{- define "tracebloc.mysqlPvName" -}}
{{ include "tracebloc.fullname" . }}-mysql-pv
{{- end }}

{{- define "tracebloc.mysqlStorage" -}}
{{ .Values.pvc.mysql | default "2Gi" }}
{{- end }}

{{/*
  The pull Secret's name. `<release>-regcred` when the chart makes it -- release
  scoped, because two releases in one namespace must not share a Secret -- or
  the operator's own name when they brought their own.

  Every imagePullSecrets block in the chart and the IMAGE_PULL_SECRET_NAME that
  jobs-manager stamps onto training pods both read THIS, so the name cannot
  disagree between the pod that creates the Secret and the pod that uses it.
*/}}
{{/*
  The name the CHART creates, whatever `existingSecret` says. Not the same
  question as `registrySecretName`, and RBAC is where the difference bites.

  The auto-upgrade Role in the GPU device-plugin namespace -- `kube-system` by
  default -- pins `get`/`update`/`patch`/`delete` to a `resourceNames` list so
  Helm can reconcile the mirrored pull Secret. Resolving that list through
  `registrySecretName` would hand the auto-upgrade ServiceAccount read AND
  delete on the OPERATOR's own dockerconfigjson in kube-system -- a privilege
  over a Secret this chart does not own and was never asked to touch.

  It also keeps the migration honest in the other direction: switching a release
  from `create: true` to `existingSecret` leaves the previously mirrored
  `<release>-regcred` behind, and Helm has to be able to delete it. A list that
  followed `existingSecret` would stop naming the orphan, so the delete would
  403 and stall auto-upgrade on every later tick.
*/}}
{{- define "tracebloc.createdRegistrySecretName" -}}
{{ include "tracebloc.fullname" . }}-regcred
{{- end }}

{{- define "tracebloc.registrySecretName" -}}
{{- $reg := .Values.dockerRegistry | default dict -}}
{{- if $reg.existingSecret -}}
{{ $reg.existingSecret }}
{{- else -}}
{{ include "tracebloc.fullname" . }}-regcred
{{- end -}}
{{- end }}

{{/*
  Name of the GPU device-plugin DaemonSet, by vendor. Takes the resolved vendor
  string as its context, NOT the root scope:
    {{ include "tracebloc.gpuDevicePluginName" "nvidia" }}

  These names are NOT release-scoped on purpose — they match the upstream
  manifests the installer used to `kubectl apply`, so an installer re-run adopts
  an existing DaemonSet in place instead of orphaning it.

  Kept in ONE helper because two templates must agree on them: gpu-device-plugin
  .yaml renders the DaemonSet, and auto-upgrade-rbac.yaml grants the auto-upgrade
  ServiceAccount update/patch/delete restricted to exactly these resourceNames. If those two ever disagreed, an `helm upgrade --atomic` tick
  would 403 in the GPU namespace, roll back, and silently kill auto-upgrade on
  every GPU edge — the failure this narrow Role exists to prevent. Deriving both
  from here makes that drift impossible rather than merely unlikely.

  Any vendor other than "amd" resolves to the NVIDIA name; gpu-device-plugin.yaml
  `fail`s the render for a vendor outside {nvidia, amd} before that can matter.
*/}}
{{- define "tracebloc.gpuDevicePluginName" -}}
{{- if eq . "amd" -}}
amdgpu-device-plugin-daemonset
{{- else -}}
nvidia-device-plugin-daemonset
{{- end -}}
{{- end }}

{{/*
  The GPU device-plugin DaemonSet's updateStrategy, for BOTH vendors.

  The plugin is OPTIONAL: a node without it trains on CPU. It must not gate the
  auto-upgrade's `helm upgrade --atomic` (which waits, with `--wait=legacy` under
  Helm 4). Helm's legacy readiness check for a DaemonSet (pkg/kube/ready.go
  daemonSetReady, the same in Helm 3 and 4) is:

    observedGeneration == generation
    AND updatedNumberScheduled == desiredNumberScheduled
    AND numberReady >= desiredNumberScheduled - maxUnavailable

  With the Kubernetes default maxUnavailable of 1, on a cluster of N >= 2 GPU nodes
  a plugin image that cannot be pulled (ImagePullBackOff) stalls the rollout after
  the first node: updatedNumberScheduled stays 1 of N, the wait times out, and
  `--atomic` rolls back the WHOLE client upgrade, every later chart version
  included (security fixes too). maxUnavailable 100% makes the last term
  `numberReady >= 0` and lets the controller replace every node's pod at once, so
  updatedNumberScheduled reaches N as soon as the new pods are bound: the wait
  passes whether or not the plugin's pods ever become Ready.

  What it costs: during a plugin rollout every node restarts its plugin pod at
  the same time (seconds without the node advertising its GPUs; running GPU pods
  keep their devices). A plugin that never becomes Ready leaves the nodes
  advertising no GPU, the CPU fallback the pre-chart imperative install had,
  while the rest of the client upgrades. Still a RollingUpdate, so the plugin
  rolls out with every release, and still a release resource, removed on
  `helm uninstall`.
*/}}
{{- define "tracebloc.gpuDevicePluginUpdateStrategy" -}}
type: RollingUpdate
rollingUpdate:
  maxUnavailable: "100%"
{{- end }}

{{/*
tracebloc.nvidiaPluginRuntimeClass — the RuntimeClass the chart's NVIDIA device plugin
runs under: gpu.devicePlugin.nvidia.runtimeClassName while the plugin is enabled with
vendor nvidia, else "". gpu-device-plugin.yaml and resource-monitor-daemonset.yaml both
read it here, so the monitor can only ever get the plugin's class. Nil-safe for
--reuse-values (no gpu map). Call with the ROOT context.
*/}}
{{- define "tracebloc.nvidiaPluginRuntimeClass" -}}
{{- $dp := (.Values.gpu | default dict).devicePlugin | default dict -}}
{{- if and $dp.enabled (eq ($dp.vendor | default "") "nvidia") -}}
{{- ($dp.nvidia | default dict).runtimeClassName | default "" -}}
{{- end -}}
{{- end }}

{{/*
  Release-scoped name shared by the auto-upgrade CronJob, ServiceAccount,
  ClusterRoleBinding, and the ConfigMap holding the upgrade script. Kept
  in one helper so the four resources stay in lockstep — the CRB references
  the SA by name, and the CronJob mounts the ConfigMap by name.
*/}}
{{- define "tracebloc.autoUpgradeName" -}}
{{ include "tracebloc.fullname" . }}-auto-upgrade
{{- end }}

{{/* The resource-monitor's cluster-scoped objects: its ClusterRole, binding and SCC. */}}
{{- define "tracebloc.resourceMonitorClusterName" -}}
tracebloc-resource-monitor-{{ include "tracebloc.fullname" . }}
{{- end }}

{{/* The ClusterRole and binding that let the resource-monitor use its SCC. */}}
{{- define "tracebloc.resourceMonitorSccRbacName" -}}
tracebloc-resource-monitor-scc-{{ include "tracebloc.fullname" . }}
{{- end }}

{{/* The ClusterRole and binding that let the edge Collector use its SCC. */}}
{{- define "tracebloc.telemetryCollectorSccRbacName" -}}
{{ include "tracebloc.telemetryCollectorName" . }}-scc
{{- end }}

{{/*
  Every cluster-scoped RBAC name a `helm upgrade` of this chart writes, rendered
  or not, one quoted YAML flow item per entry. auto-upgrade's ClusterRole pins its
  write verbs to these; a new chart ClusterRole or binding must be added here.
*/}}
{{- define "tracebloc.chartClusterRbacNames" -}}
{{- $names := list
      (include "tracebloc.autoUpgradeName" .)
      (printf "%s-scoped" (include "tracebloc.autoUpgradeName" .))
      (include "tracebloc.rbacName" .)
      (include "tracebloc.egressGateName" .)
      (include "tracebloc.appleGpuRunnerRbacName" .)
      (include "tracebloc.resourceMonitorClusterName" .)
      (include "tracebloc.resourceMonitorSccRbacName" .)
      (include "tracebloc.telemetryCollectorSccRbacName" .) -}}
{{- range $i, $n := $names }}{{ if $i }}, {{ end }}{{ $n | quote }}{{ end -}}
{{- end }}

{{/* The cluster-scoped storage, namespace and SCC names the chart writes, in the same form. */}}
{{- define "tracebloc.chartPvNames" -}}
{{- $names := list
      (include "tracebloc.clientDataPvName" .)
      (include "tracebloc.clientLogsPvName" .)
      (include "tracebloc.mysqlPvName" .)
      (include "tracebloc.egressRecordPvName" .)
      (include "tracebloc.trainingResumePvName" .)
      (include "tracebloc.artifactCachePvName" .) -}}
{{- range $i, $n := $names }}{{ if $i }}, {{ end }}{{ $n | quote }}{{ end -}}
{{- end }}

{{- define "tracebloc.chartNamespaceNames" -}}
{{- .Release.Namespace | quote }}, {{ .Values.nodeAgents.namespace.name | quote -}}
{{- end }}

{{- define "tracebloc.chartSccNames" -}}
{{- include "tracebloc.resourceMonitorClusterName" . | quote }}, {{ include "tracebloc.telemetryCollectorName" . | quote -}}
{{- end }}

{{/*
  Release-scoped name shared by the image-refresh CronJob, ServiceAccount,
  Role, RoleBinding, and ConfigMap. Same lockstep reasoning as
  tracebloc.autoUpgradeName above. Distinct from auto-upgrade because the
  two CronJobs have different cadences, different RBAC scopes (image-refresh
  is namespace-scoped; auto-upgrade is namespace-scoped plus a narrow
  ClusterRole for the chart's cluster kinds, no longer
  cluster-admin), and customers may reasonably disable one but not the other.
*/}}
{{- define "tracebloc.imageRefreshName" -}}
{{ include "tracebloc.fullname" . }}-image-refresh
{{- end }}

{{/*
  tracebloc.refuseLongCronJobNames -- renders nothing, or fails the render when a
  CronJob this release turns on would have a name over 52 characters. The API
  server refuses such a name part-way through the install. It never shortens the
  name (see tracebloc.fullname). Every CronJob template includes it, and it reads
  all of them, so the limit it names is the one that lets the whole chart install.
*/}}
{{- define "tracebloc.refuseLongCronJobNames" -}}
{{- $max := 52 -}}
{{- $longest := "" -}}
{{- $switch := "" -}}
{{- if (.Values.autoUpgrade | default dict).enabled -}}
{{-   $longest = include "tracebloc.autoUpgradeName" . -}}
{{-   $switch = "autoUpgrade.enabled" -}}
{{- end -}}
{{- if include "tracebloc.imageRefreshEnabled" . -}}
{{-   $name := include "tracebloc.imageRefreshName" . -}}
{{-   if gt (len $name) (len $longest) -}}
{{-     $longest = $name -}}
{{-     $switch = "imageRefresh.enabled" -}}
{{-   end -}}
{{- end -}}
{{- if gt (len $longest) $max -}}
{{-   $fullname := include "tracebloc.fullname" . -}}
{{-   $limit := sub $max (sub (len $longest) (len $fullname)) -}}
{{-   fail (printf "the name %q (the release name, or fullnameOverride when it is set) is %d characters, and this install allows at most %d: the chart would create a CronJob named %q, and Kubernetes refuses a CronJob name over %d characters. Nothing was changed. Use a release name of at most %d characters, or set fullnameOverride to one. The names of an existing install cannot change: there, set %s to false instead." $fullname (len $fullname) $limit $longest $max $limit $switch) -}}
{{- end -}}
{{- end }}

{{/*
  Name for the image-refresh Role + RoleBinding in the NODE-AGENTS namespace. DISTINCT from tracebloc.imageRefreshName on purpose.

  `nodeAgents.namespace.name` pointing back at the release namespace is a
  supported layout — node-agents-namespace.yaml documents it and explicitly
  skips creating the Namespace in that case. Reusing the release-namespace name
  here collided with it: two Roles and two RoleBindings with the SAME name in
  the SAME namespace. Helm either refuses the release or the later
  DaemonSet-only Role overwrites the deployments Role, at which point
  image-refresh silently loses patch on jobs-manager and requests-proxy — and
  since those pods now render IfNotPresent, they would have no update path left
  at all.

  A separate name is correct in BOTH layouts: split namespaces get one Role
  each, and the collapsed layout gets two complementary Roles (deployments,
  daemonsets) bound to the same ServiceAccount, which is exactly the intended
  grant.
*/}}
{{- define "tracebloc.imageRefreshNodeAgentsName" -}}
{{ include "tracebloc.fullname" . }}-image-refresh-node-agents
{{- end }}

{{/*
  jobs-manager Role/RoleBinding pair in the node-agents namespace. Distinct from
  tracebloc.rbacName so the pairs cannot collide when that namespace IS the
  release namespace.
*/}}
{{- define "tracebloc.rbacNodeAgentsName" -}}
{{ include "tracebloc.fullname" . }}-jobs-manager-node-agents
{{- end }}

{{/*
  jobs-manager Role/RoleBinding pair that lets it grant the Apple GPU runner a
  job's db-creds Secret (tracebloc.runnerDbCredsGrant). Distinct from
  tracebloc.rbacName, which is the ClusterRole or the Role of the same namespace.
*/}}
{{- define "tracebloc.rbacRunnerGrantName" -}}
{{ include "tracebloc.fullname" . }}-jobs-manager-runner-grant
{{- end }}

{{/*
  The admission policy and binding that hold jobs-manager to its own account
  (jobs-manager-accounts-admission.yaml). Cluster-scoped, so it carries the release.
*/}}
{{- define "tracebloc.jobsManagerAccountsName" -}}
{{ include "tracebloc.fullname" . }}-jobs-manager-accounts
{{- end }}

{{/*
  Name of the egress gate's Deployment, which took over the
  requests-proxy's workload. ONE definition: image-refresh reconciles it by name
  with `kubectl set image` and tracebloc.controlPlaneSeedDigest reads it back, so
  a rename that reached only the Deployment would leave the CronJob patching a
  workload that does not exist, freezing the digest record and tripping the
  shared flap lockout for every control-plane image.

  The gate keeps the requests-proxy's image key (`images.requestsProxy`,
  `resources.requestsProxy`, the image-refresh REQUESTS_PROXY_* settings), so an
  override stored by `--reuse-values` keeps applying to the workload it meant.
*/}}
{{- define "tracebloc.egressGateName" -}}
{{ include "tracebloc.fullname" . }}-egress-gate
{{- end }}

{{/*
  The egress gate's read-only record port (egress_record.create_record_app).
  Reached only through the Kubernetes API's service proxy: the gate's
  NetworkPolicy admits no pod to it (egress-gate-network-policy.yaml).
*/}}
{{- define "tracebloc.egressRecordPort" -}}
8889
{{- end }}

{{/*
  The egress gate's send address for the monitors and the telemetry Collector: its own
  Service, egress-gate-service.yaml, by its namespaced name, so it resolves from
  the node agents' namespace too. Not requests-proxy-service: that alias is kept
  for pods spawned before the upgrade. scripts/tests/gate-address.sh holds every
  sender's address to the render.
*/}}
{{- define "tracebloc.egressGateSendUrl" -}}
http://egress-gate.{{ .Release.Namespace }}.svc:8888
{{- end }}

{{- /* TRACEBLOC_EGRESS_GATE_NAMES for the gate and jobs-manager alike, so the two never disagree.
     A --reuse-values replay with no egressGate keys stored renders "0". */}}
{{- define "tracebloc.egressGateNames" -}}
{{- ternary "1" "0" ((default dict .Values.egressGate).names | default false) -}}
{{- end -}}

{{/*
  The egress gate's sender map, TRACEBLOC_EGRESS_GATE_SENDERS:
  "<namespace>/<service account>" of each chart workload that sends through the
  gate, to the identities it may send as, for the workloads this release
  renders. Never engine or ingestor: they prove themselves with a per-job token,
  and the gate refuses a map that names them. scripts/tests/egress_door_chart.py
  holds this to the door config's senders over every render.
*/}}
{{- define "tracebloc.egressGateSenders" -}}
{{- $senders := dict (printf "%s/%s" .Release.Namespace (include "tracebloc.serviceAccountName" .)) (list "jobs-manager" "pods-monitor") -}}
{{- if (include "tracebloc.resourceMonitorEnabled" .) -}}
{{- $_ := set $senders (printf "%s/%s" .Values.nodeAgents.namespace.name (include "tracebloc.resourceMonitorName" .)) (list "resource-monitor") -}}
{{- end -}}
{{- if eq (include "tracebloc.telemetryCollectorState" .) "enabled" -}}
{{- $_ := set $senders (printf "%s/%s" .Values.nodeAgents.namespace.name (include "tracebloc.telemetryCollectorName" .)) (list "collector") -}}
{{- end -}}
{{- toJson $senders -}}
{{- end }}

{{/*
  The proxy settings jobs-manager's `.Values.env` passthrough hands it, for the
  egress gate, which reaches the API the way jobs-manager does: the names
  client-runtime's ProxyConfig.from_env reads, and requests' URL-form and
  NO_PROXY names. With HTTP_PROXY_HOST set, tracebloc.proxyEnv owns the legacy
  names (the $proxyKeys exclusion in jobs-manager-deployment.yaml).
  scripts/tests/egress_door_chart.py holds the gate's to jobs-manager's.
*/}}
{{- define "tracebloc.egressGateProxyPassthrough" -}}
{{- $owned := list -}}
{{- if .Values.env.HTTP_PROXY_HOST -}}
{{- $owned = list "HTTP_PROXY_HOST" "HTTP_PROXY_PORT" "HTTP_PROXY_USERNAME" "HTTP_PROXY_PASSWORD" "NO_PROXY" "no_proxy" "HTTP_PROXY" "HTTPS_PROXY" "http_proxy" "https_proxy" -}}
{{- end -}}
{{- $read := list "TRACEBLOC_HTTP_PROXY_HOST" "TRACEBLOC_HTTP_PROXY_PORT" "TRACEBLOC_HTTP_PROXY_USERNAME" "TRACEBLOC_HTTP_PROXY_PASSWORD" "HTTP_PROXY_HOST" "HTTP_PROXY_PORT" "HTTP_PROXY_USERNAME" "HTTP_PROXY_PASSWORD" "HTTPS_PROXY" "https_proxy" "HTTP_PROXY" "http_proxy" "ALL_PROXY" "all_proxy" "NO_PROXY" "no_proxy" -}}
{{- range $key, $value := .Values.env -}}
{{- if and (has $key $read) (not (has $key $owned)) $value }}
{{ include "tracebloc.envPassthroughEntry" (dict "key" $key "value" $value "env" $.Values.env "root" $) | trim }}
{{- end -}}
{{- end -}}
{{- end }}

{{/*
  Whether the image-refresh CronJob renders: chosen for this edge
  (tracebloc.imageRefreshChosen) and something left to do. When ALL THREE
  managed images (jobs-manager, pods-monitor, resource-monitor) are
  digest-pinned, the operator has explicitly opted into reproducible
  pinning for every image this CronJob would refresh, so we render
  nothing — no CronJob, no RBAC, no ConfigMap. When at least one is
  unpinned, the CronJob is rendered and the script skips the pinned
  images at runtime via env flags.

  The three have changed over time: it started with jobs-manager +
  pods-monitor, then added the ingestor, the floating-tag migration
  retired the ingestor pass, and the resource-monitor came under
  refresh (it had no deliberate update path before). Keep this list in
  sync if more images come under auto-refresh in future.

  Nil-guarded with `default dict` on every dereference: these are
  newer top-level keys, and a customer who runs
  `helm upgrade --reuse-values` (instead of the recommended
  --reset-then-reuse-values that autoUpgrade itself uses) could replay
  stored values from before the keys existed. Without the guard,
  `.Values.imageRefresh.enabled` would still nil-coalesce safely, but
  `.Values.images.<image>.digest` could crash if `.Values.images` were
  ever absent. Belt-and-suspenders — see the "nil-guard every new
  top-level value key" rule in CLAUDE.md.
*/}}
{{/*
  tracebloc.resourceMonitorRefreshPinned — whether image-refresh has nothing to
  do for resource-monitor. Renders "true" when so, nothing when not.

  ONE definition, because there are TWO consumers that must agree:
  `tracebloc.imageRefreshEnabled` (does the CronJob render at all?) and the
  CronJob's own RESOURCE_MONITOR_PINNED env (does the script skip this image?).
  Writing the rule twice invites disagreement: the helper
  checked only the digest while the env also treated `resourceMonitor: false` as
  pinned. With the DaemonSet disabled and both class-1 images pinned, the CronJob
  therefore kept rendering a job that skipped every image and exited green every
  tick, forever — where retiring it was the earlier behaviour.

  Two ways to have nothing to do:
    * an HONOURED `images.resourceMonitor.digest` pin (tracebloc.pinFor -- a
      pin resolved on a registry this release does not pull from is ignored,
      so the DaemonSet floats and the CronJob keeps re-pinning it from the
      live registry), same signal as the other images, or
    * `resourceMonitor: false` — there is no DaemonSet at all, so there is
      nothing to reconcile and a cross-namespace `set image` would just fail.

  Nil-safe via tracebloc.resourceMonitorEnabled, which absent reads as enabled,
  matching the gate on the DaemonSet itself and honouring both the legacy scalar
  and the new resourceMonitor.enabled object form.
*/}}
{{- define "tracebloc.resourceMonitorRefreshPinned" -}}
{{- if not (include "tracebloc.resourceMonitorEnabled" .) -}}
true
{{- else if (include "tracebloc.pinFor" (dict "image" "resourceMonitor" "root" .)) -}}
true
{{- end -}}
{{- end }}

{{/*
tracebloc.restrictedDnsOn -- "true" when the restricted DNS resolver runs, over the
vocabulary values.schema.json admits for restrictedDns.enabled:

  true / "true"     on (restricted-dns-configmap.yaml refuses it with gateway
                    routing off and an empty allowlist)
  false / "false"   off: the cluster DNS
  "" / absent       AUTO: on wherever it can work, i.e. the egress gateway routes
                    trainings (egressProxy.enabled and routeWorkloads) or
                    restrictedDns.allowlist names zones

With routing off and no allowlist, pods resolve the backend themselves, which the
resolver would answer NXDOMAIN. Anything the schema does not admit reads as AUTO.
*/}}
{{- define "tracebloc.restrictedDnsOn" -}}
{{- $rd := default dict .Values.restrictedDns -}}
{{- $ep := default dict .Values.egressProxy -}}
{{- $choice := "" -}}
{{- if and (hasKey $rd "enabled") (not (kindIs "invalid" $rd.enabled)) -}}
{{- $choice = $rd.enabled | toString | trim | lower -}}
{{- end -}}
{{- if eq $choice "true" -}}
true
{{- else if eq $choice "false" -}}
{{- else if or (and $ep.enabled $ep.routeWorkloads) $rd.allowlist -}}
true
{{- end -}}
{{- end -}}

{{/*
tracebloc.imageRefreshChosen -- "true" when imageRefresh.enabled asks for the
CronJob on this edge, over the vocabulary values.schema.json admits:

  true / "true"     on, any stage
  false / "false"   off, any stage
  "" / absent       AUTO: on iff tracebloc.clientEnv is not prod

A prod edge never re-images its control plane from a floating tag: its images
are the chart's pins (images.prodDigests), and a new build arrives as the next
chart. Anything the schema does not admit reads as AUTO.
*/}}
{{- define "tracebloc.imageRefreshChosen" -}}
{{- $ir := default dict .Values.imageRefresh -}}
{{- $choice := "" -}}
{{- if and (hasKey $ir "enabled") (not (kindIs "invalid" $ir.enabled)) -}}
{{- $choice = $ir.enabled | toString | trim | lower -}}
{{- end -}}
{{- if eq $choice "true" -}}
true
{{- else if eq $choice "false" -}}
{{- else if ne (include "tracebloc.clientEnv" .) "prod" -}}
true
{{- end -}}
{{- end -}}

{{- define "tracebloc.imageRefreshEnabled" -}}
{{/*
  Per-image pin signal (means "skip auto-refresh for this image"):
  jobs-manager / pods-monitor are pinned when tracebloc.pinFor HONOURS their
  `digest` -- set, and resolved on the registry this release pulls from. That
  is the same decision that renders `repo@digest` and switches imagePullPolicy
  to IfNotPresent, so a pin the render ignored (registry mismatch) is unpinned
  here too and the CronJob stays to re-pin it from the live registry. The
  ingestor is no longer refreshed by this CronJob (it is spawned by
  jobs-manager from a floating tag — see the image-refresh-cronjob.yaml header
  and submit_ingestion_run in client-runtime), so the CronJob exists only to
  refresh the two class-1 images: when BOTH are pinned there is nothing left
  for it to do.
*/}}
{{- $jmPinned := include "tracebloc.pinFor" (dict "image" "jobsManager" "root" .) -}}
{{- $pmPinned := include "tracebloc.pinFor" (dict "image" "podsMonitor" "root" .) -}}
{{/*
  Resource-monitor came under refresh too, so it joins the "nothing left
  to do" test. requests-proxy deliberately does NOT: it runs the SAME
  tracebloc/jobs-manager image and follows the jobs-manager digest, so
  `$jmPinned` already covers it. (`images.requestsProxy.digest` remains an
  operator override that pins requests-proxy alone; it is checked at runtime,
  not here, because pinning only requests-proxy still leaves jobs-manager
  itself to refresh.)

  "Follows the jobs-manager digest" is only true because
  requests-proxy-deployment.yaml FALLS BACK to `images.jobsManager.digest` when
  its own key is empty. Without that fallback this test is a silent trap:
  retiring the CronJob here on a jobs-manager pin would leave the
  proxy rendering the floating tag with nothing left to reconcile it, running a
  different build of the same image forever. If that fallback is ever removed,
  requests-proxy must get its own entry in this test.
*/}}
{{- $rmPinned := include "tracebloc.resourceMonitorRefreshPinned" . -}}
{{- if not (include "tracebloc.imageRefreshChosen" .) -}}
{{- else if and $jmPinned $pmPinned $rmPinned -}}
{{- else -}}
true
{{- end -}}
{{- end }}

{{/*
  tracebloc.controlPlanePullPolicy — the pull policy for the four always-running
  control-plane images (jobs-manager, pods-monitor, requests-proxy,
  resource-monitor). ONE definition so the four call sites cannot disagree.

  The policy exists to make these pods survive a restart while offline:
  `Always` forces a registry round-trip on every (re)start, so a restart without
  the registry lands in ImagePullBackOff even with the image cached in
  containerd. The fix is IfNotPresent.

  But `Always` is not just fragility — on a floating tag it IS an update path:
  restart the pod and the kubelet re-resolves the tag. Making
  IfNotPresent UNCONDITIONAL would silently remove that path from every
  edge where the replacement (image-refresh's `kubectl set image repo@digest`)
  cannot run — those edges would have frozen on their cached image forever, with
  a green CronJob and no signal. So the policy tracks whether an
  update path actually exists:

    1. An HONOURED `digest` pin (tracebloc.effectivePin: set, resolved on the
       registry this release pulls from; requests-proxy inherits the
       jobs-manager pin) -> IfNotPresent. The reference is immutable, so
       re-checking the registry can only ever return the same image. Updates
       come from changing the pin. A pin the render IGNORED (registry
       mismatch) is not a pin here either: that workload floats, so it takes
       branch 2 or 3 like an unpinned one.
    2. Otherwise, if the image-refresh reconcile can actually drive updates on
       this edge -> IfNotPresent, because `set image` changes the REFERENCE and
       the kubelet pulls a digest it has never seen. Two conditions:
         * the CronJob renders at all (`imageRefresh.enabled`, and not every
           refreshed image already pinned), and
         * the images come from a registry the script can resolve digests on
           anonymously (tracebloc.imageRefreshResolvableRegistries: docker.io,
           ghcr.io — wherever tracebloc.tbRegistry points). Under a
           `global.imageRegistry` mirror the script goes inert by design — it
           cannot resolve there, and pinning a digest resolved elsewhere onto a
           mirrored reference could pin an image the mirror does not hold.
    3. Otherwise -> Always. No reconcile, no pin, so a floating tag plus a
       restart is the ONLY way that edge can ever move. This is exactly the
       earlier behaviour, kept for exactly the edges that still depend on it:
       mirror installs (sync the mirror, restart) and edges where image-refresh
       is off -- prod by default, or `imageRefresh.enabled: false` -- (restart
       manually), which is what values.schema.json has always promised those
       operators.

  The trade is deliberate and worth stating plainly: offline-restart safety is
  delivered precisely where the digest reconcile can deliver updates. An edge
  that opts out of the mechanism keeps the old semantics rather than silently
  freezing — a frozen control plane with no signal is worse than a restart that
  needs the network.

  Usage: {{ include "tracebloc.controlPlanePullPolicy" (dict "image" "jobsManager" "root" $) }}
  Takes the IMAGE KEY, not a digest: the helper asks tracebloc.effectivePin
  itself, so a call site cannot hand it a raw values digest the image site
  did not render.
*/}}
{{- define "tracebloc.controlPlanePullPolicy" -}}
{{- if include "tracebloc.effectivePin" . -}}
IfNotPresent
{{- else if and (include "tracebloc.imageRefreshEnabled" .root) (include "tracebloc.imageRefreshResolvable" .root) -}}
IfNotPresent
{{- else -}}
Always
{{- end -}}
{{- end }}

{{/*
  StorageClass name: when storageClass.create is true, use a release-unique name
  so each release gets its own StorageClass (avoids Helm ownership conflicts).
  When create is false, use the user-provided storageClass.name for an existing class.
*/}}
{{- define "tracebloc.storageClassName" -}}
{{- if .Values.storageClass.create -}}
{{ include "tracebloc.fullname" . }}-storage-class
{{- else -}}
{{ .Values.storageClass.name }}
{{- end -}}
{{- end -}}

{{/*
  Whether this release HAS a registry pull Secret -- whoever made it. True when
  the chart creates one (`dockerRegistry.create: true`) or when the operator
  points at one they made themselves (`dockerRegistry.existingSecret`). Omit
  `dockerRegistry` entirely, or set `create: false` with no `existingSecret`,
  for public images: nothing renders and every pull is anonymous by declaration.

  `existingSecret` exists because of a config this chart never supported and
  never noticed: `create: false` plus a Secret hand-made in
  the namespace and literally named `regcred`. That worked for exactly one pod
  -- the training pod -- because client-runtime's `job.yaml` carried `regcred`
  as a hardcoded literal, while every chart-rendered pod got no imagePullSecrets
  at all. So those installs were half-authenticated by accident, and the moment
  the chart replaces that literal with the injected name they would fall to
  an anonymous pull with nothing louder than an INFO log -- the same silent
  downgrade this PR exists to remove, moved rather than fixed.

  This is the ONE helper every consumer consults, which is why the
  contradiction check lives here: it cannot be bypassed by adding a template.
*/}}
{{- define "tracebloc.useImagePullSecrets" -}}
{{- $reg := .Values.dockerRegistry | default dict -}}
{{- if and (default false $reg.create) $reg.existingSecret -}}
{{- fail (printf "dockerRegistry.create is true AND dockerRegistry.existingSecret is %q. Those contradict: one asks the chart to build the Secret from the credentials in values, the other says one already exists. Pick one -- drop `create` to use your own Secret, or drop `existingSecret` to let the chart build it." $reg.existingSecret) -}}
{{- end -}}
{{- if or (default false $reg.create) $reg.existingSecret -}}
true
{{- end -}}
{{- end }}

{{/*
  Whether the CHART renders the Secret, as opposed to merely referencing one.
  Split out from `useImagePullSecrets` because those two questions had the same
  answer until `existingSecret` existed and now do not: gating the Secret
  template on "a Secret exists" would make the chart overwrite the operator's
  hand-made one with credentials from values it does not have -- turning a
  supported config into a broken pull on the first upgrade.
*/}}
{{- define "tracebloc.createRegistrySecret" -}}
{{- $reg := .Values.dockerRegistry | default dict -}}
{{- if default false $reg.create -}}
true
{{- end -}}
{{- end }}

{{/*
Image reference — defaults to docker.io when no registry is provided.
When `digest` (sha256:...) is set, renders registry/repo@digest (immutable pin,
preferred for security). Otherwise falls back to registry/repo:tag, where tag
defaults to "prod" when CLIENT_ENV is omitted or empty.
Usage: {{ include "tracebloc.image" (dict "repository" "library/busybox" "tag" .Values.images.busybox.tag "digest" .Values.images.busybox.digest "registry" "docker.io") }}
NOTE the resolved tag. This example previously read `.Values.env.CLIENT_ENV`
and all four image call sites were copied from it, so a documented alias
became an image tag nothing publishes.
CONTROL-PLANE IMAGES DO NOT CALL THIS DIRECTLY. jobs-manager, pods-monitor,
resource-monitor and requests-proxy go through tracebloc.controlPlaneImage,
which decides FIRST whether the values pin may be rendered at all
(tracebloc.pinFor: only on the registry it was resolved on). Passing
`.Values.images.jobsManager.digest` straight in here -- the shape this example
used to show -- is how a Docker Hub digest was rendered onto ghcr.io.
*/}}
{{- define "tracebloc.image" -}}
{{- $registry := .registry | default "docker.io" -}}
{{- $digest := .digest | default "" -}}
{{- if $digest -}}
{{ $registry }}/{{ .repository }}@{{ $digest }}
{{- else -}}
{{ $registry }}/{{ .repository }}:{{ .tag | default "prod" }}
{{- end -}}
{{- end }}

{{/*
tracebloc.thirdPartyImageDefaults -- THE chart-side copy of every values-backed
third-party image reference, keyed by its path in values.yaml. It is read ONLY
by tracebloc.thirdPartyPinDecision (below): for the nil path, and for the
identity of the chart's own pin.

WHY A COPY EXISTS AT ALL. A template cannot read values.yaml's defaults when
the block is absent: `.Values` is the merged result, and on a `--reuse-values`
upgrade from a release that predates the block (or an explicit `<block>: null`)
the chart default never reaches the render. `.Files` does not serve values.yaml
either (measured: `len (.Files.Get "values.yaml")` renders 0). So the nil path
needs its own declaration of the default -- the digest included.

`digestFor` IS THE IDENTITY OF THE CHART PIN: the `<repository>:<tag>` the
row's `digest` was resolved for. It is what the pin rule compares the rendered
repository:tag against when the operator has not declared an identity of their
own, so a pin can never be applied to an image it was not resolved for. An
unpinned row (`digest: ""`) declares none.

WHY THIS COPY CANNOT DRIFT UNSEEN. Every image site used to restate its own
defaults inline, and every one defaulted `digest` to "" -- so a nil block
rendered `registry/repo:tag` where values.yaml pins `@sha256:...`, silently,
and the AMD site still said `latest` after values.yaml had moved off it.
Now there is ONE copy, and scripts/tests/third-party-image-defaults-agreement.sh
(a DRIFT_GUARDS entry) holds it field-for-field against values.yaml, holds each
`digestFor` against its own row's repository:tag, holds its keys against the
`site` of every call below, refuses any template that hands a values digest to
tracebloc.image directly, and renders every override shape per site. Bumping a
pin in values.yaml means bumping it here in the same PR; the guard names both
places when you forget.

The table body is plain YAML with no template actions, on purpose: the guard
parses it as YAML straight out of this file.
*/}}
{{- define "tracebloc.thirdPartyImageDefaults" -}}
egressProxy.image:
  registry: ghcr.io
  repository: tracebloc/squid-tracebloc
  tag: "7.6-r0-tb.2"
  digest: "sha256:551b6f5d296fb91dbe10be7df0c46231cefeb25d3181859939974e6ca90dde80"
  digestFor: "tracebloc/squid-tracebloc:7.6-r0-tb.2"
restrictedDns.image:
  registry: docker.io
  repository: coredns/coredns
  tag: "1.14.7"
  digest: "sha256:7efd3c635b03efd68c4e8398fc45f0d993d0e9ab016f72c1cefb0fd6d01aa286"
  digestFor: "coredns/coredns:1.14.7"
sealCheck.storageAssertions.image:
  registry: docker.io
  repository: alpine/k8s
  tag: "1.36.6"
  digest: "sha256:e2d95501b5718673ba67693154fabe6c618dbe1211a32947d6d5cf16285e019b"
  digestFor: "alpine/k8s:1.36.6"
autoUpgrade.image:
  registry: docker.io
  repository: alpine/helm
  tag: "4.2.3"
  digest: "sha256:b97ba4f9b27fe7af16ee3d37e6815783c9d4a51289b6240a9024ec471611ae9b"
  digestFor: "alpine/helm:4.2.3"
autoUpgrade.cosign.image:
  registry: ghcr.io
  repository: sigstore/cosign/cosign
  tag: "v2.6.6-dev"
  digest: "sha256:64f54557460009d802770253f7c1ad1bdbac2bd6da282198b069ccf2c014cc2d"
  digestFor: "sigstore/cosign/cosign:v2.6.6-dev"
imageRefresh.image:
  registry: docker.io
  repository: alpine/k8s
  tag: "1.36.6"
  digest: "sha256:e2d95501b5718673ba67693154fabe6c618dbe1211a32947d6d5cf16285e019b"
  digestFor: "alpine/k8s:1.36.6"
gpu.devicePlugin.amd:
  registry: docker.io
  repository: rocm/k8s-device-plugin
  tag: "1.31.0.11"
  digest: "sha256:e4df5dc9a7fa34e2344852256dcc5762171a6d68f1f9a34026ce26786ae335e2"
  digestFor: "rocm/k8s-device-plugin:1.31.0.11"
gpu.devicePlugin.nvidia:
  registry: nvcr.io
  repository: nvidia/k8s-device-plugin
  tag: "v0.20.1"
  digest: "sha256:27c1b2553a690ca3d29889dcd61df97525d46f58272c0be8dc63c2b18f120075"
  digestFor: "nvidia/k8s-device-plugin:v0.20.1"
telemetryCollector.image:
  registry: ghcr.io
  repository: tracebloc/otelcol-tracebloc
  tag: "0.159.0-tb.2"
  digest: "sha256:07e6d0b0016de9c2b0f88c4798c6ad3963486d888738a2110aaee00629a5744a"
  digestFor: "tracebloc/otelcol-tracebloc:0.159.0-tb.2"
images.busybox:
  registry: docker.io
  repository: library/busybox
  tag: "1.38"
  digest: "sha256:850f8d5ddea5167d5818f023fbbf809d9dcffc9d3c844e597e26b27b401ab7d5"
  digestFor: "library/busybox:1.38"
{{- end -}}

{{/*
tracebloc.thirdPartyPinDecision -- THE ONE decision for a values-backed
third-party image site: which reference it renders, and whether a digest was
dropped on the way. Renders JSON:

  ref       the image reference the site renders
  digest    the digest in effect before the rule (block's own, else the chart's)
  identity  the rendered `<repository>:<tag>` (registry excluded, see below)
  for       the identity the digest is deemed resolved for
  dropped   true when a digest was set but NOT rendered

Arguments: `site` (the block's path in values.yaml; must be a key of
tracebloc.thirdPartyImageDefaults -- an unknown site FAILS the render, a typo
must not silently render some default) and `root`. The block is read HERE, by
walking `site` through `.Values`, and nowhere else: the image sites
(tracebloc.thirdPartyImage) and NOTES (tracebloc.droppedThirdPartyPins) both
call this function, so what NOTES reports is exactly what the sites rendered.

THE PIN RULE -- the tracebloc.pinFor mould, with repository:tag in the place of
the registry. A digest names the bytes of ONE image; applied to another it
does not pull, or -- in a mirror that happens to hold it -- pulls something
other than what the operator named. So a digest is honoured only for the image
it was resolved for:

  <site>.digest     the pin (block's own; the chart's when the block has none,
                    which is the nil path: an empty block renders the chart
                    default reference IN FULL, digest included)
  <site>.digestFor  `<repository>:<tag>` the digest was resolved for

  honoured  <=>  digest non-empty AND for == rendered repository:tag
  dropped   otherwise: the site renders `registry/repository:tag` and NOTES
            names the site, the digest's identity and the rendered one.

  `for` is `digestFor` when the block declares one. When it does not:
    * the digest IS the chart's      -> the chart row's `digestFor` (so a
      chart pin survives only while repository AND tag equal the chart
      defaults: an operator who re-homes the image and leaves the digest
      alone gets their repo:tag, not our digest on their image);
    * the digest is the operator's own -> the rendered identity (they wrote
      digest and image together; it is always honoured).

  A PATH-REWRITING MIRROR (e.g. `harbor.corp` + `dockerhub/alpine/helm`)
  holding the SAME bytes keeps the chart pin by declaring it:
  `digestFor: "dockerhub/alpine/helm:4.2.3"`. A render cannot tell that mirror
  from a different image, so it has to be said.

  REGISTRY IS NOT PART OF THE IDENTITY. `registry` and global.imageRegistry
  re-home the same repository path, and a mirror of it carries the same
  digests, so the pin survives a registry-only re-home -- global.imageRegistry
  wins over every per-site registry, as before.

NEVER `fail` on values. Dropping to the tag is the safe state, as it is for
tracebloc.pinFor; refusing to render would wedge an auto-upgrade over a pin.
*/}}
{{- define "tracebloc.thirdPartyPinDecision" -}}
{{- $all := include "tracebloc.thirdPartyImageDefaults" . | fromYaml -}}
{{- if not (hasKey $all .site) -}}
{{- fail (printf "tracebloc.thirdPartyImage: no chart default declared for image site %q; add it to tracebloc.thirdPartyImageDefaults" .site) -}}
{{- end -}}
{{- $d := index $all .site -}}
{{- $node := .root.Values -}}
{{- range $k := splitList "." .site -}}
{{- if kindIs "map" $node -}}
{{- $node = index $node $k -}}
{{- else -}}
{{- $node = dict -}}
{{- end -}}
{{- end -}}
{{- $b := dict -}}
{{- if kindIs "map" $node -}}
{{- $b = $node -}}
{{- end -}}
{{- $chartDigest := $d.digest | default "" -}}
{{- $digest := $chartDigest -}}
{{- if hasKey $b "digest" -}}
{{- $digest = $b.digest | default "" -}}
{{- end -}}
{{- $repository := $b.repository | default $d.repository -}}
{{- $tag := toString ($b.tag | default $d.tag) -}}
{{- $identity := printf "%s:%s" $repository $tag -}}
{{- $for := $b.digestFor | default "" -}}
{{- if not $for -}}
{{- if eq $digest $chartDigest -}}
{{- $for = $d.digestFor | default "" -}}
{{- else -}}
{{- $for = $identity -}}
{{- end -}}
{{- end -}}
{{- $honoured := "" -}}
{{- if and $digest (eq $for $identity) -}}
{{- $honoured = $digest -}}
{{- end -}}
{{- $registry := (dig "imageRegistry" "" (.root.Values.global | default dict)) | default ($b.registry | default $d.registry) -}}
{{- $ref := include "tracebloc.image" (dict "repository" $repository "tag" $tag "digest" $honoured "registry" $registry) -}}
{{- dict "ref" $ref "digest" $digest "identity" $identity "for" $for "dropped" (and (ne $digest "") (eq $honoured "")) | toJson -}}
{{- end -}}

{{/*
tracebloc.thirdPartyImage -- the image reference for a values-backed
third-party image site: tracebloc.thirdPartyPinDecision's `ref`, nothing else.
Every such site calls this, with its values path as `site`.
Usage: {{ include "tracebloc.thirdPartyImage" (dict "site" "autoUpgrade.image" "root" $) }}
*/}}
{{- define "tracebloc.thirdPartyImage" -}}
{{- (include "tracebloc.thirdPartyPinDecision" . | fromJson).ref -}}
{{- end -}}

{{/*
tracebloc.droppedThirdPartyPins -- one entry per third-party image site whose
digest tracebloc.thirdPartyPinDecision DROPPED, for NOTES.txt. Every row of the
defaults table is read, whether or not its workload is enabled: an entry means
the values for that site name a digest the site will not render, which is
worth knowing before the workload is switched on too. Renders nothing when no
pin was dropped.
*/}}
{{- define "tracebloc.droppedThirdPartyPins" -}}
{{- $root := . -}}
{{- range $site := (include "tracebloc.thirdPartyImageDefaults" $root | fromYaml | keys | sortAlpha) -}}
{{- $dec := include "tracebloc.thirdPartyPinDecision" (dict "site" $site "root" $root) | fromJson -}}
{{- if $dec.dropped }}
  - {{ $site }}.digest = {{ $dec.digest }}
    resolved for {{ $dec.for | default "(no identity)" }}; this release renders {{ $dec.identity }}, so it pulls {{ $dec.ref }}
{{- end -}}
{{- end -}}
{{- end -}}

{{/*
tracebloc.mirrorPrefix — registry prefix for images whose repository is a
registry-less path (docker.io implicit), e.g. the alpine/* utility-pod images.
When a private mirror is set via global.imageRegistry, returns
"<registry>/" so an air-gapped install re-homes those images onto the mirror;
returns "" when no mirror is set, so default installs render byte-identically.
Nil-guarded for --reset-then-reuse-values upgrades that predate global. Call
with the ROOT context (e.g. `include "tracebloc.mirrorPrefix" $`).

NO CALLERS IN THIS CHART since the last three sites moved
(auto-upgrade, image-refresh, storage-assertions) onto `tracebloc.image`, which
always names a registry and is what a new site should use. Retained, not
deleted: a chart that vendors this one can `include` it, and deleting a defined
template is a breaking change to that contract, not a cleanup. If you are adding
an image site, this is the wrong helper — `tracebloc.image` is the one
`scripts/tests/one-image-helper.sh` requires.
*/}}
{{- define "tracebloc.mirrorPrefix" -}}
{{- with (dig "imageRegistry" "" (.Values.global | default dict)) }}{{ . }}/{{ end -}}
{{- end -}}

{{/*
tracebloc.imageRefreshResolvableRegistries — the registries the image-refresh
script can resolve a floating tag to a digest on WITHOUT a credential: the
public token endpoints it knows (`get_token` / `get_latest_digest` in
image-refresh-cronjob.yaml carry one arm per entry). Space-separated, ONE
declaration: `tracebloc.imageRefreshResolvable` (below) and the
`tracebloc.controlPlanePullPolicy` decision both read it, and the CronJob
renders the verdict into the script's env as IMAGE_REGISTRY_RESOLVABLE — so the
pods' pull policy and the script's "can I reconcile here" guard cannot disagree.
Adding a registry here without a matching token arm in the script would make
the pods IfNotPresent while every tick WARNs "unknown registry"; the unit tests
pin the arms to this list.
*/}}
{{- define "tracebloc.imageRefreshResolvableRegistries" -}}
docker.io ghcr.io
{{- end -}}

{{/*
tracebloc.tbRegistry — the registry the tracebloc-PUBLISHED images are pulled
from: the control-plane images (tracebloc/jobs-manager, tracebloc/pods-monitor,
tracebloc/resource-monitor, and the requests-proxy, which runs the jobs-manager
image) AND the host jobs-manager stamps onto every training image it spawns
(JOB_IMAGE_HOST, rendered as "<registry>/" on both jobs-manager containers).

ONE precedence chain, so the four control-plane call sites, the two
JOB_IMAGE_HOST sites, the image-refresh CronJob and NOTES.txt cannot disagree
about where those images live:

  1. `global.imageRegistry`      — a private mirror re-homes EVERY image the
                                    chart pulls, tracebloc/* included.
                                    It always wins.
  2. `images.traceblocRegistry`  — the tracebloc-only knob: moves the
                                    tracebloc-published images -- control plane
                                    and training-image host TOGETHER -- leaving
                                    busybox, squid, alpine/*, the device plugins
                                    and the ingestor where they are.
  3. "ghcr.io"                   — the chart default since the GHCR migration.
                                    Docker Hub is a frozen archive since then,
                                    and from 1.9.218 the chart refuses it
                                    (tracebloc.assertRegistryIsNotDockerHub):
                                    its control plane reads only the legacy
                                    environment names the chart no longer
                                    sets.

ROUTED THROUGH HERE SINCE D1 STEP 6: `tracebloc/mysql-client`.
It used to be excluded because it was "published only to Docker Hub", and step 6
ends that -- the image is copied to ghcr.io at the same digests and
`build-mysql-client.yml` publishes there. Leaving it out would give the chart two
answers to "where do the tracebloc-published images live", which is the split
this helper exists to close. It is still FROZEN and digest-pinned; what changed
is the host, not the bytes (the Hub namespace is retained, frozen, never deleted
-- though the chart refuses Docker Hub from 1.9.218).

NOT routed through here, on purpose: the third-party images (each has its own
`registry` key), and the ingestor, which is named by full repository
(images.ingestor.repository, already on ghcr.io) and follows only the global
mirror.

Every read is nil-guarded and `| default`-chained: values.yaml ships
`global.imageRegistry: ""` (the key EXISTS, so `dig`'s own fallback never
applies — the trap image_refresh_test.yaml pins), and an edge upgrading with
`--reuse-values` from before `images.traceblocRegistry` existed has no such key
at all. Both must render the default, never "". The literal below RESTATES
values.yaml's `images.traceblocRegistry` default -- unavoidably, since a
template cannot read the chart's defaults apart from the merged values -- so
tests/tracebloc_registry_test.yaml pins both to one value: the chart-default
tests read values.yaml, the EMPTY-knob tests read this literal.

Call with the ROOT context: {{ include "tracebloc.tbRegistry" . }}
*/}}
{{- define "tracebloc.tbRegistry" -}}
{{- $mirror := dig "imageRegistry" "" (.Values.global | default dict) -}}
{{- $own := dig "traceblocRegistry" "" (.Values.images | default dict) -}}
{{- $mirror | default ($own | default "ghcr.io") -}}
{{- end -}}

{{/*
tracebloc.imageRefreshResolvable — "true" when the image-refresh script can
reconcile on this edge: the registry tracebloc.tbRegistry resolves to is one of
tracebloc.imageRefreshResolvableRegistries. Empty otherwise (a private mirror,
or a registry the script has no token arm for). Call with the ROOT context.
*/}}
{{- define "tracebloc.imageRefreshResolvable" -}}
{{- if has (include "tracebloc.tbRegistry" .) (splitList " " (include "tracebloc.imageRefreshResolvableRegistries" .)) -}}
true
{{- end -}}
{{- end -}}

{{/*
tracebloc.assertRegistryIsNotDockerHub -- refuse the render when the tracebloc
images would be pulled from Docker Hub.

Docker Hub is a frozen archive since 2026-09-19. Its tracebloc/* tags are
control-plane builds from client-runtime 1538927 or older, which read only the
legacy environment names (CLIENT_ID, CLIENT_PASSWORD, TB_META_*, ...). From
1.9.218 the chart sets only the TRACEBLOC_ names, so such a jobs-manager would
sign in with an empty client id. A refused render fails the fleet's atomic
auto-upgrade, so a client that still points at Docker Hub stays on the chart it
runs instead of upgrading into a broken one.

It reads tracebloc.tbRegistry's own answer, so it holds for every input that
helper reads (global.imageRegistry, images.traceblocRegistry, the default) and
cannot drift from it. Docker Hub is matched as a DOMAIN, not a list of names:
the value's host (before any path), lower-cased and without a port, is
docker.io or a host under it (index.docker.io, registry-1.docker.io). A path
does not exempt it: Docker Hub has no nested repositories, so docker.io/<x>
cannot hold tracebloc/jobs-manager either. The message names the key that set
the value.

Call with the ROOT context.
*/}}
{{- define "tracebloc.assertRegistryIsNotDockerHub" -}}
{{- $reg := include "tracebloc.tbRegistry" . -}}
{{- $host := regexReplaceAll ":[0-9]+$" (lower (first (splitList "/" $reg))) "" -}}
{{- if or (eq $host "docker.io") (hasSuffix ".docker.io" $host) -}}
{{-   $key := "images.traceblocRegistry" -}}
{{-   if dig "imageRegistry" "" (.Values.global | default dict) -}}
{{-     $key = "global.imageRegistry" -}}
{{-   end -}}
{{-   fail (printf "%s is %q, which is Docker Hub. Docker Hub has been a frozen archive since 2026-09-19: its tracebloc control-plane images are older builds that read only the legacy environment names (CLIENT_ID, CLIENT_PASSWORD), and charts from 1.9.218 set only the TRACEBLOC_ names, so jobs-manager would sign in with an empty client id. Clear the value so the client pulls from ghcr.io, the registry of record: helm upgrade %s tracebloc/client -n %s --reset-then-reuse-values --set %s= (see MIGRATION.md, 1.9.218)." $key $reg .Release.Name .Release.Namespace $key) -}}
{{- end -}}
{{- end -}}

{{/*
tracebloc.controlPlaneImages — THE declaration of the four always-running
control-plane images that share one pinning contract: the values key under
`images.` -> the repository. JSON, because a template can only return a string;
consumers `fromJson` it. ONE declaration so the image sites, the pin decision,
the image-refresh env flags and the NOTES.txt warning all iterate the same set:
a fifth image added here is pinned, refreshed and reported everywhere at once,
and a key that is not here fails the render (a template bug, never an operator
input -- see tracebloc.controlPlaneRepository).

requests-proxy runs the jobs-manager IMAGE and, when it carries no honoured pin
of its own, follows the jobs-manager pin (tracebloc.effectivePin).
*/}}
{{- define "tracebloc.controlPlaneImages" -}}
{"jobsManager":"tracebloc/jobs-manager","podsMonitor":"tracebloc/pods-monitor","resourceMonitor":"tracebloc/resource-monitor","requestsProxy":"tracebloc/jobs-manager"}
{{- end -}}

{{- define "tracebloc.controlPlaneRepository" -}}
{{- $repos := include "tracebloc.controlPlaneImages" . | fromJson -}}
{{- $repo := index $repos (.image | default "") -}}
{{- if not $repo -}}
{{- fail (printf "tracebloc.controlPlaneRepository: %q is not a control-plane image key (known: %s) -- a template bug, not a values problem" (.image | default "") (keys $repos | sortAlpha | join ", ")) -}}
{{- end -}}
{{- $repo -}}
{{- end -}}

{{/*
tracebloc.legacyPinRegistry — the registry a values pin is deemed resolved on
when `images.<image>.digestRegistry` is empty or absent: docker.io, the ONLY
registry the chart pulled the control-plane images from before the key
existed, so every pin written before it was, by construction, resolved there.
ONE literal; tracebloc.pinDeclaredRegistry is its only reader.
*/}}
{{- define "tracebloc.legacyPinRegistry" -}}
docker.io
{{- end -}}

{{/*
tracebloc.pinDeclaredRegistry — the registry a control-plane values pin claims
to have been resolved on: `images.<image>.digestRegistry`, else the legacy rule
above. Renders the bare host. Only meaningful beside a non-empty digest; the
NOTES.txt warning names it when a pin is ignored.
Usage: {{ include "tracebloc.pinDeclaredRegistry" (dict "image" "jobsManager" "root" $) }}
*/}}
{{- define "tracebloc.pinDeclaredRegistry" -}}
{{- $img := default dict (index (default dict .root.Values.images) .image) -}}
{{- $img.digestRegistry | default (include "tracebloc.legacyPinRegistry" .root) -}}
{{- end -}}

{{/*
tracebloc.pinFor — THE ONE decision: does this control-plane image render its
values digest pin, and to which digest? Renders the digest (`sha256:...`) when
the pin is HONOURED, nothing when there is no pin or the pin is IGNORED.

A digest names bytes on the registry it was resolved on. Nothing guarantees any
other registry ever held them, and a pod told to pull a digest its registry
does not have never starts -- so a pin resolved on one registry and rendered
onto another is not "the same image elsewhere", it is an unpullable reference.
That is how a digest pin outlived its registry: an operator pin resolved on
Docker Hub, the chart default moved to ghcr.io, the image site rendered
`ghcr.io/tracebloc/jobs-manager@sha256:<x>` for a digest ghcr.io never had, and
every auto-upgrade timed out and rolled back for two days -- one killed attempt
left the edge with no jobs-manager at all -- while the image-refresh script,
which by design never edits an operator pin, correctly reported the pin stale
and did nothing else.

THE RULE. A pin is honoured only on the registry it was resolved against:

  images.<image>.digest          the pin
  images.<image>.digestRegistry  the registry it was resolved on (bare host,
                                 spelled exactly as `images.traceblocRegistry`
                                 or `global.imageRegistry` would be)

  honoured  <=>  digest is non-empty AND digestRegistry == tracebloc.tbRegistry
                 (the registry this release actually pulls from)
  ignored   otherwise: the workload renders the channel tag, image-refresh
            treats the image as unpinned and re-pins it from the LIVE registry,
            and NOTES.txt carries a warning naming the image, the pin's registry
            and the effective one (tracebloc.ignoredPins).

LEGACY RULE. `digest` set and `digestRegistry` empty is a pin written before the
key existed. Every such pin was resolved on docker.io -- the only registry the
control-plane images were pulled from until then -- so it is read as
`digestRegistry: docker.io`: honoured when the effective registry is docker.io
(the documented rollback), ignored at the ghcr.io default. That IS the incident
case, and the fallback is the fix: on a registry that has no such digest, the
channel tag is the only reference that can pull.

NEVER `fail`. An install or auto-upgrade must not be blocked by a stale pin --
the tag is the safe state, and refusing to render would have wedged exactly the
fleet this exists to unwedge.

ONE FUNCTION, four consumers, so "pinned" and "rendered digest" cannot disagree:
  * tracebloc.controlPlaneImage           -> the image reference at every site
  * tracebloc.controlPlanePullPolicy      -> IfNotPresent on a pin
  * tracebloc.imageRefreshEnabled and
    tracebloc.resourceMonitorRefreshPinned -> whether the CronJob has work
  * image-refresh-cronjob.yaml env        -> the *_PINNED / *_PIN the script reads
The chart tests exercise the consumers; none of them re-derives the rule.

Nil-guarded on every dereference for `--reuse-values` replays that predate the
`images` block or the new key. Fails the render only on an unknown IMAGE KEY
(a template bug -- tracebloc.controlPlaneRepository), never on values.

Usage: {{ include "tracebloc.pinFor" (dict "image" "jobsManager" "root" $) }}
*/}}
{{- define "tracebloc.pinFor" -}}
{{- $_ := include "tracebloc.controlPlaneRepository" . -}}
{{- $img := default dict (index (default dict .root.Values.images) .image) -}}
{{- if $img.digest -}}
{{- include "tracebloc.honouredPin" . -}}
{{- else -}}
{{- include "tracebloc.prodDefaultPin" . | default (include "tracebloc.monitorStampedDigest" .) -}}
{{- end -}}
{{- end -}}

{{/*
tracebloc.prodDefaultPin — the chart-default half of tracebloc.pinFor:
the digest `images.prodDigests` names for this
control-plane image, rendered only when

  * the resolved CLIENT_ENV (tracebloc.clientEnv, aliases normalised) is prod --
    a chart-default pin never freezes a dev or staging edge;
  * the map declares the registry this release pulls from
    (`images.prodDigestsRegistry`, through tracebloc.pinRegistryHonoured, the
    same comparison as every other pin).

pinFor calls it only when `images.<image>.digest` is empty, so an operator pin
always wins. The map is keyed by the published image name, derived from
tracebloc.controlPlaneRepository (tracebloc/<name>). requests-proxy has no
entry of its own: it runs the jobs-manager image and follows the jobs-manager
pin through tracebloc.effectivePin, so a jobs-manager operator pin is what it
runs too, never this map beside it.

Nil-guarded for `--reuse-values` replays that predate the map: no map, no pin.
*/}}
{{- define "tracebloc.prodDefaultPin" -}}
{{- if ne .image "requestsProxy" -}}
{{- $images := default dict .root.Values.images -}}
{{- $name := trimPrefix "tracebloc/" (include "tracebloc.controlPlaneRepository" .) -}}
{{- $digest := get (default dict $images.prodDigests) $name | default "" -}}
{{- if and $digest (eq (include "tracebloc.clientEnv" .root) "prod") (include "tracebloc.pinRegistryHonoured" (dict "registry" ($images.prodDigestsRegistry | default "") "root" .root)) -}}
{{- $digest -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{/*
tracebloc.honouredPin — THE RULE ITSELF, with no control-plane membership
check: renders `images.<image>.digest` when it is non-empty AND
`tracebloc.pinDeclaredRegistry` equals the registry this release pulls from,
nothing otherwise. Every word of tracebloc.pinFor's contract above applies
here; pinFor is this function plus "and the key must be a control-plane image".

EXTRACTED, NOT COPIED (CLAUDE.md rule 9). D1 step 6 routes
`tracebloc/mysql-client` through tracebloc.tbRegistry like every other
tracebloc-published image, so a SECOND image outside the control-plane set now
needs the pin decision. Re-spelling `and $digest (eq ...)` at that site would
have been a copy of the rule that the mutation tests for pinFor cannot see --
break pinFor and the mysql site goes on rendering, green. One function, both
callers, so a change to the rule reaches both or neither.

Usage: {{ include "tracebloc.honouredPin" (dict "image" "mysqlClient" "root" $) }}
*/}}
{{- define "tracebloc.honouredPin" -}}
{{- $img := default dict (index (default dict .root.Values.images) .image) -}}
{{- $digest := $img.digest | default "" -}}
{{- if and $digest (include "tracebloc.pinRegistryHonoured" (dict "registry" (include "tracebloc.pinDeclaredRegistry" .) "root" .root)) -}}
{{- $digest -}}
{{- end -}}
{{- end -}}

{{/*
tracebloc.pinRegistryHonoured — THE COMPARISON every digest pin of a
tracebloc-published image is decided by (the control plane and mysql-client
through tracebloc.honouredPin, the training map through tracebloc.trainingPins;
third-party images have their own identity rule, tracebloc.thirdPartyPinDecision):
"true" when the registry a pin DECLARES it was resolved on equals
the registry this release pulls the tracebloc-published images from
(tracebloc.tbRegistry: the mirror, else images.traceblocRegistry, else the chart
default), empty otherwise. An empty or absent declaration never matches:
tbRegistry always resolves to a host, so "" is honoured nowhere.

A digest names bytes on the registry it was resolved on, and nothing guarantees
another registry ever held them. That is the whole rule, and this is the one
place it is spelled. Its callers differ only in WHERE the declaration comes
from:

  * tracebloc.honouredPin   one pin per image (control plane, mysql-client):
                            images.<image>.digestRegistry, else the legacy rule
                            (tracebloc.pinDeclaredRegistry)
  * tracebloc.trainingPins  the training digest map: images.training.digestRegistry,
                            written by the resolver beside the map. NO legacy
                            rule -- no chart ever shipped a populated map, so a
                            map without a declared registry has no provenance
                            and floats.

Extracted rather than copied, so breaking the comparison reddens the
control-plane suites AND the training suite at once.

Usage: {{ include "tracebloc.pinRegistryHonoured" (dict "registry" "ghcr.io" "root" $) }}
*/}}
{{- define "tracebloc.pinRegistryHonoured" -}}
{{- if eq (.registry | default "" | toString) (include "tracebloc.tbRegistry" .root) -}}
true
{{- end -}}
{{- end -}}

{{/*
tracebloc.trainingPinned — "true" when the jobs-manager will PIN training spawns
on this edge, empty when it will spawn the floating :<CLIENT_ENV> tag. Mirrors
the jobs-manager's own gate (training_pinning_enabled, which reads
TRAINING_IMAGE_PINNED and CLIENT_ENV) over the vocabulary values.schema.json
admits for images.training.pinned:

  true / "true"     pin (a canary, or a fleet flip)
  false / "false"   float (the break-glass)
  "" / absent       AUTO: pin iff CLIENT_ENV resolves to prod

The input is tracebloc.clientEnv, the same value this chart renders as the
jobs-manager's CLIENT_ENV, so the two sides read one fact. Anything the schema
does not admit reads as AUTO, as it does in the runtime.

WHY THE CHART ASKS AT ALL. The digest map and the capabilities describe the
PINNED engine. Rendered on an edge that floats, the map is dead weight that rolls
the jobs-manager on every promotion, and the capabilities are worse: the runtime
sizes GPU requests from them, so a floating edge would be sized for an engine it
is not running. So both are rendered only where the runtime will pin. If this
gate and the runtime's ever disagree, the only reachable direction is "chart
says float": no map reaches the pod and the runtime floats -- today's behaviour,
never an unpullable reference.

Call with the ROOT context: {{ include "tracebloc.trainingPinned" . }}
*/}}
{{- define "tracebloc.trainingPinned" -}}
{{- $training := default dict (default dict .Values.images).training -}}
{{- $choice := "" -}}
{{- if hasKey $training "pinned" -}}
{{- $choice = $training.pinned | toString | trim | lower -}}
{{- end -}}
{{- if eq $choice "true" -}}
true
{{- else if eq $choice "false" -}}
{{- else if eq (include "tracebloc.clientEnv" .) "prod" -}}
true
{{- end -}}
{{- end -}}

{{/*
tracebloc.trainingPins — "true" when the jobs-manager renders the training
digest map (TRAINING_IMAGE_DIGESTS) and the pinned engine's capabilities
(TRAINING_ENGINE_CAPABILITIES), empty when it renders neither and the edge
floats exactly as an edge with an empty map does. All three must hold:

  1. images.training.digests is non-empty;
  2. the runtime will pin here (tracebloc.trainingPinned);
  3. the map is honoured on the registry this edge pulls training images from:
     images.training.digestRegistry == tracebloc.tbRegistry, the SAME registry
     rendered as JOB_IMAGE_HOST (tracebloc.pinRegistryHonoured).

Rule 3 is the one that keeps an edge pulling. The runtime prefixes JOB_IMAGE_HOST
to `tracebloc/client-<task>-<arch>@<digest>`, so a map resolved on ghcr.io and
rendered on an edge that pulls from a customer mirror or another registry of
the operator's asks that registry for bytes it may never have held. Every
training spawn would fail to pull. (Docker Hub, frozen since the move to
ghcr.io, is refused outright: tracebloc.assertRegistryIsNotDockerHub.) On any registry but
the declared one the map is therefore not rendered and the edge floats. A mirror
that does hold the exact digests opts in by declaring itself:
`--set images.training.digestRegistry=<the mirror, spelled as global.imageRegistry>`.

The map and the capabilities are one decision, never two: the capabilities were
read off the pinned images, so they are true only where those images run.

Call with the ROOT context: {{ include "tracebloc.trainingPins" . }}
*/}}
{{- define "tracebloc.trainingPins" -}}
{{- $training := default dict (default dict .Values.images).training -}}
{{- if and $training.digests (include "tracebloc.trainingPinned" .) (include "tracebloc.pinRegistryHonoured" (dict "registry" $training.digestRegistry "root" .)) -}}
true
{{- end -}}
{{- end -}}

{{/*
tracebloc.trainingEngineHoldsToken -- "true" where a pod that runs model code may
still hold the client's token and reach tracebloc directly: every edge except one
that pins the training engine (tracebloc.trainingPins) to an engine advertising
no-backend-token. A floating edge runs the registry's :prod engine, which
carries that capability only once it is released there, and jobs-manager keeps
routing its pods through the egress proxy until then.
*/}}
{{- define "tracebloc.trainingEngineHoldsToken" -}}
{{- $training := default dict (default dict .Values.images).training -}}
{{- $caps := splitList "," (toString (default "" $training.capabilities)) -}}
{{- if not (and (include "tracebloc.trainingPins" .) (has "no-backend-token" $caps)) -}}
true
{{- end -}}
{{- end -}}

{{/*
tracebloc.trainingParentPin — the digest of the torch parent the pinned GPU
training images build FROM (images.training.parents.gpu.digest), when the
installer's prepull manifest renders; empty otherwise. ONE decision for both
uses in templates/training-prepull-configmap.yaml: whether the ConfigMap
renders at all, and the digest its Job pulls.

It holds exactly where tracebloc.trainingPins holds and the GPU entry is set.
The parent was read off the PINNED images, so it says something only where those
images run: on a floating edge (dev/staging in auto, pinned=false), on a mirror
that has not declared itself, or on another registry of the operator's it is
empty, and nothing is prepulled. GPU only: the CPU families' parents are not in scope.

The pin rule for the parent, beside tracebloc.honouredPin: a template hands
tracebloc.image this, never the values digest
(scripts/tests/third-party-image-defaults-agreement.sh, rule 3).

Call with the ROOT context: {{ include "tracebloc.trainingParentPin" . }}
*/}}
{{- define "tracebloc.trainingParentPin" -}}
{{- $training := default dict (default dict .Values.images).training -}}
{{- $parent := default dict (default dict $training.parents).gpu -}}
{{- if and $parent.digest (include "tracebloc.trainingPins" .) -}}
{{- $parent.digest -}}
{{- end -}}
{{- end -}}

{{/*
tracebloc.trainingImagePin — the digest the jobs-manager spawns training image
tracebloc/client-<task>-<arch> by, empty where it spawns the floating
:<CLIENT_ENV> tag: the map's entry for (task, arch), exactly where
tracebloc.trainingPins renders the map to the jobs-manager. The runtime's own
rule (the jobs-manager's training image reference) pins only a
(task, arch) the map holds, so an absent entry is the tag here too.

The pin rule for a training image, beside tracebloc.trainingParentPin: a
template hands tracebloc.image this, never the values digest.

Usage: {{ include "tracebloc.trainingImagePin" (dict "task" "tabular_classification" "arch" "cpu" "root" $) }}
*/}}
{{- define "tracebloc.trainingImagePin" -}}
{{- $training := default dict (default dict .root.Values.images).training -}}
{{- $entry := default dict (get (default dict $training.digests) .task) -}}
{{- if include "tracebloc.trainingPins" .root -}}
{{- get $entry .arch | default "" -}}
{{- end -}}
{{- end -}}

{{/*
tracebloc.appleGpuBundle — the digest of the macOS engine bundle the pinned
engine release names (images.training.macosBundle.digest, the sha256 of the
bundle's .tar.gz), when the chart names it to the Mac's Apple GPU runner;
empty otherwise. ONE decision for both sites: whether
templates/apple-gpu-bundle-configmap.yaml renders, and whether jobs-manager
gets TRACEBLOC_APPLE_GPU_BUNDLE_DIGEST.

It holds exactly where tracebloc.trainingPins holds, the bundle is set and
tracebloc.appleGpuTraining is on.
The version agreement sends a GPU job to the Mac only when the bundle
the runner holds is the one "its engine release names", and only a pinned edge
runs a named release. A floating edge (dev/staging in auto, pinned=false, a
mirror that has not declared itself, another registry of the operator's) runs
whatever its tag points at, so a bundle read off the pinned set says nothing
about it: nothing renders, and its GPU jobs run on the CPU. A dev or staging
Mac that should use the Apple GPU sets images.training.pinned=true, and runs the
pinned images and their bundle together.

The two sites are one decision, never two: a runner told to fetch a bundle
jobs-manager does not expect would hold it for nothing, and a jobs-manager
expecting a bundle no runner was told about would never dispatch.

Call with the ROOT context: {{ include "tracebloc.appleGpuBundle" . }}
*/}}
{{- define "tracebloc.appleGpuBundle" -}}
{{- $training := default dict (default dict .Values.images).training -}}
{{- $bundle := default dict $training.macosBundle -}}
{{- if and $bundle.digest (include "tracebloc.trainingPins" .) (include "tracebloc.appleGpuTraining" .) -}}
{{- $bundle.digest -}}
{{- end -}}
{{- end -}}

{{/*
tracebloc.appleGpuTraining — "true" when appleGpuRunner.gpuTraining is true, so
GPU trainings may go to the tracebloc runner on a Mac; empty otherwise. The
switch that turns them off without a CLI update: while it is off the chart names
the runner no bundle (tracebloc.appleGpuBundle), the runner advertises no GPU,
and jobs-manager trains every Mac GPU job on the CPU and moves any still waiting
for the Apple GPU there. The chart default is true; a values file that drops the
key or the map reads as off, as tracebloc.appleGpuRunner reads `enabled`.

Call with the ROOT context: {{ include "tracebloc.appleGpuTraining" . }}
*/}}
{{- define "tracebloc.appleGpuTraining" -}}
{{- $r := default dict .Values.appleGpuRunner -}}
{{- if eq (toString $r.gpuTraining) "true" -}}true{{- end -}}
{{- end -}}

{{/*
tracebloc.appleGpuRunner — "true" when the chart renders the Apple GPU runner's
cluster identity (templates/apple-gpu-runner-rbac.yaml) and keeps the
node-agent DaemonSets on Linux nodes, off the runner's virtual node; empty
otherwise. ONE decision for both: a runner with no identity registers no node,
and a node the DaemonSets may land on would hold their pods Pending for ever.

Off unless appleGpuRunner.enabled is true, and the chart default is false. Read
defensively: a release upgraded with --reuse-values from a chart without the
key has no appleGpuRunner map at all.

Call with the ROOT context: {{ include "tracebloc.appleGpuRunner" . }}
*/}}
{{- define "tracebloc.appleGpuRunner" -}}
{{- $r := default dict .Values.appleGpuRunner -}}
{{- if eq (toString $r.enabled) "true" -}}true{{- end -}}
{{- end -}}

{{/*
tracebloc.appleGpuRunnerAccount — the runner's ServiceAccount, a FIXED name
like the bundle ConfigMap's: whatever writes the runner's kubeconfig on the Mac
asks for its token by this name, in the release's namespace, without reading
the release.
*/}}
{{- define "tracebloc.appleGpuRunnerAccount" -}}
tracebloc-runner
{{- end -}}

{{/*
tracebloc.appleGpuRunnerRbacName — the runner's cluster-scoped objects and its
Role in kube-node-lease: outside the release's namespace, so they carry the
release's name.
*/}}
{{- define "tracebloc.appleGpuRunnerRbacName" -}}
{{ include "tracebloc.fullname" . }}-apple-gpu-runner
{{- end -}}

{{/*
tracebloc.appleGpuRunnerLeaseRules — the rules of the runner's Role in
kube-node-lease: the node's heartbeat, its lease created once, then renewed by
name. ONE list for two Roles: the runner's own (apple-gpu-runner-rbac.yaml) and
auto-upgrade's there (auto-upgrade-rbac.yaml), because RBAC lets auto-upgrade
write the runner's Role only while it holds every rule in it.
*/}}
{{- define "tracebloc.appleGpuRunnerLeaseRules" -}}
- apiGroups: ["coordination.k8s.io"]
  resources: ["leases"]
  verbs: ["create"]
- apiGroups: ["coordination.k8s.io"]
  resources: ["leases"]
  resourceNames: ["apple-gpu"]
  verbs: ["get", "update"]
{{- end -}}

{{/*
tracebloc.runnerDbCredsGrant -- "true" when jobs-manager may hand a Mac GPU
job's per-experiment db-creds Secret to the Apple GPU runner, else empty.

On a Mac the tracebloc runner, not a kubelet, resolves the pod's MYSQL_USER /
MYSQL_PASSWORD secretKeyRefs, so it must read that one Secret. jobs-manager
grants it per job: a Role that may `get` that one name and a RoleBinding to the
runner's ServiceAccount, owned by the Job. To do that jobs-manager needs
create/patch/delete on roles and rolebindings, which this gate renders.

It holds only where a runner-bound job can carry such a Secret, all three of:
  * tracebloc.appleGpuRunner -- the runner's identity renders (its ServiceAccount,
    the grant's subject), so this is a Mac that can have a runner at all; a
    pinned Linux edge with a bundle named never does;
  * tracebloc.appleGpuBundle -- jobs-manager gets TRACEBLOC_APPLE_GPU_BUNDLE_DIGEST
    only here, and without it no GPU job goes to a runner (`no-bundle-named`);
  * tracebloc.perExperimentDbCreds -- without it the pod carries no
    per-experiment Secret, so there is nothing to grant.
Anywhere else jobs-manager never makes the grant, so the chart gives no verb.

Call with the ROOT context: {{ include "tracebloc.runnerDbCredsGrant" . }}
*/}}
{{- define "tracebloc.runnerDbCredsGrant" -}}
{{- if and (include "tracebloc.appleGpuRunner" .) (include "tracebloc.appleGpuBundle" .) (include "tracebloc.perExperimentDbCreds" .) -}}
true
{{- end -}}
{{- end -}}

{{/*
tracebloc.pinIgnored — "1" when this image HAS a values digest pin that
tracebloc.pinFor did NOT honour (resolved on a registry this release does not
pull from), else "". The image-refresh CronJob reads it per image: an ignored
pin is NOT a fresh install -- the operator pinned this image on purpose and a
pinned image was never refreshed, so it carries no refresh annotation for that
reason, not because it was just born. The first tick after the pin is ignored
therefore re-pins the workload from the live registry instead of leaving it on
the channel tag until the next upstream digest change (the fresh-install skip
applied to the wrong case). Derived from the same decision as the render
(pinFor), so "ignored" here is exactly what NOTES reports and what the image
sites did.
Usage: {{ include "tracebloc.pinIgnored" (dict "image" "jobsManager" "root" $) }}
*/}}
{{- define "tracebloc.pinIgnored" -}}
{{- $img := default dict (index (default dict .root.Values.images) .image) -}}
{{- if and ($img.digest | default "") (not (include "tracebloc.pinFor" .)) -}}
1
{{- end -}}
{{- end -}}

{{/*
tracebloc.effectivePin — the digest a WORKLOAD renders: its own honoured pin
(tracebloc.pinFor), except that requests-proxy, which runs the jobs-manager
image, follows the honoured jobs-manager pin when it has no honoured pin of its
own -- so the two pods cannot run different builds of one image (the skew that
would otherwise arise). An IGNORED requests-proxy pin is not a pin, so it falls through to the
jobs-manager decision exactly like an empty one; that is what "follows the
jobs-manager pin" has always meant. Renders the digest or nothing.
Usage: {{ include "tracebloc.effectivePin" (dict "image" "requestsProxy" "root" $) }}
*/}}
{{- define "tracebloc.effectivePin" -}}
{{- $own := include "tracebloc.pinFor" . -}}
{{- if $own -}}
{{- $own -}}
{{- else if eq .image "requestsProxy" -}}
{{- include "tracebloc.pinFor" (dict "image" "jobsManager" "root" .root) -}}
{{- end -}}
{{- end -}}

{{/*
tracebloc.controlPlaneImage — the ONE image reference for a control-plane
workload: <tbRegistry>/<repository>@<effectivePin> when a pin is honoured,
<tbRegistry>/<repository>:<resolved CLIENT_ENV> otherwise. Every control-plane
image site calls this and nothing else, so no site can hand a raw
`.Values.images.<image>.digest` past the pin rule -- the shape that rendered
the unpullable reference. Third-party images keep calling tracebloc.image
directly; their digests have their own registry keys.
Usage: {{ include "tracebloc.controlPlaneImage" (dict "image" "jobsManager" "root" $) }}
*/}}
{{/*
tracebloc.controlPlaneSeedDigest — the digest a control-plane
image renders when it carries NO honoured operator pin (tracebloc.effectivePin is
empty), so a `helm upgrade` re-renders the digest image-refresh last applied
instead of reverting to the bare `:tag` — the revert that dropped
image-refresh's out-of-band `kubectl set image` pin and, on a node with a stale
`:tag` layer, silently ran an OLD image.

Read from the LIVE workload spec, NOT the `last-refreshed-*` annotation: the live
spec IS what image-refresh actually applied, so this can never render a digest
the live spec has already moved past — which closes the flap-lockout DOWNGRADE
(annotations stuck at D0 while the workload runs D1).

Gated on image-refresh being the update path (enabled AND resolvable) — the SAME
gate as controlPlanePullPolicy's IfNotPresent branch, so the pull policy and the
rendered reference cannot disagree. Returns a digest ONLY when the live ref is
`<tbRegistry>/<repository>@sha256:…` for THIS release's current registry; a bare
`:tag` (fresh install), an empty `lookup` (`helm template` / `helm diff` / the
first install), or a ref on a DIFFERENT registry (a mirror flip image-refresh has
not yet re-pinned) all yield "" → `:tag`, never a cross-registry ref the kubelet
rejects with InvalidImageName. The auto-upgrade SA that runs the upgrade `lookup`
already reads these workloads (its release-ns and node-agents Roles grant all
verbs), so this adds no RBAC and cannot hit the bootstrap lockout.

The monitors (podsMonitor, resourceMonitor) are the exception: a stamped
`images.prodDigests` entry reaches effectivePin through tracebloc.pinFor, so it wins over this seed.

Args: (dict "image" <jobsManager|podsMonitor|requestsProxy|resourceMonitor> "root" $)
*/}}
{{- define "tracebloc.controlPlaneSeedDigest" -}}
{{- $root := .root -}}
{{- $imgKey := .image -}}
{{- if and (not (include "tracebloc.effectivePin" .)) (include "tracebloc.imageRefreshEnabled" $root) (include "tracebloc.imageRefreshResolvable" $root) -}}
{{- $kind := "Deployment" -}}
{{- $ns := $root.Release.Namespace -}}
{{- $name := printf "%s-jobs-manager" (include "tracebloc.fullname" $root) -}}
{{- $container := "api" -}}
{{- if eq $imgKey "podsMonitor" -}}{{- $container = "pods-monitor-container" -}}{{- end -}}
{{- if eq $imgKey "requestsProxy" -}}{{- $name = include "tracebloc.egressGateName" $root -}}{{- $container = "gate" -}}{{- end -}}
{{- if eq $imgKey "resourceMonitor" -}}{{- $kind = "DaemonSet" -}}{{- $name = include "tracebloc.resourceMonitorName" $root -}}{{- $ns = $root.Values.nodeAgents.namespace.name -}}{{- $container = "tracebloc-resource-monitor" -}}{{- end -}}
{{- $wl := lookup "apps/v1" $kind $ns $name -}}
{{- if $wl -}}
{{- $live := "" -}}
{{- range $c := (dig "spec" "template" "spec" "containers" (list) $wl) -}}
{{- if eq (dig "name" "" $c) $container -}}{{- $live = (dig "image" "" $c) -}}{{- end -}}
{{- end -}}
{{- $prefix := printf "%s/%s@" (include "tracebloc.tbRegistry" $root) (include "tracebloc.controlPlaneRepository" .) -}}
{{- if hasPrefix $prefix $live -}}
{{- last (splitList "@" $live) -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{/*
tracebloc.monitorStampedDigest — the digest the chart's stamped
`images.prodDigests` map names for a MONITOR image (podsMonitor,
resourceMonitor), whatever CLIENT_ENV is, when the map declares the registry this
release pulls from. Empty for every other image, an empty map or a registry
mismatch, so those keep the live-spec seed.

The monitors are stateless senders behind the egress gate, so an upgrade renders
the chart's own digest and never the stale one the live spec carries: a stale
monitor digest crash-loops and blocks image-refresh, which would otherwise be
the only thing able to move it.

Args: (dict "image" <image> "root" $)
*/}}
{{- define "tracebloc.monitorStampedDigest" -}}
{{- if or (eq .image "podsMonitor") (eq .image "resourceMonitor") -}}
{{- $images := default dict .root.Values.images -}}
{{- $name := trimPrefix "tracebloc/" (include "tracebloc.controlPlaneRepository" .) -}}
{{- $digest := get (default dict $images.prodDigests) $name | default "" -}}
{{- if and $digest (include "tracebloc.pinRegistryHonoured" (dict "registry" ($images.prodDigestsRegistry | default "") "root" .root)) -}}
{{- $digest -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{- define "tracebloc.controlPlaneImage" -}}
{{- $digest := include "tracebloc.effectivePin" . -}}
{{- if not $digest -}}{{- $digest = include "tracebloc.controlPlaneSeedDigest" . -}}{{- end -}}
{{- include "tracebloc.image" (dict "repository" (include "tracebloc.controlPlaneRepository" .) "tag" (include "tracebloc.clientEnv" .root) "digest" $digest "registry" (include "tracebloc.tbRegistry" .root)) -}}
{{- end -}}

{{/*
tracebloc.ignoredPins — one entry per control-plane pin that is SET but IGNORED
by tracebloc.pinFor (registry mismatch), for the NOTES.txt warning. Derived from
the same declaration (tracebloc.controlPlaneImages) and the same decision
(pinFor) the workloads use, so the warning cannot name a pin the render
honoured, nor miss one it dropped. Renders nothing when every pin is honoured
or absent. Call with the ROOT context.
*/}}
{{- define "tracebloc.ignoredPins" -}}
{{- $root := . -}}
{{- $eff := include "tracebloc.tbRegistry" $root -}}
{{- range $image := (include "tracebloc.controlPlaneImages" $root | fromJson | keys | sortAlpha) -}}
{{- $img := default dict (index (default dict $root.Values.images) $image) -}}
{{- if and $img.digest (not (include "tracebloc.pinFor" (dict "image" $image "root" $root))) }}
  - images.{{ $image }}.digest = {{ $img.digest }}
    resolved on {{ include "tracebloc.pinDeclaredRegistry" (dict "image" $image "root" $root) }}{{ if not $img.digestRegistry }} (digestRegistry unset -- a legacy pin, deemed docker.io){{ end }}; this release pulls from {{ $eff }}
{{- end -}}
{{- end -}}
{{- end -}}

{{/*
tracebloc.ingestorDigest — the ONE effective digest for the spawned ingestor
image. Renders the digest to pin to, or nothing at all to float on
`images.ingestor.tag`. Every consumer of the ingestor image must go through
this helper so every consumer of the ingestor image (jobs-manager's spawned
ingestion Jobs, any manual backfill Job) agrees on which image is authoritative.

Precedence (most specific first):
  1. `images.ingestor.digest` non-empty  -> that digest, in ANY environment.
     The long-standing per-edge opt-in pin; unchanged semantics.
  2. otherwise the prod gate: `images.ingestor.prodPin` (default TRUE when the
     key is absent) AND the resolved CLIENT_ENV == "prod"  -> `prodDigestServiceDb`,
     the one prod pin. The retired `prodDigest` key is never read, so a release
     that stored it cannot pin the build it named.
  3. otherwise empty -> float on `tag` with imagePullPolicy=Always.

Why the gate is on CLIENT_ENV: dev and staging installs carry
`env.CLIENT_ENV: dev|stg` in their user-supplied values while the chart defaults
CLIENT_ENV to "prod", so this pins prod and floats non-prod with zero per-edge
action — and because `prodDigestServiceDb` is a chart DEFAULT, a republished pin reaches
installed edges through `helm upgrade --reset-then-reuse-values` (the fleet
auto-upgrade path), which an install-time `-f` overlay never could.

`prodPin` defaults to TRUE when the key is absent so a `--reuse-values` upgrade
from a release predating the key still pins prod, rather than silently
defeating the pin. Every read is nil-guarded for the same reason.

Usage: {{ include "tracebloc.ingestorDigest" . }}
*/}}
{{/*
  Resolved CLIENT_ENV, with the documented aliases normalized to the
  canonical dev|stg|prod keys.

  ONE definition on purpose. Normalizing inside
  tracebloc.ingestorTag only would let CLIENT_ENV=production select the prod
  float tag while tracebloc.ingestorDigest still compared the RAW value to
  "prod" and returned nothing -- silently dropping the reproducibility pin
  on an edge that looked correctly configured. Any future
  consumer of CLIENT_ENV must go through here rather than re-deriving it, the
  same reason ENV_ALIASES lives once in client-runtime proxy_config.

  THE VOCABULARY IS CLOSED, and this is the second of two guards.

  values.schema.json carries the `enum` -- that is the primary gate and it
  gives the better error. This `fail` is the backstop: the enum is only checked
  where the packaged schema is read, and `helm template/install/upgrade
  --skip-schema-validation` skips it, as does a chart repackaged without the
  schema. This helper is the single chokepoint every consumer already goes
  through (see the paragraph above), so an unrecognized value that gets past
  the enum still cannot reach an image tag. Verified both ways in
  scripts/tests/chart-env-vocabulary.sh -- and it has to live there rather than
  in client/tests/: helm-unittest validates values against the packaged schema
  and reports a violation as a plugin-level ERROR, so `failedTemplate` cannot
  assert the enum, and it offers no flag to skip validation and reach this
  `fail`.

  WHY FAIL AT ALL, rather than pass the value through. Passing through was not
  a graceful degradation, it was a silent reconfiguration of the edge in four
  places at once -- three control-plane image tags pointing at tags no producer
  publishes, a missed `channelTags` lookup, missed per-environment gate
  defaults, and a dropped prod digest pin (the pin applies only where the env
  resolves to exactly "prod"). The only validator that existed was
  client-runtime jobs_manager.py's `sys.exit(1)` on "Unknown CLIENT_ENV", which
  lives INSIDE the container that cannot start, so it cannot help. Failing at
  `helm upgrade` is consistent with the chart's own conventions: it already
  fails on placeholder clientId, empty training CIDRs, non-alphanumeric service
  passwords, perDatasetPvcs without clusterScope, and a missing metrics API.
*/}}
{{/*
  The stored values that used to turn the tb_meta / tb_ingest service accounts
  off, one NOTES line each. The accounts are always on: `serviceDbAccounts` and
  `serviceDbAccountsByEnv` are retired, and an explicit false in either is
  ignored rather than refused, so an edge that stored one is migrated by its
  next upgrade (jobs-manager mints both accounts at boot) instead of failing
  it. NOTES.txt prints what this returns, so the operator learns which value
  no longer applies. Nil-safe: a release without the keys renders nothing.
*/}}
{{- define "tracebloc.ignoredServiceDbAccountsOff" -}}
{{- $v := default dict .Values -}}
{{- if and (kindIs "bool" $v.serviceDbAccounts) (not $v.serviceDbAccounts) }}
  - serviceDbAccounts = false
{{- end -}}
{{- range $env, $on := (default dict $v.serviceDbAccountsByEnv) -}}
{{- if and (kindIs "bool" $on) (not $on) }}
  - serviceDbAccountsByEnv.{{ $env }} = false
{{- end -}}
{{- end -}}
{{- end }}

{{/*
  Whether jobs-manager gives each ingestion Job its own backend token for THIS
  edge: a per-run, ingest-scoped, 24h token minted through the
  backend's POST /ingest-token/, instead of the edge's
  shared backend token. jobs-manager reads TRACEBLOC_INGEST_RUN_TOKEN; a 404
  from the endpoint falls back to the shared token, any other failure fails the
  submit with 502.

  Resolution, highest first:
    1. `ingestRunToken` -- an explicit operator override, true or false.
    2. `ingestRunTokenByEnv[<resolved CLIENT_ENV>]` -- the fleet default.
    3. When neither says: on, unless the pinned ingestor is labelled older than
       v0.8.70 (plain `--reuse-values` keeps the old chart's pin too).

  The token is BOUND to one ingestor, so the ingestor must read
  TRACEBLOC_INGESTOR_ID / BACKEND_TOKEN_SCHEME: data-ingestors v0.8.70 and
  later do, every chart pin included. An edge that pins an older ingestor with
  `images.ingestor.digest` sets `ingestRunToken: false`.

  The render never fails on a missing key. The result is always a string, "true" or empty,
  like every sibling gate; the template renders it as an explicit "true" /
  "false" so the edge's posture is visible on the pod.
*/}}
{{- define "tracebloc.ingestRunToken" -}}
{{- $on := "true" -}}
{{- $override := (default dict .Values).ingestRunToken -}}
{{- if not (kindIs "invalid" $override) -}}
{{- if not $override }}{{ $on = "" }}{{ end -}}
{{- else -}}
{{- $env := include "tracebloc.clientEnv" . -}}
{{- $entry := get (default dict .Values.ingestRunTokenByEnv) $env -}}
{{- if and (kindIs "bool" $entry) (not $entry) }}{{ $on = "" }}{{ end -}}
{{- if not (kindIs "bool" $entry) -}}
{{- $pinned := include "tracebloc.ingestorPinLabel" (dict "root" . "key" "version") -}}
{{- if and (regexMatch "^v?[0-9]+\\.[0-9]+\\.[0-9]+" $pinned) (semverCompare "<0.8.70" $pinned) }}{{ $on = "" }}{{ end -}}
{{- end -}}
{{- end -}}
{{- $on -}}
{{- end }}

{{/*
  Whether ingestion Jobs on THIS edge write one immutable ds_<uuid4 hex> table
  per run; jobs-manager forwards
  TRACEBLOC_PER_INGESTION_TABLES into every ingestion Job it spawns.

  Resolution, highest first:
    1. `perIngestionTables` -- an explicit operator override, true or false.
    2. `perIngestionTablesByEnv[<resolved CLIENT_ENV>]` -- the fleet default
       (each fleet turns on once its ingestor is shown to carry
       the whole D16 path on a dev edge).

  An ingestor before data-ingestors v0.8.16 reports the dataset's --name
  instead of its ds_ table under the flag, so `tb data delete` misses the
  table. Every chart pin is newer; an operator-set `images.ingestor.digest`
  must be too.

  NIL-SAFE BOTH WAYS: an edge upgraded with plain `--reuse-values` from a chart
  that predates these keys has neither, and the gate resolves off -- legacy
  label-named tables, the behaviour that edge already had. Returns "true" or
  empty.
*/}}
{{- define "tracebloc.perIngestionTables" -}}
{{- $on := "" -}}
{{- $override := (default dict .Values).perIngestionTables -}}
{{- if not (kindIs "invalid" $override) -}}
{{- if $override }}{{ $on = "true" }}{{ end -}}
{{- else -}}
{{- $env := include "tracebloc.clientEnv" . -}}
{{- $byEnv := default dict .Values.perIngestionTablesByEnv -}}
{{- if get $byEnv $env }}{{ $on = "true" }}{{ end -}}
{{- end -}}
{{- $on -}}
{{- end }}

{{/*
  Whether jobs-manager mints a throwaway MySQL account per experiment
  for THIS edge.

  Resolves identically to tracebloc.bootstrapDbReparent /
  tracebloc.rotateMysqlRoot -- operator override first, else the
  per-environment default -- and shares the CLIENT_ENV normalization
  so a documented alias like `staging` cannot silently miss its
  entry.

  WHY IT WAS THE ODD ONE OUT, AND WHY THAT MATTERED. Every other gate in this
  rollout resolved through a helper with a `…ByEnv` map; this one was read as a
  bare `.Values.perExperimentDbCreds` in five templates. So the flag that
  the LAST step of the edgeuser retirement is gated on was the one flag whose fleet posture the
  chart could not record. A fleet that had been taken to the per-experiment
  credential shape held that fact only in its stored release values, where a
  values-resetting upgrade drops it -- and dropping it puts the account mint
  back on edgeuser, the account the whole ticket exists to retire.
*/}}
{{- define "tracebloc.perExperimentDbCreds" -}}
{{- $override := (default dict .Values).perExperimentDbCreds -}}
{{- if not (kindIs "invalid" $override) -}}
{{- if $override }}true{{ end -}}
{{- else -}}
{{- $env := include "tracebloc.clientEnv" . -}}
{{- $byEnv := default dict .Values.perExperimentDbCredsByEnv -}}
{{- if get $byEnv $env }}true{{ end -}}
{{- end -}}
{{- end }}

{{/*
  Whether to re-parent the account-minting bootstrap off edgeuser onto MySQL
  root. Resolves identically to tracebloc.perExperimentDbCreds —
  operator override first, else the per-environment default — so the fleet's S3
  posture reads out of one place the same way, and the CLIENT_ENV normalization
  is shared. This is the LAST, edgeuser-retiring step. dev has run
  the whole ladder and its posture is verified, so a fresh dev install
  should come up retired rather than re-walk the flips by hand. Now baked ON for
  dev, stg and prod (all three fleets retired) -- but on the baked path it resolves
  on ONLY for a fresh or already-rotated edge (tracebloc.bakedRootRotationOn),
  exactly like rotateMysqlRoot, so a baked default re-parents a fresh install while
  leaving an existing un-rotated (blind) edge alone rather than hard-failing its
  render. It MUST move in lockstep with rotate: reparent derives DB_BOOTSTRAP_PASSWORD
  from the rotation, so gating both on the same helper keeps them
  consistent -- reparent=true with rotate=false has no password to fall back on and
  hard-fails the render. An explicit override is unchanged (the manual path).
*/}}
{{- define "tracebloc.bootstrapDbReparent" -}}
{{- $override := (default dict .Values).bootstrapDbReparent -}}
{{- if not (kindIs "invalid" $override) -}}
{{- if $override }}true{{ end -}}
{{- else -}}
{{- $env := include "tracebloc.clientEnv" . -}}
{{- $byEnv := default dict .Values.bootstrapDbReparentByEnv -}}
{{- /* Baked reparent follows rotate's RESOLVED value, not bakedRootRotationOn
       directly: reparent derives DB_BOOTSTRAP_PASSWORD from the rotation, so it must be on iff rotate is on. Gating on
       bakedRootRotationOn alone left reparent baked-on when an operator explicitly
       set rotateMysqlRoot=false on an already-rotated edge (Secret still holds
       MYSQL_ROOT_PASSWORD), and reparent then hard-failed the render with no
       password to derive -- caught by the fleet auto-upgrade e2e's rotation-off
       restore. Following the resolved rotate value keeps them in lockstep in every
       case: fresh->on, blind/un-rotated->off, and explicit rotate-off->off. */ -}}
{{- if and (get $byEnv $env) (include "tracebloc.rotateMysqlRoot" .) }}true{{ end -}}
{{- end -}}
{{- end }}

{{/*
  Whether to narrow edgeuser to USAGE only at jobs-manager startup. Resolves identically to its siblings -- operator override
  first, else the per-environment default -- sharing the CLIENT_ENV normalization.

  WHAT IT IS FOR. mysql-client-initdb/10-edgeuser-bridge-grants.sql re-grants
  edgeuser its broad privileges at every FRESH datadir init and cannot branch on a
  runtime flag: it is COPYd into a digest-frozen image and the mysql entrypoint
  runs it before jobs-manager exists. So a fleet that completed the whole
  retirement can be handed a root-equivalent edgeuser again by a reinstall, with
  nothing to notice it by. With this on, jobs-manager REVOKEs it back to USAGE on
  every boot -- so the retired posture is self-sustaining rather than a property
  of the last person who ran a REVOKE by hand.

  It REVOKES; it never DROPs. The account keeps existing with USAGE only, which is
  reversible from the S0 SHOW GRANTS snapshot. DROP USER stays an operator step.

  BAKED ON FOR dev, stg AND prod, and the pairing below is enforced
  rather than documented: this is the last step of the last stage, so it is only
  legal where every predecessor gate is already on -- which every fleet now is
  (the consumer migration off edgeuser is verified live on stg and prod),
  so all three carry it as a default. The conditional below still declines the
  default on any edge whose posture is incomplete, so a single-gate override does
  not hard-fail the render.
*/}}
{{- define "tracebloc.narrowEdgeuser" -}}
{{- $override := (default dict .Values).narrowEdgeuser -}}
{{- if not (kindIs "invalid" $override) -}}
{{- /*
    EXPLICIT REQUEST: honoured as given, and refused LOUDLY by
    tracebloc.assertNarrowEdgeuserIsSafe if the posture cannot carry it. An
    operator who typed this flag gets an answer, never a silent no-op.
  */ -}}
{{- if $override }}true{{ end -}}
{{- else -}}
{{- /*
    BAKED DEFAULT: tracks the posture instead of asserting over it.
    A default says "a retired fleet narrows", and narrowing is a CONSEQUENCE of
    being retired, not an independent choice. So the default is conditional on
    the two predecessors, and an operator who steps back from the posture on one
    edge -- `perExperimentDbCreds=false` while debugging, say -- simply stops
    narrowing. They do not have to discover a second flag they never set.
    A flat `true` here made every single-gate override on a baked environment a
    HARD RENDER FAILURE (found by baking dev: it broke 5 chart tests and the
    gate-byenv-resolution guard, which renders each gate OFF by design).
    Silence is the safe direction here and only here: NOT narrowing leaves
    edgeuser's grants intact and breaks nothing, while narrowing too early
    degrades the heartbeat silently. The dangerous direction is still refused.
  */ -}}
{{- $env := include "tracebloc.clientEnv" . -}}
{{- $byEnv := default dict .Values.narrowEdgeuserByEnv -}}
{{- if get $byEnv $env -}}
{{-   if and (include "tracebloc.bootstrapDbReparent" .) (include "tracebloc.perExperimentDbCreds" .) -}}
true
{{-   end -}}
{{- end -}}
{{- end -}}
{{- end }}

{{/*
  Refuse a narrowing that this fleet cannot survive, AT RENDER TIME.

  jobs-manager refuses the same combinations at startup with a RuntimeError, and
  that refusal is the real safety net. This one exists because the render happens
  BEFORE the Deployment is patched: an operator who mis-pairs the gates gets
  `helm upgrade` refusing, rather than a CrashLooping jobs-manager on a fleet
  whose previous pod has already been terminated.

  Each condition is a way narrowing would break a consumer still authenticating
  as edgeuser -- and because the heartbeat's information_schema enumeration is
  privilege-filtered, over-revoking does not error, it silently stops returning
  datasets. That is why "the operator asked for it" is not sufficient.
*/}}
{{- define "tracebloc.assertNarrowEdgeuserIsSafe" -}}
{{- /*
    Asserts over the RESOLVED value, deliberately, and that is the whole reason it
    still exists. tracebloc.narrowEdgeuser already declines when a BAKED default
    meets an incomplete posture, so in practice this fires only for an explicit
    `.Values.narrowEdgeuser: true` -- which makes it look redundant, and a mutation
    confirmed no test can tell the two apart today.
    It is kept resolved-value-scoped anyway: scoping it to the explicit override
    would mean that if the resolver were ever made unconditional again, a baked
    default with a broken posture would render NARROW_EDGEUSER=1 with NOTHING
    checking it -- the dangerous case, silently. One mechanism guarding the other
    beats two mechanisms where the second can disable the first.
  */ -}}
{{- if (include "tracebloc.narrowEdgeuser" .) -}}
{{-   $missing := list -}}
{{-   if not (include "tracebloc.bootstrapDbReparent" .) -}}
{{-     $missing = append $missing "bootstrapDbReparent is off, so the account-minting bootstrap still authenticates AS edgeuser -- the REVOKE would strip the privileges of the connection issuing it, mid-flight" -}}
{{-   end -}}
{{-   if not (include "tracebloc.perExperimentDbCreds" .) -}}
{{-     $missing = append $missing "perExperimentDbCreds is off, so training pods still receive the shared edgeuser credential" -}}
{{-   end -}}
{{-   if $missing -}}
{{-     fail (printf "narrowEdgeuser is on but this fleet is not ready to narrow edgeuser. Blocking reasons: %s. Narrowing now would break a live consumer, and because the heartbeat's information_schema enumeration is privilege-filtered it would degrade SILENTLY rather than error -- datasets would simply stop being listed. Complete the posture first (perExperimentDbCreds, then bootstrapDbReparent, verified per fleet with docs/migration-tools/edgeuser-drop-readiness.sh), or leave narrowEdgeuser off." (join "; " $missing)) -}}
{{-   end -}}
{{- end -}}
{{- end }}

{{/*
  Whether to DROP edgeuser entirely at jobs-manager boot -- the
  step that was left as a deliberate operator action, made automatic for edges
  we cannot reach. Resolves like tracebloc.narrowEdgeuser (operator override first,
  else the per-env default), but the BAKED default is additionally conditional on
  narrowEdgeuser ALREADY resolving on: a fleet is only dropped once it is narrowed
  (edgeuser USAGE-only and unused), so DROP is the step past the risky one, staged
  behind narrowing per fleet. An explicit `.Values.dropEdgeuser: true` is honoured
  as given and guarded by tracebloc.assertDropEdgeuserIsSafe, exactly as narrowing's
  override is.
*/}}
{{- define "tracebloc.dropEdgeuser" -}}
{{- $override := (default dict .Values).dropEdgeuser -}}
{{- if not (kindIs "invalid" $override) -}}
{{- if $override }}true{{ end -}}
{{- else -}}
{{- $env := include "tracebloc.clientEnv" . -}}
{{- $byEnv := default dict .Values.dropEdgeuserByEnv -}}
{{- if get $byEnv $env -}}
{{-   if (include "tracebloc.narrowEdgeuser" .) -}}
true
{{-   end -}}
{{- end -}}
{{- end -}}
{{- end }}

{{/*
  Refuse a DROP this fleet cannot survive, AT RENDER TIME. Mirrors
  tracebloc.assertNarrowEdgeuserIsSafe: jobs-manager refuses the same combinations
  at startup, but the render happens before the Deployment is patched, so an
  operator who forces `dropEdgeuser: true` on an unready posture gets a refused
  `helm upgrade` rather than a CrashLoop. The baked default cannot reach here with
  an incomplete posture (it requires narrowEdgeuser, which requires both
  predecessors), so like its narrow sibling this fires in practice only for an
  explicit override -- kept resolved-value-scoped for the same reason.
*/}}
{{- define "tracebloc.assertDropEdgeuserIsSafe" -}}
{{- if (include "tracebloc.dropEdgeuser" .) -}}
{{-   $missing := list -}}
{{-   if not (include "tracebloc.narrowEdgeuser" .) -}}
{{-     $missing = append $missing "narrowEdgeuser is off, so edgeuser has not been REVOKEd to USAGE-only -- a DROP must follow a soaked narrow, never precede it (the baked default already stages behind narrow; this is the guard for an explicit dropEdgeuser override)" -}}
{{-   end -}}
{{-   if not (include "tracebloc.bootstrapDbReparent" .) -}}
{{-     $missing = append $missing "bootstrapDbReparent is off, so the account-minting bootstrap still authenticates AS edgeuser -- dropping it would strip the identity issuing the mint" -}}
{{-   end -}}
{{-   if not (include "tracebloc.perExperimentDbCreds" .) -}}
{{-     $missing = append $missing "perExperimentDbCreds is off, so training pods still receive the shared edgeuser credential" -}}
{{-   end -}}
{{-   if $missing -}}
{{-     fail (printf "dropEdgeuser is on but this fleet is not ready to retire edgeuser. Blocking reasons: %s. Dropping now would break a live consumer still authenticating as edgeuser, and because the heartbeat's information_schema enumeration is privilege-filtered it would degrade SILENTLY rather than error. Complete the posture first (perExperimentDbCreds, then bootstrapDbReparent), narrow it, then drop. A DROP is NOT reversible from the S0 snapshot." (join "; " $missing)) -}}
{{-   end -}}
{{- end -}}
{{- end }}

{{/*
  Whether a BAKED-DEFAULT rotateMysqlRoot / bootstrapDbReparent may resolve ON for
  THIS render without wedging an existing un-rotated edge, including one that predates the
  marker. Consulted ONLY on the
  baked-default path -- an explicit operator override bypasses this and keeps the
  fail-closed guard (the deliberate manual-rotation path for our own
  accessible existing clusters).

  The cases:
    - ALREADY born rotated -- the marker ConfigMap (tracebloc.mysqlRootRotatedMarker)
      is present -> ON. This is the case the PVC alone could not see, and getting it
      wrong is a ONE-WAY DOOR: a fresh stg/prod install
      born-rotates and mints root into the Secret, but the chart also CREATES the
      mysql-pvc on that first install (resource-policy: keep), so a PVC-only freshness
      test flips OFF on the very next auto-upgrade -- rotate/reparent both resolve off,
      secrets.yaml stops emitting MYSQL_ROOT_PASSWORD/DB_BOOTSTRAP_PASSWORD, root's
      generated password is lost and jobs-manager reverts to minting as edgeuser (the
      posture this PR retires). The marker is written iff rotation resolved on (see
      mysql-root-rotated-marker.yaml), under a CONSTANT name so this lookup is
      rename-safe.
    - ALREADY rotated BEFORE the marker shipped -- the live Secret
      carries a baked MYSQL_ROOT_PASSWORD, minted under the EARLIER
      serviceDbAccountsByEnv / rotateMysqlRootByEnv bake, but no marker was ever laid
      down: that mechanism post-dates the rotation, so those edges never got one.
      -> ON. The marker `lookup` is blind to them; without this case the marker/PVC/
      cluster arms all read "not rotated" on their next auto-upgrade and trip the same
      one-way door described above -- a SILENT loss of root on fleets that were
      already rotated. The live Secret's MYSQL_ROOT_PASSWORD key is the only signal
      that separates such an edge from an existing un-rotated one, so it is read here
      (see the refusal in the define for why that Secret lookup is rename-safe). The key lives in `mysql-credentials`; it is read from there,
      or from the release Secret when that does not exist yet (the first upgrade onto
      the split), as one WHOLE object exactly as secrets.yaml's `$dbSource` -- so a
      root key removed from `mysql-credentials` is not resurrected from the stale
      copy an older chart left in the release Secret. This
      render also resolves rotation on, so it lays the marker down -- backfilling it,
      after which every later render resolves via the rename-safe marker arm instead.
    - NEW / fresh datadir on a live cluster (no marker yet, no mysql-pvc, no baked
      root, kube-system visible) -> ON. The tier-3 mint in secrets.yaml generates root
      into the Secret, the edge is born rotated, and this same render lays down the
      marker so every later render stays on.
    - EXISTING datadir (mysql-pvc present, no marker, no baked root in the Secret), OR
      a BLIND / cluster-less render that cannot prove the datadir fresh -> OFF. Fall
      back to the edge's existing password (the image-baked literal); no mint, no wedge.
      EXCEPT with selfRotateMysqlRoot on and the cluster visible -> ON:
      mysqld applies the minted password itself at its next start, so the existing
      datadir is rotated rather than wedged.

  An accessible existing edge we DO want rotated carries an explicit
  `rotateMysqlRoot=true` override (the manual-rotation path -- how dev and edge 713
  hold it), which bypasses this helper entirely, so its rotated posture is preserved
  by the override, not re-derived here.

  A tier-1 `mysqlRootPassword` PIN also resolves ON: it is an explicit operator
  assertion of root's password (deterministic, no tier-3 mint), so it is the
  cluster-less/blind way to opt a fleet into rotation and it keeps this decidable
  under `helm template` / helm-unittest (the existing escape hatch).
*/}}
{{- define "tracebloc.bakedRootRotationOn" -}}
{{- if .Values.mysqlRootPassword -}}
true
{{- else -}}
{{- $marker := (lookup "v1" "ConfigMap" .Release.Namespace (include "tracebloc.mysqlRootRotatedMarker" .)) -}}
{{- $pvc := (lookup "v1" "PersistentVolumeClaim" .Release.Namespace (include "tracebloc.mysqlPvc" .)) -}}
{{- $clusterVisible := (lookup "v1" "Namespace" "" "kube-system") -}}
{{- $secret := (lookup "v1" "Secret" .Release.Namespace (include "tracebloc.secretName" .)) -}}
{{- $dbSecret := (lookup "v1" "Secret" .Release.Namespace (include "tracebloc.mysqlCredentialsSecret" .)) -}}
{{- /* The MySQL passwords' source, as ONE object: secrets.yaml's `$dbSource`. */ -}}
{{- $dbSource := $secret -}}
{{- if $dbSecret -}}
{{-   $dbSource = $dbSecret -}}
{{- end -}}
{{- /*
    The datadir's presence, live OR declared. `mysqlDatadirExists` is the same
    values-level surrogate secrets.yaml's root-mint guard uses: it
    OR-s the live PVC `lookup` so this arm is provable under `helm template` /
    helm-unittest and also covers a LIVE render whose PVC `lookup` cannot see the
    datadir (a not-yet-bound or renamed claim the operator knows exists).
*/ -}}
{{- $datadirPresent := (or $pvc .Values.mysqlDatadirExists) -}}
{{- if and $marker (not .Values.mysqlRootRotationAcknowledged) -}}
{{- /*
    BORN-ROTATED, looked up FIRST. The marker is
    written under a CONSTANT name and kept across a helm uninstall
    (resource-policy: keep), so it is the rename-safe "already rotated" signal.
    Consulting it BEFORE the datadir/Secret refusal below means a reinstall over a
    kept datadir whose marker survived resolves ON from the marker and never trips
    the refusal on the Secret that the uninstall deleted.

    GATED ON `mysqlRootRotationAcknowledged`. This marker
    (resource-policy: keep) can OUTLIVE the rotation it recorded: an old,
    pre-rotation Secret restored over a datadir whose marker survived leaves the
    marker present but the Secret without MYSQL_ROOT_PASSWORD. Treating the marker as
    absolute there armed rotation the ack could not clear, and secrets.yaml then
    minted a root password the live database never accepted (1045). With the ack SET
    the marker no longer forces ON: control falls through to the Secret-evidence arms
    below, which keep a still-provably-rotated edge ON (its baked Secret) but resolve
    OFF when the marker's rotation is no longer backed by the Secret -- leaving that
    edge image-baked, the ack's documented meaning. UNSET, the marker still wins (the
    safe born-rotated default), so the existing behaviour is unchanged.

    This is NOT the deleted-Secret reinstall guard: secrets.yaml's credential-
    collision refusal already owns a LIVE render with mysql-pvc
    present and the Secret GONE (copy it back to the name this render wants, or delete
    the datadir), independently of this ack. And the ack makes the SURVIVING marker
    yield WITHOUT deleting it, so an image-baked edge is durable only while the ack
    stays set unless the operator also deletes the leftover marker AND clears the ack
    afterwards (it does not self-expire and replays through --reset-then-reuse-values;
    values.yaml documents both, and why a left-set ack stops the marker backstopping
    a later root-key loss).
*/ -}}
true
{{- else -}}
{{- /*
    RENAME-SAFE BY REFUSAL, not by avoidance. The Secret's name
    follows fullnameOverride, so a rename moves it and a bare `lookup` would MISS
    and silently read "not rotated" -- exactly the reason the born-rotated signal
    was first recorded in a constant-named marker instead of the Secret. With no
    marker (a pre-marker rotated edge, or a genuinely un-rotated one) the Secret is
    the only signal left; it is read WITH the refusal that turns that silent miss
    into a loud fail. If the datadir is present but no Secret resolves under the
    current name, that is a rename, or a reinstall over a kept datadir whose
    uninstall deleted the Secret. The root key's home is the
    kept, constant-named `mysql-credentials`, so the refusal needs BOTH Secrets
    missing: with that one present the state is readable and nothing is refused --
    which is what makes a reinstall over a kept datadir just work. GATED ON
    `mysqlRootRotationAcknowledged`: that
    flag clears ALL of the guard's refuse arms (values.yaml -- the same three in
    secrets.yaml's mint), this one included, so an operator reinstalling over a kept
    datadir of an UN-ROTATED edge (no marker, Secret gone) can acknowledge and
    proceed on the image-baked password instead of being wedged.
    This is also what scripts/tests/fullname-override-completeness.sh
    requires of any Secret lookup keyed on the override-following name. Inert on
    every legitimate render: a fresh install has no datadir, an ordinary upgrade has
    the Secret, and a cluster-less render (helm template / helm-unittest / GitOps)
    has neither the PVC nor the Secret, so none of them fail here.
*/ -}}
{{- if and $datadirPresent (not $dbSecret) (not $secret) (not .Values.mysqlRootRotationAcknowledged) -}}
{{-   fail (printf "release %q in namespace %q has MySQL data (PersistentVolumeClaim %q) but neither a Secret named %q (the MySQL passwords' own Secret, kept across helm uninstall) nor one named %q (the release Secret this render resolves to), and no born-rotated marker. bakedRootRotationOn cannot read root's rotation state from a Secret that is not there, and treating the miss as \"not rotated\" would drop MYSQL_ROOT_PASSWORD and revert jobs-manager to the root-equivalent edgeuser this epic retires. TWO CAUSES look like this. (1) A RENAME (fullnameOverride changed on a live release) of a release that never ran a chart with %q: the Secret still exists under the OLD name -- copy it to the name this render wants, then re-run (secrets.yaml prints the exact kubectl/jq command), or put fullnameOverride back to the value this release was last rendered with. (2) A REINSTALL over a kept datadir whose uninstall DELETED both (docs/MIGRATIONS.md): restore them from a backup if you took one. Otherwise a born-rotated edge keeps its marker across the uninstall and this render resolves rotated from it; an un-rotated edge has no marker, so set mysqlRootRotationAcknowledged=true to proceed on the image-baked password -- the ack clears this arm the same way it clears the secrets.yaml mint arms. See docs/MIGRATIONS.md." .Release.Name .Release.Namespace (include "tracebloc.mysqlPvc" .) (include "tracebloc.mysqlCredentialsSecret" .) (include "tracebloc.secretName" .) (include "tracebloc.mysqlCredentialsSecret" .)) -}}
{{- end -}}
{{- /*
    PRE-MARKER ROTATED: the live Secret already carries a baked
    MYSQL_ROOT_PASSWORD, minted under the EARLIER serviceDbAccountsByEnv /
    rotateMysqlRootByEnv bake, but no marker was ever laid down -- that mechanism
    post-dates the rotation. Same `and $secret $secret.data (hasKey ...)` shape as
    secrets.yaml's tier-2 reads, so an empty offline lookup is nil-safe.
*/ -}}
{{- $bakedRoot := (and $dbSource $dbSource.data (hasKey $dbSource.data "MYSQL_ROOT_PASSWORD")) -}}
{{- if $bakedRoot -}}
true
{{- else if and $clusterVisible (not $datadirPresent) -}}
true
{{- else if and $clusterVisible $datadirPresent (include "tracebloc.selfRotateMysqlRootGate" .) -}}
{{- /*
    EXISTING UN-ROTATED, SELF-ROTATING. The one case above that
    resolves OFF does so because nothing could make the live database accept a
    freshly minted root password. With selfRotateMysqlRoot on, mysqld does it
    itself: the init file (tracebloc.selfRotateMysqlRoot) hands it the minted
    value at its next start, which needs no authentication and so never
    needs the old password. So this edge rotates like a fresh one. Still
    requires a VISIBLE cluster: the mint below it is only safe where tier 2 can
    preserve the value on the next render.
*/ -}}
true
{{- end -}}
{{- end -}}
{{- end -}}
{{- end }}

{{/*
  Whether the chart manages the mysql-client root password from a generated
  Secret instead of the image's baked default (Phase
  0). Operator override first (unchanged -- the manual-rotation path, still guarded
  by the fail-closed refusal); else the per-environment default, AND ONLY on a fresh or
  already-rotated edge (tracebloc.bakedRootRotationOn). Baked TRUE for dev, stg and
  prod now that all three fleets are retired -- but the datadir gate means a baked
  default born-rotates a fresh install while leaving an existing un-rotated (blind)
  edge on its current password rather than wedging its render. An existing edge we
  can reach is rotated by the explicit override + the one-time `ALTER USER 'root'`.
*/}}
{{- define "tracebloc.rotateMysqlRoot" -}}
{{- $override := (default dict .Values).rotateMysqlRoot -}}
{{- if not (kindIs "invalid" $override) -}}
{{- if $override }}true{{ end -}}
{{- else -}}
{{- $env := include "tracebloc.clientEnv" . -}}
{{- $byEnv := default dict .Values.rotateMysqlRootByEnv -}}
{{- if and (get $byEnv $env) (include "tracebloc.bakedRootRotationOn" .) }}true{{ end -}}
{{- end -}}
{{- end }}

{{/*
  The selfRotateMysqlRoot GATE as set (Part B): operator override
  first, else the per-environment default, like its siblings. Consulted directly
  only by tracebloc.bakedRootRotationOn, which cannot ask
  tracebloc.selfRotateMysqlRoot (that one includes rotateMysqlRoot, which
  includes bakedRootRotationOn). Every template asks tracebloc.selfRotateMysqlRoot.

  WHY. An existing datadir keeps the root password it was initialised with, and
  on an edge that predates rotation that is the image's default root password.
  The manual fix (docs/migration-tools/rotate-mysql-root.md) needs cluster
  access, which we do not have on customer edges, and jobs-manager cannot do it
  either: on such an edge it has no root credential at all.
  mysqld can, through init_file, which runs at startup without authentication.

  True for dev, stg and prod: the rollout flipped one environment at a time,
  prod last.
*/}}
{{- define "tracebloc.selfRotateMysqlRootGate" -}}
{{- $override := (default dict .Values).selfRotateMysqlRoot -}}
{{- if not (kindIs "invalid" $override) -}}
{{- if $override }}true{{ end -}}
{{- else -}}
{{- $env := include "tracebloc.clientEnv" . -}}
{{- $byEnv := default dict .Values.selfRotateMysqlRootByEnv -}}
{{- if get $byEnv $env }}true{{ end -}}
{{- end -}}
{{- end }}

{{/*
  Whether self-rotation is IN EFFECT for this render: the gate on
  AND rotation resolved on, so there is a chart-owned root password for mysqld
  to apply. This is what templates read, never the raw gate.
  The ONE condition every piece is rendered on -- the init container, emptyDir and
  MYSQL_HOME env in mysql-deployment.yaml, and the alphanumeric / bootstrap-pin
  refusals in secrets.yaml -- so they cannot disagree. The init container reads
  root's password from mysql-credentials, the one source every other root reader
  uses; the chart renders no second copy of it.

  It is safe to render on ANY edge because the init container decides at
  runtime, not at render time. Rehearsed on MySQL 5.7.41 and 8.4.11:
    - init_file on a FRESH datadir breaks the image entrypoint's initialisation
      (its temporary server runs init_file too, changes root@localhost, and the
      entrypoint then fails to log in). So the init container writes nothing
      unless /var/lib/mysql/mysql exists -- the entrypoint's own test.
    - an init_file that is missing or unreadable ABORTS mysqld. So the option
      that names it is never in a ConfigMap, which a running pod picks up live:
      the init container writes it, beside the SQL, into a memory emptyDir that
      mysqld reads as $MYSQL_HOME/my.cnf, a server-only option file it skips
      silently when absent. Both files exist together or not at all.
    - a failing statement inside init_file is logged and skipped; the server
      starts and runs the statements after it.
*/}}
{{- define "tracebloc.selfRotateMysqlRoot" -}}
{{- if and (include "tracebloc.selfRotateMysqlRootGate" .) (include "tracebloc.rotateMysqlRoot" .) }}true{{ end -}}
{{- end }}

{{/*
  Refusals for the root self-rotation, called from secrets.yaml with
  the root password that render resolved: dict "root" <top context> "password"
  <MYSQL_ROOT_PASSWORD>. A helper rather than inline because they render nothing:
  an inline read of tracebloc.selfRotateMysqlRoot whose only effect is a refusal
  is a call site gate-byenv-resolution.sh cannot see react.
  The password itself reaches mysqld from mysql-credentials through the
  mysql-root-init init container, which re-checks the alphanumeric rule at
  runtime for a value written there by hand.
*/}}
{{- define "tracebloc.assertSelfRotateMysqlRootIsSafe" -}}
{{- $root := .root -}}
{{- if (include "tracebloc.selfRotateMysqlRoot" $root) -}}
{{-   if not (regexMatch "^[A-Za-z0-9]+$" .password) -}}
{{-     fail "selfRotateMysqlRoot is on, but the MYSQL_ROOT_PASSWORD this release already holds is not alphanumeric ([A-Za-z0-9]+). mysqld would run it inside `ALTER USER ... IDENTIFIED BY '...'` at every start, so a quote or other SQL metacharacter would break the statement. Pin mysqlRootPassword to an alphanumeric value, or set selfRotateMysqlRoot=false for this edge." -}}
{{-   end -}}
{{-   if and $root.Values.bootstrapDbPassword (ne $root.Values.bootstrapDbPassword .password) -}}
{{-     fail "selfRotateMysqlRoot is on, so mysqld sets root to MYSQL_ROOT_PASSWORD at every start, but bootstrapDbPassword pins a DIFFERENT value. jobs-manager logs in as root with bootstrapDbPassword, so it would be locked out (1045) on every start. Unset bootstrapDbPassword: with rotation on it is derived from root's password." -}}
{{-   end -}}
{{- end -}}
{{- end }}

{{/*
  Whether jobs-manager's account-minting bootstrap logs in as the dedicated
  tb_bootstrap account rather than root. Operator override first, else the
  per-environment default, like its siblings; the baked default declines
  without bootstrapDbReparent and selfRotateMysqlRoot, an explicit override is
  refused without them (tracebloc.assertBootstrapAccountIsSafe).

  ONLY ON AN ENGINE THE CHART KNOWS IS 8.x, override or not. On 8.x root holds
  SYSTEM_USER and tb_bootstrap does not, which is what keeps it off root; on 5.7
  CREATE USER alone can alter root. An engine tracebloc.mysqlEngineMajor cannot
  tell ("unknown", a custom pin) resolves off: the edge keeps its root bootstrap,
  which is what it runs today, and the render does not refuse.
*/}}
{{- define "tracebloc.bootstrapAccount" -}}
{{- if has (include "tracebloc.mysqlEngineMajor" .) (list "8.4" "8.0") -}}
{{- $override := (default dict .Values).bootstrapAccount -}}
{{- if not (kindIs "invalid" $override) -}}
{{- if $override }}true{{ end -}}
{{- else -}}
{{- $env := include "tracebloc.clientEnv" . -}}
{{- $byEnv := default dict .Values.bootstrapAccountByEnv -}}
{{- if and (get $byEnv $env) (include "tracebloc.bootstrapDbReparent" .) (include "tracebloc.selfRotateMysqlRoot" .) }}true{{ end -}}
{{- end -}}
{{- end -}}
{{- end }}

{{/*
  Refuse a dedicated bootstrap account this release cannot create, AT RENDER
  TIME. mysqld creates tb_bootstrap through the init_file selfRotateMysqlRoot
  writes, and jobs-manager's bootstrap env exists only with
  bootstrapDbReparent; without either, jobs-manager would log in as an account
  that was never created and fail 1045 on every start.
*/}}
{{- define "tracebloc.assertBootstrapAccountIsSafe" -}}
{{- if (include "tracebloc.bootstrapAccount" .) -}}
{{-   $missing := list -}}
{{-   if not (include "tracebloc.bootstrapDbReparent" .) -}}
{{-     $missing = append $missing "bootstrapDbReparent is off, so jobs-manager has no bootstrap login to move" -}}
{{-   end -}}
{{-   if not (include "tracebloc.rotateMysqlRoot" .) -}}
{{-     $missing = append $missing "rotateMysqlRoot is off, so the chart does not own root's password" -}}
{{-   end -}}
{{-   if not (include "tracebloc.selfRotateMysqlRoot" .) -}}
{{-     $missing = append $missing "selfRotateMysqlRoot is off, so mysqld runs no init_file to create tb_bootstrap" -}}
{{-   end -}}
{{-   if $missing -}}
{{-     fail (printf "bootstrapAccount is on, but this release cannot create the tb_bootstrap account jobs-manager would log in as. Blocking reasons: %s. Turn those on first, or leave bootstrapAccount unset." (join "; " $missing)) -}}
{{-   end -}}
{{- end -}}
{{- end }}

{{/*
  The rotateMysqlRoot mint's existing-datadir refusal, called from
  secrets.yaml only when an existing datadir is known: dict "root" <top context>
  "pvc" <the datadir PVC's name>. Self-rotation lifts it, because mysqld then
  applies the minted value at its next start. A helper for the
  same reason as tracebloc.assertSelfRotateMysqlRootIsSafe.
*/}}
{{- define "tracebloc.assertRootMintOnExistingDatadirIsSafe" -}}
{{- if not (include "tracebloc.selfRotateMysqlRoot" .root) -}}
{{-   fail (printf "rotateMysqlRoot is on for this fleet, but its MySQL datadir already exists (PersistentVolumeClaim %q in namespace %q) and predates the rotation, so root still holds its install-time password. Rendering now would mint a NEW random root password into the Secret that the live database was never told about; because the mysql entrypoint reads MYSQL_ROOT_PASSWORD only at FRESH datadir init, root would then authenticate with neither value and the fleet would lose MySQL auth (helm reports success, jobs-manager CrashLoops on `1045 Access denied for user 'root'`, the upgrade times out on `Deployment not ready`). Enabling the rotation on an existing datadir REQUIRES the one-time, manual `ALTER USER 'root'` migration in docs/migration-tools/rotate-mysql-root.md -- the chart cannot run it (it would have to authenticate as root with the CURRENT password). Follow that runbook: it has you set `mysqlRootRotationAcknowledged=true` to acknowledge the manual step and let this render through. Or, from chart 1.9.205, set `selfRotateMysqlRoot=true` and mysqld runs that ALTER USER itself at its next start, with no manual step and no acknowledgement. A FRESH install needs none of this -- with no datadir yet, root is initialised with the generated value and is born rotated. (A leftover EMPTY datadir -- a first install that failed before MySQL ever initialised, whose PVC persists under resource-policy: keep -- is the same fresh case wearing a PVC: there is no live password to migrate, so set mysqlRootRotationAcknowledged=true and the next init is born rotated; the ALTER USER step then has nothing to run against and is skipped.)" .pvc .root.Release.Namespace) -}}
{{- end -}}
{{- end }}

{{/*
  Settings naming: TRACEBLOC_ENV is the canonical name for this
  var, CLIENT_ENV the legacy one. Read alias-first -- a non-empty
  env.TRACEBLOC_ENV wins, else a non-empty env.CLIENT_ENV, else "prod" -- so a
  customer values file that still says CLIENT_ENV keeps rendering unchanged.
  A BLANK value on either name is "unset", same as before this alias existed
  (env.CLIENT_ENV="" has always meant prod, per the schema's own closed enum
  and chart-env-vocabulary.sh; TRACEBLOC_ENV="" gets the identical treatment,
  not the stricter "present-but-blank fails validation" some other
  readers use, because that would change an existing, tested contract).
  remove_by: 2027-06-30, after which only TRACEBLOC_ENV is read.
*/}}
{{- define "tracebloc.clientEnv" -}}
{{- $envVals := default dict .Values.env -}}
{{- $source := "TRACEBLOC_ENV (defaulted)" -}}
{{- if $envVals.TRACEBLOC_ENV -}}
{{- $source = "TRACEBLOC_ENV" -}}
{{- else if $envVals.CLIENT_ENV -}}
{{- $source = "CLIENT_ENV" -}}
{{- end -}}
{{- $raw := $envVals.TRACEBLOC_ENV | default $envVals.CLIENT_ENV | default "prod" -}}
{{- if has (lower $raw) (list "dev" "development") -}}
{{- fail (printf "env.%s: %q: the dev environment was retired; use staging (env.TRACEBLOC_ENV=stg)." $source $raw) -}}
{{- end -}}
{{- $aliases := dict "staging" "stg" "production" "prod" -}}
{{- $resolved := $raw -}}
{{- if hasKey $aliases $raw -}}
{{- $resolved = get $aliases $raw -}}
{{- end -}}
{{- if not (has $resolved (list "stg" "prod")) -}}
{{- fail (printf "env.%s: %q is not a recognized environment. Accepted: stg, prod (canonical) or staging, production (aliases); empty/unset means prod. This value is the tag for the jobs-manager, pods-monitor and resource-monitor images, and it keys images.ingestor.channelTags, the per-environment gate defaults and the prod digest pin -- an unrecognized value would pull unpublished tags, miss every one of those lookups and silently drop the pin. Note stg is abbreviated: only the four listed spellings resolve." $source $raw) -}}
{{- end -}}
{{- $resolved -}}
{{- end }}

{{/*
  Effective floating tag for spawned ingestion Jobs.

  Precedence, mirroring tracebloc.ingestorDigest:
    1. `images.ingestor.tag`          explicit override, any environment
    2. `images.ingestor.channelTags[CLIENT_ENV]`   per-environment channel
    3. `$fallbacks[CLIENT_ENV]`       last-resort literals, so a release that
                                      predates these keys still renders under
                                      `--reuse-values`

  Only consulted when no digest applies: jobs-manager builds `repo@digest`
  when tracebloc.ingestorDigest is non-empty, and `repo:tag` otherwise
  (client-runtime submit_ingestion_run._build_image_reference).

  dev/stg resolve to the UNSIGNED internal channels. Prod is a semver float,
  not a `:prod` tag — none is published.

  WHY THE FALLBACK IS KEYED ON THE ENVIRONMENT, not a single literal.

  A single literal for every environment would make a dev or staging edge
  whose `channelTags` are absent — the `--reuse-values` replay this branch
  exists for — spawn the PROD line. That inverts the entire point of the
  channel scheme: dev/stg channels exist so an ingestor change can be
  validated on a real edge without a prod release, and an edge silently
  validating prod's image reports on the wrong artifact.

  KEEP THE `prod` ENTRY IN SYNC with values.yaml `channelTags.prod`. It is a
  second copy of the same float and there is no way to read the first from
  here: `--reuse-values` (unlike `--reset-then-reuse-values`) does not adopt
  new chart defaults, so a values lookup would be nil on exactly the releases
  this branch serves. ingestor_channel_tag_test.yaml pins both, so a bump that
  touches only one fails CI rather than drifting.
*/}}
{{- define "tracebloc.ingestorTag" -}}
{{- $ing := default dict (index (default dict .Values.images) "ingestor") -}}
{{- $explicit := $ing.tag | default "" -}}
{{- if $explicit -}}
{{- $explicit -}}
{{- else -}}
{{- $clientEnv := include "tracebloc.clientEnv" . -}}
{{- $channels := default dict $ing.channelTags -}}
{{- $channel := get $channels $clientEnv | default "" -}}
{{- if $channel -}}
{{- $channel -}}
{{- else -}}
{{- $fallbacks := dict "stg" "stg" "prod" "0.13" -}}
{{- get $fallbacks $clientEnv | default "0.13" -}}
{{- end -}}
{{- end -}}
{{- end }}

{{- define "tracebloc.ingestorDigest" -}}
{{- $ing := default dict (index (default dict .Values.images) "ingestor") -}}
{{- $explicit := $ing.digest | default "" -}}
{{- if $explicit -}}
{{- $explicit -}}
{{- else -}}
{{- $prodPin := true -}}
{{- if hasKey $ing "prodPin" -}}
{{- $prodPin = $ing.prodPin -}}
{{- end -}}
{{- $clientEnv := include "tracebloc.clientEnv" . -}}
{{- if and $prodPin (eq $clientEnv "prod") -}}
{{- $ing.prodDigestServiceDb | default "" -}}
{{- end -}}
{{- end -}}
{{- end }}

{{/*
tracebloc.ingestorPinLabel — one label of the ingestor image this edge spawns,
read from images.ingestor.pinnedImageLabels by the EXACT digest
tracebloc.ingestorDigest picks. Empty when no digest
applies (a floating tag), when that digest has no entry (an operator pin the
chart never read), or when the entry lacks the key (an image without that
label). The CLI reads the rendered values before it copies any data.

Keyed by digest so the label can never describe another image: the pin
decision lives in tracebloc.ingestorDigest alone, and this only looks it up.
Nil-guarded for --reuse-values from a release that predates the key.

Usage: {{ include "tracebloc.ingestorPinLabel" (dict "root" $ "key" "version") }}
*/}}
{{- define "tracebloc.ingestorPinLabel" -}}
{{- $digest := include "tracebloc.ingestorDigest" .root -}}
{{- if $digest -}}
{{- $ing := default dict (index (default dict .root.Values.images) "ingestor") -}}
{{- $entry := get (default dict $ing.pinnedImageLabels) $digest -}}
{{- if kindIs "map" $entry -}}
{{- get $entry .key | default "" | toString -}}
{{- end -}}
{{- end -}}
{{- end }}

{{/*
tracebloc.rawProxyLogin — the env.HTTP_PROXY_* login keys that hold a character
which ends or splits the login part of a URL (@ / # ?, and : in the username), so
were not URL-encoded. Empty when both are fine or no proxy login is rendered.
Names the KEYS only, never a value: one is a password.
*/}}
{{- define "tracebloc.rawProxyLogin" -}}
{{- $env := default dict .Values.env -}}
{{- $raw := list -}}
{{- if and $env.HTTP_PROXY_HOST $env.HTTP_PROXY_USERNAME -}}
{{-   if regexMatch "[@/#?:]" (toString $env.HTTP_PROXY_USERNAME) -}}{{- $raw = append $raw "env.HTTP_PROXY_USERNAME" -}}{{- end -}}
{{-   if regexMatch "[@/#?]" (toString ($env.HTTP_PROXY_PASSWORD | default "")) -}}{{- $raw = append $raw "env.HTTP_PROXY_PASSWORD" -}}{{- end -}}
{{- end -}}
{{- join " and " $raw -}}
{{- end -}}

{{/*
tracebloc.assertProxyLoginEncoded — refuse an INSTALL whose proxy login is not
URL-encoded. An upgrade is never refused: a release that already stores a raw
value would fail every auto-upgrade tick, so NOTES.txt warns there instead.
Never encode the login here: the installer stores the encoded form, and encoding
it again would break a working proxy.
*/}}
{{- define "tracebloc.assertProxyLoginEncoded" -}}
{{- $raw := include "tracebloc.rawProxyLogin" . -}}
{{- if and $raw .Release.IsInstall -}}
{{-   fail (printf "%s must be URL-encoded: it holds a character that breaks the proxy address (one of @ / # ?, or : in the username). Write @ as %%40, / as %%2F, # as %%23, ? as %%3F and : as %%3A, and a literal %% as %%25." $raw) -}}
{{- end -}}
{{- end -}}

{{/*
tracebloc.proxyEnv — corporate-proxy env for egress-needing workloads.
Derives HTTP(S)_PROXY + an auto-augmented NO_PROXY from .Values.env.HTTP_PROXY_*
so workload pods can reach the backend / registries through a corporate proxy.
A URL with a login comes from the proxy-login Secret (_proxy-login.tpl).
Renders nothing when HTTP_PROXY_HOST is unset (non-proxy installs unchanged).
NO_PROXY always carries the cluster-internal ranges so in-cluster + MySQL
traffic never traverses the proxy (mirrors scripts/lib/cluster.sh defaults).
Usage inside a container's env: list:
  {{- include "tracebloc.proxyEnv" . | nindent 8 }}
*/}}
{{- define "tracebloc.proxyEnv" -}}
{{- if .Values.env.HTTP_PROXY_HOST }}
{{- $noProxy := "localhost,127.0.0.1,0.0.0.0,169.254.169.254,10.0.0.0/8,172.16.0.0/12,192.168.0.0/16,.svc,.svc.cluster.local,.cluster.local" -}}
{{- with .Values.env.NO_PROXY }}{{- $noProxy = printf "%s,%s" . $noProxy -}}{{- end }}
- name: HTTP_PROXY
  {{- include "tracebloc.proxyUrlSource" . | nindent 2 }}
- name: HTTPS_PROXY
  {{- include "tracebloc.proxyUrlSource" . | nindent 2 }}
- name: http_proxy
  {{- include "tracebloc.proxyUrlSource" . | nindent 2 }}
- name: https_proxy
  {{- include "tracebloc.proxyUrlSource" . | nindent 2 }}
- name: NO_PROXY
  value: {{ $noProxy | quote }}
- name: no_proxy
  value: {{ $noProxy | quote }}
{{- end }}
{{- end -}}

{{/*
tracebloc.mysqlEngineMajor — the MySQL engine major the chart is about to run,
for the mysql-format-guard init container. Resolution mirrors
tracebloc.image's digest-wins precedence:
  digest set   -> the known pins: the chart's 8.4 index digests (the default
                  and every earlier default) map to "8.4", the frozen
                  5.7-lineage `:prod` digest (the pin the installer writes for
                  an edge that stays on 5.7) to "5.7"; any other digest is
                  "unknown" (custom pin — the guard stands down).
  digest empty -> derive from the tag: ""/prod/5.7* -> 5.7, 8.4* -> 8.4,
                  8.0* -> 8.0, anything else -> unknown.
The first sha256 literal below MUST equal the images.mysqlClient.digest default
in values.yaml — mysql_test.yaml pins the default render to "8.4", so
re-pinning the digest without updating this helper fails CI instead of silently
disarming the guard. The ones after it are earlier 8.4 defaults:
the installer wrote each into clients' values files (TB_MYSQL_84_DEFAULT_DIGEST),
so they stay mapped. The last is the 5.7 pin, which no longer renders by default
but still arms the guard for the edges that carry it.
Nil-guarded at both levels, as tracebloc.honouredPin is: an
operator's explicit `images.mysqlClient: null` or `images: null`, or a
`--reuse-values` replay from before the block existed, reads as the template
fallbacks (tag `prod` -> "5.7", the image the nil block also renders) instead of
failing the render on a nil pointer.
*/}}
{{- define "tracebloc.mysqlEngineMajor" -}}
{{- $img := default dict (index (default dict .Values.images) "mysqlClient") -}}
{{- $digest := $img.digest | default "" -}}
{{- $tag := $img.tag | default "prod" -}}
{{- if $digest -}}
{{- if has $digest (list "sha256:a15a742732ee9351593b1e84d8ed0f0a54295188ab64644ac62b22c6f450cecd" "sha256:70b9605a3d94da6b602260f1408b19624e939893c30b12f89bdc9f04ef311e38" "sha256:f1047487b225575c8453b224038ca56fa7af9b17715900602fc1e918c4e3c66c" "sha256:d94b15942e7d6e4bcbc8f4a10d570f9058cea3b842b79dfbae9a79371ceff3ee" "sha256:31fe86bd6777894b98059c3dd3f678e8ef6f164eaa44cdcfd9b1790d7a24a470" "sha256:0050bd8f38d07bed86a4f5b5791314516efd47134c98ee75a8968471aa2ebc93" "sha256:f58060c5bba7e88190725c6f4c980c45bc39cad186f507dd5557522db7cda35d") -}}
8.4
{{- else if eq $digest "sha256:f546e47fb339e0982c902cef063b081ccf2cbbaf35b475287d583b9bf3163354" -}}
5.7
{{- else -}}
unknown
{{- end -}}
{{- else if or (eq $tag "prod") (hasPrefix "5.7" $tag) -}}
5.7
{{- else if hasPrefix "8.4" $tag -}}
8.4
{{- else if hasPrefix "8.0" $tag -}}
8.0
{{- else -}}
unknown
{{- end -}}
{{- end -}}

{{/*
tracebloc.durationSeconds — parse a Go/Helm duration string (as accepted by
`helm --timeout`, e.g. "10m", "30m", "1h", "600s", "1h30m") into a whole
number of seconds. Sums every `<int><unit>` component so compound durations
work; recognises s/m/h/d, ignores anything else. Empty/nil input -> 0.
Used by auto-upgrade-cronjob.yaml so the Job's activeDeadlineSeconds
can be kept above 2 x the configured helm timeout (an --atomic upgrade plus its rollback).
*/}}
{{- define "tracebloc.durationSeconds" -}}
{{- $d := . | toString -}}
{{- $total := 0 -}}
{{- range regexFindAll "[0-9]+[smhd]" $d -1 -}}
{{- $num := regexFind "[0-9]+" . | atoi -}}
{{- $unit := regexFind "[smhd]" . -}}
{{- if eq $unit "s" -}}{{- $total = add $total $num -}}
{{- else if eq $unit "m" -}}{{- $total = add $total (mul $num 60) -}}
{{- else if eq $unit "h" -}}{{- $total = add $total (mul $num 3600) -}}
{{- else if eq $unit "d" -}}{{- $total = add $total (mul $num 86400) -}}
{{- end -}}
{{- end -}}
{{- $total -}}
{{- end -}}

{{/*
  tracebloc.telemetryCollectorName — the edge Collector's resource name. Same shape as tracebloc.resourceMonitorName: release-scoped, so
  two releases on one cluster do not collide in the shared node-agents namespace.
*/}}
{{- define "tracebloc.telemetryCollectorName" -}}
{{- printf "%s-telemetry-collector" (include "tracebloc.fullname" .) | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{/*
  tracebloc.telemetryPurgeName — the per-node job that clears the Collector's
  persisted offsets while the account's answer to usage reporting is not yes
  (templates/telemetry-offsets-purge.yaml). NOT under the `telemetry-collector`
  prefix, for the reason tracebloc.telemetryStatusName gives: five shell gates
  find the Collector's workload by that substring and assert exactly one.
*/}}
{{- define "tracebloc.telemetryPurgeName" -}}
{{- printf "%s-telemetry-purge" (include "tracebloc.fullname" .) | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{/*
  tracebloc.telemetryStatusName — the ConfigMap that records what the Collector
  decided, and why (templates/telemetry-collector-status.yaml). Deliberately NOT
  under the `telemetry-collector` prefix — see the status template for why five
  shell gates depend on that.
*/}}
{{- define "tracebloc.telemetryStatusName" -}}
{{- printf "%s-telemetry-status" (include "tracebloc.fullname" .) | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{/*
  tracebloc.telemetryStateAnnotation — the annotation key the status ConfigMap
  carries its resolved state under, and the column the status template's
  `kubectl get configmap` line reads.
*/}}
{{- define "tracebloc.telemetryStateAnnotation" -}}
tracebloc.io/telemetry-collector-state
{{- end -}}

{{/*
  tracebloc.telemetryTokenLegacyName — the earlier fixed Secret name.

  The sentinel that tracebloc.telemetryTokenSecretName rewrites to a
  release-scoped name (below). It goes with that helper, the writer's env and
  telemetry-token-rbac.yaml, all of which go once the writer is removed.
*/}}
{{- define "tracebloc.telemetryTokenLegacyName" -}}
tracebloc-telemetry-token
{{- end -}}

{{/*
  tracebloc.telemetryTokenSecretName — the name of the Secret jobs-manager writes
  the edge Collector's ingest token into, which nothing reads any
  more. The one resolver behind the writer's env and the RBAC resourceName, so
  they cannot disagree about which Secret they mean
  (scripts/tests/telemetry-token-agreement.sh).

  RELEASE-SCOPED. The name used to be a fixed
  `tracebloc-telemetry-token` in the SHARED node-agents namespace, so two releases
  on one cluster wrote one Secret — last writer wins, and the loser's Collector
  authenticated as the wrong tenant. Scoping the name to the release makes each
  edge's Secret distinct, exactly as tracebloc.telemetryCollectorName scopes the
  DaemonSet that reads it.

  THE LEGACY FIXED NAME IS "MIGRATE ME", not an operator override. Nobody chose
  `tracebloc-telemetry-token`; it was the chart default, and `helm upgrade
  --reuse-values` bakes that default into every existing release's stored values —
  the same replay the daemonset's reuse-values nil-guard is about. So defaulting
  only an ABSENT name would leave every already-installed edge on the colliding
  fixed name forever; rewriting the legacy sentinel to the release-scoped name is
  what actually migrates them. A DIFFERENT explicit name is a real choice, honoured.
*/}}
{{- define "tracebloc.telemetryTokenSecretName" -}}
{{- $tc := default (dict) .Values.telemetryCollector -}}
{{- $name := (default (dict) $tc.tokenSecret).name | default "" -}}
{{- if or (eq $name "") (eq $name (include "tracebloc.telemetryTokenLegacyName" .)) -}}
{{- printf "%s-telemetry-token" (include "tracebloc.fullname" .) -}}
{{- else -}}
{{- $name -}}
{{- end -}}
{{- end -}}

{{/*
  tracebloc.telemetryCollectorState — the ONE decider for whether the Collector
  renders, and why. Returns exactly one of:

    enabled                      render it
    disabled-by-operator         the operator said no
    off-usage-reporting-not-yes  `usageReporting.followAnswer` is on and the
                                 account's answer is not yes; no usage event is
                                 metering, so none may leave
    skipped-incomplete-values    nobody chose; the Class A lists are missing, so
                                 there is nothing coherent to collect

  NO SECRET IS LOOKED UP. The Collector used to wait for jobs-manager's
  telemetry-token Secret; it now sends through the
  egress gate with its own projected service-account token, so nothing on the
  cluster decides whether
  it renders. telemetry_collector_test.yaml renders it against a cluster that
  holds no Secret at all, in fleet mode and enabled by the operator.

  THE SKIP IS NOT DEFENSIVENESS. `helm upgrade --reuse-values` DELETES a key set
  to null and does not coalesce chart defaults back, so a release predating this
  block arrives with the whole `telemetryCollector` map gone — `enabled` absent
  (fleet mode, correctly) and `classAContainers` absent too. Rendering then dies
  on the configmap's own `fail`, an unattended hard stop on an auto-upgrade
  CronJob nobody watches. Fleet mode therefore requires a COMPLETE config.

  The attended path is untouched: an operator who set `enabled: true` with those
  lists nulled still gets the loud configmap failure naming the list, because
  that branch never reaches these checks.

  WHY THIS IS NOT A BOOLEAN, and why `telemetryCollector.enabled` has no default
  in values.yaml. `--reset-then-reuse-values` (what auto-upgrade
  runs) keeps operator CHOICES, both ways, and drops old chart DEFAULTS, measured
  on a real cluster:

    never set the flag    -> key ABSENT      (kindOf "invalid")
    --set enabled=true    -> true, preserved
    --set enabled=false   -> false, preserved

  So `kindIs "bool"` is exactly "an operator chose this", and the absent case is
  the fleet default the chart itself gets to decide.

  THE ANSWER COMES AFTER THE OPERATOR'S NO and before everything else: an opt-out
  stays the operator's, and with the answer followed even `enabled: true` sends
  nothing without a yes. Metering never rides the Collector (usage records,
  compute records and model downloads are their own routes), so off loses none.

  THE SKIP IS RECORDED, never silent — see templates/telemetry-collector-status.yaml.
*/}}
{{- define "tracebloc.telemetryCollectorState" -}}
{{- $tc := default (dict) .Values.telemetryCollector -}}
{{- $ur := default (dict) $tc.usageReporting -}}
{{- if and (kindIs "bool" $tc.enabled) (not $tc.enabled) -}}
disabled-by-operator
{{- else if and (eq (toString $ur.followAnswer) "true") (ne (toString $ur.answer) "yes") -}}
off-usage-reporting-not-yes
{{- else if kindIs "bool" $tc.enabled -}}
enabled
{{- else if or (not $tc.classAContainers) (not $tc.classANodeAgentContainers) -}}
skipped-incomplete-values
{{- else -}}
enabled
{{- end -}}
{{- end -}}

{{/*
  tracebloc.telemetryPurgeNeeded — "true" while the offsets purge must run:
  `usageReporting.followAnswer` is on and the account's answer is not yes.
  It reads the answer, NOT `tracebloc.telemetryCollectorState`: that decider
  answers `disabled-by-operator` before it reads the answer, so an operator's
  `enabled: false` hid a not-yes interval from the purge, and offsets left by an
  earlier yes were replayed when the operator re-enabled under a later yes.
*/}}
{{- define "tracebloc.telemetryPurgeNeeded" -}}
{{- $tc := default (dict) .Values.telemetryCollector -}}
{{- $ur := default (dict) $tc.usageReporting -}}
{{- if and (eq (toString $ur.followAnswer) "true") (ne (toString $ur.answer) "yes") -}}
true
{{- end -}}
{{- end -}}

{{/*
  tracebloc.telemetryRecordedEpoch — the answer epoch the live status ConfigMap records,
  if it is a well-formed token; empty otherwise, and always under `helm template`.
*/}}
{{- define "tracebloc.telemetryRecordedEpoch" -}}
{{- $prev := default (dict) (lookup "v1" "ConfigMap" .Values.nodeAgents.namespace.name (include "tracebloc.telemetryStatusName" .)) -}}
{{- $kept := toString (default "" (get (default (dict) (get $prev "data")) "answerEpoch")) -}}
{{- if regexMatch "^[a-z0-9]{16}$" $kept -}}{{- $kept -}}{{- end -}}
{{- end -}}

{{/*
  tracebloc.telemetryAnswerEpoch — a random token per unbroken yes: the recorded one while
  the live status says `enabled`, else a new one, minted once per render. Empty unless the
  answer is followed and the Collector runs; its init container clears other epochs' state.
*/}}
{{- define "tracebloc.telemetryAnswerEpoch" -}}
{{- $tc := default (dict) .Values.telemetryCollector -}}
{{- $ur := default (dict) $tc.usageReporting -}}
{{- if and (eq (toString $ur.followAnswer) "true") (eq (include "tracebloc.telemetryCollectorState" .) "enabled") -}}
{{- $prev := default (dict) (lookup "v1" "ConfigMap" .Values.nodeAgents.namespace.name (include "tracebloc.telemetryStatusName" .)) -}}
{{- $kept := include "tracebloc.telemetryRecordedEpoch" . -}}
{{- if and $kept (eq (toString (get (default (dict) (get $prev "data")) "state")) "enabled") -}}
{{- $kept -}}
{{- else -}}
{{- if not (hasKey .Values "__telemetryAnswerEpoch") -}}
{{- $_ := set .Values "__telemetryAnswerEpoch" (randAlphaNum 16 | lower) -}}
{{- end -}}
{{- get .Values "__telemetryAnswerEpoch" -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{/*
  tracebloc.telemetryOptOutEnv — the opt-out env entry for a control-plane
  container whose image reads TRACEBLOC_SKIP_TELEMETRY. Renders nothing unless
  `tracebloc.telemetryCollectorState` is disabled-by-operator or
  off-usage-reporting-not-yes. Include it in
  every container of `tracebloc.controlPlaneImages` (not wait-for-mysql, which
  sends no telemetry). A container that also renders the `.Values.env`
  passthrough includes `tracebloc.telemetryOptOutEnvUnlessPassthrough` instead.
*/}}
{{- define "tracebloc.telemetryOptOutEnv" -}}
{{- if has (include "tracebloc.telemetryCollectorState" .) (list "disabled-by-operator" "off-usage-reporting-not-yes") -}}
- name: TRACEBLOC_SKIP_TELEMETRY
  value: "1"
{{- end -}}
{{- end -}}

{{/*
  tracebloc.telemetryOptOutEnvUnlessPassthrough — as `tracebloc.telemetryOptOutEnv`,
  for a container that renders the `.Values.env` passthrough: when the operator's
  own `env.TRACEBLOC_SKIP_TELEMETRY` sets it, the entry is skipped (a duplicate
  env name is ambiguous to apply tooling) -- EXCEPT under
  off-usage-reporting-not-yes, where the stop wins: the passthrough drops the
  operator's key (jobs-manager-deployment.yaml, `$consentStopKeys`) and this
  renders the stop, because the operator's value may be one that leaves
  telemetry on.
*/}}
{{- define "tracebloc.telemetryOptOutEnvUnlessPassthrough" -}}
{{- if or (eq (include "tracebloc.telemetryCollectorState" .) "off-usage-reporting-not-yes") (not (hasKey (default dict .Values.env) "TRACEBLOC_SKIP_TELEMETRY")) -}}
{{- include "tracebloc.telemetryOptOutEnv" . -}}
{{- end -}}
{{- end -}}

{{/*
  tracebloc.backendUrl — the tracebloc API base URL for this CLIENT_ENV, with a
  trailing slash.

  Resolved through `tracebloc.clientEnv` rather than the raw value, so a
  documented alias (`staging`) lands on the same host as its canonical form and
  cannot silently route an install at the wrong backend — a defect that has happened before.

  The single source for templates. The installer keeps two copies, because shell
  cannot read Helm: `scripts/lib/credentials.sh::_backend_url` and
  `scripts/lib/preflight.sh::_pf_backend_host`. Change all three together.
*/}}
{{- define "tracebloc.backendUrl" -}}
{{- $env := include "tracebloc.clientEnv" . -}}
{{- if eq $env "stg" -}}
https://stg-api.tracebloc.io/
{{- else if eq $env "prod" -}}
https://api.tracebloc.io/
{{- else -}}
{{- fail (printf "tracebloc.backendUrl: %q names no tracebloc backend; only stg and prod do." $env) -}}
{{- end -}}
{{- end -}}

{{/*
  tracebloc.nodeAgentsInUse — true when a POD-BEARING tenant of
  nodeAgents.namespace is enabled (narrowed from "anything the chart owns").

  ONE PREDICATE, not N readers. Five templates put something in that namespace
  and each carried its own copy of "is resource-monitor on"; when the Collector
  became a second tenant, two of them were widened and the rest were not, so the
  configuration this feature exists to enable — resourceMonitor off, Collector on
  — created the namespace, landed the DaemonSet, and left the RBAC that manages it
  behind. Adding a third POD-BEARING tenant should be one line here, not an audit.

  "POD-BEARING" IS THE LOAD-BEARING WORD, and it is narrower than the sentence
  this docstring used to open with. Every consumer left is about pods: RBAC that
  patches or deletes DaemonSets there, and the image pull Secret they pull with.
  A later change added an occupant with no pods — telemetry-token-rbac.yaml's Role
  and RoleBinding, which let jobs-manager write the Collector's token Secret
  before anyone can enable the Collector, and therefore render unconditionally.
  Widening this helper to cover it would make it a constant `true`: measured, that
  grants auto-upgrade and image-refresh DaemonSet rights in a namespace that has
  no DaemonSets (4 extra RBAC objects) and leaves a question that can only be
  answered one way. The Namespace object no longer asks it either — with a
  pod-less occupant always present, the namespace is always required.

  So: a new occupant belongs here only if it brings PODS. One that does not gates
  itself, and says why it does not gate on this.

  THE NIL-GUARD IS LOAD-BEARING, which is the other reason this is central. A bare
  `.Values.telemetryCollector.enabled` throws "nil pointer evaluating
  interface {}.enabled" for anyone running `helm upgrade --reuse-values` from a
  chart that predates the key — a very common operator habit, and it fails before
  a single resource lands. Guarded once here instead of five times.

  Emits the string "true" or nothing, so callers use it as
  `(include "tracebloc.nodeAgentsInUse" .)` inside an `and`.
*/}}
{{- define "tracebloc.nodeAgentsInUse" -}}
{{- /*
  THE COLLECTOR TENANT IS ASKED THROUGH ITS OWN DECIDER, not through the raw
  `enabled` key. `telemetryCollectorState` exists precisely
  because `enabled` stopped being the answer: in FLEET MODE the key is ABSENT and
  the state is still `enabled`, so the DaemonSet renders. Reading `$tc.enabled`
  here therefore said "no pod-bearing tenant" about a namespace that was about to
  receive a DaemonSet -- and on an edge with `resourceMonitor: false` and a
  mirrored registry that is a Collector with no image pull Secret, i.e.
  ImagePullBackOff on every node.
  
  This is the exact failure the docstring above describes happening once already:
  "each carried its own copy of 'is resource-monitor on'; when the Collector
  became a second tenant, two of them were widened and the rest were not." The
  tri-state made `enabled` a second copy of the answer for a third time.
*/ -}}
{{- if or (include "tracebloc.resourceMonitorEnabled" .) (eq (include "tracebloc.telemetryCollectorState" .) "enabled") (include "tracebloc.telemetryPurgeNeeded" .) }}true{{ end -}}
{{- end -}}

{{/*
tracebloc.gpuEnv -- the jobs-manager's GPU_REQUESTS / GPU_LIMITS env pair, rendered
ONCE for both containers (api and pods-monitor) so the request == limit invariant
lives in one place. Three situations, not two:

  * `env.GPU_LIMITS` absent            -> emits NEITHER var; the runtime keeps its
                                          legacy assume-a-GPU default. A lone
                                          `env.GPU_REQUESTS` is IGNORED here on
                                          purpose: GPU_LIMITS is the gate, and an
                                          edge that carried a lone empty
                                          GPU_REQUESTS on an older chart must not
                                          flip to CPU-only on upgrade.
  * `env.GPU_LIMITS: ""`               -> both empty: the operator declared CPU-only.
  * `env.GPU_LIMITS: nvidia.com/gpu=N` -> both set; GPU_REQUESTS takes the
                                          operator's value when given, else
                                          GPU_LIMITS' own (it used to
                                          take a literal "nvidia.com/gpu=1", which
                                          the API server rejects beside any other
                                          limit). Two different explicit values are
                                          written as given; the runtime warns once.

Each var renders under its canonical TRACEBLOC_ name only (TRACEBLOC_GPU_REQUESTS /
TRACEBLOC_GPU_LIMITS), the name every reader takes. The values keys stay
`env.GPU_REQUESTS` / `env.GPU_LIMITS` -- they are the chart's input API.
*/}}
{{- define "tracebloc.gpuEnv" -}}
{{- if hasKey .Values.env "GPU_LIMITS" }}
{{- $req := ternary .Values.env.GPU_REQUESTS .Values.env.GPU_LIMITS (hasKey .Values.env "GPU_REQUESTS") | default "" }}
{{- $lim := .Values.env.GPU_LIMITS | default "" }}
- name: TRACEBLOC_GPU_REQUESTS
  value: {{ $req | quote }}
- name: TRACEBLOC_GPU_LIMITS
  value: {{ $lim | quote }}
{{- end }}
{{- end }}

{{/*
tracebloc.inferenceResourceEnv -- the size of an INFERENCE pod, rendered ONCE for both containers like `tracebloc.gpuEnv`.

  * `env.INFERENCE_RESOURCE_REQUESTS` / `env.INFERENCE_RESOURCE_LIMITS`
      -> TRACEBLOC_INFERENCE_RESOURCE_REQUESTS / _LIMITS, each only when its key
         is set ("cpu=2,memory=8Gi", like RESOURCE_*). The runtime mirrors a lone
         side. Absent: inference pods get the training envelope.
  * `env.INFERENCE_GPU_LIMITS` is THE GATE for the GPU pair, as GPU_LIMITS is:
      absent                  -> neither var; inference follows training's GPU.
      ""                      -> both empty: inference pods run on CPU while
                                 training keeps its GPU.
      "nvidia.com/gpu=N"      -> both set; INFERENCE_GPU_REQUESTS takes the
                                 operator's value when given, else this one
                                 (Kubernetes needs request == limit).

Canonical TRACEBLOC_ names only: these are new settings. The keys
are excluded from the generic env passthrough, which drops an empty value -- the
"" that means CPU-only inference.
*/}}
{{- define "tracebloc.inferenceResourceEnv" -}}
{{- if hasKey .Values.env "INFERENCE_RESOURCE_REQUESTS" }}
- name: TRACEBLOC_INFERENCE_RESOURCE_REQUESTS
  value: {{ .Values.env.INFERENCE_RESOURCE_REQUESTS | default "" | quote }}
{{- end }}
{{- if hasKey .Values.env "INFERENCE_RESOURCE_LIMITS" }}
- name: TRACEBLOC_INFERENCE_RESOURCE_LIMITS
  value: {{ .Values.env.INFERENCE_RESOURCE_LIMITS | default "" | quote }}
{{- end }}
{{- if hasKey .Values.env "INFERENCE_GPU_LIMITS" }}
{{- $req := ternary .Values.env.INFERENCE_GPU_REQUESTS .Values.env.INFERENCE_GPU_LIMITS (hasKey .Values.env "INFERENCE_GPU_REQUESTS") | default "" }}
{{- $lim := .Values.env.INFERENCE_GPU_LIMITS | default "" }}
- name: TRACEBLOC_INFERENCE_GPU_REQUESTS
  value: {{ $req | quote }}
- name: TRACEBLOC_INFERENCE_GPU_LIMITS
  value: {{ $lim | quote }}
{{- end }}
{{- end }}

{{/*
tracebloc.gpuUnsupportedEnv -- why the installer left the GPU off as UNSUPPORTED: env.GPU_UNSUPPORTED_REASON (one human sentence) and
env.GPU_UNSUPPORTED_NAME (the card, e.g. "NVIDIA GeForce GT 710"), which BOTH
installers set with --set-string, empty unless the card or its driver is too old
for the GPU images, the GPU is not NVIDIA, or the container runtime cannot see
the NVIDIA GPU. The resource monitor sends them on every heartbeat as
gpu_unsupported_reason / gpu_unsupported_name, so the web
app can say why the client runs on CPU. env.GPU_UNSUPPORTED_CODE
is the machine-readable kind beside the sentence (compute_too_old /
driver_too_old / not_nvidia / runtime_cannot_see_gpu), sent as
gpu_unsupported_code. The names are a cross-repo contract: do
not rename one side alone.

Each renders only when non-empty, under its TRACEBLOC_ canonical only, the name
its readers take; either spelling of the values key works, the canonical first
(the passthrough's alias-first rule).
*/}}
{{- define "tracebloc.gpuUnsupportedEnv" -}}
{{- $env := default dict .Values.env -}}
{{- range $key := list "GPU_UNSUPPORTED_REASON" "GPU_UNSUPPORTED_NAME" "GPU_UNSUPPORTED_CODE" }}
{{- $value := (get $env (printf "TRACEBLOC_%s" $key)) | default (get $env $key) | default "" | toString }}
{{- if $value }}
- name: TRACEBLOC_{{ $key }}
  value: {{ $value | quote }}
{{- end }}
{{- end }}
{{- end }}

{{/*
tracebloc.hostOsEnv -- the host machine's operating system:
env.TRACEBLOC_HOST_OS, e.g. "Ubuntu 22.04" or "Windows 11", which the installer
sets with --set-string (empty when it cannot tell). The resource monitor sends it
on every heartbeat as `os`, and the web app shows it beside the machine's name.
Only the installer can answer: the monitor's own /etc/os-release is its image's.
Renders only when non-empty, and under the canonical name only: the variable is new,
so it has no legacy spelling (settings naming).
*/}}
{{- define "tracebloc.hostOsEnv" -}}
{{- $value := (get (default dict .Values.env) "TRACEBLOC_HOST_OS") | default "" | toString }}
{{- if $value }}
- name: TRACEBLOC_HOST_OS
  value: {{ $value | quote }}
{{- end }}
{{- end }}

{{/*
tracebloc.machineFactsEnv -- what the installer read off the host machine, for the
dashboard: env.TRACEBLOC_MACHINE_KIND (laptop / desktop / server / cloud),
env.TRACEBLOC_CLOUD_PROVIDER (aws / azure / gcp) and env.TRACEBLOC_HOST_CPU_NAME (the
host's CPU model, set on macOS, where the node's /proc/cpuinfo names none). BOTH
installers set all three with --set-string, empty when they cannot tell; the
resource monitor sends them on every heartbeat. Each renders only when non-empty,
so an unknown fact is an UNSET variable, never an empty one: the platform keeps
what it had for a missing key and would clear it for an empty one. Canonical names
only: the variables are new, so they have no legacy spelling.
*/}}
{{- define "tracebloc.machineFactsEnv" -}}
{{- $env := default dict .Values.env }}
{{- range $key := list "TRACEBLOC_MACHINE_KIND" "TRACEBLOC_CLOUD_PROVIDER" "TRACEBLOC_HOST_CPU_NAME" }}
{{- $value := (get $env $key) | default "" | toString }}
{{- if $value }}
- name: {{ $key }}
  value: {{ $value | quote }}
{{- end }}
{{- end }}
{{- end }}

{{/*
tracebloc.reportUsage -- "true" when the pod watcher is switched on to cut usage
records: env.TRACEBLOC_REPORT_USAGE, else env.REPORT_USAGE, read as the passthrough
renders it (a non-empty canonical wins) and as the runtime reads it (1|true|yes,
case-insensitive, whitespace-stripped). On in values.yaml; empty or anything else is off.
*/}}
{{- define "tracebloc.reportUsage" -}}
{{- $env := default dict .Values.env -}}
{{- $v := get $env "TRACEBLOC_REPORT_USAGE" | toString -}}
{{- if not $v -}}{{- $v = get $env "REPORT_USAGE" | toString -}}{{- end -}}
{{- if has (lower (trim $v)) (list "1" "true" "yes") -}}true{{- end -}}
{{- end -}}

{{/*
tracebloc.envPassthroughEntry -- ONE `.Values.env` passthrough entry for the
jobs-manager containers, rendered under its TRACEBLOC_ canonical where the name
has one.
Usage: {{ include "tracebloc.envPassthroughEntry" (dict "key" $key "value" $value "env" $.Values.env "root" $) }}
The caller keeps its own exclusion list; this renders only what passed it.

WHY THE PASSTHROUGH RENDERS THE CANONICAL. The chart renders the canonical, and
client-runtime reads the canonical FIRST. A passthrough copy renders after the
chart's and wins (Kubernetes keeps the last duplicate), so an
`env.JOB_IMAGE_HOST` override that rendered only the legacy name would leave the
canonical at the chart's value -- and an alias-first reader would silently
ignore the operator. For every name listed below the passthrough therefore
renders the CANONICAL with the value, and either spelling of the values key has
the same effect:

  * `env.X` alone                  -> TRACEBLOC_X = env.X.
  * `env.TRACEBLOC_X` alone        -> TRACEBLOC_X = env.TRACEBLOC_X.
  * both set, canonical non-empty  -> the canonical wins (the alias-first rule);
                                      env.X renders nothing, so no duplicate.
  * both set, canonical empty      -> the range already skips the empty one, so
                                      env.X renders TRACEBLOC_X (blank canonical
                                      = legacy, as every reader treats it).

The legacy env name is NOT rendered: client-runtime's jobs-manager and
pods-monitor, and the tracebloc-telemetry package they pin, read every name
below canonical first.

The list is every legacy name with a TRACEBLOC_ canonical that an `env.` key can
carry into either container, past the other's (or its own) passthrough
exclusions, plus the operator knobs the chart never
renders itself and only passes through (the GPU / SHM line and the lines after
it: every such knob client-runtime's jobs-manager or pods-monitor reads
TRACEBLOC_<name> first -- the switches EMIT_OOM_RESCUE / EMIT_TOPOLOGY /
TRAINING_RESUME_ENABLED, which jobs-manager also writes onto the training pod
under both names, and the timing, envelope and ingestion knobs), the split proxy
keys (excluded when env.HTTP_PROXY_HOST is set, where tracebloc.proxyEnv renders
the URL form; they reach a container beside env.TRACEBLOC_HTTP_PROXY_HOST), plus the
installer-set GPU_UNSUPPORTED_REASON / GPU_UNSUPPORTED_NAME / GPU_UNSUPPORTED_CODE
(the last line), which the resource monitor renders too
(tracebloc.gpuUnsupportedEnv). TB_X maps to
TRACEBLOC_X. A name excluded from a container's passthrough never reaches this
helper there, so listing it is inert in that container. The values keys the
chart READS (`env.GPU_LIMITS`, `env.RESOURCE_*`, ...) are its input API and are
not listed: the chart renders the canonical from them and excludes both
spellings from the passthrough. scripts/tests/chart-env-passthrough-alias.bats
derives the pairs from the render and fails on one missing here.
*/}}
{{- define "tracebloc.envPassthroughEntry" -}}
{{- $aliased := list
      "CLIENT_PASSWORD" "CLIENT_PVC" "CLIENT_LOGS_PVC"
      "POD_TOKEN_SIGNING_SECRET" "POD_TOKEN_TTL_SECONDS"
      "PER_INGESTION_TABLES" "PER_DATASET_PVCS" "PER_EXPERIMENT_DB_CREDS" "NARROW_EDGEUSER" "DROP_EDGEUSER" "SERVICE_DB_ACCOUNTS"
      "TB_CREDMGR_USER" "TB_CREDMGR_PASSWORD" "TB_META_USER" "TB_META_PASSWORD" "TB_INGEST_USER" "TB_INGEST_PASSWORD"
      "INGESTOR_IMAGE_REPOSITORY" "INGESTOR_IMAGE_TAG" "INGESTOR_IMAGE_DIGEST"
      "REQUESTS_PROXY_URL" "EGRESS_PROXY_URL" "JOB_IMAGE_HOST"
      "TELEMETRY_TOKEN_SECRET_NAMESPACE" "TELEMETRY_TOKEN_SECRET_NAME" "TELEMETRY_TOKEN_SECRET_KEY"
      "TRAINING_IMAGE_DIGESTS" "TRAINING_IMAGE_PINNED" "TRAINING_ENGINE_CAPABILITIES"
      "NODE_AGENTS_NAMESPACE" "NODE_NAME" "RELEASE_NAME" "RELEASE_SECRET_NAME"
      "MYSQL_MIGRATION_JOB_IMAGE" "MYSQL_MIGRATION_SERVICE_ACCOUNT" "MYSQL_MIGRATION_HELM_IMAGE"
      "GPU_VISIBLE_DEVICES" "GPU_SCALE_FROM_ZERO_GRACE_SECONDS" "GPU_POD_ENVELOPE"
      "TRAINING_SHM_BOUND" "TRAINING_SHM_SIZE_LIMIT"
      "EMIT_OOM_RESCUE" "EMIT_TOPOLOGY" "TRAINING_RESUME_ENABLED" "DERIVE_JOB_ENVELOPE" "MULTI_GPU_LEASE_SECONDS"
      "MULTI_GPU_MIN_PARAMETERS"
      "DEVICE_TYPE" "JOB_TTL_SECONDS_AFTER_FINISHED" "JOB_ACTIVE_DEADLINE_SECONDS"
      "IMAGE_PULL_STUCK_GRACE_SECONDS" "RESPIN_RECOVER_GRACE_SECONDS" "HF_HUB_OFFLINE_ENFORCE"
      "INGESTION_HTTP_PORT" "INGESTION_SUBMIT_MAX_BODY_BYTES" "SB_MAX_DELIVERY_COUNT" "POD_TOKEN_REQUIRE_BOUND_CLAIMS"
      "INGESTION_HTTP_DISABLED" "SB_APP_DELIVERY_CAP"
      "HTTP_PROXY_HOST" "HTTP_PROXY_PORT" "HTTP_PROXY_USERNAME" "HTTP_PROXY_PASSWORD"
      "HOST_UID" "HOST_GID" "DATASET_SCOPED_MOUNTS" "LOGS_SCOPED_MOUNTS" "TELEMETRY_COLLECTOR_NAMESPACE"
      "GPU_UNSUPPORTED_REASON" "GPU_UNSUPPORTED_NAME" "GPU_UNSUPPORTED_CODE"
      "REPORT_USAGE"
-}}
{{- $key := .key -}}
{{- $legacy := "" -}}
{{- if has $key $aliased -}}
{{-   $legacy = $key -}}
{{- else if hasPrefix "TRACEBLOC_" $key -}}
{{-   $stem := trimPrefix "TRACEBLOC_" $key -}}
{{-   if has $stem $aliased -}}{{ $legacy = $stem }}{{- else if has (printf "TB_%s" $stem) $aliased -}}{{ $legacy = printf "TB_%s" $stem }}{{- end -}}
{{- end -}}
{{- if not $legacy }}
- name: {{ $key }}
  {{- include "tracebloc.passthroughSource" . | nindent 2 }}
{{- else -}}
{{-   $canon := printf "TRACEBLOC_%s" (trimPrefix "TB_" $legacy) -}}
{{-   if or (eq $key $canon) (not (get .env $canon)) }}
- name: {{ $canon }}
  {{- include "tracebloc.passthroughSource" . | nindent 2 }}
{{-   end }}
{{- end }}
{{- end }}

{{/*
tracebloc.seLinuxLevel -- a pod securityContext's seLinuxOptions for a pod that mounts
a release PersistentVolumeClaim: selinux.level when selinux.confine, else nothing.
Why one level: see selinux in values.yaml.
*/}}
{{- define "tracebloc.seLinuxLevel" -}}
{{- $s := default dict .Values.selinux -}}
{{- if $s.confine -}}
{{- $_ := required "selinux.level is required when selinux.confine is on" $s.level -}}
seLinuxOptions:
  level: {{ $s.level | quote }}
{{- end -}}
{{- end -}}

{{/*
tracebloc.seLinuxHostAgent -- a pod securityContext's seLinuxOptions for a pod that
mounts host paths: spc_t when selinux.confine, the type it runs as unconfined, since
the kubelet never relabels a hostPath. Else nothing.
*/}}
{{- define "tracebloc.seLinuxHostAgent" -}}
{{- if (default dict .Values.selinux).confine -}}
seLinuxOptions:
  type: spc_t
{{- end -}}
{{- end -}}

{{/*
tracebloc.mysqlResources — the resources of mysql-client and of its
mysql-first-boot init container, which runs the same mysqld for initialisation.
requests.memory == limits.memory and no default CPU limit: the reasons are on
mysql-client in mysql-deployment.yaml. An explicit limits.cpu is honoured, but
buys no Guaranteed QoS: ComputePodQOS needs requests == limits in EVERY
container, and `mysql-format-guard` carries no resources.
*/}}
{{- define "tracebloc.mysqlResources" -}}
requests:
  memory: {{ .Values.resources.mysql.requests.memory | default "1Gi" | quote }}
  cpu: {{ .Values.resources.mysql.requests.cpu | default "150m" | quote }}
limits:
  memory: {{ .Values.resources.mysql.limits.memory | default "1Gi" | quote }}
  {{- with .Values.resources.mysql.limits.cpu }}
  cpu: {{ . | quote }}
  {{- end }}
{{- end }}

{{/*
tracebloc.mysqlFirstBoot — "true" when the mysql-first-boot init container renders:
an 8.x engine, whose official entrypoint runs as bash PID 1 (the hook arrives
through BASH_ENV) and which initialises a datadir holding dot-files. 5.7 and
custom (unknown) images initialise in mysql-client, as before.
*/}}
{{- define "tracebloc.mysqlFirstBoot" -}}
{{- if has (include "tracebloc.mysqlEngineMajor" .) (list "8.4" "8.0") }}true{{ end -}}
{{- end }}
