#!/usr/bin/env bash
#
#  list-images.sh — the COMPLETE set of images an install pulls.
#
#  WHY THIS EXISTS. INSTALL.md told a blocked-registry operator to enumerate the
#  pull set with:
#
#      helm template tracebloc/client | grep -oE 'image: "[^"]+"' | sort -u
#
#  That command is wrong in three separate ways, all measured on develop:
#
#    1. IT ERRORS. With default values `helm template ./client` exits 1 on
#       `storageClass.provisioner is required` and then on `clientId is
#       required`. The operator gets a stack of Helm errors, not a list. If they
#       redirect stderr they get SILENCE, which reads as "no images to mirror".
#    2. IT CANNOT SEE RUN-TIME-SPAWNED IMAGES. The 32 `tracebloc/client-<task>-
#       <arch>` training images and the ingestor are named by jobs-manager at
#       spawn time, not by any chart template. `grep -c 'client-'` over the
#       rendered output is 0.
#    3. IT MISSES CONDITIONAL TEMPLATES. The GPU device plugins render only when
#       `gpu.devicePlugin.enabled=true`, which is not the default -- so a GPU
#       site enumerating with defaults silently omits them.
#
#  The consequence is the expensive kind: the control plane comes up completely
#  clean on a mirror, `helm test` passes, the install is signed off -- and the
#  FIRST EXPERIMENT ImagePullBackOffs on an image nobody was told to copy.
#
#  WHAT IS *NOT* BROKEN, because it was the ticket's headline claim and it is
#  false: `global.imageRegistry` DOES re-home the training images. The chart
#  derives `JOB_IMAGE_HOST` from it (templates/jobs-manager-deployment.yaml) and
#  `client/tests/global_image_registry_test.yaml` asserts exactly that, as it
#  does for `INGESTOR_IMAGE_REPOSITORY`. So the operator must NOT be told to set
#  `JOB_IMAGE_HOST` by hand -- it is derived, and setting it would be one more
#  thing to get wrong. The defect is knowing WHAT TO COPY, not how to re-home it.
#
#  EVERYTHING HERE IS DERIVED (CLAUDE.md rule 1). A hand-written list of 32 image
#  names would drift the first time a task is renamed -- and
#  exactly that drift already went unnoticed for months.
#
#    chart images   <- `helm template` on YOUR values, so conditionals resolve
#                      -- the torch parent included: on a GPU-capable edge whose
#                      training map renders, the chart carries the installer's
#                      prepull Job (ConfigMap <release>-training-prepull) as YAML
#                      text, and its `image:` line is read with the rest. A mirror
#                      that declares itself in images.training.digestRegistry
#                      must hold that parent at that digest, or the prepull
#                      waits out its deadline and nothing is warmed.
#    mirror prefix  <- the rendered JOB_IMAGE_HOST
#    ingestor       <- the rendered INGESTOR_IMAGE_REPOSITORY + TAG/DIGEST
#    training tasks <- Docker Hub's `client-*` repository list for the namespace
#                      (the NAMES; the host prefix is the rendered JOB_IMAGE_HOST,
#                      ghcr.io by chart default since the GHCR migration -- the
#                      images are dual-published under the same names, and GHCR
#                      has no anonymous repository-list endpoint to derive from)
#
#  FAILS CLOSED (rule 3). A failed render, an unreadable registry, or a task
#  enumeration of zero is an ERROR, not an empty section. "We could not tell"
#  must never print as "nothing to mirror" -- that is the bug this replaces.
#
#  USAGE
#    scripts/list-images.sh [--env prod|stg] [--chart <path-or-ref>] [-- <helm args>]
#
#    # a real mirrored install, enumerated with the operator's own values:
#    scripts/list-images.sh --env prod -- -f my-values.yaml --set global.imageRegistry=mirror.corp.example
#
#  TRACEBLOC_TASK_REPOS may hold a newline- or space-separated task-repo list to
#  bypass the registry call (used by the test suite; also an escape hatch on a
#  host that cannot reach the registry at all).
#
#  TRACEBLOC_REGISTRY_URL overrides the repository-list endpoint (a private
#  mirror of it, or a fixture in the test suite). TRACEBLOC_REGISTRY_NAMESPACE
#  overrides the namespace the task repos live under.

set -euo pipefail

