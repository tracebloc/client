#!/usr/bin/env bash
# =============================================================================
#  diagnose.sh — `--diagnose` support bundle
#
#  Collects logs + cluster/host status into ONE redacted archive the customer
#  can send to support, collapsing multi-round triage into a single file.
#
#  Three guarantees:
#   • Best-effort — works even when the install is broken (the whole collection
#     runs under `set +e`; every section is independent).
#   • Credential-safe — clientPassword, proxy credentials (user:pass@host), and
#     password=/token/secret values are redacted from EVERY file before it is
#     archived; if one cannot be, no archive is written. clientId is kept (it's the
#     identifier support needs, not a secret).
#   • No training output — a training's log tail stays on this machine; the
#     bundle says where to read it (_drop_log_tails, _drop_termination_messages).
#
#  Side-effect-safe to source (function definitions only).
# =============================================================================

# The xtrace hold (output.sh). A no-op with an output.sh from before it, so a mixed
# set of libs runs, unheld, rather than stopping on a missing command.
declare -F _tb_trace_off >/dev/null 2>&1 || _tb_trace_off() { :; }
declare -F _tb_trace_on >/dev/null 2>&1 || _tb_trace_on() { :; }

# The key names whose value is a secret, as an ERE: BSD sed has no `I` flag, so each
# letter is a class. A name may carry a prefix (MYSQL_PASSWORD, SharedAccessKey), never a
# suffix: SharedAccessKeyName and secretName are not secrets.
_TB_DIAG_KEY_ERE='[Pp][Aa][Ss][Ss]([Ww][Oo][Rr][Dd]|[Ww][Dd]|[Pp][Hh][Rr][Aa][Ss][Ee])|[Pp][Ww][Dd]|[Tt][Oo][Kk][Ee][Nn]|[Ss][Ee][Cc][Rr][Ee][Tt]|[Cc][Rr][Ee][Dd][Ee][Nn][Tt][Ii][Aa][Ll]|[Aa][Uu][Tt][Hh][Oo][Rr][Ii][Zz][Aa][Tt][Ii][Oo][Nn]'
_TB_DIAG_KEY_ERE+='|([Aa][Pp][Ii]|[Aa][Cc][Cc][Ee][Ss][Ss]|[Aa][Cc][Cc][Oo][Uu][Nn][Tt]|[Ss][Ee][Cc][Rr][Ee][Tt]|[Pp][Rr][Ii][Vv][Aa][Tt][Ee]|[Ss][Tt][Oo][Rr][Aa][Gg][Ee]|[Ee][Nn][Cc][Rr][Yy][Pp][Tt][Ii][Oo][Nn])[_-]?[Kk][Ee][Yy]'

# Redact secrets from a file. Applied to every collected file before archiving. The
# result goes to a new file, so a sed that fails (a full disk) never leaves the original
# to be archived: the file is deleted and the status is 1. LC_ALL=C reads any byte.
# In order: a key with `:` or `=`, quoted or not, to the end of the line (a value may hold
# spaces and quotes); a --flag; a URL's user and password up to the last `@`; a bearer or
# long `token` credential; a signed URL's sig= or ticket=; an AWS key id. Not redacted: a
# URL password of one to five digits then a `/`, which reads as host:port/path@digest.
_redact_file() {
  local f="$1"
  [[ -f "$f" ]] || return 0
  if LC_ALL=C sed -E \
    -e "s/((${_TB_DIAG_KEY_ERE})([\\\\]*[\"'])?[[:space:]]*[:=][[:space:]]*).*/\\1[REDACTED]/" \
    -e "s/(--[A-Za-z0-9_-]*(${_TB_DIAG_KEY_ERE})[[:space:]]+)(\"[^\"]*\"|'[^']*'|[^[:space:]]+)/\\1[REDACTED]/g" \
    -e 's#([a-zA-Z][a-zA-Z0-9+.-]*://)([^/"[:space:]]*|[^:/[:space:]]*:([0-9]*|(/|[0-9]{6,}/|[0-9]*[^0-9/[:space:]])[^[:space:]]*))@#\1[REDACTED]@#g' \
    -e "s/([Bb][Ee][Aa][Rr][Ee][Rr][[:space:]:=]+[\"']?)[^[:space:]\"',;]+/\\1[REDACTED]/g" \
    -e 's/([Tt][Oo][Kk][Ee][Nn][[:space:]]+)[A-Za-z0-9._-]{20,}/\1[REDACTED]/g' \
    -e 's/(^|[^A-Za-z])([Ss][Ii][Gg]|[Tt][Ii][Cc][Kk][Ee][Tt])=[^&"[:space:]]+/\1\2=[REDACTED]/g' \
    -e 's/A[KS]IA[0-9A-Z]{16}/[REDACTED]/g' \
    "$f" > "$f.redacted" 2>/dev/null && mv -f "$f.redacted" "$f" 2>/dev/null; then
    return 0
  fi
  rm -f "$f" "$f.redacted" 2>/dev/null
  return 1
}

