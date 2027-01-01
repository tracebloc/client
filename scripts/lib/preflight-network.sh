#!/usr/bin/env bash
# =============================================================================
#  preflight-network.sh — the preflight's network and connectivity checks
#
#  The network profile a person reads first (_pf_network_profile: an explicit
#  proxy, a corporate CA bundle, TLS inspection), then a probe of every host this
#  install will fetch from (_pf_connectivity), with one line and one remedy per
#  cause when a host does not answer.
#
#  Moved out of preflight.sh, which keeps the backend host map (_pf_backend_host),
#  the line helpers and run_preflight. Sourced after preflight.sh and preflight-storage.sh.
#  Side-effect-safe to source (function definitions only).
# =============================================================================

# The xtrace hold (output.sh). A no-op with an output.sh from before it, so a mixed
# set of libs runs, unheld, rather than stopping on a missing command.
declare -F _tb_trace_off >/dev/null 2>&1 || _tb_trace_off() { :; }
declare -F _tb_trace_on >/dev/null 2>&1 || _tb_trace_on() { :; }

# ── Probes (overridden in bats so checks run without net) ─────────────────────

# Probe a URL for reachability. Echoes one of: ok|dns|refused|timeout|tls|blocked|nocurl
# (or "http <code>" in strict mode). "Reachable" = any HTTP response (200/401/403 all
# count — TLS + HTTP completed). Pass "strict" as $2 for targets whose CONTENT must
# exist (2xx/3xx only — e.g. the Helm repo index.yaml, where the site root 404s by
# design and plain reachability proves nothing).
# Respects the caller's HTTP(S)_PROXY env (curl picks it up), so a TLS-inspecting
# proxy without its CA surfaces here as 'tls'.
_pf_probe_url() {
  local url="$1" mode="${2:-}" code ec
  has curl || { echo "nocurl"; return 0; }
  code=$(curl_secure -sS -o /dev/null --max-time 8 -w '%{http_code}' "$url" 2>/dev/null) && ec=0 || ec=$?
  if [[ -n "$code" && "$code" != "000" ]]; then
    if [[ "$mode" == "strict" && ! "$code" =~ ^[23] ]]; then echo "http $code"; return 0; fi
    echo "ok"; return 0
  fi
  case "${ec:-1}" in
    6)     echo "dns" ;;
    7)     echo "refused" ;;
    28)    echo "timeout" ;;
    35|60) echo "tls" ;;
    *)     echo "blocked" ;;
  esac
  return 0
}

# How far this machine's clock is from a server's, in whole seconds (local minus server), read
# from the Date: header of one response; empty when it cannot be read (no curl, no answer, no
# header, a date this host's `date` cannot parse; HTTP dates are English, so BSD `date -j -f`
# runs under LC_ALL=C or %a/%b fail on a non-English Mac). Certificate checks compare the clock with
# the certificate's dates, so a clock hours or days off fails every handshake as "not yet
# valid" or "expired". -k is safe here: only the header's time is read, nothing it carries
# is trusted. Its own seam: tests replace it.
_pf_clock_skew() {
  has curl || return 0
  local hdr date_str remote local_now
  hdr="$(curl_secure -ksSI --max-time 6 "https://${1:-tracebloc.github.io}/" 2>/dev/null)" || true
  date_str="$(printf '%s\n' "$hdr" | tr -d '\r' | sed -n 's/^[Dd][Aa][Tt][Ee]: //p')"
  date_str="${date_str%%$'\n'*}"
  [[ -n "$date_str" ]] || return 0
  # BSD is chosen by `date -j`, never by trying -d first: BSD date reads -d as a DST value and prints the
  # CURRENT time, so an unparseable header there reads nothing instead of falling through to a zero skew.
  if date -j >/dev/null 2>&1; then remote="$(LC_ALL=C TZ=UTC date -j -f '%a, %d %b %Y %H:%M:%S GMT' "$date_str" +%s 2>/dev/null)" || true
  else remote="$(date -u -d "$date_str" +%s 2>/dev/null)" || true; fi
  [[ "$remote" =~ ^[0-9]+$ ]] || return 0
  local_now="$(date +%s)"
  echo $(( local_now - remote ))
}

# "N minutes" / "N hours" / "N days" for a span of seconds (rounded down, at least 1).
_pf_span_words() {
  local n="${1#-}" v u
  if   (( n >= 86400 )); then v=$(( n / 86400 )); u=day
  elif (( n >= 3600 ));  then v=$(( n / 3600 ));  u=hour
  else v=$(( n / 60 )); (( v >= 1 )) || v=1;      u=minute
  fi
  (( v == 1 )) || u="${u}s"
  printf '%s %s' "$v" "$u"
}

