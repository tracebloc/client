#!/usr/bin/env bash
# =============================================================================
#  gpu-nvidia.sh — NVIDIA driver installation + Container Toolkit (Linux)
# =============================================================================

# ── Drivers ──────────────────────────────────────────────────────────────────
# _nvidia_driver_pkg_pick FLOOR_MAJOR SEARCH — from `apt-cache search` output, the
# newest nvidia-driver-<N>[-flavour] package whose series N is at or above the
# floor's major, or nothing. Pass 0 as FLOOR_MAJOR for the newest of any series.
_nvidia_driver_pkg_pick() {
  local picked
  picked="$(printf '%s\n' "$2" | awk -v floor="$1" '
    $1 ~ /^nvidia-driver-[0-9]+(-[a-z]+)*$/ {
      n = $1; sub(/^nvidia-driver-/, "", n); sub(/-.*/, "", n)
      if (n + 0 >= floor + 0) print $1
    }' | sort -t- -k3 -n)" || picked=""
  printf '%s' "${picked##*$'\n'}"
}

# _nvidia_driver_not_installed REASON [COMMAND] -- the driver step put no driver in: say
# so, name the manual route. install_nvidia_drivers then returns 1, so dispatch_gpu_setup
# skips the toolkit and there is no reboot flow: the install goes on CPU-only.
# A "drivers installed, reboot" over nothing installed only led to
# a reboot, still no driver, and the same again on the next run. COMMAND, when the
# installer knows it, is the exact install to run by hand, said with one sudo before it.
_nvidia_driver_not_installed() {
  local _rerun="this installer"
  [[ -n "${TB_PREPARE_HOST_RUN:-}" ]] && _rerun="prepare-host"
  warn "The NVIDIA driver was NOT installed: ${1}. This install continues in CPU mode."
  if [[ -n "${2:-}" ]]; then
    hint "To use the GPU, install the NVIDIA driver yourself: sudo ${2#sudo }, reboot, then re-run ${_rerun}."
  else
    hint "To use the GPU, install the NVIDIA driver for your distribution yourself, then re-run ${_rerun}."
  fi
}

# _nvidia_driver_offered_pick FLOOR_MAJOR DEVICES [desktop|headless] -- from
# `ubuntu-drivers devices` output, the driver to install for THIS machine's GPU, in
# ubuntu-drivers' own spelling (`595-open`, `580-server`), or nothing.
# The archive can carry a series ubuntu-drivers does not offer for the card, or offers
# only in another flavour: on Ubuntu 26.04 with an RTX 4050 the archive's newest was
# 615, offered only as 615-open and 615-server-open, so asking for nvidia:615-server and
# nvidia:615 installed nothing. In order, at or above the floor's series:
#   desktop (the default): 1. the driver ubuntu-drivers marks `recommended`; 2. else
#     the newest -server or -server-open; 3. else the newest of any flavour.
#   headless: 1. the newest -server or -server-open (the compute driver with the long
#     support branch and no X stack, as before); 2. else `recommended`; 3. else
#     the newest of any flavour.
# -server comes before -server-open within a series. Below the floor only when
# nothing reaches it: the newest offered. Pure.
_nvidia_driver_offered_pick() {
  printf '%s\n' "$2" | awk -v floor="$1" -v mode="${3:-desktop}" '
    $1 == "driver" && $3 ~ /^nvidia-driver-[0-9]+(-server)?(-open)?$/ {
      name = $3; sub(/^nvidia-driver-/, "", name)
      n = name; sub(/-.*/, "", n); n = n + 0
      tier = 0
      if (n >= floor + 0) {
        rec = ($0 ~ / recommended/); srv = (name ~ /-server/)
        if (mode == "headless") tier = srv ? 3 : (rec ? 2 : 1)
        else if (rec) tier = 3
        else if (srv) tier = 2
        else tier = 1
      }
      key = tier * 100000 + n * 10 + (name ~ /-open$/ ? 0 : 1)
      if (pick == "" || key > best) { best = key; pick = name }
    }
    END { if (pick != "") print pick }'
}

# _nvidia_host_is_desktop -- 0 when this machine boots to a desktop: systemd's default
# target is graphical.target (Ubuntu Desktop, a laptop), 1 otherwise (Ubuntu Server, a
# cloud GPU VM: multi-user.target), and 1 when systemd cannot say. It decides between
# ubuntu-drivers' recommended desktop driver and the -server compute driver
# (_nvidia_driver_offered_pick); an unknown machine keeps the server driver, the choice
# before that. Bounded: systemctl on a wedged bus must not hang the install.
_nvidia_host_is_desktop() {
  local target
  has systemctl || return 1
  target="$(_bounded "${TB_PROBE_TIMEOUT:-5}" systemctl get-default 2>/dev/null)" || return 1
  [[ "${target%%$'\n'*}" == graphical.target ]]
}