ENV_TAG=""          # empty => derive from the render's CLIENT_ENV
ENV_TAG_EXPLICIT=0  # set when the operator passed --env
CHART=""
HELM_ARGS=()

while [ $# -gt 0 ]; do
  case "$1" in
    --env)   ENV_TAG="${2:?--env needs a value}"; ENV_TAG_EXPLICIT=1; shift 2 ;;
    --chart) CHART="${2:?--chart needs a value}"; shift 2 ;;
    --)      shift; HELM_ARGS=("$@"); break ;;
    # The WHOLE header, not a fixed slice. `sed -n '2,50p'` stopped at line 50
    # while USAGE sits at 53 and the TRACEBLOC_* seams at 58-66, so --help cut
    # off mid-sentence and named neither -- the operator asking how to run this
    # was shown everything except how to run it. Same defect, same cause as
    # resolve-training-digests.sh's `2,45p` (a hard-coded
    # range silently drops whatever the header grows past it. This reads to the
    # first non-comment line instead, so the slice cannot drift.
    # Captured, not piped: under `set -o pipefail` an early-closing reader turns
    # SIGPIPE into exit 141 and this repo has a dedicated check for that class.
    -h|--help) awk 'NR > 1 { if (!/^#/) exit; sub(/^##? ?/, ""); print }' "$0"; exit 0 ;;
    *) echo "list-images: unknown argument '$1'" >&2; exit 2 ;;
  esac
done

if [ "$ENV_TAG_EXPLICIT" -eq 1 ]; then
  case "$ENV_TAG" in
    prod|stg) ;;
    dev) echo "list-images: --env dev: the dev environment was retired; use staging (--env stg)" >&2; exit 2 ;;
    *) echo "list-images: --env must be prod or stg (got '$ENV_TAG')" >&2; exit 2 ;;
  esac
fi

ROOT=$(cd "$(dirname "$0")/.." && pwd)
[ -n "$CHART" ] || CHART="$ROOT/client"

# curl_secure() carries the repo's TLS floor and timeout bounds.
# A bare `curl` here would be an unbounded, un-floored fetch, and the style guard
# rejects one by name -- correctly: this call reaches the public internet.
# The core modules, in the order install-k8s.sh sources them,
# less kube.sh and record.sh: curl_secure() and what it reaches read neither.
# shellcheck source=scripts/lib/settings.sh
. "$ROOT/scripts/lib/settings.sh"
# shellcheck source=scripts/lib/output.sh
. "$ROOT/scripts/lib/output.sh"
# shellcheck source=scripts/lib/progress.sh
. "$ROOT/scripts/lib/progress.sh"
# shellcheck source=scripts/lib/errors.sh
. "$ROOT/scripts/lib/errors.sh"
# shellcheck source=scripts/lib/retry.sh
. "$ROOT/scripts/lib/retry.sh"
# shellcheck source=scripts/lib/download.sh
. "$ROOT/scripts/lib/download.sh"
# shellcheck source=scripts/lib/root.sh
. "$ROOT/scripts/lib/root.sh"
# shellcheck source=scripts/lib/host.sh
. "$ROOT/scripts/lib/host.sh"
# shellcheck source=scripts/lib/substrate.sh
. "$ROOT/scripts/lib/substrate.sh"

# docs/INSTALL.md tells TLS-inspecting sites to export TRACEBLOC_CA_BUNDLE, and
# the fetch-failure remedy below names it -- but curl_secure() reads only curl's
# own CURL_CA_BUNDLE / SSL_CERT_FILE, and the installer's wire_ca_trust() lives
# in lib/cluster.sh, which this script does not source. So an operator who had
# already set the documented variable still got an x509 failure and was pointed
# at a knob that was on and inert .
#
# ONLY IF UNSET. These vars REPLACE the trust store rather than adding to it, so
# an explicit CURL_CA_BUNDLE is the operator's deliberate choice and must win.
ca_bundle_mapped=0
if [ -n "${TRACEBLOC_CA_BUNDLE:-}" ] && [ -z "${CURL_CA_BUNDLE:-}" ]; then
  export CURL_CA_BUNDLE="$TRACEBLOC_CA_BUNDLE"
  ca_bundle_mapped=1
fi

command -v helm >/dev/null 2>&1 || { echo "list-images: helm is required" >&2; exit 1; }