# The pause between connectivity attempts: its own seam, so a test stubs it
# without a file-wide no-op `sleep`.
_pf_retry_pause() { sleep "$1"; }

# _pf_probe_url, retried after a pause: a network blip lasts seconds, so attempts
# made back to back all land inside it. Waits 1s, then 3s, before giving up.
_pf_probe_with_retry() {
  local url="$1" mode="${2:-}" status pause
  status="$(_pf_probe_url "$url" "$mode")"
  for pause in 1 3; do
    [[ "$status" == "ok" ]] && break
    _pf_retry_pause "$pause"
    status="$(_pf_probe_url "$url" "$mode")"
  done
  printf '%s' "$status"
}

# ── Network profile ───────────────────────────────────────────────────
# A plain-language read of the network BEFORE the endpoint probes, so a user on a
# restricted/corporate network sees what's happening up front instead of a cryptic
# failure minutes in. Detects an explicit proxy, a configured corporate CA bundle,
# and (best-effort) TLS inspection. Never fatal, bounded, PII-free (proxy
# credentials are stripped and never printed/logged). The connectivity probes and
# the break-and-inspect hint below still own the actionable fix guidance.

# Strip scheme:// and any user:pass@ credentials from a proxy URL; echo bare
# host:port. Credentials must NEVER reach the screen or log.
_pf_proxy_hostport() {
  local u="${1:-}"
  u="${u#*://}"     # drop scheme://
  u="${u##*@}"      # drop user:pass@ credentials (PII), to the LAST @: a password may hold one
  u="${u%%/*}"      # drop any /path
  echo "$u"
}