# _nvidia_driver_pkg_in NAME... -- 0 when dpkg holds the package of one of the drivers
# NAME (ubuntu-drivers' spelling, `595-open`, `580-server`, `575`): exactly
# nvidia-driver-NAME, or the nvidia-headless(-no-dkms)-NAME that
# `ubuntu-drivers install --gpgpu` puts in.
_nvidia_driver_pkg_in() {
  local pkgs name
  has dpkg-query || return 1
  # dpkg-query exits 1 when one pattern matches nothing, after printing what the other
  # matched: the output is the answer, never the code.
  pkgs="$(dpkg-query -W -f='${db:Status-Abbrev} ${Package}\n' 'nvidia-driver-*' 'nvidia-headless-*' 2>/dev/null || true)"
  for name in "$@"; do
    if grep -Eq "^ii +nvidia-(driver|headless|headless-no-dkms)-${name}\$" <<<"$pkgs"; then return 0; fi
  done
  return 1
}

# _nvidia_driver_went_in NAME... -- 0 when one of the drivers NAME is on this machine
# after the install step: its package (_nvidia_driver_pkg_in), or the
# kernel's nvidia module is of NAME's series. `ubuntu-drivers install` exits 0 on "No
# drivers found for installation", so its exit code never says a
# driver went in; and an older driver already on the machine (a 535 not loaded) is not
# the one just asked for, so any other series is no answer either.
_nvidia_driver_went_in() {
  local name ver=""
  if _nvidia_driver_pkg_in "$@"; then return 0; fi
  if has modinfo; then
    ver="$(modinfo -F version nvidia 2>/dev/null)" || ver=""
    for name in "$@"; do
      [[ -n "$ver" && "${ver%%.*}" == "${name%%-*}" ]] && return 0
    done
  fi
  return 1
}

# _nvidia_ubuntu_drivers_install NAME -- ubuntu-drivers installs NAME. A -server driver
# is asked for with --gpgpu first, then, when that put nothing in, by its plain name,
# which `ubuntu-drivers devices` listed. Each ask is added to the caller's `tried` and
# becomes its `cmd` (the hint's command). Its exit code is not the verdict: the caller
# reads _nvidia_driver_went_in.
_nvidia_ubuntu_drivers_install() {
  if [[ "$1" == *-server* ]]; then
    cmd="ubuntu-drivers install --gpgpu nvidia:${1}"; tried="'${cmd}'"
    if tb_root ubuntu-drivers install --gpgpu "nvidia:${1}" && { tb_root_planning || _nvidia_driver_went_in "$1"; }; then
      return 0
    fi
    log "ubuntu-drivers install --gpgpu nvidia:${1} put no driver in; asking for nvidia:${1} without --gpgpu."
  fi
  cmd="ubuntu-drivers install nvidia:${1}"; tried="${tried:+${tried} and }'${cmd}'"
  tb_root ubuntu-drivers install "nvidia:${1}"
}

# _nvidia_utils_install NAME -- nvidia-smi for the headless driver NAME (`580-server`,
# `615-server-open`). `ubuntu-drivers install --gpgpu` puts in nvidia-headless-no-dkms-NAME,
# which does not pull in the package nvidia-smi is in, nvidia-utils; the -open drivers
# share it with the others. Returns 1, said, when it did not install.
_nvidia_utils_install() {
  local pkg="nvidia-utils-${1%-open}" _rerun="the installer"
  if [[ -n "${TB_PREPARE_HOST_RUN:-}" ]]; then _rerun="prepare-host"; fi
  log "Installing ${pkg}: nvidia-smi for the NVIDIA driver ${1}."
  if $PM_INSTALL "$pkg"; then return 0; fi
  warn "${pkg} did not install, so nvidia-smi is missing and the installer can't check this GPU."
  hint "To use the GPU, install it yourself: sudo apt-get install ${pkg}, then re-run ${_rerun}."
  return 1
}