# ---------------------------------------------------------------------------
# 1. The chart-rendered set.
#
# The two values below are required by the chart and carry no defaults, so a
# bare `helm template` errors. They are placeholders for ENUMERATION ONLY --
# image names do not depend on them. They go in with --set, which wins over the
# operator's own `-- -f values.yaml`. Passing them is what turns the doc's error into a list.
# ---------------------------------------------------------------------------
RENDER=$(mktemp); ERRLOG=$(mktemp); CURLERR=$(mktemp)
# CURLERR is created here, with the other scratch files, so the ONE trap covers
# it. It was previously mktemp'd inside the paging loop and removed by explicit
# `rm -f`, which a SIGINT mid-fetch skipped.
trap 'rm -f "$RENDER" "$ERRLOG" "$CURLERR"' INT TERM HUP
# _tb_done: macOS /bin/bash 3.2 exits 0 when `set -u` aborts under an EXIT trap, so the
# trap turns a 0 nobody sentinelled into 1; every intended exit sets it first.
_tb_done=0 _tb_rc=0
trap '_tb_rc=$?; rm -f "$RENDER" "$ERRLOG" "$CURLERR"; if [ "$_tb_rc" -eq 0 ] && [ "${_tb_done:-}" != 1 ]; then _tb_rc=1; fi; exit "$_tb_rc"' EXIT

# THE KUBERNETES VERSION THE RENDER CLAIMS. `helm template`
# has no cluster to ask, so without --kube-version it claims helm's built-in default,
# and helm before 3.17 defaults below the chart's kubeVersion floor (3.15: v1.30), so
# the render is refused before any image is read. The images do not depend on it, so
# a local chart is rendered at its own floor unless the caller passed --kube-version.
KUBE_ARGS=()
case " ${HELM_ARGS[*]+"${HELM_ARGS[*]}"} " in
  *" --kube-version "* | *" --kube-version="*) ;;
  *)
    if [ -r "$CHART/Chart.yaml" ]; then
      kube_floor=$(sed -nE 's/^kubeVersion:[[:space:]]*["'\'']?>=[[:space:]]*v?([0-9]+\.[0-9]+(\.[0-9]+)?).*$/\1/p' "$CHART/Chart.yaml")
      [ -z "$kube_floor" ] || KUBE_ARGS=(--kube-version "$kube_floor")
    fi
    ;;
esac

# THE COLLECTOR RENDERS ONLY ON A YES to usage reporting, which the installer passes
# and the operator's values do not hold, so the pull set is rendered as answered yes.
render_chart() {   # EXTRA-HELM-ARGS... ; the operator's own args come last
  helm template "$CHART" \
    "${KUBE_ARGS[@]+"${KUBE_ARGS[@]}"}" \
    --set storageClass.create=false \
    --set clientId=enumerate-only \
    --set clientPassword=enumerate-only \
    "$@" \
    "${HELM_ARGS[@]+"${HELM_ARGS[@]}"}" >"$RENDER" 2>"$ERRLOG"
}

rendered=0
if render_chart --set telemetryCollector.usageReporting.answer=yes; then
  rendered=1
elif grep -q usageReporting "$ERRLOG" && render_chart; then
  rendered=1   # an older --chart whose schema has no usage-reporting answer
fi
if [ "$rendered" != 1 ]; then
  echo "list-images: helm template failed, so the pull set is UNKNOWN." >&2
  echo "  Refusing to print a partial list -- an incomplete mirror is the failure" >&2
  echo "  this tool exists to prevent." >&2
  sed 's/^/  helm: /' "$ERRLOG" >&2
  exit 1
fi

# `- image:` COUNTS. A container written as a one-line list item puts the dash
# and the key on the same line, and an anchor that allows only whitespace before
# `image:` drops it silently -- which is this tool's own completeness claim
# failing. client/templates/mysql-deployment.yaml renders the mysql pod's main
# container exactly that way, so `tracebloc/mysql-client` -- a control-plane
# image -- was missing from every mirror set this script produced, and the mysql
# pod ImagePullBackOffs on a blocked-registry install: precisely the failure
# the mirror check exists to prevent.
# scripts/tests/mirror-enumeration-complete.sh now compares this extraction
# against a PyYAML walk of the same render, so a third YAML form cannot slip
# past the way this one did.
# `|| true`: a no-match `grep` exits 1, which `pipefail` propagates and `set -e`
# turns into a script abort HERE — before the empty check below, making its
# fail-loud diagnostic dead code. Survive the empty case so the
# check runs and prints the actionable message, exactly as line 338 does.
chart_images=$(grep -hoE '^[[:space:]]*(-[[:space:]]+)?image:[[:space:]]*"?[^"[:space:]]+' "$RENDER" \
               | sed -E 's/^[[:space:]]*(-[[:space:]]+)?image:[[:space:]]*"?//' | sort -u) || true

