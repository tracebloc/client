#!/usr/bin/env bash
{  # one compound command: a download cut short is a syntax error, so nothing in it runs and bash exits non-zero
# =============================================================================
#  Bootstrap installer — downloads the installer sub-scripts from GitHub and
#  runs install-k8s.sh.
#
#  SUPPLY-CHAIN HARDENING
#  ----------------------
#  This is the most privileged code in the whole product: the sub-scripts it
#  fetches mint the machine credential, write it to disk, and run Helm. So the
#  fetch is verified, not trusted:
#
#    1. Pin to one release tag (REF), not a mutable branch. A tag or its assets
#       could still be replaced, so what is trusted is the manifest signed for
#       that tag (2, 3), not the place it came from. The release pipeline bumps
#       the default REF below on each release (see docs/SUPPLY_CHAIN.md), so
#       `curl | bash` of THIS script pins every sub-script to its own tag.
#    2. Fetch a signed manifest (manifest.sha256) listing the expected sha256 of
#       every sub-script, verify each file against it, and ABORT on any mismatch
#       or missing entry — BEFORE install-k8s.sh (and thus provision.sh / Helm)
#       runs.
#    3. Anchor the manifest's authenticity with a cosign keyless signature
#       (same Sigstore machinery the CLI binary already uses). On the default
#       path the signature is REQUIRED: if cosign is unavailable AND cannot be
#       bootstrapped, the install fails closed rather than silently degrading to
#       a checksum fetched over the same channel an on-path attacker controls.
#
#  Usage (macOS / Linux):
#    curl -fsSL https://github.com/tracebloc/client/releases/latest/download/install.sh | bash
#    bash <(curl -fsSL https://tracebloc.io/i.sh)
#  (Only the release asset is stamped with its pinned tag. The raw.githubusercontent
#   .../main/scripts/... copy is this file unstamped, so it refuses to run — never
#   hand a customer that URL.)
#
#  Developer / unreleased-branch override (UNVERIFIED — not for customers). The
#  sub-scripts are fetched from the raw TREE of TRACEBLOC_SOURCE_REPO (default
#  tracebloc/client, which carries no scripts/ tree), so point it at a source whose
#  tree is readable — a public fork with your branch pushed:
#    curl -fsSL ... | TRACEBLOC_SOURCE_REPO=<you>/client TRACEBLOC_BRANCH=<branch> TRACEBLOC_ALLOW_UNVERIFIED=1 bash
#  (TRACEBLOC_REF=<vX.Y.Z> pins another release instead.) A source tree served
#  from elsewhere -- a per-commit installer bundle unpacked and served on this
#  machine, say -- is named whole
#  with TRACEBLOC_SOURCE_URL (https, or http to 127.0.0.1 / localhost / [::1]):
#    TRACEBLOC_SOURCE_URL=http://127.0.0.1:8765 TRACEBLOC_ALLOW_UNVERIFIED=1 bash install.sh
#
#  Windows (PowerShell, as the signed-in user; an administrator is needed only
#  once per machine, to enable WSL, and the installer names that one step):
#    irm https://github.com/tracebloc/client/releases/latest/download/install.ps1 | iex
# =============================================================================
set -euo pipefail

# ── Minimal colours for THIS script's own output ─────────────────────────────
# output.sh (which owns the shared colour palette + helpers) is one of the files
# this bootstrap is about to fetch and verify, so it isn't sourced yet. Define a
# small local palette, disabled under the same rule as output.sh's: stdout not a
# terminal, NO_COLOR, TERM=dumb or TRACEBLOC_PLAIN=1. _tb_anim says
# whether this script's own spinner frames may redraw in place; plain, each step
# prints one static line instead.
if [[ -t 1 && -z "${NO_COLOR:-}" && "${TERM:-}" != "dumb" \
      && "${TRACEBLOC_PLAIN:-}" != "1" ]]; then
  _B=$'\033[1m'; _C=$'\033[0;36m'; _D=$'\033[2m'; _G=$'\033[0;32m'; _R=$'\033[0m'
  _tb_anim=1
else
  _B=""; _C=""; _D=""; _G=""; _R=""
  _tb_anim=0
fi

# The bootstrap's live line: on a terminal a spinner with the time spent, redrawn in
# place by a background ticker until _tb_boot_live_end; plain, nothing (the copy has
# no line for these waits, only their ✔). Mirrors progress.sh's tb_live_quiet.
_tb_boot_live_pid=""; _tb_boot_live_msg=""; _tb_boot_live_t0=0
_tb_boot_live() {
  _tb_boot_live_end
  _tb_boot_live_msg="$1"; _tb_boot_live_t0=$SECONDS
  [[ "$_tb_anim" == 1 ]] || return 0
  tput civis 2>/dev/null || true
  _tb_boot_tick
}
_tb_boot_tick() {
  local msg="$_tb_boot_live_msg" t0="$_tb_boot_live_t0" parent=$$
  (
    trap - ERR; set +e
    frames=('⠋' '⠙' '⠹' '⠸' '⠼' '⠴' '⠦' '⠧' '⠇' '⠏'); i=0
    while kill -0 "$parent" 2>/dev/null; do
      printf '\r\033[K  %s%s%s %s  %s%ss%s' "$_C" "${frames[i]}" "$_R" "$msg" "$_D" "$(( SECONDS - t0 ))" "$_R"
      i=$(( (i + 1) % 10 ))
      sleep 0.12
    done
  ) &
  _tb_boot_live_pid=$!
}
_tb_boot_live_end() {
  if [[ -n "$_tb_boot_live_pid" ]]; then
    _tb_boot_kill
    printf '\r\033[K'
  fi
  # A hold clears the pid but leaves the cursor hidden; the message marks a live line began.
  if [[ -n "$_tb_boot_live_msg" && "$_tb_anim" == 1 ]]; then tput cnorm 2>/dev/null || true; fi
  _tb_boot_live_msg=""
}
# A line printed while the live line runs goes above it.
_tb_boot_hold() {
  [[ -n "$_tb_boot_live_pid" ]] || return 0
  _tb_boot_kill
  printf '\r\033[K'
}
# SIGKILL, never TERM (progress.sh's _tb_live_kill): until the ticker has reset the traps
# it inherited, a TERM runs this script's EXIT trap inside it, whose rm -rf "$TMPDIR"
# deletes the files just fetched (bash 5.2: 21-29 of 1000 stops). No trap catches a KILL.
_tb_boot_kill() {
  kill -KILL "$_tb_boot_live_pid" 2>/dev/null || true
  wait "$_tb_boot_live_pid" 2>/dev/null || true
  _tb_boot_live_pid=""
}
_tb_boot_resume() {
  [[ -n "$_tb_boot_live_msg" && -z "$_tb_boot_live_pid" && "$_tb_anim" == 1 ]] || return 0
  _tb_boot_tick
}

# ── A current folder that no longer exists ───────────────────────────────────
# A terminal left in a folder that was deleted meanwhile makes EVERY new bash
# print "shell-init: error retrieving current directory: getcwd: …" once at
# start-up, and this bootstrap starts install-k8s.sh, which starts more. Four of
# those lines read as the installer failing. The installer
# never needs the caller's folder -- it works in mktemp dirs and ~/.tracebloc --
# so move to $HOME once, say so in one line, and every child starts clean. The
# lines bash printed before this script ran (the shell reading `curl | bash`)
# cannot be taken back. `-d "$PWD"` is false exactly when the folder is gone:
# bash keeps the old path in PWD, and the path no longer resolves. The cd's
# stderr is dropped because bash's own `cd` prints the same getcwd complaint
# while it records OLDPWD; the cd itself succeeds.
if [[ -n "${PWD:-}" && ! -d "$PWD" && -n "${HOME:-}" && -d "$HOME" ]]; then
  cd "$HOME" 2>/dev/null
  echo "${_D}Your current folder no longer exists, so the installer continues from your home folder.${_R}"
fi

# ── Platform gate ────────────────────────────────────────────────────────────
case "$(uname -s)" in
  MINGW*|MSYS*|CYGWIN*)
    echo "[ERROR] Windows detected. Use PowerShell instead:"
    echo "  irm https://tracebloc.io/i.ps1 | iex"
    exit 1 ;;
esac