# _nvidia_smi_missing_for -- prints the installed headless driver whose nvidia-smi is
# missing (_nvidia_utils_install's NAME, without -open), or nothing: nvidia-smi is there,
# or no such driver is. Of several, the one of the kernel module's series, else the newest.
_nvidia_smi_missing_for() {
  local pkgs ver=""
  if has nvidia-smi || ! has dpkg-query; then return 0; fi
  pkgs="$(dpkg-query -W -f='${db:Status-Abbrev} ${Package}\n' 'nvidia-headless-*' 2>/dev/null || true)"
  if has modinfo; then ver="$(modinfo -F version nvidia 2>/dev/null)" || ver=""; fi
  # `hi` is an installed package on hold (apt-mark hold).
  awk -v series="${ver%%.*}" '
    $1 ~ /^[ih]i$/ && $2 ~ /^nvidia-headless-(no-dkms-)?[0-9]+(-server)?(-open)?$/ {
      name = $2; sub(/^nvidia-headless-(no-dkms-)?/, "", name); sub(/-open$/, "", name)
      n = name; sub(/-.*/, "", n); key = n + (n + 0 == series + 0 ? 100000 : 0)
      if (key > best) { best = key; pick = name }
    }
    END { if (pick != "") print pick }' <<<"$pkgs"
}

# _nvidia_driver_loaded_setup -- the kernel runs the NVIDIA driver and nvidia-smi does not
# answer. No driver is installed over it. A headless driver gets its missing nvidia-smi,
# which needs no reboot, and detect_gpu then judges the GPU: 0 when it is kept. Else 1, CPU
# mode, said: what cannot be read is `unreadable` (_nvidia_gpu_floor_gate).
_nvidia_driver_loaded_setup() {
  local name
  name="$(_nvidia_smi_missing_for)"
  if [[ -n "$name" ]]; then
    $PM_UPDATE || log "The package index refresh failed; asking for nvidia-utils from the index already here."
    # A failure is said there; the gate below then gives the CPU-mode verdict.
    _nvidia_utils_install "$name" || true
    if tb_root_planning; then return 0; fi
  fi
  if has nvidia-smi && _gpu_smi &>/dev/null; then detect_gpu; fi
  if ! $NVIDIA_DRIVER_OK; then
    _nvidia_gpu_floor_gate "" ""
    hint "The NVIDIA driver is loaded, so it was not installed again. If nvidia-smi reports a driver/library version mismatch, reboot first."
    return 1
  fi
  if _gpu_floor_skips; then return 1; fi
  return 0
}

# _nvidia_driver_not_loaded NAME... -- 0, said, when the package of a driver NAME, which the
# install step is about to ask for, is already here. The kernel does not run it, and asking
# again installs nothing: that sent every re-run on a machine whose driver never loads
# (Secure Boot) to another reboot. The caller stays in CPU mode.
_nvidia_driver_not_loaded() {
  local name _rerun="the installer"
  if ! _nvidia_driver_pkg_in "$@"; then return 1; fi
  if [[ -n "${TB_PREPARE_HOST_RUN:-}" ]]; then _rerun="prepare-host"; fi
  name="$(_nvidia_smi_missing_for)"
  if [[ -n "$name" ]]; then _nvidia_utils_install "$name" || true; fi
  warn "The NVIDIA driver ${1} is installed but not loaded, so it was not installed again. This install continues in CPU mode."
  hint "To use the GPU, reboot, then re-run ${_rerun}. If you already rebooted, the driver does not load: look for the reason in 'sudo dmesg | grep -i nvidia' (Secure Boot is a common one)."
  return 0
}

# _nvidia_reboot_asked -- asks whether to reboot now: true for y or yes. Enter, n or
# no, no terminal (unattended, as TRACEBLOC_SKIP_REBOOT_PROMPT) and a failed read are
# no; any other answer is asked again. It reads the terminal, never stdin: under
# `curl … | bash` stdin is the (EOF) install pipe, and a bare `read` there would fail
# under `set -e` right after a successful driver install.
_nvidia_reboot_asked() {
  local _choice="" _tty="${TRACEBLOC_TTY:-/dev/tty}"
  [[ -r "$_tty" ]] || return 1
  while read -r -p "  Reboot now? [y/N]: " _choice <"$_tty"; do
    case "$(printf '%s' "$_choice" | tr '[:upper:]' '[:lower:]')" in
      y|yes)   return 0 ;;
      ""|n|no) return 1 ;;
    esac
    tb_choice_refused "$_choice" y/n n
  done
  return 1
}