if [ -z "$chart_images" ]; then
  echo "list-images: the render produced no image: lines at all, which cannot be" >&2
  echo "  right for this chart. Refusing to report an empty pull set." >&2
  exit 1
fi

# The prefix jobs-manager stamps onto spawned images, read from the render rather
# than reconstructed -- so a mirror set via global.imageRegistry is reflected here
# automatically, and this tool cannot disagree with the chart about it.
# `awk ... exit` rather than piping into an early-closing reader: such a reader
# sends SIGPIPE upstream, and under `set -o pipefail` that becomes exit 141 and
# kills the whole script. This repo has a dedicated
# `quality / pipefail early-close` check for that class -- and
# the first version of this script tripped it in four places.
# Scans forward to the first `value:` after the `name:`, rather than taking the
# next line. Helm PRESERVES TEMPLATE COMMENTS in rendered output, and
# INGESTOR_IMAGE_REPOSITORY carries six lines of them between its name and its
# value -- so "the next line" returned a comment and the ingestor entry came out
# as prose with a digest glued on. Measured, not guessed: /tmp render line 2351.
# The name ends at a non-name character: with the canonical read first, an
# unbounded match would take `TRACEBLOC_ENV` from a `TRACEBLOC_ENV_<X>` entry
# rendered above it -- a prefix-sharing name, silently the wrong value.
first_env_value() {   # $1 = env var name; prints the rendered value, or nothing
  awk -v want="name: $1([^A-Za-z0-9_]|\$)" '
    $0 ~ want { found = 1; next }
    found && /^[[:space:]]*value:/ {
      sub(/^[[:space:]]*value:[[:space:]]*/, "")
      gsub(/^"|"$/, "")
      print; exit
    }
    found && /^[[:space:]]*- name:/ { exit }   # ran past the entry: no value
  ' "$RENDER"
}

# Settings naming: the chart sets each of these under its
# TRACEBLOC_ canonical beside the legacy name, and a render of an OLDER chart
# (an operator's pinned --chart ref) carries the legacy name alone. So the
# canonical is read first and the legacy name is the fallback -- a blank or
# absent canonical leaves the legacy value exactly as before. Legacy reads go
# with the legacy names, remove_by 2027-06-30.
env_value_alias() {   # $1 = canonical, $2 = legacy; prints the first non-empty value
  local v
  v=$(first_env_value "$1")
  [ -n "$v" ] || v=$(first_env_value "$2")
  printf '%s\n' "$v"
}

job_host=$(env_value_alias TRACEBLOC_JOB_IMAGE_HOST JOB_IMAGE_HOST)
[ -n "$job_host" ] || { echo "list-images: TRACEBLOC_JOB_IMAGE_HOST/JOB_IMAGE_HOST is absent from the render, so the training-image host is UNKNOWN." >&2; exit 1; }

ing_repo=$(env_value_alias TRACEBLOC_INGESTOR_IMAGE_REPOSITORY INGESTOR_IMAGE_REPOSITORY)
ing_tag=$(env_value_alias TRACEBLOC_INGESTOR_IMAGE_TAG INGESTOR_IMAGE_TAG)
ing_digest=$(env_value_alias TRACEBLOC_INGESTOR_IMAGE_DIGEST INGESTOR_IMAGE_DIGEST)
[ -n "$ing_repo" ] || { echo "list-images: TRACEBLOC_INGESTOR_IMAGE_REPOSITORY/INGESTOR_IMAGE_REPOSITORY is absent from the render." >&2; exit 1; }

# ---------------------------------------------------------------------------
# The training-image TAG comes from the render, not from a default.
#
# Bugbot, High, and correct: the first version defaulted --env to prod and
# stamped that onto the task images while every other line in the output came
# from the render. A values file selecting `stg` therefore produced `:prod` task
# images beside `:stg` control-plane images -- the operator mirrors the wrong
# training set and the first non-prod experiment ImagePullBackOffs. That is the
# exact failure this tool exists to prevent, reintroduced by the one value that
# was not derived (rule 1).
#
# CLIENT_ENV is what jobs-manager stamps as the tag, so it is the authority.
# --env stays as an explicit override for enumerating a DIFFERENT environment
# than the values describe, but a disagreement is reported rather than silently
# resolved: a mismatch is far more likely a mistake than an intention.
# ---------------------------------------------------------------------------
rendered_env=$(env_value_alias TRACEBLOC_ENV CLIENT_ENV)   # the stage canonical is TRACEBLOC_ENV (the canon wins)

