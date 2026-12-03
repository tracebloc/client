#!/usr/bin/env bash
# =============================================================================
#  gpu-amd.sh — AMD ROCm installation (Linux)
# =============================================================================

_detect_ubuntu_codename() {
  if [[ -f /etc/os-release ]]; then
    # shellcheck disable=SC1091
    . /etc/os-release
    echo "${UBUNTU_CODENAME:-${VERSION_CODENAME:-}}"
  elif has lsb_release; then
    lsb_release -cs
  fi
}

_detect_rhel_version() {
  if [[ -f /etc/os-release ]]; then
    # shellcheck disable=SC1091
    . /etc/os-release
    echo "${VERSION_ID:-}"
  fi
}

# _amdgpu_install_url DISTRO -- the pinned amdgpu-install package for DISTRO (jammy,
# noble, el8, el9), built from settings.sh's pin: never `latest`, never a scraped
# listing. Nothing, and 1, for a distro with no pin.
_amdgpu_install_url() {
  local base="https://repo.radeon.com/amdgpu-install/${TRACEBLOC_AMDGPU_INSTALL_VERSION:-}" v="${TRACEBLOC_AMDGPU_INSTALL_PKG_VERSION:-}"
  [[ -n "${TRACEBLOC_AMDGPU_INSTALL_VERSION:-}" && -n "$v" ]] || return 1
  case "$1" in
    jammy|noble) printf '%s/ubuntu/%s/amdgpu-install_%s_all.deb' "$base" "$1" "$v" ;;
    el8|el9)     printf '%s/rhel/%s/amdgpu-install-%s.%s.noarch.rpm' "$base" "${1#el}" "$v" "$1" ;;
    *) return 1 ;;
  esac
}

# _amdgpu_install_pin DISTRO -- the sha256 settings.sh pins for DISTRO's package, or nothing.
_amdgpu_install_pin() {
  case "$1" in
    jammy) printf '%s' "${TRACEBLOC_AMDGPU_INSTALL_SHA256_UBUNTU_JAMMY:-}" ;;
    noble) printf '%s' "${TRACEBLOC_AMDGPU_INSTALL_SHA256_UBUNTU_NOBLE:-}" ;;
    el8)   printf '%s' "${TRACEBLOC_AMDGPU_INSTALL_SHA256_RHEL_8:-}" ;;
    el9)   printf '%s' "${TRACEBLOC_AMDGPU_INSTALL_SHA256_RHEL_9:-}" ;;
  esac
}

install_rocm() {
  log "AMD ROCm setup"

  if has rocm-smi; then
    success "AMD GPU drivers loaded."
    return
  fi

  local distro="" rhel_ver
  if has apt-get; then
    distro="$(_detect_ubuntu_codename)"
  elif has dnf || has yum; then
    rhel_ver="$(_detect_rhel_version)"
    if [[ -n "$rhel_ver" ]]; then distro="el${rhel_ver%%.*}"; fi
  else
    warn "Automatic GPU driver install only supported on Ubuntu/RHEL/CentOS."
    hint "Install manually: https://rocm.docs.amd.com/en/latest/deploy/linux/quick_start.html"
    return
  fi

  # The package is held to settings.sh's pin for this distribution; one with no pin
  # is refused before anything is downloaded.
  local url want
  url="$(_amdgpu_install_url "$distro")" || url=""
  want="$(_amdgpu_install_pin "$distro")"
  if [[ -z "$url" || -z "$want" ]]; then
    hint "Install manually: https://rocm.docs.amd.com/en/latest/deploy/linux/quick_start.html"
    error "This installer has no pinned amdgpu-install for ${distro:-this distribution}, so it cannot verify the AMD GPU driver installer. It supports Ubuntu 22.04 and 24.04 and RHEL 8 and 9."
  fi

  log "Installing ROCm..."
  # Private directory, not a fixed /tmp name: the package is handed to the package
  # manager as root, so a file another account owns at that name in sticky /tmp could
  # be swapped between our download and root installing it.
  local pkg_tmp="" pkg_path
  tb_scratch_dir pkg_tmp tracebloc-amdgpu \
    || error "Could not create a private temporary directory for the ROCm installer under ${TMPDIR:-/tmp}. Free some disk space or set TMPDIR to a writable directory, then re-run."
  pkg_path="${pkg_tmp}/${url##*/}"
  log "Downloading ${url##*/} ..."
  retry 3 5 curl_secure -fsSL "$url" -o "$pkg_path"
  _assert_download_size "$pkg_path" 10000 "amdgpu-install" "$pkg_tmp" "repo.radeon.com"
  if ! _verify_sha256 "$want" "$pkg_path"; then
    tb_scratch_rm "$pkg_tmp"
    error "System tool checksum verification failed"
  fi

  if has apt-get;  then sudo apt-get install -y "$pkg_path"
  elif has dnf;    then sudo dnf install -y "$pkg_path"
  else                  sudo yum install -y "$pkg_path"; fi
  sudo amdgpu-install -y --usecase=rocm
  tb_scratch_rm "$pkg_tmp"

  sudo usermod -aG render,video "$USER"
  success "AMD GPU drivers installed."
  hint "A logout/login may be needed for full GPU access."
}