# ── An argument this installer does not know ────────────────────────────────
# Refused before the early bailout and before anything is downloaded, so a typo
# (`--wipe-dta`) is never taken for nothing and answered with the home screen
# install-k8s.sh refuses the same set again for a direct run.
# unknown_flag_refusal ARG... -- the message for the first argument the installer does not
# know, or nothing when every one is known. A mistyped flag
# (`--wipe-dta`) used to be dropped with no word, so the run went on as if it had not been
# typed. The nearest known flag is named when one is within two edits. Bash 3.2: no
# associative arrays. The known set is the same in install.sh and install-k8s.sh, and
# install-unknown-flag.bats holds the two equal.
unknown_flag_refusal() {
  local _plain="--force --reinstall --reuse-data --wipe-data --diagnose --help -h --print prepare-host --prepare-host"
  local _a _name _k _best="" _bestd=99 _d
  for _a in "$@"; do
    case "$_a" in --data-dir=*) continue ;; esac
    case " $_plain " in *" $_a "*) continue ;; esac
    _name="${_a%%=*}"
    for _k in $_plain --data-dir; do
      _d="$(_flag_distance "$_name" "$_k")"
      if [[ "$_d" -lt "$_bestd" ]]; then _bestd="$_d"; _best="$_k"; fi
    done
    if [[ "$_bestd" -le 2 ]]; then
      [[ "$_best" == "--data-dir" ]] && _best="--data-dir=DIR"
      printf 'Unknown flag %s. Did you mean %s? Nothing was installed. Run with --help to see the flags.' "$_a" "$_best"
    else
      printf 'Unknown flag %s. Nothing was installed. Run with --help to see the flags.' "$_a"
    fi
    return 0
  done
}

# _flag_distance A B -- the edit distance of two short words (Levenshtein, two rows).
_flag_distance() {
  local _s="$1" _t="$2" _i _j _c _m=${#1} _n=${#2}
  local _p=() _q=()
  for ((_j = 0; _j <= _n; _j++)); do _p[_j]=$_j; done
  for ((_i = 1; _i <= _m; _i++)); do
    _q[0]=$_i
    for ((_j = 1; _j <= _n; _j++)); do
      _c=1; [[ "${_s:_i-1:1}" == "${_t:_j-1:1}" ]] && _c=0
      _c=$((_p[_j-1] + _c))
      [[ $((_p[_j] + 1)) -lt $_c ]] && _c=$((_p[_j] + 1))
      [[ $((_q[_j-1] + 1)) -lt $_c ]] && _c=$((_q[_j-1] + 1))
      _q[_j]=$_c
    done
    for ((_j = 0; _j <= _n; _j++)); do _p[_j]=${_q[_j]}; done
  done
  echo "${_p[_n]}"
}
_tb_unknown="$(unknown_flag_refusal "$@")"
if [[ -n "$_tb_unknown" ]]; then
  echo "[ERROR] $_tb_unknown" >&2
  exit 1
fi

# ── Early bailout: already set up and healthy → skip the whole download ──────
# Before fetching ANYTHING, if the tracebloc CLI is already present AND reports a
# healthy setup, there is nothing to download or install — hand straight to the
# home screen. `tracebloc doctor` is the health probe; it is BOUNDED (stock macOS
# has no coreutils `timeout`, so we background + poll + kill on overrun) and its
# EXIT CODE is the gate: an old CLI that doesn't know `doctor` returns non-zero, so
# we simply fall through to a normal install. Skipped on a forced reinstall
# (--force/--reinstall or TRACEBLOC_FORCE_REINSTALL=1), on the dev/unverified path,
# whenever the operator explicitly pinned a REF/BRANCH (an explicit version
# request must always (re)install, never bail), on an explicit substrate
# request (TRACEBLOC_SUBSTRATE, below), and unless the install record names the
# substrate served here (_tb_record_served, below).
_tb_bail_ok=1
_tb_force=0
# The release pin is TRACEBLOC_REF alone and the dev-branch override TRACEBLOC_BRANCH
# alone: an inherited REF or BRANCH is overwritten. Both resolve into the variable
# the rest of this bootstrap reads.
REF="${TRACEBLOC_REF:-}"
BRANCH="${TRACEBLOC_BRANCH:-}"
[[ "${TRACEBLOC_FORCE_REINSTALL:-0}" == "1" ]] && { _tb_bail_ok=0; _tb_force=1; }
[[ "${TRACEBLOC_ALLOW_UNVERIFIED:-0}" == "1" ]] && { _tb_bail_ok=0; _tb_force=1; }
[[ -n "${REF:-}" || -n "${BRANCH:-}" ]] && { _tb_bail_ok=0; _tb_force=1; }
# `tracebloc upgrade` (TRACEBLOC_UPGRADE_CLI=1): the user explicitly asked to bring
# the CLI to the latest release. Skip the healthy bailout so we reach install-k8s.sh,
# whose stop-and-check gate — seeing the same flag — goes on to the normal flow: step
# b brings the CLI to latest and step c moves the node forward. NOT a forced
# reinstall: leave _tb_force at 0. A below-floor CLI is the gate's cli-outdated case
# either way, so the floor keeps its stricter meaning.
[[ "${TRACEBLOC_UPGRADE_CLI:-0}" == "1" ]] && _tb_bail_ok=0
# An explicit substrate request (TRACEBLOC_SUBSTRATE set to anything; empty is
# none, as install-k8s.sh reads it) is install-k8s.sh's to answer, so it skips ONLY
# the bailout, with no _tb_force. install-k8s.sh hands a healthy
# machine on its own substrate to the home screen, and refuses by name a machine
# that runs tracebloc on k3d (reinstall.sh) or a request it cannot serve.
# install-bootstrap.bats reads the variable's name and the substrates from the
# install contract (scripts/spec/install-record.schema.json).
[[ -n "${TRACEBLOC_SUBSTRATE:-}" ]] && _tb_bail_ok=0
# A TRACEBLOC_ variable this bootstrap does not read is not judged here: the known set is
# every installer source's, and none is downloaded yet. It only asks for the name check:
# on a healthy machine the bailout below fetches the installer, which names the setting
# (TRACEBLOC_SETTINGS_CHECK_ONLY: tb_warn_unknown_settings, then it stops, touching
# nothing), and this bootstrap then hands to the home screen as the bailout does. Any
# other machine goes to the full install, whose validate_config names it. The core
# cannot do the handing: a healthy native k3s re-run does not end at the home screen
# there, it moves the node forward (assess_existing_install).
# install-bootstrap.bats holds this list to the names this file reads.
# Only this bootstrap sets it, so one left in the environment is never read as its request.
unset TRACEBLOC_SETTINGS_CHECK_ONLY
_tb_name_check=0
_tb_name_only=0
_tb_own_settings=" TRACEBLOC_ALLOW_UNVERIFIED TRACEBLOC_BANNER_SHOWN TRACEBLOC_BRANCH TRACEBLOC_CA_BUNDLE TRACEBLOC_CLUSTER_NAME TRACEBLOC_COSIGN TRACEBLOC_DOCTOR_TIMEOUT TRACEBLOC_ENV TRACEBLOC_FORCE_REINSTALL TRACEBLOC_INSTALL_REF TRACEBLOC_LAUNCH_PATH TRACEBLOC_PLAIN TRACEBLOC_RECORD_HOME TRACEBLOC_REF TRACEBLOC_SETTINGS_CHECK_ONLY TRACEBLOC_SOURCE_REPO TRACEBLOC_SOURCE_URL TRACEBLOC_SUBSTRATE TRACEBLOC_UPGRADE_CLI "
if [[ "$_tb_bail_ok" == "1" ]]; then
  while IFS= read -r _a; do
    [[ -n "${!_a:-}" ]] || continue
    case "$_tb_own_settings" in *" $_a "*) ;; *) _tb_name_check=1; break ;; esac
  done < <(compgen -e | grep -E '^TRACEBLOC_[A-Za-z0-9_]*$' || true)
fi
for _a in "$@"; do
  case "$_a" in
    --force|--reinstall) _tb_bail_ok=0; _tb_force=1 ;;
    # prepare-host must reach the sub-script even on a healthy machine — it's
    # useful there (grant ANOTHER researcher the k3s group), and the
    # healthy-bailout would otherwise open the home screen and silently skip the
    # TRACEBLOC_PREPARE_USER grant. It skips ONLY the bailout — no
    # _tb_force — so host-prep is never mislabeled as a forced reinstall (the
    # sub-script dispatches prepare-host before its assess gate anyway).
    prepare-host|--prepare-host) _tb_bail_ok=0 ;;
    # install-k8s.sh's terminal commands: the support bundle and the help text.
    # They install nothing, and a healthy machine is where people ask for the
    # bundle ("which version am I on?"). The bailout used to open the home screen
    # instead, so `bash -s -- --diagnose` produced no bundle there.
    # Like prepare-host, they skip ONLY the bailout, with no
    # _tb_force. install-bootstrap.bats derives this list from install-k8s.sh's
    # dispatch, so a new terminal flag there fails that test until it is added
    # here.
    --diagnose|--help|-h) _tb_bail_ok=0 ;;
  esac
done