# install_nvidia_drivers -- returns 0 when the driver is loaded or went in (then the
# reboot flow), 1 when it did not (_nvidia_driver_not_installed) or the driver that is
# here cannot be used (_nvidia_driver_loaded_setup, _nvidia_driver_not_loaded). Its caller
# runs it as an `if` condition, where `set -e` is off, so every install below is checked
# by hand.
install_nvidia_drivers() {
  if $NVIDIA_DRIVER_OK; then
    success "NVIDIA drivers loaded."
    return
  fi
  if _nvidia_kernel_module_loaded; then _nvidia_driver_loaded_setup; return; fi

  log "Installing NVIDIA drivers..."
  warn "NVIDIA GPU detected but no driver is loaded — setting one up now..."

  # The floor's series (facts.env NVIDIA_DRIVER_FLOOR_LINUX). The package is the
  # newest the archive lists at or above it; when it lists none, the newest it
  # does list, said: naming a series the archive does not carry would abort the
  # install. A driver installed here below the hard floor is judged on the next
  # run, which leaves the GPU off (_nvidia_gpu_floor_gate). Only an empty listing
  # falls back to the floor's series by name. Where ubuntu-drivers lists drivers
  # for this GPU, its list decides instead (_nvidia_driver_offered_pick);
  # the archive is read only when it lists none. Whatever was
  # asked, a driver must be on the machine afterwards (_nvidia_driver_went_in).
  # if/else, never `a && b || c`: a FAILED install of the package found must
  # fail here, not quietly fall through to another driver.
  local floor_series="${TB_NVIDIA_DRIVER_FLOOR%%.*}" search pkg series failed="" offered="" devices="" cmd="" tried="" mode=headless
  local -a want=()
  # Only apt-get, dnf and pacman have a driver install here. yum and zypper hosts
  # (setup-linux.sh knows both) are told so, never told a driver went in.
  if ! has apt-get && ! has dnf && ! has pacman; then
    local pm="this machine's package manager"
    if has zypper; then pm="zypper"; elif has yum; then pm="yum"; fi
    _nvidia_driver_not_installed "the installer has no automatic NVIDIA driver install for ${pm}"
    return 1
  fi
  if ! $PM_UPDATE; then
    if has ubuntu-drivers; then cmd="$(_nvidia_driver_update_cmd "$floor_series")"; fi
    _nvidia_driver_not_installed "the package index refresh failed" "$cmd"
    return 1
  fi
  if has apt-get; then
    $PM_INSTALL ubuntu-drivers-common 2>/dev/null || true
    # What ubuntu-drivers offers for THIS GPU decides. Its warnings go
    # to the install log, never the screen; its answer is read, never trusted blind.
    if has ubuntu-drivers; then
      devices="$(_bounded "${TRACEBLOC_UBUNTU_DRIVERS_TIMEOUT:-120}" ubuntu-drivers devices 2>>"${LOG_FILE:-/dev/null}")" || {
        # A timeout (124) is no empty list: the series below comes from the archive, unchecked against this GPU.
        (( $? == 124 )) && warn "ubuntu-drivers did not list this GPU's drivers within ${TRACEBLOC_UBUNTU_DRIVERS_TIMEOUT:-120}s — choosing the series from the package archive instead."
        devices=""
      }
      # A desktop gets ubuntu-drivers' recommended driver; a server, the -server one.
      if _nvidia_host_is_desktop; then mode=desktop; fi
      offered="$(_nvidia_driver_offered_pick "$floor_series" "$devices" "$mode")"
    fi
    if [[ -n "$offered" ]]; then
      series="${offered%%-*}"
      want=("$offered")
      if _nvidia_driver_not_loaded "$offered"; then return 1; fi
      log "ubuntu-drivers offers nvidia:${offered} for this GPU (${mode} machine); installing it."
      if (( series < floor_series )); then
        warn "No NVIDIA driver ${floor_series} or newer is offered for this GPU — installing nvidia:${offered}, older than the driver tracebloc's GPU training images need (CUDA 13), so GPU training will not work on it: update it to ${floor_series} or newer when one is available, then re-run the installer."
      fi
      _nvidia_ubuntu_drivers_install "$offered" || failed="${tried} failed"
    else
      search="$(apt-cache search "^nvidia-driver-[0-9]" 2>/dev/null || true)"
      pkg="$(_nvidia_driver_pkg_pick "$floor_series" "$search")"
      if [[ -z "$pkg" ]]; then
        pkg="$(_nvidia_driver_pkg_pick 0 "$search")"
        if [[ -n "$pkg" ]]; then
          warn "No NVIDIA driver ${floor_series} or newer is available from this machine's package sources — installing ${pkg}, older than the driver tracebloc's GPU training images need (CUDA 13), so GPU training will not work on it: update it to ${floor_series} or newer when one is available, then re-run the installer."
        fi
      fi
      series="${pkg#nvidia-driver-}"; series="${series%%-*}"; series="${series:-$floor_series}"
      if _nvidia_driver_not_loaded "$series" "${series}-server" "${pkg#nvidia-driver-}"; then return 1; fi
      # The first ask's errors stay on the screen and in the log: a
      # series it does not offer is said, not swallowed. `tried` names each ask, `cmd`
      # the last one (the hint's command), `want` the drivers they put in.
      if has ubuntu-drivers; then
        want=("${series}-server" "$series")
        cmd="ubuntu-drivers install --gpgpu nvidia:${series}-server"; tried="'${cmd}'"
        if ! tb_root ubuntu-drivers install --gpgpu "nvidia:${series}-server"; then
          cmd="ubuntu-drivers install nvidia:${series}"; tried="${tried} and '${cmd}'"
          tb_root ubuntu-drivers install "nvidia:${series}"
        fi
      elif [[ -n "$pkg" ]]; then
        cmd="apt-get install ${pkg}"; tried="'${cmd}'"; want=("${pkg#nvidia-driver-}")
        $PM_INSTALL "$pkg"
      else
        # apt lists no nvidia-driver-N: `cmd` stays empty, so the hint never repeats this.
        tried="'apt-get install nvidia-driver-${floor_series}'"; want=("$floor_series")
        $PM_INSTALL "nvidia-driver-${floor_series}"
      fi || failed="the NVIDIA driver package did not install"
    fi
    # An install that "succeeded" over nothing (ubuntu-drivers exits 0 on "No drivers
    # found for installation") is no install: the GPU stays off, said, with the command.
    if [[ -z "$failed" ]] && ! tb_root_planning && ! _nvidia_driver_went_in ${want[@]+"${want[@]}"}; then
      failed="no NVIDIA driver package is installed after ${tried}"
    fi
    # `cmd` is the ask that put the driver in. A failure here is said, and is no failed
    # driver install: the run after the reboot asks again (_nvidia_driver_loaded_setup).
    if [[ -z "$failed" && "$cmd" == *"--gpgpu nvidia:"* ]]; then _nvidia_utils_install "${cmd##*nvidia:}" || true; fi
  elif has dnf; then
    tb_root dnf install -y epel-release 2>/dev/null || true
    # Detect RHEL/CentOS major and arch for correct NVIDIA repo (rhel8/rhel9, x86_64/aarch64)
    local rhel_major rhel_arch
    if [[ -f /etc/os-release ]]; then
      # shellcheck disable=SC1091
      . /etc/os-release
      rhel_major="${VERSION_ID%%.*}"
      rhel_major="${rhel_major:-9}"
    else
      rhel_major="9"
    fi
    case "$(uname -m)" in
      x86_64)  rhel_arch="x86_64" ;;
      aarch64|arm64) rhel_arch="sbsa" ;;
      *)       rhel_arch="x86_64" ;;
    esac
    tb_root dnf config-manager --add-repo \
      "https://developer.download.nvidia.com/compute/cuda/repos/rhel${rhel_major}/${rhel_arch}/cuda-rhel${rhel_major}.repo" 2>/dev/null || true
    # The akmod package is the fallback; when both fail, that is a failed install.
    tb_root dnf module install -y nvidia-driver:latest-dkms 2>/dev/null || \
      tb_root dnf install -y akmod-nvidia || \
      failed="neither 'dnf module install nvidia-driver:latest-dkms' nor 'dnf install akmod-nvidia' succeeded"
  elif has pacman; then
    $PM_INSTALL nvidia nvidia-utils || failed="'pacman -S nvidia nvidia-utils' failed"
  fi
  if [[ -n "$failed" ]]; then
    _nvidia_driver_not_installed "$failed" "$cmd"
    return 1
  fi

  # --print installed nothing, so there is nothing to reboot for.
  if tb_root_planning; then return 0; fi
  local _rerun="the installer"
  [[ -n "${TB_PREPARE_HOST_RUN:-}" ]] && _rerun="prepare-host"
  warn "GPU drivers installed — a reboot is likely required."
  hint "After rebooting, re-run ${_rerun}. Driver steps will be skipped."
  if [[ -n "${TRACEBLOC_SKIP_REBOOT_PROMPT:-}" ]]; then
    log "TRACEBLOC_SKIP_REBOOT_PROMPT set — skipping reboot prompt."
    # DECLARE THE HANDOFF, then exit. This is the installer's "complete this step
    # and re-run" stop — the drivers went in fine and the machine needs a reboot —
    # and telemetry keys `install.run.cancelled` on this marker rather than on the
    # number 2, because grep/curl/tar all exit 2 too and one of those escaping
    # under `set -e` must be counted as the failure it is. Without this line the
    # run books itself as `unexpected_exit_2`, which is the safe direction to be
    # wrong in but still wrong. Guarded for a stale bootstrap that did not fetch
    # telemetry.sh (same shape as install_cleanup's emit call).
    if declare -F telemetry_rerun_handoff >/dev/null 2>&1; then telemetry_rerun_handoff; fi
    exit 2
  fi
  if _nvidia_reboot_asked; then tb_root reboot; fi
  warn "Skipping reboot. GPU may not be available until you restart."
}