# The Helm values a support bundle shows. The values a release stores,
# and the installer's values.yaml, hold clientPassword and the chart's other secrets, and
# a line-wise redaction misses any key it does not name and any value spread over lines.
# So the bundle never takes them whole: _diag_values_view shows a value only under these
# paths (dotted, a path and everything under it), the ones support reads: the machine's
# environment, sizing and GPU words, storage, the runner, images, the network and the
# feature switches. Even under them, a key named like a secret (_diag_values_secret_key),
# and anything under it, stays hidden, and a key holding a dot never matches a path.
# Every other key is listed with its value replaced, so support still sees which keys
# are set. A key added to the chart is hidden until it is named here.
# scripts/tests/diagnose.bats plants a value in every key of client/values.yaml and fails
# on any value outside this list, and on any name here that reads as a secret.
TB_DIAG_VALUES_KEEP="env.TRACEBLOC_ENV env.CLIENT_ENV
  env.RESOURCE_LIMITS env.RESOURCE_REQUESTS env.RESOURCE_PROVENANCE
  env.GPU_LIMITS env.GPU_REQUESTS env.GPU_UNSUPPORTED_CODE env.GPU_UNSUPPORTED_NAME
  env.GPU_UNSUPPORTED_REASON env.RUNTIME_CLASS_NAME env.SINGLE_NODE env.DEVICE_TYPE
  env.TRACEBLOC_CLOUD_PROVIDER env.TRACEBLOC_HOST_CPU_NAME env.TRACEBLOC_HOST_OS
  env.TRACEBLOC_MACHINE_KIND
  global.imageRegistry dockerRegistry.server dockerRegistry.create
  gpu appleGpuRunner hostPath jobData storageClass pvc singleNode clusterScope namespace
  resources localApi selinux images networkPolicy.enabled egressProxy.enabled
  telemetryCollector.enabled autoUpgrade.enabled perExperimentDbCreds trainingResume
  artifactCache
  perIngestionTablesByEnv trainingResumeEnabledByEnv perExperimentDbCredsByEnv
  narrowEdgeuserByEnv dropEdgeuserByEnv serviceDbAccountsByEnv ingestRunTokenByEnv
  bootstrapDbReparentByEnv rotateMysqlRootByEnv selfRotateMysqlRootByEnv"
# A key named like a secret, as diagnose.bats reads one (case-insensitive, an awk ERE).
TB_DIAG_SECRET_KEY_RE='pass(word|wd)?|secret|credential|creds?$|api[_-]?key|private[_-]?key|key$|tokens?$|auth$'
# Kept paths whose last key reads like a secret but holds a switch, not one: each is
# null, true or false in client/values.yaml (diagnose.bats checks it), and only the
# path itself is let through, nothing under it.
TB_DIAG_SECRET_NAME_OK="perExperimentDbCreds"
TB_DIAG_VALUE_HIDDEN="[not collected]"