# The bailout answers only a machine whose user record names k3s, the one substrate
# served here; any other machine is install-k8s.sh's, which refuses one on k3d before
# its own healthy gate. The parse is substrate.sh's _tb_record_substrate_in.
_tb_record_served() {
  local f="${HOME:-}/.tracebloc/install-record.json" k='"substrate"' flat rest
  [[ -n "${HOME:-}" && -f "$f" && -r "$f" ]] || return 1
  flat="$(tr '\n' ' ' 2>/dev/null <"$f")" || return 1
  rest=${flat#*"$k"}
  [[ "$rest" != "$flat" && "$rest" != *"$k"* ]] || return 1
  [[ "$(printf '%s' "$flat" | sed -n 's/.*"substrate"[[:space:]]*:[[:space:]]*"\([a-z0-9][a-z0-9-]*\)".*/\1/p')" == "k3s" ]]
}
[[ "$_tb_bail_ok" == "1" ]] && ! _tb_record_served && _tb_bail_ok=0

# A force flag means an explicit (re)install was requested (force, dev/
# unverified path, or a pinned REF/BRANCH). install-k8s.sh runs its OWN read-only
# stop-and-check gate (assess_existing_install) that short-circuits a healthy
# machine to the home screen and exits 0 — so without propagating our intent, a
# pinned-ref re-run would download the new installer and then do nothing. Export
# TRACEBLOC_FORCE_REINSTALL so the downstream gate is skipped and the full
# (idempotent) flow runs. (--force/--reinstall pass through via "$@" too, but env
# is the only channel for the REF/BRANCH/unverified reasons.) The core reads it
# first (lib/assess.sh), so it also overrides a TRACEBLOC_FORCE_REINSTALL=0 left
# in the shell.
[[ "$_tb_force" == "1" ]] && export TRACEBLOC_FORCE_REINSTALL=1

# TRACEBLOC_DOCTOR_TIMEOUT in whole seconds, as install.ps1 reads it: anything else (`20s`, `0`) is 20.
_tb_doctor_timeout=20
if [[ "${TRACEBLOC_DOCTOR_TIMEOUT:-}" =~ ^0*([1-9][0-9]{0,5})$ ]]; then _tb_doctor_timeout="${BASH_REMATCH[1]}"; fi

_tb_check_healthy() {
  # Run `tracebloc doctor` behind a small inline spinner, bounded so a wedged CLI
  # can't hang the bootstrap. Returns doctor's exit code (0 = healthy), or 124 on
  # timeout. 0.2s ticks; TRACEBLOC_DOCTOR_TIMEOUT (default 20s) bounds it.
  local timeout="${_tb_doctor_timeout:-20}" maxticks tick=0 rc
  # ARRAY of glyphs, not a single string: the braille frames are 3-byte UTF-8, and
  # macOS's system bash 3.2 slices `${str:i:1}` and counts `${#str}` by BYTES, so a
  # string form renders mid-glyph garbage. An array indexes whole elements on 3.2
  # (matches spin() in lib/progress.sh).
  local frames=('⠋' '⠙' '⠹' '⠸' '⠼' '⠴' '⠦' '⠧' '⠇' '⠏') i=0 f
  maxticks=$(( timeout * 5 ))
  # </dev/null: under `curl … | bash` stdin is the install pipe, so a
  # diagnostic that reads stdin would consume/block on the script bytes.
  tracebloc doctor </dev/null >/dev/null 2>&1 &
  local pid=$!
  # A live line on a terminal that animates; plain, nothing (its ✔ line follows).
  if [[ "$_tb_anim" == 1 ]]; then tput civis 2>/dev/null || true; fi
  while kill -0 "$pid" 2>/dev/null; do
    f="${frames[i]}"; i=$(( (i + 1) % ${#frames[@]} ))
    if [[ "$_tb_anim" == 1 ]]; then printf '\r  %s%s%s Checking your secure environment...' "$_C" "$f" "$_R"; fi
    if [[ "$tick" -ge "$maxticks" ]]; then
      kill "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true
      if [[ "$_tb_anim" == 1 ]]; then printf '\r\033[K'; tput cnorm 2>/dev/null || true; fi
      return 124
    fi
    sleep 0.2; tick=$(( tick + 1 ))
  done
  wait "$pid"; rc=$?
  if [[ "$_tb_anim" == 1 ]]; then printf '\r\033[K'; tput cnorm 2>/dev/null || true; fi
  return "$rc"
}

# The PATH of the shell that started this install, before anything below or the
# core libs prepends to it: the shell the user types `tracebloc` into next. The CLI
# step reads it to say "run it now" when the CLI's directory was already on it,
# and "open a new terminal" only when it was not (install-cli.sh,
# _cli_on_launch_path). Kept when already set, so a nested run keeps the first.
export TRACEBLOC_LAUNCH_PATH="${TRACEBLOC_LAUNCH_PATH:-${PATH:-}}"

# The CLI installer drops the binary in ~/.local/bin when /usr/local/bin isn't
# writable, and a fresh curl|bash shell doesn't have that on PATH — so mirror
# provision_client's prepend before probing, or a healthy ~/.local/bin install
# is missed and forces a needless full re-download.
export PATH="${HOME:+${HOME}/.local/bin:}${PATH}"

# The bailout answers only a client of THIS run's stage: a healthy
# prod machine asked for a staging install (or the reverse) is install-k8s.sh's to refuse,
# by name, so the early exit is skipped, with no _tb_force, for a stage that differs or
# cannot be read, or when more than one client release is listed (detect_installed_client's
# one-client guard, not this early exit, judges those).
_tb_stage_matches() {
  local timeout="${_tb_doctor_timeout:-20}" maxticks tick=0 out pid want have
  command -v helm >/dev/null 2>&1 || return 1
  out="$(mktemp "${TMPDIR:-/tmp}/tracebloc-stage-XXXXXX" 2>/dev/null)" || return 1
  maxticks=$(( timeout * 5 ))
  # The release's own stored stage, read as assess.sh's _assess_release_client_env reads
  # it (TRACEBLOC_ENV, else CLIENT_ENV, else prod), on the k3s context the installer merges.
  # The values hold secrets: only the stage is ever written out.
  (
    # pipefail: awk's END always prints `stage=`, so a `helm get values` that fails would
    # otherwise read as an empty stage, which the case below maps to prod.
    set -o pipefail
    # The cluster's name: this run's, else the install record's (assess.sh's _assess_k3s_pinned reads it the same way),
    # else the default; the context is k3s-<name>.
    name="${TRACEBLOC_CLUSTER_NAME:-}"
    if [ -z "$name" ]; then
      name="$(sed -n 's/^  "cluster_name": "\([^"]*\)",\{0,1\}$/\1/p' "${TRACEBLOC_RECORD_HOME:-${HOME:-}}/.tracebloc/install-record.json" 2>/dev/null </dev/null | sed -n 1p)" || name=""
    fi
    ctx="k3s-${name:-tracebloc}"
    rel_ns="$(helm --kube-context "$ctx" list -A --deployed --failed --pending --uninstalling 2>/dev/null </dev/null | awk '/[[:space:]]client-[0-9]/ { n++; if (n == 1) first = $1 " " $2 } END { if (n == 1) print first }')" || exit 1
    [ -n "$rel_ns" ] || exit 1
    set -- $rel_ns
    helm --kube-context "$ctx" get values "$1" -n "$2" 2>/dev/null </dev/null | awk '
      /^[^[:space:]#]/ { in_env = ($0 ~ /^env:/); next }
      in_env && /^[[:space:]]+(TRACEBLOC_ENV|CLIENT_ENV):/ {
        k=$1; sub(/:$/, "", k); v=$0; sub(/^[^:]*:[[:space:]]*/, "", v); gsub(/["\047[:space:]]/, "", v)
        if (v != "") val[k] = v
      }
      END { print "stage=" (val["TRACEBLOC_ENV"] != "" ? val["TRACEBLOC_ENV"] : val["CLIENT_ENV"]) }'
  ) >"$out" 2>/dev/null </dev/null &
  pid=$!
  while kill -0 "$pid" 2>/dev/null; do
    if [[ "$tick" -ge "$maxticks" ]]; then
      kill "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true
      rm -f "$out"; return 1
    fi
    sleep 0.2; tick=$(( tick + 1 ))
  done
  wait "$pid" || { rm -f "$out"; return 1; }
  have="$(sed -n 's/^stage=//p' "$out" 2>/dev/null)"; rm -f "$out"; have="${have%%$'\n'*}"
  want="${TRACEBLOC_ENV:-}"
  case "$have" in staging) have=stg ;; production) have=prod ;; '') have=prod ;; esac
  case "$want" in staging) want=stg ;; production) want=prod ;; '') want=prod ;; esac
  [[ "$have" == "$want" ]]
}
[[ "$_tb_bail_ok" == "1" ]] && command -v tracebloc >/dev/null 2>&1 && ! _tb_stage_matches && _tb_bail_ok=0

# _tb_hand_to_home -- the bailout's answer: say so and hand to the interactive home screen
# (exec replaces this process).
_tb_hand_to_home() {
  printf '  %s✔%s tracebloc is already set up · nothing to install\n' "$_G" "$_R"
  # What machines read off this answer (e2e's reinstall journey): only when no person watches.
  [[ -t 1 ]] || printf '  ✓ Already set up and healthy — nothing to download or install.\n'
  printf '\n  Run %s`tracebloc`%s to manage your secure environment.\n\n' "$_C" "$_R"
  # Under `curl … | bash` stdin is the install pipe, so give the home screen
  # the user's real terminal instead — but only when /dev/tty is actually
  # OPENABLE (a readable device node with no controlling terminal — e.g. under
  # CI / a detached session — still fails to open, which would abort the exec);
  # otherwise /dev/null, never the pipe. exec only returns if it FAILED to
  # replace the process — surface that instead of a silent exit 0.
  # The name-only path exported TRACEBLOC_SETTINGS_CHECK_ONLY for the core; the CLI must not inherit it.
  unset TRACEBLOC_SETTINGS_CHECK_ONLY
  if { : </dev/tty; } 2>/dev/null; then exec tracebloc </dev/tty; else exec tracebloc </dev/null; fi
  printf '  %sCould not launch tracebloc automatically — run %stracebloc%s%s to use it.%s\n' "$_B" "$_C" "$_R" "$_B" "$_R" >&2
  exit 1
}

if [[ "$_tb_bail_ok" == "1" ]] && command -v tracebloc >/dev/null 2>&1; then
  printf '\n'
  if _tb_check_healthy; then
    if [[ "$_tb_name_check" == "1" ]]; then
      # Healthy, with a setting this file does not read: the installer names it first.
      _tb_name_only=1
      export TRACEBLOC_SETTINGS_CHECK_ONLY=1
    else
      _tb_hand_to_home
    fi
  fi
fi

# ── Pinned, immutable release ref ──────────────────────────────────────────
# DEFAULT_REF is the immutable git tag this bootstrap fetches from. The release
# pipeline rewrites this line on every release so the published installer always
# pins itself to its own release (see docs/SUPPLY_CHAIN.md "Release pipeline").
# It MUST be a tag (vX.Y.Z), never a branch — a tag's bytes can't be moved.
DEFAULT_REF="__TRACEBLOC_RELEASE_REF__"

# Escape hatch for engineers iterating on an unreleased branch. This BYPASSES
# the immutable-tag guarantee and (combined with the unsigned-dev manifest path)
# the signature chain, so it is gated behind an explicit opt-in and shouts.
ALLOW_UNVERIFIED="${TRACEBLOC_ALLOW_UNVERIFIED:-0}"

# Resolve the ref to fetch from. Precedence: TRACEBLOC_REF (pin a different
# release tag) > TRACEBLOC_BRANCH (dev only) > the pinned DEFAULT_REF. A branch
# requires the unverified opt-in below.
if [[ -n "${REF:-}" ]]; then
  :                       # explicit pin — honored as-is
elif [[ -n "${BRANCH:-}" ]]; then
  REF="$BRANCH"
  USING_BRANCH=1
else
  REF="$DEFAULT_REF"
fi

# If the published installer wasn't stamped with a real tag (e.g. someone ran a
# raw checkout of scripts/install.sh off a branch instead of the released
# artifact), DEFAULT_REF is still the placeholder. Refuse rather than silently
# fetch from an unpinned location.
if [[ "$REF" == "__TRACEBLOC_RELEASE_REF__" ]]; then
  if [[ "$ALLOW_UNVERIFIED" == "1" ]]; then
    REF="main"
    USING_BRANCH=1
    echo "[WARN]  No pinned release ref baked into this installer; falling back to 'main' because TRACEBLOC_ALLOW_UNVERIFIED=1." >&2
  else
    echo "[ERROR] This installer wasn't stamped with a pinned release tag, so it can't verify what it fetches." >&2
    echo "        Install the published release:" >&2
    echo "          bash <(curl -fsSL https://tracebloc.io/i.sh)" >&2
    echo "        or, for local development only, re-run with TRACEBLOC_ALLOW_UNVERIFIED=1." >&2
    exit 1
  fi
fi

# Validate the ref shape (defends the URL we build from it).
[[ "$REF" =~ ^[a-zA-Z0-9._/-]+$ ]] || { echo "[ERROR] Invalid ref: $REF"; exit 1; }

# A ref that isn't a vX.Y.Z tag is a mutable branch — the exact thing this pin closes.
# Allow it only under the explicit unverified opt-in, and say so loudly.
# The version-suffix class is restricted to [A-Za-z0-9.] (e.g. -rc1, .4): a looser
# trailer like ([.-].+)? admits '/' and '..', so a ref such as
# 'v1.2.3-../../heads/main' would pass this gate and then curl would collapse the
# '..' to fetch sub-scripts off the MUTABLE 'main' branch — the immutable-tag
# guarantee bypassed with no opt-in.
if [[ "${USING_BRANCH:-0}" == "1" || ! "$REF" =~ ^v[0-9]+\.[0-9]+\.[0-9]+([.-][A-Za-z0-9.]+)?$ ]]; then
  if [[ "$ALLOW_UNVERIFIED" == "1" ]]; then
    echo "============================================================================" >&2
    echo "[WARN]  UNVERIFIED INSTALL: fetching from mutable ref '$REF', signature checks" >&2
    echo "        relaxed. This is for tracebloc development only — never for a customer" >&2
    echo "        or production box. A moved ref here can run arbitrary privileged code." >&2
    echo "============================================================================" >&2
  else
    echo "[ERROR] '$REF' is not an immutable release tag (expected vX.Y.Z)." >&2
    echo "        The bootstrap only trusts content-addressable release tags so a moved" >&2
    echo "        branch ref can't change what runs as root on your box." >&2
    echo "        Use a release tag, or for local dev set TRACEBLOC_ALLOW_UNVERIFIED=1." >&2
    exit 1
  fi
fi

# Belt-and-suspenders: even after the shape checks above, refuse a ref carrying a
# path separator or a parent-dir token before it is interpolated into a URL. A
# '/' or '..' here is a path-traversal lever (curl collapses '..', so the fetch
# could escape the pinned tag onto a mutable branch) — independent of which
# branch above let the ref through.
case "$REF" in
  */*|*..*)
    echo "[ERROR] Ref '$REF' contains a path separator or '..' — refusing to build a" >&2
    echo "        fetch URL from it (path-traversal guard)." >&2
    exit 1 ;;
esac

# The source repo whose raw TREE the dev/unverified path reads sub-scripts from.
# Defaults to the public mirror. The public mirror does NOT carry a scripts/ tree
# — its default branch is .github + README only, and no tag exposes scripts/
# (verified against tracebloc/client on 2026-09-18) — so TRACEBLOC_BRANCH= against the
# default here has nothing to fetch. A maintainer iterating on an unreleased ref
# points this at a source whose raw tree is actually readable: a public fork, or
# the source repo itself (private, so its raw URLs need a token curl won't
# send — a public fork is the practical choice). Customer installs never use this.
SOURCE_REPO="${TRACEBLOC_SOURCE_REPO:-tracebloc/client}"
# Validate the owner/repo shape before it is interpolated into a URL (same care as
# $REF above): exactly one '/' and shell-safe chars. The character class admits '.'
# so a segment could be all dots ('a/..' matches the regex) — reject '..' explicitly,
# the same parent-dir traversal lever $REF guards against, rather than trusting the
# shape alone to exclude it.
if [[ ! "$SOURCE_REPO" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ || "$SOURCE_REPO" == *..* ]]; then
  echo "[ERROR] TRACEBLOC_SOURCE_REPO='$SOURCE_REPO' is not a valid owner/repo." >&2
  exit 1
fi
REPO_RAW="https://raw.githubusercontent.com/${SOURCE_REPO}/${REF}"
# TRACEBLOC_SOURCE_URL replaces that whole tree base, for a source that is not a
# GitHub tree at all: a per-commit installer bundle a test harness serves on this
# machine (`<base>/scripts/install-k8s.sh`, `<base>/scripts/manifest.sha256`, ...).
# It is the same trust as TRACEBLOC_SOURCE_REPO -- the operator names where the
# dev path reads its sub-scripts -- so it is honoured ONLY under
# TRACEBLOC_ALLOW_UNVERIFIED=1, and refused rather than ignored without it, so a
# customer path can never be redirected by it. https anywhere; plain http only to
# this machine, so it never becomes a cleartext fetch across a network. Its shape
# is checked before it is interpolated into a URL, as $REF's is above.
if [[ -n "${TRACEBLOC_SOURCE_URL:-}" ]]; then
  if [[ "$ALLOW_UNVERIFIED" != "1" ]]; then
    echo "[ERROR] TRACEBLOC_SOURCE_URL is a development override: it is honoured only with" >&2
    echo "        TRACEBLOC_ALLOW_UNVERIFIED=1. Unset it to install from the pinned release." >&2
    exit 1
  fi
  _tb_src_path='(/[A-Za-z0-9._~-]+)*/?'
  _tb_src_https="^https://[A-Za-z0-9.-]+(:[0-9]+)?${_tb_src_path}\$"
  _tb_src_local="^http://(127\.0\.0\.1|localhost|\[::1\])(:[0-9]+)?${_tb_src_path}\$"
  if [[ "$TRACEBLOC_SOURCE_URL" == *..* ]] \
     || { [[ ! "$TRACEBLOC_SOURCE_URL" =~ $_tb_src_https ]] && [[ ! "$TRACEBLOC_SOURCE_URL" =~ $_tb_src_local ]]; }; then
    echo "[ERROR] TRACEBLOC_SOURCE_URL='$TRACEBLOC_SOURCE_URL' is not an https URL, or an http URL" >&2
    echo "        to 127.0.0.1 / localhost / [::1], of plain path segments." >&2
    exit 1
  fi
  REPO_RAW="${TRACEBLOC_SOURCE_URL%/}"
fi
# The RELEASE ASSETS for this ref. Everything the customer path fetches — the
# sub-scripts (attached as flat assets by basename), the signed manifest, and its
# cosign sig/cert/bundle — is served from here. the public mirror
# carries no scripts/ tree, so the old raw-by-tag transport 404s for every
# customer tag; and even where a tree IS present on the mirror it tracks only the
# newest stable publish (the mirror's tree push is gated to that release), so a
# raw-by-tag fetch of an older or pre-release tag would serve another release's
# bytes and fail the signature check. Release assets are published per tag, so
# they are the correct transport for the sub-script *content* (signing happens in
# CI *after* the tag is cut, so the manifest + its cosign material were always
# release assets — the same pattern the CLI uses for SHA256SUMS). Every fetched
# byte is still verified against the signed manifest below, so serving the bytes
# from the release changes the transport, not the integrity guarantee.
REPO_REL="https://github.com/tracebloc/client/releases/download/${REF}"

# Where to fetch one sub-script from. Customer path → the RELEASE ASSET addressed
# by basename ($REPO_REL/<name>), and ONLY the release asset: the customer path
# never reads the source tree, so it can never fetch from raw.githubusercontent.
# Dev/unverified path (TRACEBLOC_ALLOW_UNVERIFIED=1) → the source TREE
# ($REPO_RAW/scripts/...), DELIBERATELY tree-only. It does NOT fall back to (or
# prefer) the release asset — unlike download_manifest, which is release-first and
# may fall back to raw — because that asymmetry is the point: the manifest can
# safely try two locations, but a privileged sub-script must come from exactly the
# one place the operator chose. So the dev path is coherent only against a ref
# whose tree $REPO_RAW actually serves; set TRACEBLOC_SOURCE_REPO to a source you
# control (a public fork) when iterating on an unreleased branch.
subscript_url() {
  local f="$1"
  if [[ "$ALLOW_UNVERIFIED" == "1" ]]; then
    printf '%s/%s' "$REPO_RAW" "$f"
  else
    printf '%s/%s' "$REPO_REL" "$(basename "$f")"
  fi
}

# Who may SIGN the manifest — deliberately a DIFFERENT constant from where it is
# DOWNLOADED (REPO_RAW / REPO_REL above). Customers fetch from the public mirror
# (tracebloc/client), but the release is built and cosign-signed in the private
# source repo (renamed from tracebloc/client on 2026-09-17), and the keyless
# certificate's SAN names the repo that RAN the release workflow:
# every release cut before the rename carries the old name, every release after
# it the new one. Trust exactly those two — anything else is rejected — so both
# the last pre-rename stable and the first post-rename one verify. A verifier
# pinned to the old name alone fails every post-rename release with "signature
# verification FAILED"; the CLI shipped that live.
# ONE declaration: install.ps1 carries the same set as $SignerRepos and a test on
# each side holds the two in lockstep.
SIGNER_REPOS='client|client-dev'
# The identity, derived from that set and narrowed to the exact release workflow
# on a tag ref: every signed release to date (sampled v1.8.2 … v1.9.123 against the
# published certs on 2026-09-17) carries
#   https://github.com/tracebloc/<repo>/.github/workflows/release-helm-chart.yaml@refs/tags/vX.Y.Z
# Anchored so a look-alike host or org cannot prefix its way in (cosign matches unanchored).
SIGNER_ID_RE="^https://github\.com/tracebloc/(${SIGNER_REPOS})/\.github/workflows/release-helm-chart\.yaml@refs/tags/v.*"
_tb_caller_tmpdir="${TMPDIR:-}"   # the name-only path hands it back to the CLI it execs
TMPDIR="$(mktemp -d)"
# The trap must not turn an abort into a success. On macOS /bin/bash 3.2 a `set -u` abort under an EXIT
# trap exits with the trap's last status (0 after the rm), and `$?` inside the trap is the last COMPLETED
# command's status, so `rc=$?; ...; exit $rc` exits 0 too (measured on 3.2.57). So the trap fails closed:
# a 0 becomes 1 unless the script reached its normal end and set _tb_done=1. Every other exit below the
# trap is `exit 1`. A live line still drawing (a Ctrl-C mid-download) is ended.
_tb_done=0
trap '_tb_rc=$?; _tb_boot_live_end; rm -rf "$TMPDIR"; if [ "$_tb_rc" -eq 0 ] && [ "$_tb_done" != 1 ]; then _tb_rc=1; fi; exit "$_tb_rc"' EXIT

mkdir -p "$TMPDIR/lib"

# The sub-scripts to fetch, the integrity surface: each has a digest in manifest.sha256, generated
# from exactly this set at release (gen-manifest.sh --check); scripts/vendor/k3s-install.sh is upstream k3s's pinned install.sh, not a lib.
# One entry per line, sorted by path (gen-manifest.sh --check holds it), so two PRs adding files touch different lines; order is free.
FILES=(
  "scripts/install-k8s.sh"
  "scripts/lib/assess.sh"
  "scripts/lib/chart-source.sh"
  "scripts/lib/cluster.sh"
  "scripts/lib/credentials.sh"
  "scripts/lib/dashboard-link.sh"
  "scripts/lib/detect-gpu.sh"
  "scripts/lib/diagnose.sh"
  "scripts/lib/download.sh"
  "scripts/lib/errors.sh"
  "scripts/lib/gpu-amd.sh"
  "scripts/lib/gpu-nvidia.sh"
  "scripts/lib/gpu-plugins.sh"
  "scripts/lib/helm-progress.sh"
  "scripts/lib/helm-release.sh"
  "scripts/lib/helm-set-args.sh"
  "scripts/lib/host.sh"
  "scripts/lib/install-cli.sh"
  "scripts/lib/install-client-helm.sh"
  "scripts/lib/install-lock.sh"
  "scripts/lib/k3s-apparmor.sh"
  "scripts/lib/k3s-config.sh"
  "scripts/lib/k3s-firewall.sh"
  "scripts/lib/k3s-gpu.sh"
  "scripts/lib/k3s-kubeconfig.sh"
  "scripts/lib/k3s-prepared.sh"
  "scripts/lib/k3s.sh"
  "scripts/lib/kube.sh"
  "scripts/lib/mac-container.sh"
  "scripts/lib/mac-login-items.sh"
  "scripts/lib/mac-runtime.sh"
  "scripts/lib/machine-facts.sh"
  "scripts/lib/mysql-engine.sh"
  "scripts/lib/output.sh"
  "scripts/lib/preflight-network.sh"
  "scripts/lib/preflight-storage.sh"
  "scripts/lib/preflight.sh"
  "scripts/lib/probe.sh"
  "scripts/lib/progress.sh"
  "scripts/lib/provision.sh"
  "scripts/lib/record.sh"
  "scripts/lib/reinstall.sh"
  "scripts/lib/retry.sh"
  "scripts/lib/root.sh"
  "scripts/lib/settings.sh"
  "scripts/lib/setup-linux.sh"
  "scripts/lib/setup-macos.sh"
  "scripts/lib/substrate.sh"
  "scripts/lib/summary.sh"
  "scripts/lib/telemetry.sh"
  "scripts/lib/training-fit.sh"
  "scripts/vendor/k3s-install.sh"
)

# ONE backoff schedule for every release download — the sub-scripts below and the optional trust
# assets fetch_optional gets — so the two can't drift apart. Each entry is the wait before the next
# attempt, so ${#DL_DELAYS[@]}+1 attempts over ~75 s. It used to be three attempts 5 s apart in each
# function, ~10 s in all, and a GitHub 500 on a sub-script one minute after a release was published
# outlasted that and failed a fresh install at "Downloading". Only a failure that a wait can cure is
# retried: no answer (000 — DNS, a refused connect), 408, 429, a 5xx, or a code outside 100-599 (an edge
# or proxy fault, seen as 618). A 4xx other than 408 and 429 is the server's answer and returns at once.
#
# The status is read only after curl has FAILED, and curl -f fails on a status
# alone only at 400 and above (exit 22). So a failed curl that reports a lower
# status failed in transport, and that is retried too: the body cut after
# "200 OK" (56 reset, 18 short, 28 timeout), or a redirect whose target never
# answered (302, then 7; every release asset redirects to GitHub's CDN). Measured
# with curl 8.7.1 on 14 Oct 2026: v1.9.214-rc.1 gave up on all four at once.
DL_DELAYS=(5 10 20 40)

_dl_retriable() {
  case "$1" in
    ""|000|408|429) return 0 ;;
    4[0-9][0-9]) return 1 ;;       # the server's answer
    *) return 0 ;;                 # 5xx; below 400 the transfer failed; and a code off the HTTP scale (an edge's 618) is a fault, not an answer
  esac
}