# Echo the first explicit proxy from the environment as a bare host:port (creds stripped),
# or empty when none is set. HTTPS takes precedence (that's the one that matters for our
# all-HTTPS egress). Names passed as arguments replace the list.
# _pf_env_proxy runs with bash -x held off, the secret it holds out of the trace (output.sh);
# _tb_untraced__pf_env_proxy below is the function itself.
_pf_env_proxy() { { _tb_trace_off; } 2>/dev/null; _tb_untraced__pf_env_proxy "$@"; local _tb_rc=$?; _tb_trace_on; return "$_tb_rc"; }
_tb_untraced__pf_env_proxy() {
  local v val
  [[ $# -gt 0 ]] || set -- HTTPS_PROXY https_proxy HTTP_PROXY http_proxy
  for v in "$@"; do
    val="${!v:-}"; [[ -n "$val" ]] && { _pf_proxy_hostport "$val"; return 0; }
  done
  return 0
}

# Echo the first explicit proxy from the environment VERBATIM (scheme + any
# user:pass credentials intact), or empty. For the probe CONNECTION only — an
# authenticated proxy needs the credentials to answer the CONNECT, or it 407s and
# the inspection probe silently returns 'unknown'. NEVER print/log this;
# display always uses the credential-stripped _pf_env_proxy.
# _pf_env_proxy_raw runs with bash -x held off, the secret it holds out of the trace (output.sh);
# _tb_untraced__pf_env_proxy_raw below is the function itself.
_pf_env_proxy_raw() { { _tb_trace_off; } 2>/dev/null; _tb_untraced__pf_env_proxy_raw "$@"; local _tb_rc=$?; _tb_trace_on; return "$_tb_rc"; }
_tb_untraced__pf_env_proxy_raw() {
  local v val
  for v in HTTPS_PROXY https_proxy HTTP_PROXY http_proxy; do
    val="${!v:-}"; [[ -n "$val" ]] && { printf '%s' "$val"; return 0; }
  done
  return 0
}

# Percent-decode a URL-encoded string (proxy userinfo), as .NET's
# [Uri]::UnescapeDataString does, so an encoded credential (e.g. a "%40" in a
# password) authenticates as the user wrote it. Percent-only: userinfo
# does not use '+'-for-space, so '+' is left literal.
_pf_urldecode() {
  local s="${1:-}"
  # Escape literal backslashes first so printf '%b' expands ONLY the percent-escapes we
  # turn into \xHH below -- otherwise a '\' (or a '\n'/'\t') in the password is taken as
  # an escape, diverging from .NET's percent-only UnescapeDataString .
  s="${s//\\/\\\\}"
  printf '%b' "${s//%/\\x}"
}

# Echo the configured corporate CA bundle path when TRACEBLOC_CA_BUNDLE or
# CURL_CA_BUNDLE points at a readable file; empty otherwise. SOFT (never errors) —
# the hard validation lives in cluster.sh's _resolve_ca_bundle at cluster-create.
_pf_env_ca_bundle() {
  local v val
  for v in TRACEBLOC_CA_BUNDLE CURL_CA_BUNDLE; do
    val="${!v:-}"; [[ -n "$val" && -f "$val" && -r "$val" ]] && { echo "$val"; return 0; }
  done
  return 0
}

# Return 0 if an X.509 issuer string names a well-known PUBLIC CA (a normal direct
# chain); 1 otherwise (a corporate re-signer — i.e. TLS inspection). Pure/testable.
_pf_issuer_is_public() {
  # Here-string, not a pipe into grep -q: -q closes on the first
  # match, and under inherited pipefail that makes the pipeline 141 even on a
  # MATCH -- inverting this predicate's answer for a long issuer string.
  grep -qiE "DigiCert|Sectigo|Comodo|Let'?s Encrypt|ISRG|Google Trust|GTS |GlobalSign|Amazon|Entrust|GeoTrust|Baltimore|USERTrust|Actalis|Buypass|SSL\.com|Certum|IdenTrust|Microsoft (Azure|RSA|ECC)" <<<"${1:-}"
}

# Best-effort affirmative TLS-inspection probe. Echo yes|no|unknown. Reads the
# issuer of the cert served for a well-known public host (through the proxy when
# one is set); a non-public issuer means a corporate CA is re-signing TLS. Bounded
# and non-hanging: needs openssl AND a timeout tool, else 'unknown' (we never run
# an unbounded openssl s_client that a blackholed 443 could hang forever).
# _pf_detect_tls_inspection runs with bash -x held off, the secret it holds out of the trace (output.sh);
# _tb_untraced__pf_detect_tls_inspection below is the function itself.
_pf_detect_tls_inspection() { { _tb_trace_off; } 2>/dev/null; _tb_untraced__pf_detect_tls_inspection "$@"; local _tb_rc=$?; _tb_trace_on; return "$_tb_rc"; }
_tb_untraced__pf_detect_tls_inspection() {
  has openssl || { echo "unknown"; return 0; }
  { has timeout || has gtimeout; } || { echo "unknown"; return 0; }
  local host="github.com" raw issuer creds user="" pass=""
  local -a args=(s_client -connect "${host}:443" -servername "$host")
  # Connect THROUGH the proxy using the raw value: -proxy takes host:port (creds
  # stripped), and an authenticated proxy additionally needs -proxy_user/-proxy_pass
  # (openssl >= 3.0) or it 407s and issuer capture fails → a false 'unknown' on the
  # exact TLS-inspecting networks this exists to detect. Credentials go to
  # openssl only, URL-decoded (_pf_urldecode) and NEVER printed/logged.
  raw="$(_pf_env_proxy_raw)"
  if [[ -n "$raw" ]]; then
    args+=(-proxy "$(_pf_proxy_hostport "$raw")")
    # Capture-then-match, not `openssl -help | grep -q`: under pipefail, grep -q closing
    # the pipe early makes openssl take SIGPIPE and the pipeline fail, dropping the
    # credential flags on exactly the authenticated proxies this handles.
    if [[ "$raw" == *"@"* ]] && { _pf_ossl_help="$(openssl s_client -help 2>&1 || true)"; [[ "$_pf_ossl_help" == *"-proxy_user"* ]]; }; then
      creds="${raw#*://}"; creds="${creds%%@*}"          # user[:pass], percent-encoded
      if [[ "$creds" == *:* ]]; then
        user="$(_pf_urldecode "${creds%%:*}")"; pass="$(_pf_urldecode "${creds#*:}")"
      else
        user="$(_pf_urldecode "$creds")"; pass=""        # user@ with no password
      fi
      # Pass the password via env: (openssl reads $_TB_PROXY_PASS) so it never lands
      # in argv / ps / /proc/*/cmdline on a shared host. Username isn't secret.
      args+=(-proxy_user "$user" -proxy_pass "env:_TB_PROXY_PASS")
    fi
  fi
  # echo | : send EOF so s_client returns after the handshake. We deliberately do
  # NOT pass -verify_return_error — we want the served cert's issuer even when the
  # corporate CA isn't trusted, so we can name the inspection. The password is
  # exported ONLY inside this command-substitution subshell (openssl reads it via
  # env:), so it never reaches argv or the parent shell. `|| issuer=""` keeps a
  # failed/timed-out probe from aborting under `set -euo pipefail` (like _pf_probe_url).
  issuer="$(
    export _TB_PROXY_PASS="$pass"
    echo | _bounded 8 openssl "${args[@]}" 2>/dev/null | openssl x509 -noout -issuer 2>/dev/null  # set-u-safe: seeded with the s_client verb
  )" || true   # keep a captured issuer: s_client often exits non-zero (SIGPIPE after
                # x509 finishes) even on a good handshake; a genuinely empty capture is
                # still caught by the [[ -z ]] below .
  [[ -z "$issuer" ]] && { echo "unknown"; return 0; }
  if _pf_issuer_is_public "$issuer"; then echo "no"; else echo "yes"; fi
}

# Print the plain-language network profile line (only when noteworthy — a plain
# direct connection stays silent; the "Connected:" line already confirms egress).
# Exports PF_NET_PROXY / PF_NET_CA / PF_NET_INSPECT for later reuse.
_pf_network_profile() {
  PF_NET_PROXY="$(_pf_env_proxy)"
  PF_NET_CA="$(_pf_env_ca_bundle)"
  PF_NET_INSPECT="$(_pf_detect_tls_inspection)"

  # Nothing noteworthy: no proxy and inspection not affirmatively detected.
  [[ -z "$PF_NET_PROXY" && "$PF_NET_INSPECT" != "yes" ]] && return 0

  local -a parts=()
  [[ -n "$PF_NET_PROXY" ]]            && parts+=("corporate proxy detected (${PF_NET_PROXY})")
  [[ "$PF_NET_INSPECT" == "yes" ]]    && parts+=("TLS inspection detected")
  [[ -n "$PF_NET_CA" ]]               && parts+=("your company's certificate is configured")
  local joined="" p
  for p in "${parts[@]}"; do joined="${joined:+$joined; }$p"; done  # set-u-safe: past the early return, a proxy or TLS inspection adds a part
  info "Network: ${joined}."
  return 0
}

# True on a host where k3s's install.sh installs the k3s-selinux policy from
# rpm.rancher.io: /usr/share/selinux is a directory, and the host is one its
# install_selinux_rpm serves -- an rpm release file, or ID_LIKE starting with
# suse (read from install.sh at v1.36.3+k3s1: setup_selinux, install_selinux_rpm).
# The api.github.com version lookup beside it times out to a default, so it is not
# a host the install needs. ROOT (default /) is the tests' seam.
_pf_k3s_selinux_rpm_host() {
  local root="${1:-}" f id_like=""
  [[ -d "${root}/usr/share/selinux" ]] || return 1
  for f in redhat-release centos-release oracle-release fedora-release system-release; do
    [[ -r "${root}/etc/${f}" ]] && return 0
  done
  if [[ -r "${root}/etc/os-release" ]]; then
    id_like="$(sed -n 's/^ID_LIKE=//p' "${root}/etc/os-release")"
    id_like="${id_like%%$'\n'*}"; id_like="${id_like#\"}"; id_like="${id_like%\"}"
    [[ "${id_like%% *}" == "suse" ]] && return 0
  fi
  return 1
}

# _pf_proxy_unreached N -- all N hosts failed, none on TLS: name the proxy (never its
# login) and its remedy. Returns 1, saying nothing, when no proxy is set. curl takes
# https through these four names, in this order, and never through HTTP_PROXY.
_pf_proxy_unreached() {
  local proxy
  if proxy="$(_pf_env_proxy https_proxy HTTPS_PROXY all_proxy ALL_PROXY)"; [[ -n "$proxy" ]]; then
    _pf_say _pf_fail_line "No connection through the proxy · ${proxy}"
    _pf_detail hint "Every host was tried through the proxy ${proxy}: it is down, it wants a login, or it blocks them all. HTTPS_PROXY takes a login as http://user:password@host:port."
    _pf_next "Check HTTPS_PROXY and the proxy's login, then run the installer again:" "$1"
  elif proxy="$(_pf_env_proxy)"; [[ -n "$proxy" ]]; then
    _pf_say _pf_fail_line "HTTPS doesn't go through your proxy · ${proxy}"
    _pf_detail hint "Only HTTP_PROXY is set, and HTTPS downloads ignore it, so every host was tried without the proxy."
    _pf_next "Set HTTPS_PROXY to your proxy's address, then run the installer again:" "$1"
  else
    return 1
  fi
}

_pf_connectivity() {
  _pf_network_profile   # announce the network profile before the probes
  # Can't probe without curl — and on the direct ./install-k8s.sh path the
  # installer hasn't installed it yet. Skip with a warning rather than hard-fail
  # with a misleading "egress blocked" (curl is installed downstream).
  if ! has curl; then
    warn "Skipping connectivity check — curl isn't available yet (the installer will add it)."  # style-guard: allow (copy, not a call)
    return 0
  fi
  local backend_host cfail=0 tls_seen=0 clock_off=0 c label rest url mode status
  # A stage no mapping knows names no backend to probe: a hard fail, never prod's.
  if ! backend_host="$(_pf_backend_host 2>/dev/null)"; then
    _pf_detail _pf_fail_line "$(tb_stage_refusal "$(tb_client_env)")"
    PF_HARD_FAIL=$(( ${PF_HARD_FAIL:-0} + 1 ))
    _pf_detail hint "Set TRACEBLOC_ENV to stg or prod, or leave it unset for prod, then re-run."
    return 0
  fi

  # Critical: the install cannot succeed without these (image pulls, creds, chart).
  # Entries are "label|url" with an optional third "|strict" field.
  local mirror reg_hosts reg_names hub_status=""
  local -a criticals=()
  _pf_connectivity_registries
  criticals+=(
    "tracebloc API (${backend_host})|https://${backend_host}/"
    # The chart repo is probed at its index.yaml, strictly (third field): the site
    # ROOT 404s by design, while the index must exist for `helm repo add`.
    "tracebloc Helm charts (tracebloc.github.io)|https://tracebloc.github.io/client/index.yaml|strict"
  )
  local tool_hosts nodes_trust
  _pf_connectivity_hosts
  # Probe each critical host in the FOREGROUND (so PF_HARD_FAIL updates in THIS
  # shell — a backgrounded spinner subshell couldn't propagate it), advancing a
  # live line (quiet when plain: the copy has only its ✔). Failures are collected
  # and printed after the line is cleared.
  local -a fails=()
  tb_live_quiet "Checking your internet connection..."
  for c in "${criticals[@]}"; do  # set-u-safe: criticals was just given two literal entries
    label="${c%%|*}"; rest="${c#*|}"; url="${rest%%|*}"
    mode=""; [[ "$rest" == *"|"* ]] && mode="${rest##*|}"
    status="$(_pf_probe_with_retry "$url" "$mode")"
    if [[ "$status" != "ok" ]]; then
      fails+=("${label}|${status}")
      if [[ "$status" == "tls" ]]; then tls_seen=1; fi
    fi
  done
  # A new k3s pulls its own images from Docker Hub, mirror or not (docs/INSTALL.md).
  if [[ -n "$mirror" ]] && ! _pf_on_mac_node && _native_k3s_binary_due; then
    hub_status="$(_pf_probe_with_retry "https://registry-1.docker.io/v2/")"
  fi
  tb_live_done

  if [[ ${#fails[@]} -eq 0 ]]; then
    # Collapsed happy-path line (always shown — this IS the connectivity result,
    # not one of the arch/CPU/RAM/disk lines the summary folds together).
    log "Connected: tracebloc.io, ${reg_names}"
    success "Internet connection verified"
  else
    local ff hosts="" slow="" h tls_n=0 to_n=0 all_tls=0 skew
    for ff in "${fails[@]}"; do  # set-u-safe: the else of the empty-fails check
      _pf_detail _pf_fail_line "${ff%%|*} unreachable (${ff#*|})"
      PF_HARD_FAIL=$(( ${PF_HARD_FAIL:-0} + 1 ))
      cfail=$(( cfail + 1 ))
      h="${ff%%|*}"; h="${h##*(}"; h="${h%%)*}"
      if [[ "${ff#*|}" == timeout ]]; then
        to_n=$(( to_n + 1 )); slow="${slow:+${slow}, }${h}"
      else
        hosts="${hosts:+${hosts}, }${h}"
      fi
      [[ "${ff#*|}" != tls ]] || tls_n=$(( tls_n + 1 ))
    done
    # A person reads one line per cause: a network whose certificate this machine does not
    # trust (every FAILED host failed on TLS, whether or not other hosts answered: a
    # TLS-inspecting proxy often passes GitHub through uninspected), no connection at all, the
    # hosts this network blocks, or the hosts that never answered. A timeout cannot tell
    # offline from blocked, so it is never named either. With a proxy set and no host
    # answering, the proxy is the cause named. Each remedy covers its ✖ lines.
    if [[ "$tls_n" -eq "${#fails[@]}" ]]; then
      all_tls=1
      # A wrong clock fails every handshake the same way, so when no host answered, compare the
      # clock with a server's: more than an hour off, the clock is the cause and the proxy is
      # not named (the CA hints below would send a person after a corporate CA they do not
      # have). A host that answered proves the clock is good enough, and minutes of drift
      # expire no certificate, so neither case reads the clock.
      skew=""
      if [[ "${#fails[@]}" -eq "${#criticals[@]}" ]]; then skew="$(_pf_clock_skew)" || skew=""; fi
      if [[ "$skew" =~ ^-?[0-9]+$ ]] && (( ${skew#-} > 3600 )); then
        tls_seen=0; clock_off=1
        _pf_say _pf_fail_line "This machine's clock is $(_pf_span_words "$skew") $( (( skew > 0 )) && echo fast || echo slow )"
        _pf_detail hint "Certificates can't be checked until the clock is right."
        if [[ "${OS:-}" == Darwin ]]; then
          _pf_next "Turn on System Settings > General > Date & Time > Set time and date automatically, then run the installer again:" "${#fails[@]}"
        else
          _pf_next "Turn on time sync (sudo timedatectl set-ntp true), then run the installer again:" "${#fails[@]}"
        fi
      else
        _pf_say _pf_fail_line "This network's certificate isn't trusted"
        _pf_next "Point CURL_CA_BUNDLE at a file with the standard certificates and your company's, then run the installer again:" "${#fails[@]}"
      fi
    elif [[ "${#fails[@]}" -eq "${#criticals[@]}" && "$tls_n" -eq 0 ]] && _pf_proxy_unreached "${#fails[@]}"; then
      :
    elif [[ "${#fails[@]}" -eq "${#criticals[@]}" && "$to_n" -eq 0 ]]; then
      _pf_say _pf_fail_line "No internet connection"
      _pf_next "Connect this machine to the internet, then run the installer again:" "${#fails[@]}"
    else
      if [[ "$to_n" -lt "${#fails[@]}" ]]; then
        _pf_say _pf_fail_line "Blocked on this network · ${hosts}"
        _pf_next "Allow HTTPS to those addresses, then run the installer again:" "$(( ${#fails[@]} - to_n ))"
      fi
      if [[ "$to_n" -gt 0 ]]; then
        _pf_say _pf_fail_line "No answer from · ${slow}"
        _pf_next "Check this machine's connection and proxy, then run the installer again:" "$to_n"
      fi
    fi
  fi

  if [[ "$tls_seen" -eq 1 ]]; then
    local tls_why="A TLS/certificate error usually means a break-and-inspect (TLS-inspecting) proxy whose corporate CA isn't trusted here."
    local tls_fix="Fix THESE host checks with CURL_CA_BUNDLE=/path/to/ca-bundle.pem, one PEM file holding the standard CAs and your company's (it replaces the system's CAs for the installer's HTTPS downloads, so your company's CA alone fails every host the proxy passes through), or by adding the CA to the system trust store. ${nodes_trust} trusted separately via TRACEBLOC_CA_BUNDLE (or CURL_CA_BUNDLE) at cluster-create — so CURL_CA_BUNDLE covers both, TRACEBLOC_CA_BUNDLE only the nodes. Ask IT for the bundle if unsure."
    # Every host on TLS: the ✖ line and its remedy say it, so this is detail. Mixed
    # with other failures, these lines are the only certificate advice a person reads.
    if [[ "$all_tls" -eq 1 ]]; then
      _pf_detail hint "$tls_why"; _pf_detail hint "$tls_fix"
    else
      hint "$tls_why"; hint "$tls_fix"
    fi
  fi
  # A wrong clock is the cause when it is named: the network is not blocked, so no egress or
  # registry-block advice follows it.
  if [[ "$cfail" -gt 0 && "$clock_off" -eq 0 ]]; then
    _pf_detail hint "Allow HTTPS (443) egress to the host(s) named above — the always-needed set is ${reg_hosts}, ${backend_host}, tracebloc.github.io, plus any tool-download host listed (${tool_hosts}) — or set HTTPS_PROXY if you use a corporate proxy."
  fi
  if [[ "$clock_off" -eq 0 ]]; then _pf_registry_hints; fi
  return 0
}

# The registries this install pulls from, first among _pf_connectivity's criticals: sets its
# mirror, criticals, reg_hosts (the egress hint) and reg_names (the Connected line). With
# TRACEBLOC_IMAGE_REGISTRY set the chart pulls every image from that mirror, so the mirror
# is probed in place of the public registries. A Mac probes them all: its node image (Docker
# Hub), kernel and init image (ghcr.io) come from the public registries either way.
_pf_connectivity_registries() {
  mirror="$(_pf_proxy_hostport "${TRACEBLOC_IMAGE_REGISTRY:-}")"   # the bare host[:port]
  if [[ -n "$mirror" ]]; then
    criticals=("Image mirror (${mirror})|https://${mirror}/v2/")
    reg_hosts="$mirror"; reg_names="image mirror (${mirror})"
    _pf_on_mac_node || return 0
  fi
  # auth.docker.io is Docker Hub's token endpoint: a network that allows
  # registry-1 but blocks the token host fails only at in-cluster pull time.
  criticals+=("Docker Hub (registry-1.docker.io)|https://registry-1.docker.io/v2/" \
              "Docker Hub auth (auth.docker.io)|https://auth.docker.io/token" \
              "GitHub Container Registry (ghcr.io)|https://ghcr.io/")
  reg_hosts="${reg_hosts:+${reg_hosts}, }registry-1.docker.io, auth.docker.io, ghcr.io"
  reg_names="${reg_names:+${reg_names}, }Docker Hub (registry-1.docker.io), GitHub (ghcr.io)"
}

# What to do when a registry itself did not answer, read from _pf_connectivity's fails,
# mirror and hub_status: without the registries the images can't be pulled directly at all,
# so name the mirror / offline options, or, with a mirror set, what it does not cover.
_pf_registry_hints() {
  local ff public_blocked=0 mirror_blocked=0
  for ff in ${fails[@]+"${fails[@]}"}; do
    case "${ff%%|*}" in
      "Image mirror ("*) mirror_blocked=1 ;;
      *registry-1.docker.io*|*auth.docker.io*|*ghcr.io*) public_blocked=1 ;;
    esac
  done
  if [[ "$mirror_blocked" -eq 1 ]]; then
    _pf_detail hint "TRACEBLOC_IMAGE_REGISTRY points this install at ${mirror}, which didn't answer over HTTPS. Check the address, and that this machine can reach it."
  fi
  if [[ "$public_blocked" -eq 1 && -n "$mirror" ]]; then
    _pf_detail hint "On a Mac, the node's own image, kernel and init image come from Docker Hub and ghcr.io, and the mirror doesn't replace them. See the 'Blocked container registry' section of docs/INSTALL.md."
  elif [[ "$public_blocked" -eq 1 ]]; then
    _pf_detail hint "The container registries (Docker Hub / GHCR) look blocked here, so the images can't be pulled directly. If your site runs a mirror you CAN reach, point the install at it; for a fully offline site, an air-gapped image bundle is the alternative. See the 'Blocked container registry' section of docs/INSTALL.md."
  fi
  if [[ -n "$hub_status" && "$hub_status" != ok ]]; then
    warn "Docker Hub didn't answer. k3s pulls its own images from there, not from your mirror: unless you have loaded them on this machine, the cluster can't start. See 'Blocked container registry' in docs/INSTALL.md."
  fi
}

# The tool-download hosts _pf_connectivity adds to its criticals; sets its tool_hosts and nodes_trust.
# Tool-binary download hosts — HARD: a blocked one used to pass preflight
# then fail the install ~30s later. Only added when the fetch will actually happen
# (tool absent; a present tool is never re-downloaded). Release downloads redirect
# to an asset host and _pf_probe_url does not follow redirects, so github.com
# passing proves nothing about the asset host — probe it explicitly. check-drift.sh
# holds the probe list to these hosts. main() leaves every run here on k3s: on the
# macOS node, or native k3s (Linux, and inside tracebloc's WSL distro).
_pf_connectivity_hosts() {
  if _pf_on_mac_node; then
    # A Mac sets up only the macOS node (slim client 4.1). Apple's runtime
    # package comes from its GitHub release, whose download redirects to
    # release-assets.githubusercontent.com (keyed on the runtime's folder, which a
    # re-run reuses); kubectl, pinned to the node's release, from dl.k8s.io; helm from
    # get.helm.sh when absent. The kernel and init image (ghcr.io) and the node image
    # (Docker Hub) are in the always-needed set above.
    if [[ ! -e "$(_mac_ct_install_root 2>/dev/null)" ]]; then
      criticals+=("Apple container package (github.com)|https://github.com/" \
                  "Apple container assets (release-assets.githubusercontent.com)|https://release-assets.githubusercontent.com/")
    fi
    criticals+=("kubectl (dl.k8s.io)|https://dl.k8s.io/")
    if ! has helm; then criticals+=("Helm (get.helm.sh)|https://get.helm.sh/"); fi
    tool_hosts="github.com / release-assets.githubusercontent.com / dl.k8s.io / get.helm.sh"
    # The node takes the CA's roots by path (mac-container.sh's _mac_ct_node_ca).
    nodes_trust="The macOS node is"
  else
    # NATIVE k3s fetches no kubectl (k3s carries its own), so dl.k8s.io is not probed. Its
    # hosts are keyed on what THIS run fetches, never on k3s merely being there, so a
    # re-run that needs a host is checked for it before anything changes:
    #   - the binary, from github.com, whose release download redirects to
    #     release-assets.githubusercontent.com (measured on v1.36.3+k3s1 under 1.1b):
    #     on the predicate step c downloads on, a k3s that is absent or not the pin;
    #   - nothing from raw.githubusercontent.com: k3s's install.sh ships with the
    #     installer (scripts/vendor/);
    #   - rpm.rancher.io on EVERY run of an SELinux rpm host: install.sh runs on every
    #     pass and installs or refreshes k3s-selinux from there each time, and with
    #     the host blocked a re-run fails at its `dnf install` (measured on Rocky 9).
    #     Its api.github.com version lookup is not probed: install.sh only warns
    #     when it fails (measured too).
    if _native_k3s_binary_due; then
      criticals+=("k3s download (github.com)|https://github.com/" \
                  "k3s assets (release-assets.githubusercontent.com)|https://release-assets.githubusercontent.com/")
    fi
    # On an SELinux-enforcing host a missing policy is fatal to install.sh.
    if _pf_k3s_selinux_rpm_host; then
      criticals+=("k3s SELinux policy (rpm.rancher.io)|https://rpm.rancher.io/")
    fi
    if ! has helm;    then criticals+=("Helm (get.helm.sh)|https://get.helm.sh/"); fi
    tool_hosts="github.com / release-assets.githubusercontent.com / get.helm.sh / rpm.rancher.io"
    nodes_trust="k3s is"
  fi
}

# _pf_nvidia_toolkit_due -- 0 when step b will fetch NVIDIA's container toolkit from
# nvidia.github.io: detect_gpu kept an NVIDIA GPU, no toolkit answers here, and the package
# manager is one NVIDIA's repository serves. A WSL distro's image carries its toolkit.
_pf_nvidia_toolkit_due() {
  [[ "${GPU_VENDOR:-}" == nvidia ]] || return 1
  if _gpu_floor_skips || tb_in_wsl_distro; then return 1; fi
  if has nvidia-ctk && nvidia-ctk --version &>/dev/null; then return 1; fi
  has apt-get || has dnf || has yum
}

# _pf_nvidia_toolkit_host -- step a's check of nvidia.github.io. It runs after detect_gpu,
# which judges the GPU, and only warns: without the toolkit the install goes on in CPU mode.
_pf_nvidia_toolkit_host() {
  local status fix="allow HTTPS to nvidia.github.io"
  if [[ -n "${TRACEBLOC_SKIP_PREFLIGHT:-}" ]] || ! has curl || ! _pf_nvidia_toolkit_due; then return 0; fi
  status="$(_pf_probe_with_retry "https://nvidia.github.io/libnvidia-container/gpgkey" strict)"
  log "NVIDIA container toolkit (nvidia.github.io): ${status}"
  [[ "$status" != ok ]] || return 0
  warn "This machine can't reach nvidia.github.io, where NVIDIA's container toolkit comes from."
  # curl, apt and dnf all read the system's trust store; apt and dnf read no CURL_CA_BUNDLE.
  if [[ "$status" == tls ]]; then
    hint "Its certificate isn't trusted here, which usually means a company proxy that inspects HTTPS."
    fix="add your company's CA to this machine's trust store"
  fi
  hint "The install goes on in CPU mode. To train on the GPU, ${fix}, then run the installer again."
}