# _diag_values_view -- the Helm values YAML on STDIN as the bundle shows it: each line under
# a TB_DIAG_VALUES_KEEP path as it is; any other key with its value replaced by
# TB_DIAG_VALUE_HIDDEN, a list item the same, a multi-line value's further lines dropped;
# comments and anything it cannot read as a key, a list item or a value's continuation
# dropped. Under a kept path the secret-name check still runs on every key: one inside a
# list item (`- key: v` and its sibling lines), one inside a flow collection
# (`k: {a: b}`, `- [..]`), whose whole value is then hidden, and one that a kept value's
# further lines read as (any piece of the line, so a multi-line flow's `, k: v` too),
# which hides that line and the lines under it. Reads to EOF.
_diag_values_view() {
  # One line: BSD awk refuses a -v value that holds a newline.
  awk -v keep="${TB_DIAG_VALUES_KEEP//$'\n'/ }" -v hid="$TB_DIAG_VALUE_HIDDEN" -v sre="$TB_DIAG_SECRET_KEY_RE" \
      -v okp="$TB_DIAG_SECRET_NAME_OK" '
    BEGIN {
      nk = split(keep, K, /[[:space:]]+/); n = split(okp, T, /[[:space:]]+/)
      for (i = 1; i <= n; i++) if (T[i] != "") OK[T[i]] = 1
      depth = 0; cont = -1; chid = -1
    }
    function kept(p,   i) {
      for (i = 1; i <= depth; i++) if (B[i]) return 0
      for (i = 1; i <= nk; i++) {
        if (K[i] == "") continue
        if (p == K[i] || index(p, K[i] ".") == 1) return 1
      }
      return 0
    }
    function path(   i, p) { p = ""; for (i = 1; i <= depth; i++) p = p (p == "" ? "" : ".") N[i]; return p }
    function iskey(s) { return s ~ /^("[^"]*"|'"'"'[^'"'"']*'"'"'|[A-Za-z0-9_.\/-]+)[[:space:]]*:([[:space:]]|$)/ }
    function keyof(s) { sub(/[[:space:]]*:([[:space:]].*)?$/, "", s); gsub(/^["'"'"']|["'"'"']$/, "", s); return s }
    function secret(k) { return tolower(k) ~ sre }
    # Any piece of a line, split at flow punctuation, that reads as a secret-named key.
    function anysecret(s,   n, i, P) {
      gsub(/[][{}]/, ",", s)
      n = split(s, P, ",")
      for (i = 1; i <= n; i++) {
        sub(/^[[:space:]]+/, "", P[i]); sub(/^(-[[:space:]]+)+/, "", P[i])
        if (iskey(P[i]) && secret(keyof(P[i]))) return 1
      }
      return 0
    }
    # A flow collection holding a key named like a secret, at any depth.
    function flowsecret(s) { return s ~ /^[[{}]/ && anysecret(s) }
    /^[[:space:]]*$/ { next }
    /^[[:space:]]*#/ { next }
    /^(---|\.\.\.)[[:space:]]*$/ { next }
    {
      match($0, /^ */); ind = RLENGTH; body = substr($0, ind + 1)
      # A further line of the value above: shown only where that value is, and even
      # there a line that reads as a secret-named key hides with the lines under it.
      if (cont >= 0 && ind > cont) {
        if (!contok) next
        if (chid >= 0 && ind > chid) next
        chid = -1
        b = body; sub(/^(-[[:space:]]+)+/, "", b); pre = substr($0, 1, length($0) - length(b))
        if (iskey(b) && secret(keyof(b))) { print pre keyof(b) ": " hid; chid = ind; next }
        if (anysecret(b)) { print pre hid; chid = ind; next }
        print; next
      }
      cont = -1; chid = -1
      while (depth > 0 && I[depth] >= ind) depth--
      if (body ~ /^-([[:space:]]|$)/) {
        p = path()
        if (!kept(p)) { print substr($0, 1, ind) "- " hid; cont = ind; contok = 0; next }
        # A kept list item: a mapping in it is read like any other, from its own column.
        rest = body; sub(/^(-([[:space:]]+|$))+/, "", rest)
        depth++; N[depth] = "-"; I[depth] = ind; B[depth] = 0
        if (!iskey(rest)) {
          if (flowsecret(rest)) { print substr($0, 1, ind) "- " hid; cont = ind; contok = 0 }
          else { print; cont = ind; contok = 1 }
          next
        }
        ind = length($0) - length(rest); body = rest
      }
      if (!iskey(body)) next
      key = keyof(body)
      rest = body; sub(/^("[^"]*"|'"'"'[^'"'"']*'"'"'|[^:]+)[[:space:]]*:[[:space:]]*/, "", rest)
      depth++; N[depth] = key; I[depth] = ind
      p = path()
      # Never kept: a key named like a secret (unless the path is TB_DIAG_SECRET_NAME_OK),
      # and a key holding a dot, which would otherwise read as the prefix of a kept path.
      B[depth] = ((secret(key) && !(p in OK)) || index(key, ".") > 0)
      if (rest == "" || rest ~ /^#/) { print substr($0, 1, ind) key ":"; next }
      if (kept(p) && !flowsecret(rest)) { print; cont = ind; contok = 1; next }
      print substr($0, 1, ind) key ": " hid; cont = ind; contok = 0
    }
  '
}

# Redact every regular file under a directory. Names each file that could not be, and
# returns 1 then, or when the files cannot be listed or the list cannot reach the loop
# (bash 3.2 puts a here-string in a temp file, which a full disk refuses).
_redact_tree() {
  local f files rc=0
  files="$(find "$1" -type f 2>/dev/null)" || return 1
  while IFS= read -r f; do
    _redact_file "$f" || { echo "  Could not redact ${f#"$1"/}." >&2; rc=1; }
  done <<<"$files" || return 1
  return "$rc"
}

# A training's log tail is training output, which stays on this machine unless
# its owner sends it. Each filter streams stdin to stdout, so one that fails
# leaves its file short, never holding a tail; LC_ALL=C reads any byte.

# jobs-manager logs a failed pod's tail as one line, `... log.tail=<JSON-quoted
# tail>`: the line stays, and the tail gives way to where to read it.
_drop_log_tails() {   # HOW -- the command that reads this log on this machine
  _TB_DIAG_HOW="$1" LC_ALL=C awk '
    { i = index($0, "log.tail=") }
    i { print substr($0, 1, i - 1) "log.tail=[left out of this bundle: a training log tail. Read it on this machine with: " ENVIRON["_TB_DIAG_HOW"] "]"; next }
    { print }'
}

# A terminated container state's `Message:` in `kubectl describe` is the attempt's
# log tail, later lines unindented up to `Exit Code:`. Only a waiting state's is
# kept; any other drops to `Exit Code:` or the end. `[ \t]`: not every awk has [[:space:]].
_drop_termination_messages() {   # NS POD
  _TB_DIAG_NS="$1" _TB_DIAG_POD="$2" LC_ALL=C awk '
    drop && /^      Exit Code:[ \t]+-?[0-9]+[ \t]*$/ { drop = 0 }
    drop { next }
    /^    [^ ]/ { waiting = ($0 ~ /^    (State|Last State):[ \t]+Waiting[ \t]*$/) }
    /^      Message:/ && !waiting { print "      Message:      [left out of this bundle: a training log tail. Read it on this machine with: kubectl describe pod -n " ENVIRON["_TB_DIAG_NS"] " " ENVIRON["_TB_DIAG_POD"] "]"; drop = 1; next }
    { print }'
}

# _diag_collect_kubectl DIR NS KT — run_diagnose's kubectl stage (KT: --request-timeout).
_diag_collect_kubectl() {
  local d="$1" ns="$2" kt="$3"
  if has kubectl; then
    {
      echo "## nodes";        kubectl get nodes -o wide $kt 2>&1
      echo; echo "## pods (all namespaces)"; kubectl get pods -A -o wide $kt 2>&1
      echo; echo "## workloads"; kubectl get deploy,ds,sts -A $kt 2>&1
      echo; echo "## recent events"; kubectl get events -A --sort-by=.lastTimestamp $kt 2>&1 | tail -120
    } > "$d/02-kubectl.txt" 2>&1
    {
      echo "## describe of non-Running pods in namespace '$ns'"
      for p in $(kubectl get pods -n "$ns" --no-headers $kt 2>/dev/null | awk '$3!="Running" && $3!="Completed"{print $1}'); do
        echo; echo "### $p"; kubectl describe pod -n "$ns" "$p" $kt 2>&1 | _drop_termination_messages "$ns" "$p"
      done
    } > "$d/03-describe.txt" 2>&1
    # workload logs (current + previous), Deployments READ from the release (a
    # rebuilt name misses an overridden one); unresolved is said in a file of its own.
    local w _role _wl_rows rel; rel="$(_client_release_in "$ns")"
    if _wl_rows="$(_client_workloads "$ns" 5s)"; then
      while read -r _role w; do
        kubectl logs -n "$ns" "deploy/$w" --all-containers --tail=500 $kt           </dev/null 2>&1 \
          | _drop_log_tails "kubectl logs -n $ns deploy/$w --all-containers" > "$d/logs/${w}.log" 2>&1
        kubectl logs -n "$ns" "deploy/$w" --all-containers --previous --tail=500 $kt </dev/null 2>&1 \
          | _drop_log_tails "kubectl logs -n $ns deploy/$w --all-containers --previous" > "$d/logs/${w}.previous.log" 2>&1
      done <<<"$_wl_rows"
    else
      {
        echo "## secure environment workload logs NOT collected"
        echo "Could not list the secure environment's workload Deployments in namespace '$ns' by release label"
        echo "(app.kubernetes.io/instance=$rel). Deployments carrying that label:"
        kubectl get deployment -n "$ns" -l "app.kubernetes.io/instance=$rel" $kt 2>&1
      } > "$d/logs/workloads-unresolved.txt" 2>&1
    fi
    # The resource-monitor DaemonSet is READ too: the chart puts it in the
    # node-agents namespace as `<fullname>-resource-monitor`. Unresolved: own file.
    local _rm
    if _rm="$(_resource_monitor_daemonset "$ns" 5s)"; then
      kubectl logs -n "${_rm%% *}" "daemonset/${_rm#* }" --tail=300 $kt </dev/null > "$d/logs/resource-monitor.log" 2>&1
    else
      {
        echo "## resource-monitor logs NOT collected"
        echo "Could not find exactly one DaemonSet of release '$rel' (app.kubernetes.io/instance=$rel, any namespace)"
        echo "whose pods run the '$_TB_RESOURCE_MONITOR_CONTAINER' container. None is expected when the"
        echo "chart runs with the resource-monitor disabled. DaemonSets carrying that label:"
        kubectl get daemonset -A -l "app.kubernetes.io/instance=$rel" $kt 2>&1
      } > "$d/logs/resource-monitor-unresolved.txt" 2>&1
    fi
  fi
}

# _diag_collect_helm DIR NS — run_diagnose's helm stage.
_diag_collect_helm() {
  local d="$1" ns="$2"
  # helm has no --request-timeout: run it only when a BOUNDED probe reaches the API.
  if has helm && { ! has kubectl || kubectl cluster-info --request-timeout=5s >/dev/null 2>&1; }; then
    # NOTE: deliberately NOT collecting `helm get manifest` (base64 Secrets the
    # redaction can't see); the values reach the bundle only via _diag_values_view.
    local hrc rel; rel="$(_client_release_in "$ns")"
    {
      echo "## helm list -A";          helm list -A 2>&1
      echo; echo "## helm get values $rel (values outside TB_DIAG_VALUES_KEEP: ${TB_DIAG_VALUE_HIDDEN})"
      hrc=0
      ( set -o pipefail; helm get values "$rel" -n "$ns" 2>/dev/null </dev/null | _diag_values_view ) || hrc=$?
      [[ "$hrc" -eq 0 ]] || echo "(helm exit $hrc)"
    } > "$d/04-helm.txt" 2>&1
  elif has helm; then
    echo "## helm skipped — API unreachable (bounded cluster-info probe failed)" > "$d/04-helm.txt" 2>&1
  fi
}

run_diagnose() {
  set +e   # every step is best-effort — never abort the bundle mid-collection

  local ts base outdir d ns cn ctx
  ts="$(date +%Y%m%d-%H%M%S 2>/dev/null)"; [[ -z "$ts" ]] && ts="bundle"
  # Read as the install reads it (~ and a $HOME-relative path): validate_config never ran here.
  base="$(_tb_home_path "${host_data_dir:-$HOME/.tracebloc}")"; mkdir -p "$base" 2>/dev/null
  cn="${cluster_name:-tracebloc}"
  outdir="$(mktemp -d "${TMPDIR:-/tmp}/tracebloc-diag-XXXXXX" 2>/dev/null)"
  if [[ -z "$outdir" || ! -d "$outdir" ]]; then echo "  diagnose: cannot create a temp directory" >&2; return 1; fi
  d="$outdir/tracebloc-diagnose-$ts"; mkdir -p "$d/logs"

  # Namespace discovery — namespace isn't set on a standalone diagnose run,
  # so find the namespace of the jobs-manager pod (falls back to "default").
  # Every kubectl call below carries --request-timeout: `set +e` does NOT bound an
  # indefinite BLOCK, and --diagnose is the "API may be wedged" path, where an
  # unbounded call would freeze the bundle this function exists to produce.
  local kt="--request-timeout=5s"
  # tracebloc's cluster, by the context its install record names, as the CLI finds it:
  # the install adds that context and leaves the user's current one alone. With none
  # recorded, the current context is read.
  ctx="$(_tb_record_prior kube_context "$(cat "$(tb_record_path)" 2>/dev/null)")"
  ctx="${ctx#\"}"; ctx="${ctx%\"}"; [[ "$ctx" != null ]] || ctx=""
  if [[ -n "$ctx" && -z "${TB_KUBE_CONTEXT_PIN:-}" ]] && declare -F _native_k3s_pin_context >/dev/null 2>&1; then
    _native_k3s_pin_context "$ctx" \
      || { rm -rf "$outdir"; tb_scratch_reap; echo "  diagnose: cannot write the temporary file that names tracebloc's kube context" >&2; return 1; }
  fi
  ns="${namespace:-}"
  if [[ -z "$ns" ]] && has kubectl; then
    ns="$(kubectl get pods -A $kt 2>/dev/null | awk '/-jobs-manager/{print $1; exit}')"
  fi
  [[ -z "$ns" ]] && ns="default"
  if has kubectl && kubectl cluster-info $kt >/dev/null 2>&1; then detect_installed_client; fi   # for _client_release_in

  # Surface the client version first — the #1 thing support needs to know.
  local cver; cver="$(_chart_version "$ns")"
  info "secure environment version: ${cver:-unknown}   (namespace: $ns)"
  info "Collecting diagnostics — this is safe; credentials are redacted before the file is written."

  # Host audit — read-only capability/privilege probe + install tier, honest and useful
  # here: --diagnose installs nothing. Guarded: a stale bootstrap may not have fetched
  # probe.sh. Sets PROBE_*/INSTALL_TIER, which the 00-host.txt section below records. The
  # panel is shown here, where host_audit would put it in the log on a terminal.
  # The substrate resolves first: the tier classifier reads it (a Mac is the macOS node
  # only once it resolves k3s), and --diagnose runs before install-k8s.sh's own resolve.
  if declare -F tb_substrate_resolve >/dev/null 2>&1; then
    tb_substrate_resolve
  fi
  if declare -F render_host_audit >/dev/null 2>&1; then
    run_host_probes
    render_host_audit
  fi

  # ── host / versions ──
  {
    echo "# tracebloc diagnose ($ts)"
    echo "OS:   $(uname -s) $(uname -r)"
    echo "ARCH: $(uname -m)"
    echo "TRACEBLOC_ENV: ${TRACEBLOC_ENV:-<unset>}   CLUSTER_NAME: $cn   NAMESPACE: $ns"
    echo "CLIENT VERSION: ${cver:-unknown}"
    echo; echo "## versions"
    has kubectl && kubectl version --client 2>/dev/null
    has helm    && helm version --short 2>/dev/null
    echo; echo "## cpu / mem / disk"
    if [[ "$(uname -s)" == "Darwin" ]]; then
      echo "ncpu=$(sysctl -n hw.ncpu 2>/dev/null)  memsize=$(sysctl -n hw.memsize 2>/dev/null)"
    else
      echo "nproc=$(unset OMP_NUM_THREADS OMP_THREAD_LIMIT; nproc 2>/dev/null)"; grep -i MemTotal /proc/meminfo 2>/dev/null
    fi
    # A pipe on purpose. run_diagnose sets `set +e` at its top so
    # no step can abort the bundle, so the 141 the conversion guards against
    # cannot fire here — and `head -20` STREAMS, where capturing df in full would
    # block the whole bundle on an unresponsive NFS/overlay mount. No marker
    # needed: the guard reads `set +e` and does not flag this region.
    df -h 2>/dev/null | head -20
    # Install-tier readout (set by host_audit above; plain for the bundle).
    if declare -F run_host_probes >/dev/null 2>&1; then
      echo; echo "## install tier"
      echo "INSTALL_TIER=${INSTALL_TIER:-?}  reason=${INSTALL_TIER_REASON:-?}"
      echo "privilege=${PROBE_PRIVILEGE:-?}"
    fi
  } > "$d/00-host.txt" 2>&1

  # ── kubectl overview + per-pod detail ──
  _diag_collect_kubectl "$d" "$ns" "$kt"

  # ── helm (redacted afterwards) ──
  _diag_collect_helm "$d" "$ns"

  # ── install artifacts (copied, redacted afterwards) ──
  cp "$base"/install-*.log "$d/" 2>/dev/null
  # The installer's values file holds clientPassword: shown the way the stored values are.
  if [[ -f "$base/values.yaml" ]]; then
    { echo "# ${base}/values.yaml (values outside TB_DIAG_VALUES_KEEP: ${TB_DIAG_VALUE_HIDDEN})"
      _diag_values_view < "$base/values.yaml"; } > "$d/values.yaml" 2>/dev/null
  fi

  # ── proxy / env ──
  # A proxy URL may carry a password: written with bash -x held off (output.sh), so the
  # trace does not show it; _redact_tree takes it out of the file below.
  { _tb_trace_off; } 2>/dev/null
  {
    echo "## proxy environment"
    local v
    for v in HTTP_PROXY HTTPS_PROXY NO_PROXY http_proxy https_proxy no_proxy; do
      echo "$v=${!v:-<unset>}"
    done
  } > "$d/05-proxy.txt" 2>&1
  _tb_trace_on

  # ── REDACT every collected file, THEN archive ──
  _diag_archive "$outdir" "tracebloc-diagnose-$ts" "$base/tracebloc-diagnose-$ts.tgz"
}

# _diag_archive OUTDIR NAME BUNDLE -- run_diagnose's last stage: redact OUTDIR/NAME, archive
# it as BUNDLE, delete OUTDIR. Says "saved" only when every file was redacted and tar
# succeeded; otherwise no archive stays and the status is 1.
_diag_archive() {
  local outdir="$1" name="$2" bundle="$3" failed=""
  if ! _redact_tree "$outdir/$name"; then
    failed="Could not remove credentials from every collected file, so no diagnostics archive was written."
  elif ! tar -czf "$bundle" -C "$outdir" "$name" 2>/dev/null || [[ ! -f "$bundle" ]]; then
    rm -f "$bundle" 2>/dev/null
    failed="Could not create the diagnostics archive."
  fi
  rm -rf "$outdir" 2>/dev/null
  tb_scratch_reap

  echo ""
  if [[ -n "$failed" ]]; then
    echo "  $failed" >&2
    echo "  Check the free disk space in ${TMPDIR:-/tmp} and ${bundle%/*}, then run --diagnose again." >&2
    return 1
  fi
  success "Diagnostics saved (credentials redacted):"
  echo "    $bundle"
  hint "Send this file to tracebloc support — it has logs + status with passwords removed."
  return 0
}
