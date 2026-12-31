#!/usr/bin/env bash
# =============================================================================
#  install-k8s.sh  —  One-command Kubernetes + GPU installer  (macOS & Linux)
#
#  Engine  : k3s in Apple's container runtime on a Mac; native k3s on Linux and
#            in tracebloc's WSL distro on Windows
#  GPUs    : NVIDIA (Linux)  ✓     AMD (Linux) ✓     macOS passthrough ✗
#
#  Usage (macOS / Linux):
#    bash <(curl -fsSL https://tracebloc.io/i.sh)
#    -- OR --
#    chmod +x install-k8s.sh && ./install-k8s.sh
#
#  Windows (PowerShell, as the signed-in user; an administrator is needed only
#  once per machine, to enable WSL, and the installer names that one step):
#    irm https://tracebloc.io/i.ps1 | iex
#
#  Environment variable overrides (optional), read under their TRACEBLOC_ names
#  and the legacy aliases listed here:
#    TRACEBLOC_SUBSTRATE=k3s     default: k3s
#                                (the Kubernetes runtime to set up: native k3s on
#                                Linux and inside WSL, and k3s in Apple's VM on a Mac
#                                with Apple silicon and macOS 26 or later. k3d is
#                                set up on no OS: asking for it is refused by name,
#                                and a machine that runs tracebloc on k3d is refused
#                                with the way off it (reinstall.sh). A re-run keeps the
#                                runtime the install recorded; the installer prints
#                                "tracebloc-installer substrate=<name>" first, and
#                                refuses a runtime it doesn't support)
#    TRACEBLOC_CLUSTER_NAME=myapp  default: tracebloc
#    TRACEBLOC_NAMESPACE=myns    default: tracebloc  (k8s namespace + local label;
#                                not prompted — the client is identified by its credentials)
#    TRACEBLOC_HELM_VERSION=v4.2.3  default: v4.2.3  (only the pinned release: any other tag is refused)
#    TRACEBLOC_HOST_DATA_DIR=~/.tracebloc  default: ~/.tracebloc
#    TRACEBLOC_STORAGE_MODE=hostpath  default: node-local
#                                node-local (default) stores datasets on k3s local-path
#                                INSIDE the node — no ~/.tracebloc host dirs, wiped on
#                                cluster delete.
#                                Set TRACEBLOC_STORAGE_MODE=hostpath to keep datasets in
#                                ~/.tracebloc on the host (survive cluster delete;
#                                required for a TRACEBLOC_HOST_DATASET_DIR network mount).
#    TRACEBLOC_HOST_DATASET_DIR=/data01/tracebloc  optional separate dataset dir (hostpath)
#                                Linux/k3s path only.
#    TRACEBLOC_ENV=dev           optional; if unset, no stage var is added to values
#    TRACEBLOC_FORCE_REINSTALL=1  skip the "already set up" stop-and-check gate
#                                and re-run every step (same as --force/--reinstall)
#    TRACEBLOC_LEFTOVER_ACTION=reuse|wipe  non-interactive answer to the leftover-data
#                                guard — same as --reuse-data / --wipe-data.
#                                A new install onto a machine that still holds old
#                                data STOPS and asks by default rather than
#                                silently adopting it; a fresh TRACEBLOC_HOST_DATA_DIR (or
#                                --data-dir=PATH) sidesteps the prompt.
#    TRACEBLOC_SKIP_LEFTOVER_GUARD=1  bypass the leftover-data guard entirely
#    TRACEBLOC_SKIP_REBOOT_PROMPT=1 (Linux) skip "Reboot now?" after NVIDIA driver install
#    TRACEBLOC_SKIP_EXAMPLE=1    don't set up your account's example use case after a
#                                connected install (the CLI you signed in with sets it
#                                up once per account)
#    TRACEBLOC_EXAMPLE_TIMEOUT=15m  how long setting up the example use case may take
#                                with no terminal attached (CI, automation); past it,
#                                that step stops and the install still succeeds
#    TRACEBLOC_REPORT_USAGE=1    report each training container's running time,
#                                CPU use and hardware to tracebloc (1|true|yes;
#                                default off). It also lets the client read CPU time
#                                from the kubelet: `get` on nodes/proxy, cluster-wide
#    TRACEBLOC_TRAINING_RESOURCES="cpu=4,memory=16Gi"  CPU/RAM each training run
#                                may use (sized to the machine, else the contract
#                                floor cpu=1,memory=2Gi; sets requests==limits)
# =============================================================================