if [ -z "$ENV_TAG" ]; then
  if [ -z "$rendered_env" ]; then
    echo "list-images: TRACEBLOC_ENV/CLIENT_ENV is absent from the render, so the training-image tag is UNKNOWN." >&2
    echo "  Refusing to guess: a wrong tag mirrors the wrong training set, which is the" >&2
    echo "  failure this tool exists to prevent. Pass --env prod|stg to state it." >&2
    exit 1
  fi
  ENV_TAG="$rendered_env"
elif [ -n "$rendered_env" ] && [ "$rendered_env" != "$ENV_TAG" ]; then
  echo "list-images: --env says '$ENV_TAG' but the render's CLIENT_ENV says '$rendered_env'." >&2
  echo "  Those produce different training images. Drop --env to follow the values" >&2
  echo "  (the usual case), or fix the values if '$ENV_TAG' is what you meant." >&2
  exit 2
fi

case "$ENV_TAG" in
  prod|stg) ;;
  *) echo "list-images: resolved environment '$ENV_TAG' is not one of prod|stg." >&2; exit 1 ;;
esac

# ---------------------------------------------------------------------------
# 2. The run-time-spawned training images.
#
# The task list lives in NEITHER the chart nor this repo -- jobs-manager builds
# `tracebloc/client-<task>-<arch>` from the experiment's category. The registry's
# own repository list is therefore the authority available here, and it is the
# right one for mirroring: what is PUBLISHED is what can be copied. (A host that
# cannot reach the registry cannot mirror from it either, so needing registry
# access for this step is not an extra constraint.)
# ---------------------------------------------------------------------------
# The registry namespace the task repositories live under. It is the SAME value
# used to query the repository list below, so the printed path and the
# enumeration cannot disagree about it. jobs-manager builds
# `tracebloc/client-<task>-<arch>` (client-runtime/jobs_manager.py:292) and
# prefixes JOB_IMAGE_HOST, so the full path is <host><namespace>/<repo>:<env>.
# The first version dropped the namespace and printed
# `docker.io/client-<task>-cpu`, which does not exist.
REGISTRY_NAMESPACE="${TRACEBLOC_REGISTRY_NAMESPACE:-tracebloc}"
task_repos=""

if [ -n "${TRACEBLOC_TASK_REPOS:-}" ]; then
  task_repos=$(printf '%s\n' "$TRACEBLOC_TASK_REPOS" | tr ' ' '\n' | sed '/^$/d' | sort -u)