# Fetch $1 to $2 on the schedule above: 0 = fetched, 1 = not fetched. Leaves the
# last outcome in FETCH_STATUS (the HTTP code, 000 for no answer), FETCH_TRIES and
# FETCH_WAITED (seconds slept), and FETCH_URL, so a refusal can name all four.
FETCH_STATUS=""; FETCH_TRIES=0; FETCH_WAITED=0; FETCH_URL=""
# A third argument "quiet" keeps curl's own error line off the terminal: the
# optional fetches say what failed through their refusal, and a 404 on an asset an
# older release never had is not worth a line. A required download leaves it
# visible -- the x509 / proxy line is what tells a corporate-proxy CA problem from
# a GitHub outage. "large" is quiet too, and bounded by a stall instead of the clock:
# cosign is ~135 MB, which --max-time 300 fails on any link under ~3.6 Mbit/s.
_dl_fetch() {
  local url="$1" dest="$2" quiet="${3:-}" max=$(( ${#DL_DELAYS[@]} + 1 )) delay
  FETCH_URL="$url"; FETCH_STATUS=""; FETCH_TRIES=0; FETCH_WAITED=0
  while :; do
    FETCH_TRIES=$((FETCH_TRIES + 1))
    # --tlsv1.2 floor; honor any proxy / custom-CA env the corporate-proxy
    # segment relies on — curl picks up HTTPS_PROXY/NO_PROXY/
    # CURL_CA_BUNDLE from the environment automatically. --connect-timeout/--max-time
    # (added to every fetch in this file) turn a stalled endpoint into a retriable
    # failure instead of hanging the "Downloading" phase forever.
    if [[ "$quiet" == large ]]; then
      if FETCH_STATUS="$(curl -fsSL --tlsv1.2 --connect-timeout 30 --speed-limit 1024 --speed-time 60 -w '%{http_code}' "$url" -o "$dest" 2>/dev/null)"; then return 0; fi
    elif [[ -n "$quiet" ]]; then
      FETCH_STATUS="$(curl -fsSL --tlsv1.2 --connect-timeout 30 --max-time 300 -w '%{http_code}' "$url" -o "$dest" 2>/dev/null)" && return 0
    else
      FETCH_STATUS="$(curl -fsSL --tlsv1.2 --connect-timeout 30 --max-time 300 -w '%{http_code}' "$url" -o "$dest")" && return 0
    fi
    _dl_retriable "$FETCH_STATUS" || return 1
    [[ $FETCH_TRIES -lt $max ]] || return 1
    delay="${DL_DELAYS[$((FETCH_TRIES - 1))]}"
    _tb_boot_hold
    echo "[WARN]  Download failed (attempt $FETCH_TRIES/$max, status ${FETCH_STATUS:-000}). Retrying in ${delay}s..." >&2
    _tb_boot_resume
    sleep "$delay"
    FETCH_WAITED=$((FETCH_WAITED + delay))
  done
}

# A sub-script the installer can't run without: fetched on the schedule, or the
# bootstrap exits naming the URL, the last status and how long it waited.
download_with_retry() {
  _dl_fetch "$1" "$2" && return 0
  _tb_boot_live_end
  echo "[ERROR] Failed to download $1 (last status: ${FETCH_STATUS:-000}) after $FETCH_TRIES attempt(s) over ${FETCH_WAITED}s."
  exit 1
}

# Fetch one OPTIONAL asset — the manifest, its sig/cert/bundle, the cosign
# bootstrap — without exiting: 0 = fetched, 1 = not fetched, and the caller
# decides between falling through and failing closed. A 404 is an answer (a
# release cut before signing, or before the offline bundle, has no such asset),
# so it returns at once. A timeout, a reset (before or after the status line), a
# 5xx is a blip and gets the same schedule download_with_retry gives every
# sub-script. These fetches used to be single-shot, so one dropped connection on the manifest refused the whole
# install as "couldn't fetch the integrity checksums" on a release whose assets
# had been published for hours.
fetch_optional() {
  _dl_fetch "$1" "$2" quiet
}

# The cause line of a refusal over an optional asset fetch_optional couldn't get.
# $1 is the advice for a 404 (the release doesn't publish it); any other status
# was the network, and pinning a different tag would not have helped.
_fetch_refusal_cause() {
  if [[ "$FETCH_STATUS" == "404" ]]; then
    echo "        $1" >&2
  else
    echo "        Downloading ${FETCH_URL:-the asset} failed after $FETCH_TRIES attempt(s) over ${FETCH_WAITED}s" >&2
    echo "        (last status: ${FETCH_STATUS:-none}) — check your network or proxy and re-run." >&2
  fi
}

# ── Fetch the sub-scripts ─────────────────────────────────────────────────
# Behind the live line while the (quiet on success) fetch loop runs; a
# retry/failure inside download_with_retry prints its own [WARN]/[ERROR] and, on
# hard failure, exits. Its line is verify_against_manifest's, once every file is
# checked.
fetch_subscripts() {
  local f dest
  _tb_boot_live "Downloading the installer..."
  for f in "${FILES[@]}"; do  # set-u-safe: FILES is the literal list above
    dest="$TMPDIR/${f#scripts/}"
    mkdir -p "${dest%/*}"
    download_with_retry "$(subscript_url "$f")" "$dest"
  done
  _tb_boot_live_end
}

# ── Pick a sha256 tool (coreutils on Linux, shasum on macOS) ───────────────
_sha256_of() {
  local file="$1"
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$file" | awk '{print $1}'
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$file" | awk '{print $1}'
  else
    return 1
  fi
}

# ── Verify each sub-script against the signed manifest ─────────────────────
# manifest.sha256 lines:  <sha256>␠␠scripts/<path>
# A missing manifest, a missing line, or a digest mismatch ABORTS — before any
# privileged sub-script (provision.sh mints+writes the credential; install-
# client-helm.sh runs Helm) is executed.
# Wire an explicitly-provided corporate CA into cosign so a TLS-inspecting proxy that
# re-signs HTTPS doesn't fail the signature check with an x509 error. cosign is
# Go: it reads SSL_CERT_FILE on LINUX, but on macOS Go uses the system Keychain and
# IGNORES SSL_CERT_FILE — so on macOS the CA must live in the Keychain, or
# use the offline installer path. curl ALREADY honors the user's own
# CURL_CA_BUNDLE natively, and we must NOT re-export it from a corp-root-only
# TRACEBLOC_CA_BUNDLE (CURL_CA_BUNDLE is replace-not-augment). Fail fast on a
# set-but-unreadable bundle rather than a later generic cosign error.
_bootstrap_wire_ca() {
  local var ca
  for var in TRACEBLOC_CA_BUNDLE CURL_CA_BUNDLE; do
    ca="${!var:-}"; [[ -z "$ca" ]] && continue
    if [[ ! -f "$ca" || ! -r "$ca" ]]; then
      echo "[ERROR] $var is set to '$ca' but that CA bundle file can't be read —" >&2
      echo "        fix its path/permissions and re-run." >&2
      exit 1
    fi
    # Don't clobber a fuller pre-set SSL_CERT_FILE (replace-not-augment): only set it
    # when the user hasn't already. Effective for cosign on Linux (note above).
    # NOT on macOS: Go reads the Keychain there, so the export helps cosign not at all,
    # while OpenSSL curl honors SSL_CERT_FILE replace-not-augment — a corp-root-only
    # bundle would shrink download trust for zero gain. The readability
    # fail-fast above still runs on every platform.
    [[ "$(uname -s)" != "Darwin" && -z "${SSL_CERT_FILE:-}" ]] && export SSL_CERT_FILE="$ca"
    return 0
  done
}

# The installer's signed manifest, fetched and authenticated BEFORE the sub-scripts,
# so no file is trusted before it is checked (verify_manifest_signature). MANIFEST_OK
# says whether there is a manifest to check the files against, SIGNATURE_OK whether
# it was authenticated; both stay empty on the dev path's skips, which warn instead.
MANIFEST_OK=""; SIGNATURE_OK=""
verify_installer_manifest() {
  local manifest="$TMPDIR/manifest.sha256"

  # Trust an explicit corporate CA before cosign's HTTPS calls.
  _bootstrap_wire_ca

  : >"$TMPDIR/sha256-probe"
  if ! _sha256_of "$TMPDIR/sha256-probe" >/dev/null 2>&1; then
    echo "[ERROR] No sha256 tool (sha256sum / shasum) on PATH — can't verify the" >&2
    echo "        installer's integrity. Install coreutils (Linux) or ensure" >&2
    echo "        /usr/bin/shasum is on PATH (macOS), then re-run." >&2
    exit 1
  fi

  _tb_boot_live "Verifying the installer..."
  if ! download_manifest "$manifest"; then
    _tb_boot_live_end
    if [[ "$ALLOW_UNVERIFIED" == "1" ]]; then
      echo "[WARN]  No integrity checksums published at ref '$REF' — skipping the integrity check (TRACEBLOC_ALLOW_UNVERIFIED=1)." >&2
      return 0
    fi
    echo "[ERROR] Couldn't fetch the installer's integrity checksums for ref '$REF' — refusing to run" >&2
    echo "        unverified installer scripts." >&2
    _fetch_refusal_cause "If this ref pre-dates signed releases, pin a newer release tag."
    exit 1
  fi
  MANIFEST_OK=1

  # Authenticate the manifest itself (cosign keyless) before trusting a single
  # digest in it. Fail-closed unless explicitly opted out.
  verify_manifest_signature "$manifest"
}

# Every fetched sub-script against the manifest's digest, then the one line the
# download section prints (_downloaded_line). Authentic when the manifest was
# (SIGNATURE_OK); all of them checked either way.
verify_against_manifest() {
  local manifest="$TMPDIR/manifest.sha256"
  [[ -n "$MANIFEST_OK" ]] || { _downloaded_line; return 0; }

  local f rel expected actual
  for f in "${FILES[@]}"; do  # set-u-safe: FILES is the literal list above
    rel="$f"                              # manifest keys are repo-relative: scripts/...
    # Match the line whose LAST field is exactly this path (independent of how
    # many spaces the sha tool emits); take its first field as the digest.
    expected="$(awk -v p="$rel" '$NF == p {print $1; exit}' "$manifest")"
    if [[ -z "$expected" ]]; then
      echo "[ERROR] $rel isn't in the installer's signed checksum list — refusing to run it." >&2
      exit 1
    fi
    actual="$(_sha256_of "$TMPDIR/${f#scripts/}")"
    if [[ "$actual" != "$expected" ]]; then
      echo "[ERROR] Integrity check FAILED for $rel" >&2
      echo "          expected: $expected" >&2
      echo "          actual:   $actual" >&2
      echo "        Someone may have tampered with the installer. Aborting before any" >&2
      echo "        privileged step runs." >&2
      exit 1
    fi
  done
  _downloaded_line
}

# _downloaded_line -- what the download came to, in one line, claiming no more than
# was checked: signed by tracebloc only when the manifest was authenticated
# (SIGNATURE_OK), verified only when every file matched it (MANIFEST_OK). The dev
# path's skips warned above it.
_downloaded_line() {
  if [[ -n "$MANIFEST_OK" && -n "$SIGNATURE_OK" ]]; then
    printf '  %s✔%s Downloaded and verified · signed by tracebloc\n' "$_G" "$_R"
  elif [[ -n "$MANIFEST_OK" ]]; then
    printf '  %s✔%s Downloaded and verified\n' "$_G" "$_R"
  else
    printf '  %s✔%s Downloaded\n' "$_G" "$_R"
  fi
}

download_manifest() {
  local dest="$1"
  # Authoritative source: the signed release asset. Fall back to a copy in the
  # source tree only under the unverified dev opt-in (a branch checkout has no
  # release assets). A per-commit bundle serves one generated from its commit;
  # a git tree has none, and the caller then skips the check.
  if fetch_optional "$REPO_REL/manifest.sha256" "$dest"; then
    return 0
  fi
  if [[ "$ALLOW_UNVERIFIED" == "1" ]]; then
    fetch_optional "$REPO_RAW/scripts/manifest.sha256" "$dest"
    return $?
  fi
  return 1
}

# Verify manifest.sha256 with cosign keyless. The signing identity is the
# release workflow's OIDC certificate (same chain as the CLI binary). When
# cosign is missing we try to bootstrap a pinned one; if that fails we fail
# closed (never trust the manifest's digests without authenticating the
# manifest), unless the operator explicitly accepted the risk.
verify_manifest_signature() {
  local manifest="$1"
  local sig="$TMPDIR/manifest.sha256.sig"
  local cert="$TMPDIR/manifest.sha256.cert"
  local bundle="$TMPDIR/manifest.sha256.bundle"
  # The keyless signing identity: the release workflow's OIDC cert, from the ONE
  # declaration above (SIGNER_ID_RE — both repo names, exact workflow), held to the tag
  # asked for: an older release's signed manifest served as $REF is refused.
  # Shared by both the offline-bundle and the online sig/cert paths below.
  local id_re="${SIGNER_ID_RE%v.\*}${REF//./[.]}\$"
  local issuer='https://token.actions.githubusercontent.com'

  if ! ensure_cosign; then
    _tb_boot_live_end
    if [[ "$ALLOW_UNVERIFIED" == "1" ]]; then
      echo "[WARN]  cosign unavailable — the installer's signature NOT verified (TRACEBLOC_ALLOW_UNVERIFIED=1)." >&2
      echo "[WARN]  Proceeding on checksum-only integrity. Not for production." >&2
      return 0
    fi
    echo "[ERROR] cosign is required to verify the installer's signature and" >&2
    echo "        couldn't be found or bootstrapped. Refusing to fall back to an" >&2
    echo "        unauthenticated, same-channel checksum." >&2
    echo "        Fix: install cosign (https://docs.sigstore.dev/cosign/installation/)" >&2
    echo "        and re-run, or for local development only set TRACEBLOC_ALLOW_UNVERIFIED=1." >&2
    exit 1
  fi

  # OFFLINE Sigstore bundle first: the bundle carries the Rekor inclusion
  # proof, so this verifies signature + cert identity + tlog inclusion with NO live
  # Rekor call — immune to networks that block/TLS-inspect sigstore, and the ONLY
  # path that verifies our short-lived keyless cert once it has expired (its embedded
  # timestamp proves the cert was valid at signing). Releases cut before the bundle
  # existed simply 404 here and fall through to the online .sig/.cert path below;
  # so does any bundle that doesn't verify — the online path does the SAME full
  # keyless check, just needing live Rekor, so this is a fallback, never a downgrade.
  if fetch_optional "$REPO_REL/manifest.sha256.bundle" "$bundle"; then
    if _cosign verify-blob \
          --bundle "$bundle" \
          --certificate-identity-regexp "$id_re" \
          --certificate-oidc-issuer "$issuer" \
          --offline \
          "$manifest" >/dev/null 2>&1; then
      _signature_verified
      return 0
    else
      _cosign_started "$?"
    fi
  fi

  if ! fetch_optional "$REPO_REL/manifest.sha256.sig"  "$sig" \
     || ! fetch_optional "$REPO_REL/manifest.sha256.cert" "$cert"; then
    _tb_boot_live_end
    if [[ "$ALLOW_UNVERIFIED" == "1" ]]; then
      echo "[WARN]  The installer's signature isn't published for ref '$REF' — not verified (TRACEBLOC_ALLOW_UNVERIFIED=1)." >&2
      return 0
    fi
    echo "[ERROR] Couldn't fetch the installer's signature for release '$REF' — can't" >&2
    echo "        confirm the download is authentic." >&2
    _fetch_refusal_cause "This release doesn't publish one. Pin a release tag that ships it."
    exit 1
  fi

  if _cosign verify-blob \
        --certificate-identity-regexp "$id_re" \
        --certificate-oidc-issuer "$issuer" \
        --certificate "$cert" \
        --signature "$sig" \
        "$manifest" >/dev/null 2>&1; then
    _signature_verified
  else
    _cosign_started "$?"
    _tb_boot_live_end
    # Plain language, no internal identifiers — parity with install.ps1.
    echo "[ERROR] Couldn't confirm the installer download is authentic, so the install" >&2
    echo "        stopped before changing anything on your machine." >&2
    exit 1
  fi
}

# _cosign_started RC -- refuse when RC says cosign never ran (126, 127: a noexec temp folder), and say that.
_cosign_started() {
  case "$1" in 126|127) ;; *) return 0 ;; esac
  _tb_boot_live_end
  echo "[ERROR] The signature check couldn't start (cosign exit $1), so the install stopped" >&2
  echo "        before changing anything on your machine." >&2
  if [[ "$COSIGN_BIN" == "$TMPDIR/cosign" ]]; then
    echo "        The temp folder ${TMPDIR%/*} most likely does not allow programs to run (noexec)." >&2
    echo "        Set TMPDIR to a folder that does, then re-run: export TMPDIR=~/tracebloc-tmp && mkdir -p ~/tracebloc-tmp" >&2
  else
    echo "        Check that this cosign runs, then re-run: $COSIGN_BIN" >&2
  fi
  exit 1
}

# The manifest is tracebloc's: the download section's line says so (_downloaded_line).
_signature_verified() {
  _tb_boot_live_end
  SIGNATURE_OK=1
}

# _cosign ARG... -- $COSIGN_BIN with sigstore's TUF cache inside this run's $TMPDIR.
# cosign keeps the TUF root it verifies with under $TUF_ROOT, else under
# $HOME/.sigstore/root (v2.4.1 and v3 alike, measured), and nothing
# removed that folder: every install left ~/.sigstore behind (measured live). TUF_ROOT is set for this one process only, never exported, so the
# user's own ~/.sigstore and their own TUF_ROOT are neither read nor written, and the
# cache goes with $TMPDIR on exit. A ~/.sigstore an earlier install left stays: it
# cannot be told from one the user's own cosign made.
_cosign() { TUF_ROOT="$TMPDIR/sigstore-root" "$COSIGN_BIN" "$@"; }

# Resolve a usable cosign into $COSIGN_BIN. Prefer one already on PATH; else
# fetch the pinned release binary for this OS/arch from the cosign GitHub
# release and verify it against its published checksums before use (a cosign we
# can't vouch for is no better than no cosign).
COSIGN_BIN=""
COSIGN_VERSION="v2.6.6"   # keep in lockstep with cli release.yml's cosign-installer pin
ensure_cosign() {
  if command -v cosign >/dev/null 2>&1; then
    COSIGN_BIN="cosign"
    return 0
  fi

  local os arch
  case "$(uname -s)" in
    Linux)  os="linux"  ;;
    Darwin) os="darwin" ;;
    *) return 1 ;;
  esac
  case "$(uname -m)" in
    x86_64|amd64)  arch="amd64" ;;
    arm64|aarch64) arch="arm64" ;;
    *) return 1 ;;
  esac

  local base="https://github.com/sigstore/cosign/releases/download/${COSIGN_VERSION}"
  local asset="cosign-${os}-${arch}"
  local bin="$TMPDIR/cosign"
  local sums="$TMPDIR/cosign_checksums.txt"

  # The checksums first (a few KB): they vouch for a handed-down cosign too.
  fetch_optional "$base/cosign_checksums.txt" "$sums" || return 1

  local want got sums_line
  # Pure-bash slicing, NOT `grep | awk | head -1`. head closes the pipe after the
  # first line; on a checksums file that lists the asset more than once (a mirror,
  # a proxy-mangled fetch) awk takes SIGPIPE and pipefail makes the pipeline 141.
  # That does NOT abort today — the sole caller is `if ! ensure_cosign`, and a
  # condition context suppresses errexit for the whole function — so this is
  # hardening, not a live bug fix. It is worth doing anyway: the safety of a
  # function sitting in the signature-verification path should not rest on how
  # its caller happens to be written, and one bare call would turn this into an
  # abort of the bootstrap with no message. Slicing keeps "first match, first
  # field" exactly.
  sums_line="$(grep " ${asset}\$" "$sums" || true)"   # every matching line
  sums_line="${sums_line%%$'\n'*}"                    # …the first one
  want="${sums_line%% *}"                             # …its digest field
  [[ -n "$want" ]] || return 1

  # The website shim (tracebloc.io/i.sh) has usually just fetched and digest-checked
  # this same pinned build to verify THIS script, into its own temp dir, which is
  # not on PATH. TRACEBLOC_COSIGN hands that path down so it is not downloaded a
  # second time (~135 MB). It is used only when it IS the pinned
  # build for this OS/arch -- the same checksum a fresh download must match -- so
  # any other file there costs one warning and the download below, never trust.
  if [[ -n "${TRACEBLOC_COSIGN:-}" ]]; then
    if [[ -f "$TRACEBLOC_COSIGN" && -x "$TRACEBLOC_COSIGN" ]] \
       && got="$(_sha256_of "$TRACEBLOC_COSIGN")" && [[ "$got" == "$want" ]]; then
      COSIGN_BIN="$TRACEBLOC_COSIGN"
      return 0
    fi
    _tb_boot_hold
    echo "[WARN]  TRACEBLOC_COSIGN ($TRACEBLOC_COSIGN) is not cosign ${COSIGN_VERSION} for ${os}/${arch} -- downloading it instead." >&2
    _tb_boot_resume
  fi

  _dl_fetch "$base/$asset" "$bin" large || return 1
  got="$(_sha256_of "$bin")" || return 1
  if [[ "$want" != "$got" ]]; then
    _tb_boot_hold
    echo "[ERROR] Bootstrapped cosign failed its own checksum — not using it." >&2
    return 1
  fi
  chmod +x "$bin"
  COSIGN_BIN="$bin"
  # The core checks the chart with this same pinned build (verify_client_chart), and
  # holds it to the checksum again before using it, so it is not downloaded twice.
  export TRACEBLOC_COSIGN="$bin"
  return 0
}