# ── Container Toolkit ────────────────────────────────────────────────────────
# Signature of the installed GPU stack (toolkit + driver versions). Empty when it
# can't be determined -> the caller then never caches, so it always re-verifies.
# k3s-gpu.sh's GPU gate (_native_k3s_gpu_wire) compares it with the last wired run's.
_gpu_stack_signature() {
  local ctk drv ctk_out drv_out
  # BOUNDED: a half-ready driver or a stuck device node can make these
  # hang; this runs at the GPU gate on every re-run. On timeout the value is empty,
  # which already means "don't cache".
  #
  # Capture whole, then take the first line with `%%$'\n'*` — NOT `… | head -1`.
  # Under `set -o pipefail` head closes the pipe after line 1, so a chatty/wedged
  # probe whose output passes the ~64KB pipe buffer makes the producer take SIGPIPE
  # and the pipeline exit 141. That used to be papered over by a trailing `|| true`,
  # which is a fail-open: it swallowed the 141 AND every real failure code alike.
  # `|| …_out=""` keeps the documented contract (absent tool / timeout ⇒ empty ⇒
  # don't cache) explicit and set -e safe, with no pipe left to break.
  ctk_out="$(_bounded "${TB_PROBE_TIMEOUT:-5}" nvidia-ctk --version 2>/dev/null)" || ctk_out=""
  drv_out="$(_bounded "${TB_PROBE_TIMEOUT:-5}" nvidia-smi --query-gpu=driver_version --format=csv,noheader 2>/dev/null)" || drv_out=""
  ctk="${ctk_out%%$'\n'*}"
  drv="${drv_out%%$'\n'*}"
  [[ -n "${ctk}${drv}" ]] && printf '%s|%s' "$ctk" "$drv"
  # Always succeed: the installer runs under `set -e`, and the caller assigns this via
  # `$(...)` — an empty signature means "don't cache", not "abort the install".
  return 0
}