else
  command -v curl >/dev/null 2>&1 || { echo "list-images: curl is required to enumerate task images (or set TRACEBLOC_TASK_REPOS)" >&2; exit 1; }
  # Preflighted rather than discovered mid-loop: an absent interpreter used to be
  # indistinguishable from "the registry returned no more pages".
  command -v python3 >/dev/null 2>&1 || { echo "list-images: python3 is required to parse the registry response (or set TRACEBLOC_TASK_REPOS)" >&2; exit 1; }
  page_n=1
  # Overridable so the fail-closed path below is TESTABLE, and so a site with a
  # private mirror of the repository list can point at it. Without a knob here the
  # refusal could only be reasoned about, never exercised -- and an unexercised
  # guard is indistinguishable from one that does not work (rule 5). Note that
  # settings.sh prepends the system PATH, so stubbing `curl` is not an option.
  # Docker Hub is queried for the repository NAMES whatever host the render
  # stamps (ghcr.io by chart default): GHCR exposes no anonymous repository-list
  # endpoint, and the training images are dual-published under the same names,
  # so the names agree. A site that blocks Docker Hub but reaches the rendered
  # host still enumerates via TRACEBLOC_REGISTRY_URL or TRACEBLOC_TASK_REPOS.
  page="${TRACEBLOC_REGISTRY_URL:-https://hub.docker.com/v2/repositories/${REGISTRY_NAMESPACE}/?page_size=100}"
  while [ -n "$page" ]; do
    # curl's OWN stderr is kept and shown. Bugbot, medium, and it matters here
    # more than usual: this script exists for blocked-registry and TLS-inspecting
    # sites, and behind a break-and-inspect proxy the real failure is the CA
    # trust path, not a missing task list. Discarding the diagnostic and
    # suggesting TRACEBLOC_TASK_REPOS showed the operator the ONE remedy that
    # cannot help -- the same "clean symptom, wrong cause" shape the mirror
    # check is about. The parse branch below already printed the response body; this one
    # printed nothing.
    # The three `# style-guard: allow` markers below are on lines where `curl`
    # appears inside a MESSAGE, not as a command. check-style.sh's rule 3 greps
    # `\bcurl\b` and exempts comment lines but not string literals, so a
    # diagnostic that names the tool trips the rule that exists to stop calling
    # the tool directly. The documented opt-out is the right lever; rewording the
    # messages to dodge the grep would make them worse for the operator.
    : >"$CURLERR"   # reused across pages; truncate rather than re-mktemp
    if ! body=$(curl_secure -fsS "$page" 2>"$CURLERR"); then
      echo "list-images: could not read the registry repository list, so the training-image set is UNKNOWN." >&2
      echo "  Refusing to print a list that omits them." >&2
      if [ -s "$CURLERR" ]; then
        sed 's/^/  curl: /' "$CURLERR" >&2   # style-guard: allow
      else
        echo "  curl produced no diagnostic (exit status only)." >&2   # style-guard: allow
      fi
      # The remedies, most-likely first for the sites this tool serves. Named
      # rather than left to the operator to infer: docs/INSTALL.md documents
      # TRACEBLOC_CA_BUNDLE for exactly the x509 case, and an operator reading
      # "set TRACEBLOC_TASK_REPOS" would never reach it.
      case "$(tr -d '\n' <"$CURLERR")" in
        *certificate*|*x509*|*"SSL"*|*"TLS"*)
          # FOUR states, not two .
          # Telling an operator who already exported a bundle to "point curl at your
          # CA bundle" is telling them to do the thing they did. What the message has
          # to name is the file curl ACTUALLY opened, and TRACEBLOC_CA_BUNDLE alone
          # cannot answer that: with only CURL_CA_BUNDLE set, the documented knob is
          # unset and inert, and the bundle that really failed went unnamed.
          echo "  This looks like a TLS trust failure rather than a blocked registry." >&2
          if [ "$ca_bundle_mapped" -eq 1 ]; then
            echo "  TRACEBLOC_CA_BUNDLE is set (${TRACEBLOC_CA_BUNDLE}) and this script mapped it" >&2
            echo "  onto CURL_CA_BUNDLE, so that bundle does not cover this host -- check it." >&2
          elif [ -n "${CURL_CA_BUNDLE:-}" ] && [ -n "${TRACEBLOC_CA_BUNDLE:-}" ]; then
            echo "  TRACEBLOC_CA_BUNDLE is set (${TRACEBLOC_CA_BUNDLE}) but CURL_CA_BUNDLE was" >&2
            echo "  ALREADY set (${CURL_CA_BUNDLE}), and that one wins -- the TRACEBLOC one is" >&2
            echo "  on and inert. Check that bundle, or unset CURL_CA_BUNDLE to let this map." >&2
          elif [ -n "${CURL_CA_BUNDLE:-}" ]; then
            echo "  CURL_CA_BUNDLE is set (${CURL_CA_BUNDLE}) and the fetch used it, so that bundle does" >&2
            echo "  not cover this host -- check it. Setting TRACEBLOC_CA_BUNDLE now would be inert:" >&2
            echo "  the mapping is only-if-unset, so yours keeps winning." >&2
          else
            echo "  Point the fetch at your corporate CA bundle and retry:" >&2
            echo "    export TRACEBLOC_CA_BUNDLE=/path/to/corporate-ca.pem   # or CURL_CA_BUNDLE" >&2
          fi
          echo "  See the TLS-inspecting network notes in docs/INSTALL.md." >&2 ;;
        *"Could not resolve"*|*"resolve host"*)
          echo "  DNS did not resolve the registry host. If this site blocks it outright," >&2
          echo "  set TRACEBLOC_REGISTRY_URL to a reachable mirror of the repository list," >&2
          echo "  or TRACEBLOC_TASK_REPOS to the task-repo list itself." >&2 ;;
        *)
          echo "  If the registry is unreachable from this host by design, set" >&2
          echo "  TRACEBLOC_REGISTRY_URL to a mirror of the repository list, or" >&2
          echo "  TRACEBLOC_TASK_REPOS to the task-repo list itself." >&2 ;;
      esac
      exit 1
    fi
    # FAILS CLOSED (rule 3). Bugbot, High, and correct: the first version wrote
    # `2>/dev/null || echo ""` and `|| true` here, and never preflighted python3.
    # A missing interpreter, a truncated body, or a later page that failed to
    # parse all read as "no more names" -- so after ONE successful page the
    # script printed a PARTIAL training list and exited 0. A partial list is
    # worse than no list: it looks complete and mirrors the wrong set.
    #
    # One interpreter call now emits the next-page URL and the names together,
    # so a parse failure cannot half-succeed, and its exit status is checked.
    parsed=$(printf '%s' "$body" | python3 -c '
import json, sys
d = json.load(sys.stdin)
print(d.get("next") or "")
for r in d.get("results", []):
    print(r["name"])
' 2>/dev/null) || {
      echo "list-images: could not parse the registry response for page ${page_n}, so the" >&2
      echo "  training-image set is INCOMPLETE and therefore UNKNOWN. Refusing to print a" >&2
      echo "  partial list -- that is exactly the failure this tool exists to prevent." >&2
      echo "  Set TRACEBLOC_TASK_REPOS to bypass the registry entirely." >&2
      # The interpreter's own traceback is suppressed in favour of this: the
      # first bytes of what actually came back are the useful diagnostic (an
      # HTML error page, a rate-limit notice, an empty body). Suppressing
      # STDERR is safe precisely because the EXIT STATUS is checked -- the
      # original defect was `|| echo ""`, which discarded the status.
      printf '  first 200 bytes of the response: %s\n' "$(printf '%s' "${body:0:200}")" >&2
      exit 1
    }
    page="${parsed%%$'\n'*}"
    names="${parsed#*$'\n'}"
    [ "$names" = "$parsed" ] && names=""   # single-line response: no names at all
    task_repos=$(printf '%s\n%s\n' "$task_repos" "$names" | sed '/^$/d' | grep -E '^client-' | sort -u || true)
    page_n=$((page_n + 1))
    if [ "$page_n" -gt 50 ]; then
      echo "list-images: registry pagination did not terminate after 50 pages. Refusing to" >&2
      echo "  loop forever or to print whatever was collected so far." >&2
      exit 1
    fi
  done