_tb_fetch_core() {
  # The signed manifest first, so no sub-script is fetched before it can be checked.
  verify_installer_manifest

  # ── Banner ───────────────────────────────────────────────────────────────────
  # Draw the first-run title here (mirrors output.sh::print_banner) so the
  # curl|bash path shows it above "Downloading". Export TRACEBLOC_BANNER_SHOWN
  # so the install-k8s.sh we're about to fetch doesn't draw a SECOND banner, and
  # TRACEBLOC_INSTALL_REF so its title can state the version on the direct path.
  export TRACEBLOC_BANNER_SHOWN=1
  export TRACEBLOC_INSTALL_REF="$REF"
  _tb_ver_suffix=""
  case "$REF" in
    v[0-9]*) _tb_ver_suffix="${_D} · ${REF}${_R}" ;;   # only a real vX.Y.Z tag is a "version"
  esac
  # A healthy machine asked only to name a misspelt setting installs nothing: no title, "Setting up", "Downloading".
  if [[ "$_tb_name_only" != "1" ]]; then
    printf '\n\n  %s%stracebloc%s%s\n\n  Setting up tracebloc on your machine\n\n  %s─────────────────────────────────────────────%s\n\n\n  %sDownloading%s\n\n' "$_B" "$_C" "$_R" "$_tb_ver_suffix" "$_D" "$_R" "$_B" "$_R"
  fi

  fetch_subscripts
  verify_against_manifest

  # Spacing before install-k8s.sh's first step, "[1/6] Checking your machine" (its
  # banner is suppressed by TRACEBLOC_BANNER_SHOWN).
  printf '\n\n'

  chmod +x "$TMPDIR/install-k8s.sh"
}