# The toolkit's repository files. Variables, so the suite writes them in a sandbox.
TB_NVIDIA_TOOLKIT_KEYRING="/usr/share/keyrings/nvidia-container-toolkit-keyring.gpg"
TB_NVIDIA_TOOLKIT_APT_LIST="/etc/apt/sources.list.d/nvidia-container-toolkit.list"
TB_NVIDIA_TOOLKIT_YUM_REPO="/etc/yum.repos.d/nvidia-container-toolkit.repo"
TB_NVIDIA_TOOLKIT_YUM_KEY="/etc/pki/rpm-gpg/RPM-GPG-KEY-nvidia-container-toolkit"

# The key NVIDIA signs the toolkit's repository with ("NVIDIA CORPORATION (Open Source
# Projects) <cudatools@nvidia.com>"), by fingerprint, and where the repository is. The
# served key is trusted only when it is this one key; the repository files are written
# here, never taken from the server, so they name only this key and this URL.
TB_NVIDIA_TOOLKIT_SIGNER_FPR="C95B321B61E88C1809C4F759DDCAE044F796ECB0"
TB_NVIDIA_TOOLKIT_REPO="https://nvidia.github.io/libnvidia-container/stable"

# _nvidia_toolkit_repo_files_readable [FILE...] -- every FILE that exists and is not
# readable by all is set to 0644; with no FILE, the toolkit's four repository files.
# The core runs under `umask 077` (settings.sh), which `sudo gpg -o` and
# `sudo tee` inherit, so these files came out 0600. apt reads a source list and checks
# its keyring as the unprivileged _apt user: with a 0600 keyring it refused the
# repository as "not signed" (NO_PUBKEY) and the install stopped, and the 0600 files it
# left made every later `apt-get update` fail, so each re-run fell back to CPU.
# setup-linux.sh's setup_pm runs this before the run's first package index refresh, so a
# machine an older installer left that way is repaired; the writes below run it too.
# The check reads as this user; only a repair runs as root.
_nvidia_toolkit_repo_files_readable() {
  local f
  if [[ $# -eq 0 ]]; then
    set -- "$TB_NVIDIA_TOOLKIT_KEYRING" "$TB_NVIDIA_TOOLKIT_APT_LIST" "$TB_NVIDIA_TOOLKIT_YUM_REPO" "$TB_NVIDIA_TOOLKIT_YUM_KEY"
  fi
  for f in "$@"; do
    [[ -e "$f" ]] || continue
    [[ -n "$(find "$f" -maxdepth 0 -perm -0444 2>/dev/null)" ]] && continue
    tb_root chmod 0644 "$f" || warn "Couldn't make ${f} readable (chmod 0644): the package manager will refuse the NVIDIA repository until it is."
  done
  return 0
}

# _nvidia_toolkit_key_fetch DEST -- NVIDIA's repository key into DEST. 1, and no DEST,
# when it could not be downloaded: the caller goes on without the toolkit. A key that was
# downloaded is refused (error) unless it holds exactly one primary key and that key is
# TB_NVIDIA_TOOLKIT_SIGNER_FPR. An empty pin, a key gpg cannot read and a second key all
# refuse: fail closed. The caller reads the exit code, so `set -e` is off in here: every
# command that matters has its own `||`.
# --print downloads nothing, so it checks nothing: the writes it feeds are listed.
_nvidia_toolkit_key_fetch() {
  local dest="$1" fprs="" gpg_home gpg_out gpg_rc=0 gpg_said
  if tb_root_planning; then return 0; fi
  curl_secure -fsSL --max-time 30 "https://nvidia.github.io/libnvidia-container/gpgkey" -o "$dest" \
    || { rm -f "$dest"; return 1; }
  # gpg reads the key in a homedir of its own: it stops where it cannot create ~/.gnupg
  # (HOME at a missing directory, or a user whose home is missing).
  gpg_home="$(mktemp -d)" || error "Couldn't make a temporary directory to read the NVIDIA container toolkit's repository key in."
  gpg_out="$(gpg --homedir "$gpg_home" --batch --with-colons --import-options show-only --import "$dest" 2>"${gpg_home}/stderr")" || gpg_rc=$?
  # The fingerprint of each primary key: the fpr line right after a pub line. The listing
  # decides, not gpg's exit status: gpg exits 2 on a warning after a valid listing.
  fprs="$(awk -F: '/^pub:/{p=1; next} /^fpr:/{ if (p) print $10; p=0 }' <<<"$gpg_out")" || fprs=""
  # gpg's own words, its note that it made the new homedir's keybox left out.
  gpg_said="$(awk '!/keybox .* created$/ { printf "%s%s", s, $0; s = " " }' "${gpg_home}/stderr" 2>/dev/null)" || gpg_said=""
  rm -rf "$gpg_home"
  if [[ -z "$TB_NVIDIA_TOOLKIT_SIGNER_FPR" || "$fprs" != "$TB_NVIDIA_TOOLKIT_SIGNER_FPR" ]]; then
    rm -f "$dest"
    if [[ -z "$fprs" && "$gpg_rc" -ne 0 ]]; then
      error "gpg couldn't read the NVIDIA container toolkit's repository key (exit ${gpg_rc}), so it was not installed. gpg said: ${gpg_said:-nothing}"
    fi
    error "The NVIDIA container toolkit's repository key is not the pinned key (want ${TB_NVIDIA_TOOLKIT_SIGNER_FPR:-none}, got ${fprs:-no readable key}), so it was not installed. Something between this machine and nvidia.github.io changed it; re-run on a network that does not rewrite downloads."
  fi
}

# _nvidia_toolkit_missed VERB [KEEP] -- the toolkit did not come from nvidia.github.io:
# TB_NVIDIA_TOOLKIT_MISSED says so, for the caller's CPU-mode warning. The repository files
# this run wrote go, because dnf stops every later command on a repository it cannot
# reach. KEEP, not empty, leaves them: this run wrote none, or the machine had them before.
_nvidia_toolkit_missed() {
  TB_NVIDIA_TOOLKIT_MISSED="this machine couldn't ${1} NVIDIA's container toolkit from nvidia.github.io"
  # A held lock or a full disk fails the same way, so the host is not blamed here.
  if [[ "$1" == install ]]; then
    TB_NVIDIA_TOOLKIT_MISSED="the package manager couldn't install NVIDIA's container toolkit, and its own error is above"
  fi
  [[ -z "${2:-}" ]] || return 0
  tb_root rm -f "$TB_NVIDIA_TOOLKIT_APT_LIST" "$TB_NVIDIA_TOOLKIT_KEYRING" "$TB_NVIDIA_TOOLKIT_YUM_REPO" "$TB_NVIDIA_TOOLKIT_YUM_KEY" \
    || warn "Couldn't remove NVIDIA's repository files. If the package manager fails on nvidia.github.io, remove ${TB_NVIDIA_TOOLKIT_APT_LIST} or ${TB_NVIDIA_TOOLKIT_YUM_REPO}."
}

# _nvidia_container_toolkit_package -- nvidia-container-toolkit from NVIDIA's
# repository, unless an nvidia-ctk that answers is already here. A key or a package that
# cannot be had from nvidia.github.io stops nothing: TB_NVIDIA_TOOLKIT_MISSED is set and
# the install goes on in CPU mode. A key that is not the pinned one stops it. It touches no
# container runtime: k3s-gpu.sh's _native_k3s_gpu_prepare runs it, then writes the CDI
# spec (slim client 1.1i).
_nvidia_container_toolkit_package() {
  local keep=""
  TB_NVIDIA_TOOLKIT_MISSED=""
  log "Setting up NVIDIA container toolkit"
  if [[ -e "$TB_NVIDIA_TOOLKIT_APT_LIST" || -e "$TB_NVIDIA_TOOLKIT_YUM_REPO" ]]; then keep=1; fi

  if has nvidia-ctk && nvidia-ctk --version &>/dev/null 2>&1; then
    log "NVIDIA Container Toolkit already installed."
  else
    log "Installing nvidia-container-toolkit..."

    if has apt-get; then
      local nvidia_gpg_tmp
      nvidia_gpg_tmp="$(mktemp)"
      if ! _nvidia_toolkit_key_fetch "$nvidia_gpg_tmp"; then _nvidia_toolkit_missed download keep; return 0; fi
      tb_root gpg --batch --yes --dearmor -o "$TB_NVIDIA_TOOLKIT_KEYRING" "$nvidia_gpg_tmp"
      rm -f "$nvidia_gpg_tmp"
      # Written here, not fetched: `$(ARCH)` is apt's own variable.
      printf 'deb [signed-by=%s] %s/deb/$(ARCH) /\n' "$TB_NVIDIA_TOOLKIT_KEYRING" "$TB_NVIDIA_TOOLKIT_REPO" \
        | tb_root tee "$TB_NVIDIA_TOOLKIT_APT_LIST" >/dev/null
      # 0644 before apt reads them: _apt must read both.
      _nvidia_toolkit_repo_files_readable "$TB_NVIDIA_TOOLKIT_KEYRING" "$TB_NVIDIA_TOOLKIT_APT_LIST"
      if ! { tb_root apt-get update -qq && $PM_INSTALL nvidia-container-toolkit; }; then
        _nvidia_toolkit_missed install "$keep"; return 0
      fi

    elif has dnf || has yum; then
      # The verified key is the repository's only gpgkey, from a file; repo_gpgcheck checks
      # the signed metadata, which carries every package's checksum (NVIDIA's own settings).
      local nvidia_key_tmp
      nvidia_key_tmp="$(mktemp)"
      if ! _nvidia_toolkit_key_fetch "$nvidia_key_tmp"; then _nvidia_toolkit_missed download keep; return 0; fi
      tb_root mkdir -p "${TB_NVIDIA_TOOLKIT_YUM_KEY%/*}"
      tb_root cp "$nvidia_key_tmp" "$TB_NVIDIA_TOOLKIT_YUM_KEY"
      rm -f "$nvidia_key_tmp"
      printf '[nvidia-container-toolkit]\nname=nvidia-container-toolkit\nbaseurl=%s/rpm/$basearch\nrepo_gpgcheck=1\ngpgcheck=0\nenabled=1\ngpgkey=file://%s\n' \
        "$TB_NVIDIA_TOOLKIT_REPO" "$TB_NVIDIA_TOOLKIT_YUM_KEY" \
        | tb_root tee "$TB_NVIDIA_TOOLKIT_YUM_REPO" >/dev/null
      _nvidia_toolkit_repo_files_readable "$TB_NVIDIA_TOOLKIT_YUM_KEY" "$TB_NVIDIA_TOOLKIT_YUM_REPO"
      if ! { has dnf && tb_root dnf install -y nvidia-container-toolkit || tb_root yum install -y nvidia-container-toolkit; }; then
        _nvidia_toolkit_missed install "$keep"; return 0
      fi

    elif has pacman; then
      if   has yay;  then yay  -S --noconfirm nvidia-container-toolkit
      elif has paru; then paru -S --noconfirm nvidia-container-toolkit
      else warn "AUR helper not found — install nvidia-container-toolkit from AUR manually."; fi
    fi
    log "NVIDIA Container Toolkit installed."
  fi
}
