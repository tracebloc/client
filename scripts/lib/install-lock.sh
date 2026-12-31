#!/usr/bin/env bash
# =============================================================================
#  install-lock.sh — one installer run at a time on Linux and in the WSL distro.
#  The run takes an exclusive, non-blocking flock(2) on a file beside the install
#  record for its whole life; a second run refuses by name, with the holder's PID
#  and start time, before it installs, mints or writes anything. The kernel drops
#  the lock when its holder exits, so a killed run never leaves the machine locked.
#  macOS keeps its own lock, the helm lock (helm-release.sh), around each helm call.
# =============================================================================

# The lock is held on this descriptor until the run ends (a fixed number: bash 3.2
# has no {fd} form). A child that outlives the run would keep the lock, so every
# long-lived background loop and the log tee are started with `9>&-` (this number). A
# step keeps it on purpose: tb_step_reap ends it with the run, and one that outlives
# that still holds the next run off.
_TB_INSTALL_LOCK_FD=9
# What the lock did before the log file exists; tb_install_lock_note logs it once it does.
_TB_INSTALL_LOCK_NOTE=""
# flock -E: the exit code that means "held by another", told from a flock that failed.
_TB_INSTALL_LOCK_BUSY=75

# _tb_install_lock_file -- where the lock lives: install.lock beside the install record.
_tb_install_lock_file() {
  local _rec; _rec="$(tb_record_path)"
  printf '%s/install.lock' "${_rec%/*}"
}

# _tb_install_lock_holder FILE -- the holder's text ("PID N, started T"), or nothing.
_tb_install_lock_holder() {
  local _pid="" _at="" _l
  while IFS= read -r _l; do
    case "$_l" in
      pid=*) _pid="${_l#pid=}" ;;
      started=*) _at="${_l#started=}" ;;
    esac
  done < "$1" 2>/dev/null || true
  [[ "$_pid" =~ ^[0-9]+$ ]] || return 0
  printf 'PID %s%s' "$_pid" "${_at:+, started $_at}"
}

# _tb_install_lock_ended FILE -- true when the PID the holder recorded is gone, so what
# holds the lock is a step of that run. Only "No such process" says so: another user's
# live run answers "not permitted".
_tb_install_lock_ended() {
  local _pid _why
  _pid="$(sed -n 's/^pid=\([0-9][0-9]*\)$/\1/p' "$1" 2>/dev/null)" || return 1
  [[ -n "$_pid" ]] || return 1
  if _why="$(LC_ALL=C kill -0 "$_pid" 2>&1)"; then return 1; fi
  [[ "$_why" == *"No such process"* ]]
}

# tb_install_lock_note -- write what tb_install_lock did to the install log, once it is open.
tb_install_lock_note() { [[ -z "$_TB_INSTALL_LOCK_NOTE" ]] || log "$_TB_INSTALL_LOCK_NOTE"; return 0; }

# tb_install_lock -- take the install-wide lock, or end the run by name when another
# install holds it. Linux and WSL only (the Mac's lock is the helm lock). A host with
# no flock, or a home it cannot write, runs unlocked and says so in the log: refusing
# every such install would be worse than the race this closes. The log is not open yet:
# the outcome is kept for tb_install_lock_note.
tb_install_lock() {
  [[ "${OS:-$(uname -s)}" == "Linux" ]] || return 0
  [[ -n "${TRACEBLOC_RECORD_HOME:-${HOME:-}}" ]] || { _TB_INSTALL_LOCK_NOTE="Install lock: no home to keep it in; running without it."; return 0; }
  command -v flock >/dev/null 2>&1 || { _TB_INSTALL_LOCK_NOTE="Install lock: flock is not installed; running without it."; return 0; }
  local _f _dir _holder
  _f="$(_tb_install_lock_file)"; _dir="${_f%/*}"
  mkdir -p "$_dir" 2>/dev/null || { _TB_INSTALL_LOCK_NOTE="Install lock: couldn't create ${_dir}; running without it."; return 0; }
  # <> opens without truncating: a run that loses must still read the holder's line.
  if ! eval "exec ${_TB_INSTALL_LOCK_FD}<>\"\$_f\"" 2>/dev/null; then
    _TB_INSTALL_LOCK_NOTE="Install lock: couldn't open ${_f}; running without it."; return 0
  fi
  local _rc=0
  flock -n -E "$_TB_INSTALL_LOCK_BUSY" "$_TB_INSTALL_LOCK_FD" 2>/dev/null || _rc=$?
  if [[ $_rc -ne 0 && $_rc -ne $_TB_INSTALL_LOCK_BUSY ]]; then
    # A filesystem that cannot lock (NFS lockd, FUSE) is no other install.
    eval "exec ${_TB_INSTALL_LOCK_FD}>&-"
    _TB_INSTALL_LOCK_NOTE="Install lock: flock failed on ${_f} (exit ${_rc}); running without it."; return 0
  fi
  if [[ $_rc -ne 0 ]]; then
    _holder="$(_tb_install_lock_holder "$_f")"
    eval "exec ${_TB_INSTALL_LOCK_FD}>&-"
    TB_EXIT_REFUSED=1
    if _tb_install_lock_ended "$_f"; then
      tb_fail_next "Wait a minute for it to finish, then run the installer again:"
      error "A step of an interrupted tracebloc install is still finishing on this machine. That install (${_holder}) has ended."
    fi
    tb_fail_next "Wait for it to finish, or stop it, then run the installer again:"
    error "Another tracebloc install is already running on this machine${_holder:+ (${_holder})}. Two installs at once would race on the cluster, the client and the release."
  fi
  # Ours: say who holds it. Truncate through the path (same inode), not the descriptor.
  printf 'pid=%s\nstarted=%s\n' "$$" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$_f" 2>/dev/null || true
  _TB_INSTALL_LOCK_NOTE="Install lock: held on ${_f}."
}
