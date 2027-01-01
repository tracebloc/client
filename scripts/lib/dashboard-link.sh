#!/usr/bin/env bash
# =============================================================================
#  dashboard-link.sh — the end of an interactive install: open the dashboard
#  in this machine's browser, or say where to open it.
# =============================================================================

# ── Open the dashboard ──────────────────────────────────────────────────────
# At the end of a connected, interactive install the installer opens the plain
# dashboard address (_dashboard_url): `open` on macOS, `xdg-open` on a Linux
# desktop, Start-Process through interop in WSL. Over ssh, without a desktop, or
# when no browser opens, a line after the summary says where to open it.
#
# It asks the backend for nothing and reads no credential. It never fails the
# install: open_dashboard_link and print_dashboard_link return 0 on every path.

# The one shape of URL this installer will hand to a browser: https, a host and a
# path. A quote would break out of the PowerShell string on WSL; a query or a
# fragment could carry a ticket, and the dashboard address has neither.
_dashboard_link_url_ok() {
  [[ "${1:-}" =~ ^https://[A-Za-z0-9.-]+(:[0-9]+)?/[A-Za-z0-9/_-]*$ ]]
}

# _dashboard_link_open URL -- hand URL to this machine's browser. 0 when an opener
# took it, 1 when there is none to take it (no desktop, root, no opener) or the run
# came over ssh: a browser here would open on this machine's screen, not in front
# of whoever runs the install (tb_over_ssh).
_dashboard_link_open() {
  local url="$1" ps="" fallback
  _dashboard_link_url_ok "$url" || return 1
  _dashboard_link_desktop || return 1
  if declare -F _probe_wsl >/dev/null 2>&1 && _probe_wsl; then
    # The browser is the Windows host's. The URL is validated above, so it
    # carries no quote to break out of the single-quoted PowerShell string.
    fallback="${TRACEBLOC_WINDOWS_POWERSHELL:-/mnt/c/Windows/System32/WindowsPowerShell/v1.0/powershell.exe}"
    if command -v powershell.exe >/dev/null 2>&1; then ps="powershell.exe"
    elif [[ -x "$fallback" ]]; then ps="$fallback"
    fi
    [[ -n "$ps" ]] || return 1
    _bounded "${TB_WSL_INTEROP_TIMEOUT:-20}" "$ps" -NoProfile -NonInteractive \
      -Command "Start-Process '$url'" >/dev/null 2>&1 || return 1
    return 0
  fi
  # A browser started as root is the wrong user's (or refuses to start).
  [[ "$(id -u 2>/dev/null)" != 0 ]] || return 1
  case "${OS:-$(uname -s)}" in
    Darwin)
      has open || return 1
      open "$url" >/dev/null 2>&1 || return 1
      ;;
    Linux)
      # XWayland sets DISPLAY on the common Wayland desktops too; a desktop session
      # with none gets the address printed instead.
      [[ -n "${DISPLAY:-}" ]] || return 1
      has xdg-open || return 1
      _dashboard_link_xdg_open "$url" || return 1
      ;;
    *) return 1 ;;
  esac
  return 0
}

# _dashboard_link_xdg_open URL -- xdg-open, detached. On i3 or sway it runs the browser
# itself, in the foreground, so a deadline here would close the browser: still running
# after 5s (10 ticks of 0.5s) means opened, and an opener that ended first says
# by its status. It keeps running after the installer: no terminal, no hangup, and
# neither the install lock (fd 9) nor the terminal copy (fd 7) stays open in it.
_dashboard_link_xdg_open() {
  local pid n=0
  ( trap '' HUP; exec xdg-open "$1" ) </dev/null >/dev/null 2>&1 7>&- 9>&- &
  pid=$!
  while kill -0 "$pid" 2>/dev/null; do
    if [[ $n -ge 10 ]]; then disown "$pid" 2>/dev/null || true; return 0; fi
    sleep 0.5; n=$((n + 1))
  done
  wait "$pid"
}

# _dashboard_link_desktop -- a browser on this machine is in front of whoever runs the
# install: not over ssh, and a Mac, Windows (through WSL) or a Linux desktop session.
_dashboard_link_desktop() {
  ! tb_over_ssh || return 1
  if declare -F _probe_wsl >/dev/null 2>&1 && _probe_wsl; then return 0; fi
  [[ "${OS:-$(uname -s)}" == Darwin || -n "${DISPLAY:-}" || -n "${WAYLAND_DISPLAY:-}" ]]
}

# _dashboard_link_interactive -- a person is at this install: a terminal that can
# really be OPENED, for reading and for the print. Mode bits say yes for a
# /dev/tty with no controlling terminal (the house probe, _tty_usable and
# _login_tty_ok, opens it for that reason), and `>` would truncate a regular file
# a case names as TRACEBLOC_TTY, so this opens it for append.
_dashboard_link_interactive() {
  local tty="${TRACEBLOC_TTY:-/dev/tty}"
  { : <"$tty" >>"$tty"; } 2>/dev/null
}

# open_dashboard_link -- before the summary of a connected install: opens the
# dashboard, and says so to the summary (_TB_DASHBOARD_OPENED, its first next step),
# or leaves print_dashboard_link to say that any computer's browser will do. Prints
# nothing itself.
_TB_DASHBOARD_OPENED=""; _TB_DASHBOARD_ANYWHERE=""
open_dashboard_link() {
  local url
  _TB_DASHBOARD_OPENED=""; _TB_DASHBOARD_ANYWHERE=""
  [[ "${TRACEBLOC_CLIENT_STATE:-}" == "connected" ]] || return 0
  _dashboard_link_interactive || return 0
  # A stage with no dashboard has nothing to open or to print.
  url="$(_dashboard_url 2>/dev/null)" || return 0
  if _dashboard_link_open "$url"; then
    log "Dashboard: opened in the browser."
    _TB_DASHBOARD_OPENED=1
    return 0
  fi
  log "Dashboard: no browser opened here; the line after the summary says where to open it."
  _TB_DASHBOARD_ANYWHERE=1
  return 0
}

# print_dashboard_link -- after the summary: where to open the dashboard, when no
# browser opened here.
print_dashboard_link() {
  [[ -n "${_TB_DASHBOARD_ANYWHERE:-}" ]] || return 0
  printf '  Open your dashboard on any computer: %s\n\n' "$(_dashboard_url)"
  _TB_DASHBOARD_ANYWHERE=""
  return 0
}