if [[ "$_tb_name_only" == "1" ]]; then
  # Names the TRACEBLOC_ setting(s) nothing reads, installs nothing, exits 0. The check is
  # advisory, so a machine that is healthy is never kept from its home screen by it:
  # anything that goes wrong BEFORE the core runs (no network, the
  # manifest or a digest refused, no sha256 tool) skips the check and the bootstrap
  # hands to the home screen. Nothing fetched is run in that case. A refusal by the core
  # itself still ends the run here, with its own status. The subshell has no EXIT trap of
  # ours, so it ends a live line itself; `.core-ran` says how far it got.
  set +e
  (
    set -e
    trap '_tb_rc=$?; _tb_boot_live_end; if [ "$_tb_rc" -eq 0 ] && [ "$_tb_done" != 1 ]; then _tb_rc=1; fi; exit "$_tb_rc"' EXIT
    _tb_fetch_core
    : >"$TMPDIR/.core-ran"
    bash "$TMPDIR/install-k8s.sh" "$@"
    _tb_done=1
  )
  _tb_rc=$?
  set -e
  if [[ "$_tb_rc" != 0 ]]; then
    if [[ -f "$TMPDIR/.core-ran" ]]; then exit "$_tb_rc"; fi
    printf '  [WARN]  Could not check your TRACEBLOC_ settings this time, so none was checked; nothing was changed.\n' >&2
  fi
  _tb_done=1
  _tb_boot_live_end; rm -rf "$TMPDIR"   # exec runs no EXIT trap
  # The CLI gets the caller's TMPDIR, not the removed one. The trap goes first: a failed exec would run it on that.
  trap - EXIT
  if [[ -n "$_tb_caller_tmpdir" ]]; then TMPDIR="$_tb_caller_tmpdir"; else unset TMPDIR; fi
  printf '\n'
  _tb_hand_to_home
fi
_tb_fetch_core
bash "$TMPDIR/install-k8s.sh" "$@"
_tb_done=1
}