fi

if [ -z "$task_repos" ]; then
  echo "list-images: enumerated ZERO training-image repositories." >&2
  echo "  That is not a plausible answer for this product, and an empty section" >&2
  echo "  here is precisely the failure this tool exists to prevent. Refusing." >&2
  exit 1
fi

# ---------------------------------------------------------------------------
# 3. Output.
# ---------------------------------------------------------------------------
n_chart=$(printf '%s\n' "$chart_images" | sed '/^$/d' | wc -l | tr -d ' ')
n_task=$(printf '%s\n' "$task_repos" | sed '/^$/d' | wc -l | tr -d ' ')

echo "# Complete pull set for this install (chart + run-time-spawned)."
echo "# Copy each into your mirror under the SAME repository path and tag/digest."
echo "#"
echo "# ${n_chart} chart image(s), ${n_task} training image(s), 1 ingestor."
echo "# Training images and the ingestor are spawned by jobs-manager at run time"
echo "# and are invisible to \`helm template\` -- that is why this script exists."
echo
echo "# --- rendered by the chart ---"
printf '%s\n' "$chart_images"
echo
echo "# --- spawned at run time: ingestor ---"
if [ -n "$ing_digest" ]; then
  echo "${ing_repo}@${ing_digest}"
else
  echo "${ing_repo}:${ing_tag}"
fi
echo
echo "# --- spawned at run time: training images (tag :${ENV_TAG}) ---"
printf '%s\n' "$task_repos" | while IFS= read -r r; do
  [ -n "$r" ] && echo "${job_host}${REGISTRY_NAMESPACE}/${r}:${ENV_TAG}"
done

# _tb_done: the normal end -- keep its status.
# shellcheck disable=SC2320 # the last command's status is the one to keep
_tb_rc=$?; _tb_done=1; exit "$_tb_rc"