set -euo pipefail

# ── Resolve script directory (works with symlinks and macOS BSD readlink) ────
_realpath() {
  local target="$1"
  while [[ -L "$target" ]]; do
    local dir; dir="$(cd "$(dirname "$target")" && pwd)"
    target="$(readlink "$target")"
    [[ "$target" != /* ]] && target="$dir/$target"
  done
  echo "$(cd "$(dirname "$target")" && pwd)/$(basename "$target")"
}
SCRIPT_DIR="$(dirname "$(_realpath "$0")")"
LIB_DIR="${SCRIPT_DIR}/lib"

# ── Source modules ───────────────────────────────────────────────────────────
# A stale bootstrap (tracebloc.io/i.sh: its FILES list is hand-maintained) may not have fetched
# a module. Refuse by name before the first source; plain printf, since errors.sh may be the one missing.
_tb_missing=""
for _tb_m in settings output progress errors retry download root kube host substrate record \
  preflight preflight-storage detect-gpu gpu-nvidia gpu-amd setup-macos setup-linux cluster k3s k3s-firewall \
  k3s-apparmor k3s-gpu k3s-prepared k3s-config k3s-kubeconfig gpu-plugins install-client-helm training-fit helm-progress mysql-engine credentials dashboard-link chart-source helm-set-args machine-facts helm-release summary diagnose; do
  [[ -f "${LIB_DIR}/${_tb_m}.sh" ]] || _tb_missing="${_tb_missing} ${_tb_m}.sh"
done
if [[ -n "$_tb_missing" ]]; then
  printf 'This installer is missing:%s\nIt came from an out-of-date copy of the bootstrap. Run the installer again:\n  bash <(curl -fsSL https://tracebloc.io/i.sh)\n' "$_tb_missing" >&2
  exit 1
fi
unset _tb_m _tb_missing
source "${LIB_DIR}/settings.sh"; source "${LIB_DIR}/output.sh"; source "${LIB_DIR}/progress.sh"
source "${LIB_DIR}/errors.sh"; source "${LIB_DIR}/retry.sh"; source "${LIB_DIR}/download.sh"
source "${LIB_DIR}/root.sh"; source "${LIB_DIR}/kube.sh"; source "${LIB_DIR}/host.sh"; source "${LIB_DIR}/substrate.sh"; source "${LIB_DIR}/record.sh"
# telemetry.sh next, so the install clock starts before any work and step_header / install_cleanup find its
# hooks. Guarded: a stale bootstrap may lack it, and aborting for want of self-reporting is a poor trade.
if [[ -f "${LIB_DIR}/telemetry.sh" ]]; then
  source "${LIB_DIR}/telemetry.sh"
fi
source "${LIB_DIR}/preflight.sh"; source "${LIB_DIR}/preflight-storage.sh"; source "${LIB_DIR}/detect-gpu.sh"
source "${LIB_DIR}/gpu-nvidia.sh"; source "${LIB_DIR}/gpu-amd.sh"; source "${LIB_DIR}/setup-macos.sh"; source "${LIB_DIR}/setup-linux.sh"
source "${LIB_DIR}/cluster.sh"
source "${LIB_DIR}/k3s.sh"
source "${LIB_DIR}/k3s-firewall.sh"
source "${LIB_DIR}/k3s-apparmor.sh"
source "${LIB_DIR}/k3s-gpu.sh"
source "${LIB_DIR}/k3s-prepared.sh"
source "${LIB_DIR}/k3s-config.sh"
source "${LIB_DIR}/k3s-kubeconfig.sh"
# The macOS node (2.1 part 6) is three libs, all or none; a stale bootstrap may lack them (refused by name, _native_k3s_refuse_host).
if [[ -f "${LIB_DIR}/mac-runtime.sh" && -f "${LIB_DIR}/mac-container.sh" && -f "${LIB_DIR}/mac-login-items.sh" ]]; then
  source "${LIB_DIR}/mac-runtime.sh"
  source "${LIB_DIR}/mac-container.sh"
  source "${LIB_DIR}/mac-login-items.sh"
fi
source "${LIB_DIR}/gpu-plugins.sh"; source "${LIB_DIR}/install-client-helm.sh"; source "${LIB_DIR}/training-fit.sh"; source "${LIB_DIR}/helm-progress.sh"; source "${LIB_DIR}/mysql-engine.sh"; source "${LIB_DIR}/credentials.sh"; source "${LIB_DIR}/dashboard-link.sh"; source "${LIB_DIR}/chart-source.sh"; source "${LIB_DIR}/helm-set-args.sh"; source "${LIB_DIR}/machine-facts.sh"; source "${LIB_DIR}/helm-release.sh"
# install-cli.sh may be absent if an older bootstrap copy (e.g. a not-yet-updated
# tracebloc.io/i.sh, whose FILES list is hand-maintained) didn't fetch it. Guard the
# source so a stale bootstrap degrades gracefully (Step 5 is skipped) instead of aborting
# under `set -e`. An `if` block, NOT `[[ -f … ]] && source`: a false `&&` trips `set -e`.
if [[ -f "${LIB_DIR}/install-cli.sh" ]]; then
  source "${LIB_DIR}/install-cli.sh"
fi
# provision.sh (the sign-in + client-create-before-Helm step) likewise: absent under a
# stale bootstrap, the installer degrades to the dual-mode credential path.
if [[ -f "${LIB_DIR}/provision.sh" ]]; then
  source "${LIB_DIR}/provision.sh"
fi
# assess.sh (the stop-and-check gate) likewise: absent under a stale bootstrap, the
# installer simply runs the full flow (no gate).
if [[ -f "${LIB_DIR}/assess.sh" ]]; then
  source "${LIB_DIR}/assess.sh"
fi
# reinstall.sh (D10: native k3s never on a machine that runs tracebloc on k3d) may
# likewise be absent under a stale bootstrap. Guarded like the others, but main()
# never SKIPS its check when it is missing: the run then refuses by name.
if [[ -f "${LIB_DIR}/reinstall.sh" ]]; then
  source "${LIB_DIR}/reinstall.sh"
fi
# probe.sh (host capability/privilege audit) likewise: absent under a stale bootstrap,
# `--diagnose` simply omits the install-tier section.
if [[ -f "${LIB_DIR}/probe.sh" ]]; then
  source "${LIB_DIR}/probe.sh"
fi
# install-lock.sh (one run at a time, Linux and WSL): absent under a stale bootstrap, no lock.
if [[ -f "${LIB_DIR}/install-lock.sh" ]]; then
  source "${LIB_DIR}/install-lock.sh"
fi
source "${LIB_DIR}/summary.sh"
source "${LIB_DIR}/diagnose.sh"

# The run is not finished until it says so: bash 3.2 hands the
# EXIT trap a 0 for a `set -u` abort, so a 0 counts only with _tb_done=1, which
# main's normal end and each intended `exit 0` set (tb_exit_rc, errors.sh). Set
# here, not inherited: an exported _tb_done=1 must not vouch for this run.
_tb_done=0
trap 'install_cleanup; exit "${_TB_EXIT_RC:-1}"' EXIT
# Record the site of the first failing command. `set -E` (errtrace)
# is what makes this useful: without it an ERR trap fires only at top level, so
# every failure inside install_macos / install_linux — i.e. nearly all of them —
# stayed invisible, and the user got a generic closer over an empty log.
# _record_err is the trap's FIRST command so `$?` is still the failure's status;
# the location is passed in because BASH_SOURCE/LINENO inside the recorder would
# describe errors.sh. Recording only — it never alters control flow.
set -E
trap '_record_err "${BASH_SOURCE[0]:-?}:${LINENO}" "$BASH_COMMAND"' ERR
# Route SIGINT/SIGTERM through a normal exit so the EXIT trap (install_cleanup)
# always runs — it shreds the transient machine credential. Without these,
# a Ctrl-C in the brief mint→source window could leave the 0600 secret on disk.
trap 'exit 130' INT
trap 'exit 143' TERM

# ── Main ─────────────────────────────────────────────────────────────────────
#  Structured as the six-step first-run run-through (a–f). Each step prints a
#  numbered gerund header via step_header ("[1/6] Checking your machine") and a
#  trailing blank-line pair (the run-through's spacing). Step b owns the prerequisites
#  AND the tracebloc CLI (moved out of provisioning — step d needs it to sign in).
main() {
  # install.sh's healthy bailout found a TRACEBLOC_ variable it does not read and asks only
  # for the name check (the known set is every installer source's, and only this run has
  # them): name each such setting, touch nothing, and stop with 0 so the bootstrap hands
  # the healthy machine to the home screen. Terminal like --help, so no run event either, and it runs before _main_dispatch: a refusal there
  # (the Mac floor, the k3d check, a flag) would end the bootstrap's run before the home screen.
  if [[ "${TRACEBLOC_SETTINGS_CHECK_ONLY:-}" == "1" ]]; then
    trap - EXIT
    # validate_config's pair, in its order: a retired setting is a known name.
    tb_say_ignored_settings
    tb_warn_unknown_settings
    _tb_done=1
    exit 0
  fi

  _main_dispatch "$@"
  _main_begin "$@"
  _main_steps_a_to_c
  _main_steps_d_to_f
}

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

# The flags that answer and exit, whatever else was asked, AT ANY POSITION as install.sh
# scans them: the failure footer says "re-run with --diagnose", so it comes appended to the
# command that failed, which must not run again. --help wins over --diagnose.
# install-bootstrap.bats reads the terminal flags off the case arms here.
_main_terminal_flags() {
  local _arg _dir
  for _arg in "$@"; do
    case "$_arg" in
      --help|-h) print_help ;;
    esac
  done
  for _arg in "$@"; do
    case "$_arg" in
      # Support bundle: redacted diagnostics, before any install work (so it works even when
      # the install is broken), read from the --data-dir the run was given. Clear the EXIT
      # trap so the post-install cleanup message doesn't fire after a diagnose run.
      --diagnose)
        for _dir in "$@"; do case "$_dir" in --data-dir=*) host_data_dir="${_dir#*=}" ;; esac; done
        trap - EXIT; run_diagnose; exit $? ;;
    esac
  done
}

# Before the run commits to installing: --help, --diagnose, the refusals, prepare-host.
_main_dispatch() {
  _main_terminal_flags "$@"

  # The Windows installer's client run hands over the credential on stdin
  # (TRACEBLOC_CREDENTIAL_STDIN=1, tracebloc's WSL distro): read it before anything else,
  # so the write that sent it is always read. It refuses nothing here: what it found
  # wrong, and a build without provision.sh, is refused by name after the substrate line
  # (refuse_wsl_run). Both are set by that read alone, never inherited: a stale
  # TRACEBLOC_STDIN_CRED_FILE would hand step d a credential this run never read, and a
  # stale refusal would refuse a run that was never handed one.
  TRACEBLOC_STDIN_CRED_FILE=""; TB_STDIN_CRED_REFUSAL=""
  if [[ "${TRACEBLOC_CREDENTIAL_STDIN:-}" == 1 ]] && declare -F provision_read_stdin_credential >/dev/null 2>&1; then
    provision_read_stdin_credential
  fi

  # The substrate line (the installer contract, scripts/spec/install-record.schema.json):
  # printed BEFORE anything below can refuse, so whoever reads this output can tell which
  # substrate a refusal belongs to. Only then is an unsupported request refused, by name.
  # --help and --diagnose above install nothing and refuse nothing, so they print no line.
  # A re-run without TRACEBLOC_SUBSTRATE keeps the substrate its install recorded
  # (tb_substrate_resolve, read-only); a Mac gets k3s on Apple container, and Linux,
  # outside WSL and inside it, native k3s, k3d being retired on every OS. A resolution
  # that cannot tell, or a request for a retired substrate, is refused by name after the
  # line. So is a new install on a Mac below the floor (Apple silicon, macOS 26 or later),
  # before setup_log_file writes anything; prepare-host below is refused there too.
  tb_substrate_resolve
  print_substrate_token

  # An argument the installer does not know is refused before anything is read, written
  # or installed, naming it and the nearest flag it does know: the two
  # flag loops below only ever pick out what they know, so a typo reached the install as
  # if it had not been typed.
  local _unk
  _unk="$(unknown_flag_refusal "$@")"
  [[ -z "$_unk" ]] || { TB_EXIT_REFUSED=1; error "$_unk"; }
  refuse_unsupported_substrate
  refuse_unresolved_substrate
  # tracebloc's WSL distro runs only as the Windows installer runs it: native k3s, and one
  # of its two runs (host.sh). Any other WSL distro is refused, whatever the substrate.
  refuse_wsl_run
  # A stage no mapping knows (the retired dev environment among them) is refused
  # here, before any path reads it.
  refuse_unknown_env
  # A Mac below the floor is stopped here, first on every path and as its own
  # refusal: every Mac resolves k3s since 4.1, so
  # the D10 check below, which asks the macOS node's refusals, would reach it next.
  refuse_unsupported_mac
  # Native k3s is never set up on a machine that runs tracebloc on k3d (D10): what
  # tracebloc's own install record says is read, and such a machine is refused by
  # name before anything below installs, writes or starts. A bootstrap too old to
  # have fetched reinstall.sh cannot read it, so it refuses by name too.
  declare -F refuse_k3d_machine >/dev/null 2>&1 \
    || error "This installer build can't check whether this machine runs tracebloc on k3d (stale bootstrap), and k3s is never set up beside it. Re-run: bash <(curl -fsSL https://tracebloc.io/i.sh)"
  refuse_k3d_machine

  # prepare-host: the standalone, admin-run Tier-2 step — installs the privileged
  # prerequisites so a researcher can then install unprivileged at Tier 0, and grants them
  # k3s through its group. Terminal like --diagnose (never provisions as the admin); clear
  # the EXIT trap so no post-install cleanup message fires. Accept both the bootstrap
  # positional (`… | bash -s -- prepare-host`) and the direct flag, AT ANY POSITION —
  # install.sh's bailout exemption scans all args, so a run like `--force prepare-host`
  # must dispatch here too, never fall through into a (forced) full provision as the admin
  # (Bugbot r4). --print: list every command prepare-host would run as root, and run none.
  # Read from the arguments only, never the environment.
  local _a_ph _a_pr
  TRACEBLOC_PREPARE_PRINT=""
  for _a_pr in "$@"; do [[ "$_a_pr" == "--print" ]] && TRACEBLOC_PREPARE_PRINT=1; done
  for _a_ph in "$@"; do
    [[ "$_a_ph" == "prepare-host" || "$_a_ph" == "--prepare-host" ]] || continue
    # Replace the full install_cleanup (its credential-shred + "did not complete"
    # messaging don't apply to a host-prep run) with a lightweight reaper that still tears
    # down the sudo keepalive preflight_sudo starts — otherwise it orphans a background
    # loop polling `sudo` every 50s, and the step a Ctrl-C leaves running. It reaps the
    # private download directories too: prepare-host installs the same prerequisites, so it
    # can be mid-download when it dies. Its status takes tb_exit_rc's rule, inlined: like the declare -F guard above
    # it, this trap cannot assume the libs loaded. A refusal that set its way out
    # (tb_fail_next) shows it through tb_end_of_run; a plain failure ends silent.
    trap '_tb_rc=$?; if [ -n "${SUDO_KEEPALIVE_PID:-}" ]; then kill "$SUDO_KEEPALIVE_PID" 2>/dev/null || true; fi; if [ "$_tb_rc" -ne 0 ] && declare -F tb_step_reap >/dev/null 2>&1; then tb_step_reap; fi; if declare -F tb_scratch_reap >/dev/null 2>&1; then tb_scratch_reap; fi; [ "$_tb_rc" -ne 0 ] || [ "${_tb_done:-0}" = 1 ] || _tb_rc=1; if [ "$_tb_rc" -ne 0 ] && [ -n "${TB_EXIT_REFUSED:-}" ] && [ -n "${_TB_FAIL_SET:-}" ] && declare -F tb_end_of_run >/dev/null 2>&1; then tb_end_of_run "$_tb_rc"; fi; exit "$_tb_rc"' EXIT
    setup_log_file
    # The leftover-data answers apply here too: prepare-host on native k3s refuses
    # --wipe-data and lists the named user's data with no wipe offered, and the re-run hint
    # it prints names --reuse-data, and --data-dir is the administrator's own choice of
    # where the volumes live. The install's own flag loop below never runs on this path,
    # so they are read before the dispatch.
    local _a_lf
    for _a_lf in "$@"; do
      case "$_a_lf" in
        --reuse-data) leftover_action=reuse ;;
        --wipe-data)  leftover_action=wipe ;;
        --data-dir=*) host_data_dir="${_a_lf#*=}" ;;
      esac
    done
    if declare -F run_prepare_host >/dev/null 2>&1; then
      run_prepare_host; _ph_rc=$?; [[ $_ph_rc -ne 0 ]] || _tb_done=1; exit "$_ph_rc"
    fi
    error "This installer build doesn't include prepare-host (stale bootstrap). Re-run: bash <(curl -fsSL https://tracebloc.io/i.sh) prepare-host"
  done
  # --print lists prepare-host's commands; an install has no --print, and must never
  # start one when an administrator asked only to see a plan.
  [[ -z "$TRACEBLOC_PREPARE_PRINT" ]] \
    || error "--print lists what prepare-host would run as root, and runs none of it. Ask for it with prepare-host: bash <(curl -fsSL https://tracebloc.io/i.sh) prepare-host --print"
}

# The run committed to installing: its flags, the checks before its log, the log itself.
_main_begin() {
  # Past this line the run is committed to installing, so it is the one that produces an
  # outcome event. Everything above is terminal and touches nothing: --help exits 0,
  # --diagnose clears the EXIT trap, and prepare-host swaps it for a lightweight reaper.
  # Without this latch, a `--help` emitted install.run.succeeded and inflated the
  # denominator of the failure rate the ticket exists to produce (Bugbot).
  #
  # NOT covered, deliberately: prepare-host. It is a different command with its
  # own registry component (§10.1 gives `installer` the components install /
  # preflight / upgrade), and reporting it as tracebloc.component=install would
  # be mislabelling it rather than measuring it.
  if declare -F telemetry_run_started >/dev/null 2>&1; then
    telemetry_run_started
  fi

  # Run-modifying flags (unlike --help/--diagnose, which are terminal). --force /
  # --reinstall skips the stop-and-check gate below and re-runs every step. Also
  # honored via TRACEBLOC_FORCE_REINSTALL=1 for the curl|bash path (assess.sh
  # seeds that default; here we let the flag override it).
  local _arg
  for _arg in "$@"; do
    case "$_arg" in
      --force|--reinstall) force_reinstall=1 ;;
      # Leftover-data guard: non-interactive answers to the reuse/wipe/
      # new-dir prompt. --data-dir=PATH just points host_data_dir elsewhere
      # (validate_config resolves it below), so a fresh dir sidesteps the prompt.
      --reuse-data) leftover_action=reuse ;;
      --wipe-data)  leftover_action=wipe ;;
      --data-dir=*) host_data_dir="${_arg#*=}" ;;
    esac
  done

  # Refuse a sudo-wrapped full run BEFORE any file is created: running the
  # whole install as root sets the cluster up for root and root-owns the user's ~/.tracebloc
  # + ~/.kube. prepare-host (the admin path) already dispatched-and-exited above;
  # a genuine root login (no SUDO_USER) is allowed. Guarded so a stale bootstrap
  # without the helper proceeds as before (same pattern as early_data_dir_guard).
  if declare -F refuse_sudo_wrapped_install >/dev/null 2>&1; then
    refuse_sudo_wrapped_install
  fi

  validate_config
  # A native k3s re-run keeps the storage its release was installed with:
  # read it here, before the first pre-install reader of
  # TB_STORAGE_MODE (the guard below, preflight, guard_leftover_data), so each judges
  # where the release keeps its data. It decides only when it can see the release;
  # otherwise install_client_helm reads it once k3s is up. Guarded like its neighbours.
  if declare -F _native_k3s_release_storage >/dev/null 2>&1; then
    _native_k3s_release_storage early
  fi
  # Pre-log network-FS guard: setup_log_file mkdirs host_data_dir and redirects the whole
  # session's output onto it — refuse a network-FS target BEFORE that unguarded mkdir can
  # fail (or land root-squashed) on an NFS home. Guarded so a stale bootstrap without the
  # new helper proceeds as before (same pattern as the assess/host_audit gates below).
  if declare -F early_data_dir_guard >/dev/null 2>&1; then
    early_data_dir_guard
  fi
  # One install at a time on Linux and WSL, after the guard whose mkdir it must not pre-empt (unlocked on a stale bootstrap).
  # An `if` block, NOT `declare -F … && fn`: under `set -e` a false `&&` aborts the run.
  if declare -F tb_install_lock >/dev/null 2>&1; then
    tb_install_lock
  fi
  setup_log_file
  if declare -F tb_install_lock_note >/dev/null 2>&1; then
    tb_install_lock_note
  fi
  # Committed to installing: from here every artefact is recorded as it is created.
  TRACEBLOC_RECORD_ARMED=1
  print_banner

  # ── Stop-and-check gate ──────────────────────────────────────────────────
  # assess_existing_install inspects the machine READ-ONLY: a fresh or degraded box
  # gets one line, a healthy native k3s one log line, and every one goes on to the
  # normal flow below (step c moves a healthy node forward). It ends the run on a
  # client of another stage than this run's, --force/--reinstall included, and
  # skips the rest of its reads for them. Guarded so a stale bootstrap that didn't
  # fetch assess.sh simply runs the full flow.
  if declare -F assess_existing_install >/dev/null 2>&1; then
    assess_existing_install
  fi

  # Trust an explicit corporate CA across every host tool (cosign/helm/git/curl)
  # BEFORE preflight's HTTPS probes and any tool download, so a TLS-inspecting proxy
  # is handled end-to-end. Guarded so a stale bootstrap without the helper
  # proceeds as before (same pattern as the assess/early_data_dir gates).
  if declare -F wire_ca_trust >/dev/null 2>&1; then
    wire_ca_trust
  fi
}

# Steps a to c: the machine checked, its dependencies installed, its cluster created.
_main_steps_a_to_c() {
  # ── a) Check your machine ────────────────────────────────────────────────
  step_header a "Checking your machine"
  run_preflight
  detect_gpu
  # Host audit: capability/privilege probe + the chosen install tier (INSTALL_TIER).
  # Guarded: a stale bootstrap without probe.sh simply skips it.
  if declare -F host_audit >/dev/null 2>&1; then
    host_audit
  fi
  # The chart step e installs, checked against tracebloc's signature while nothing on
  # the machine has changed yet (verify_client_chart), so a refusal can say so.
  verify_client_chart --before-deps
  if declare -F native_k3s_ask_rights >/dev/null 2>&1; then native_k3s_ask_rights; fi
  step_end a

  # ── b) Install dependencies ──────────────────────────────────────────────
  #     Prerequisites (the cluster runtime + system tools) AND the tracebloc CLI. The
  #     CLI moved here from provisioning: step d (provision_client) needs it to sign in
  #     and mint the credential, so it must exist before then. install_tracebloc_cli is
  #     non-fatal on its own; step d's `has tracebloc` guard makes a genuinely missing
  #     CLI fatal at the point it's actually required.
  step_header b "Installing dependencies"
  case "$OS" in
    Darwin)   install_macos ;;
    Linux)    install_linux ;;
    MINGW*|MSYS*|CYGWIN*)
      error "Windows detected. Use PowerShell instead:
  irm https://tracebloc.io/i.ps1 | iex" ;;
    *)        error "Unsupported OS: $OS" ;;
  esac
  # Guarded: a stale bootstrap may not have fetched install-cli.sh — then step d's
  # guard (or install_client_helm's dual-mode path) surfaces it. Not in tracebloc's
  # WSL distro: the CLI is the Windows host's, which signs in and creates the client
  # there, so step d here takes the credential it handed over.
  # The CLI step itself never fails; require_tracebloc_cli_floor then stops a run
  # left with a CLI below the platform's floor.
  if [[ -z "$(tb_wsl_phase 2>/dev/null)" ]] && declare -F install_tracebloc_cli >/dev/null 2>&1; then
    install_tracebloc_cli
    require_tracebloc_cli_floor
  fi
  step_end b

  # ── c) Create your secure environment ────────────────────────────────────
  step_header c "Creating your secure environment"
  create_cluster
  # The cluster runs now (step c started a stopped one): the stage of a release the gate could
  # not read is read here, before the WSL cluster run hands over and before anything is
  # registered or upgraded. Guarded like the gate.
  if declare -F assess_stage_recheck >/dev/null 2>&1; then
    assess_stage_recheck
  fi
  # The Windows installer's cluster run ends here: the cluster is up and its
  # kubeconfig merged on the host, which now signs in and creates the client with
  # its own CLI, then runs this core again for the client run.
  if [[ "$(tb_wsl_phase 2>/dev/null)" == "cluster" ]]; then
    tb_record_write
    # One install, one event: the client run reports it (telemetry.sh).
    if declare -F telemetry_run_handed_on >/dev/null 2>&1; then
      telemetry_run_handed_on
    fi
    # What the stop-and-check gate found, for the host's account steps (host.sh):
    # written last, so a file there means this run reached its exit 0.
    tb_wsl_handover_write
    success "The cluster is ready. The Windows installer registers this machine next."
    _tb_done=1
    exit 0
  fi
  # Guarded like the steps' own calls: a stale bootstrap may not carry it.
  if declare -F print_environment_created >/dev/null 2>&1; then
    print_environment_created
  fi
  # The GPU device plugin is no longer applied imperatively here: the chart renders it
  # as a Helm-managed DaemonSet, gated on gpu.devicePlugin.enabled, which
  # install_client_helm sets in step (e) from GPU_VENDOR. So it comes up WITH the release
  # (tracked, and removed on uninstall) and node verification follows the Helm install.
  echo ""; echo ""
}

# Steps d to f: the machine registered, tracebloc installed and connected.
_main_steps_d_to_f() {
  # ── d) Register your machine ─────────────────────────────────────────────
  #     Sign in + `client create` BEFORE Helm, so the minted credential + derived
  #     namespace feed the chart. Dual-mode (TRACEBLOC_VALUES_FILE / pre-supplied
  #     credentials) skips sign-in. Guarded so a stale bootstrap that didn't fetch
  #     provision.sh degrades to the dual-mode path inside install_client_helm.
  step_header d "Registering your machine"
  if declare -F provision_client >/dev/null 2>&1; then
    provision_client
  fi
  echo ""; echo ""

  # ── e) Install tracebloc ─────────────────────────────────────────────────
  step_header e "Installing tracebloc"
  echo -e "  Everything runs on this machine. Raw records stay on your machine."
  echo -e "  What else leaves, and why: https://docs.tracebloc.io/environment-setup/security"
  echo ""
  install_client_helm
  tb_record_write   # the namespace is decided now
  # The Apple-GPU runner's login item, after the chart, which holds its
  # ServiceAccount. The macOS node only, and only with a CLI that carries the runner.
  if declare -F _mac_ct_ensure_runner >/dev/null 2>&1; then _mac_ct_ensure_runner; fi
  # Node-level GPU verification (informational): the chart-managed device plugin
  # rolls out as part of the Helm release above, so confirm the node
  # now advertises the GPU here rather than before Helm. verify_gpu no-ops for a
  # CPU-only host (GPU_VENDOR neither nvidia nor amd).
  verify_gpu
  echo ""; echo ""

  # ── f) Connect to tracebloc ──────────────────────────────────────────────
  #     Wait for the client's workloads to actually come up, then the rich summary.
  step_header f "Connecting to tracebloc"
  wait_for_client_ready
  # The CPU training image, after readiness so its pull never shares the link with the
  # control plane's, and before the example use case, whose first training runs on it.
  # It does not wait for the pull.
  _prepull_training_cpu
  # The account's example use case, by the CLI this run signed in (install-cli.sh).
  # Guarded so a stale bootstrap without it proceeds as before.
  if declare -F setup_example_use_case >/dev/null 2>&1; then
    setup_example_use_case
  fi
  # The GPU training base image, after the example so its multi-GB pull never shares
  # the link with the example's. It does not wait for the pull.
  _prepull_training_parent
  # The macOS node's one restart, after the pre-pulls it waits for, so the runner never
  # restarts it while the user works (mac-login-items.sh). Never the install's failure.
  if declare -F _mac_ct_runner_after_install >/dev/null 2>&1; then _mac_ct_runner_after_install || true; fi
  # A connected, interactive install opens the dashboard (dashboard-link.sh) before the
  # summary, whose first next step then says it is open. When no browser opened here, the
  # line after the summary says where to open it. Neither fails the install; guarded for
  # a stale bootstrap without them.
  if declare -F open_dashboard_link >/dev/null 2>&1; then
    open_dashboard_link || true
  fi
  print_summary
  if declare -F print_dashboard_link >/dev/null 2>&1; then
    print_dashboard_link || true
  fi

  tb_wsl_client_state_write
  # Exit code reflects reality (client_outcome_ok): failures are non-zero so
  # re-runs and automation can tell the difference.
  client_outcome_ok || exit 1
}

main "$@"
_tb_done=1   # the normal end: a 0 from here on is a real success (tb_exit_rc)
