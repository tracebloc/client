#!/usr/bin/env bash
# =============================================================================
#  mac-container.sh -- the macOS node on Apple's `container` runtime
# (slim client 2.1 parts 3 and 6).
# -----------------------------------------------------------------------------
#  On macOS, k3s runs as one container in a Linux micro-VM from Apple's open-source
#  `container` runtime. The runtime is put on disk and started by mac-runtime.sh (parts 1 and 2); this
#  file runs k3s on it (part 3), and its end (part 6) makes the path reachable behind
#  TRACEBLOC_SUBSTRATE=k3s on a Mac: step b runs _mac_ct_install_macos, step c
#  _mac_ct_create_cluster. The login items that keep the node and the Apple-GPU
#  runner running (parts 4 and 4b) are mac-login-items.sh. The three are sourced
#  together (install-k8s.sh), or not at all.
#
#  macOS tools only, under bash 3.2. The bats suite runs in both unit jobs with
#  those tools stubbed (mac-container.bats).
# =============================================================================

# The xtrace hold (output.sh). A no-op with an output.sh from before it, so a mixed
# set of libs runs, unheld, rather than stopping on a missing command.
declare -F _tb_trace_off >/dev/null 2>&1 || _tb_trace_off() { :; }
declare -F _tb_trace_on >/dev/null 2>&1 || _tb_trace_on() { :; }

# =============================================================================
#  Part 3: the node.
# -----------------------------------------------------------------------------
#  k3s runs as one container on the system part 2 started, in the shape the spike
#  measured (the fresh-Mac kit's node_run):
#    - the image is rancher/k3s's linux/arm64 manifest, pulled by its digest
#      (K3S_IMAGE_ARM64_DIGEST, at the pinned K8S_VERSION);
#    - all its state is one volume, named like the container, at /var/lib/rancher/k3s;
#    - --cap-add ALL --read-only-path NONE --masked-path NONE, without which k3s stops
#      at "open /proc/sys/kernel/panic: read-only file system";
#    - the API published on 127.0.0.1:6443 only, the local API (the dashboard's
#      "is this machine" handshake) on 127.0.0.1 only, and a
#      packet filter inside the node (TB_MAC_CT_NODE_WALL) that drops what other VMs on
#      this Mac send it;
#    - --rosetta when Rosetta is installed, while the chart's MySQL pin is amd64;
#    - a fixed node IP: the container's address changes on every start, so the node
#      advertises a loopback alias, TB_MAC_CT_NODE_IP, that the entrypoint adds.
#  The config is _native_k3s_render_config's, never a fork, plus the Mac's own keys.
#  It reaches the node as ARGUMENTS (open decision 1, option b): the entrypoint
#  writes it, and the kubelet drop-in, into /etc/rancher/k3s, then execs k3s. The
#  host keeps its own copies in _mac_ct_node_dir: config.yaml (the node name and the
#  ranges, frozen there as on Linux), run-args (the argv the node was created with)
#  and k3s.yaml (fetched from the node).
#
#  A run whose argv differs from run-args recreates the node on its volume (measured:
#  the data is kept). A container or a volume of the node's name that run-args does
#  not vouch for is refused, never adopted (D5): nothing shows this installer made it.
#
#  The join token is pinned on the host, outside the volume: k3s
#  encrypts its datastore's bootstrap data with it, and without one it reads the
#  server/token it rewrites, unsynced, on every start. A VM killed seconds after a
#  start can tear that file, and k3s then refuses its own data on every start after
#  ("bootstrap data already found and encrypted with different token"). The token is
#  written once to _mac_ct_node_dir/token (0600) and reaches the node as an argument;
#  the entrypoint writes it to TB_MAC_CT_NODE_TOKEN_FILE before every start, and the
#  config names that file (`token-file`). A node made before the pin keeps the token
#  it already has (_mac_ct_node_token), never a fresh one.
#
#  The volume is made with an ext4 journal. Apple container makes a
#  volume without one unless `--opt journal=` asks for it, and a VM killed while the
#  node writes is a power loss to that filesystem: without a journal it came back
#  corrupt ("structure needs cleaning", directories containerd's metadata still names
#  gone), and containerd then refused to start on every start after. A volume an
#  earlier installer made without a journal cannot be given one in place: the run says
#  so, and how to get one, and goes on.
#
#  A corporate CA (TRACEBLOC_CA_BUNDLE, else CURL_CA_BUNDLE) reaches the node by path,
#  as the host's roots reach the WSL distro. Its certificates are
#  copied to _mac_ct_node_dir/ca, a folder the node mounts read-only: Apple container
#  mounts folders, not files. On every start, before k3s, the entrypoint rebuilds the
#  trust bundle containerd's image pulls read from the image's own copy and those
#  roots. The roots' checksum is in the argv, so new roots recreate the node (the argv
#  rule above) and k3s reads them as it starts; the same roots restart nothing. Once
#  the node is Ready this Mac reads the bundle back and holds it to every root it
#  handed in. No registries.yaml: with the bundle rebuilt, the WSL distro's containerd
#  pulled with none.
#
#  "Ready" is a Ready condition whose heartbeat is newer than the start this run
#  made: for about 40 s after a restart the stored status is the old one (S-M).
#
#  Behind a proxy the node runs with this Mac's proxy environment, as native k3s's
#  service does (cluster.sh's _node_proxy_env), with the node IP added to
#  NO_PROXY: k3s reaches its own API there, and no default range covers it. The values
#  cross in a file, never on the line: a proxy's URL can hold a password, and the argv
#  is `container run`'s command line. The file (<node dir>/proxy.env, 0600, as the join
#  token's) is handed to the runtime as `--env-file`, so the argv names only its path.
#  A changed proxy recreates the node (its data kept), and k3s and its containerd read
#  it as they start; a run without one recreates it without, and removes the file. No
#  value is logged.
#  hostPath storage and a dataset folder (TRACEBLOC_STORAGE_MODE=hostpath,
#  TRACEBLOC_HOST_DATASET_DIR) are folders on this Mac, each mounted into the node at its
#  own path (_mac_ct_node_mounts). The chart's hostPath PVs then name the same folder on
#  both sides, as on native k3s, where the node is the host: the
#  values (_hostpath_paths_block), the folders the installer prepares
#  (_ensure_release_dirs) and the summary read them unchanged. The folders are frozen
#  with the node, as its name and ranges are: an installed release's PVs name them, and
#  hostPath volumes cannot move.
#  The job-data folder is the node-local install's one folder
#  on this Mac: the dataset, logs and resume claims live in it (the chart's jobData.path),
#  so a job the Apple-GPU runner starts on the Mac reads them at the paths a pod does;
#  k3s and MySQL stay in the node. It is the user's own, at mode 0700, and mounted at its
#  own path like the hostPath folders (_mac_ct_job_data_dir, _mac_ct_job_data_private).
#  Measured on the e2e Mac (spike run 39148554631): the node's file sharing checks no
#  mode, so pods of any uid write it without opening it, and what they write is the
#  user's on this Mac. Nothing chmods inside it: a chmod in the node would reach the Mac.
#
#  Step c reaches it through _mac_ct_create_cluster (part 6).
# =============================================================================

# The node's address: TEST-NET-1, never routed, so it is free on any network.
TB_MAC_CT_NODE_IP="192.0.2.10"
# The interface flannel uses inside the node (the container's only one).
TB_MAC_CT_NODE_IFACE="eth0"
# The port the node's API listens on, published on this Mac's 127.0.0.1 only
# (_mac_ct_node_argv), and a port the node's packet filter lets this Mac reach.
TB_MAC_CT_NODE_API_PORT="6443"
# The node's packet filter: a chain in the mangle table of both IP families, which
# PREROUTING sends everything arriving on TB_MAC_CT_NODE_IFACE through, before
# kube-proxy's NodePort DNAT can see it. Every VM on this Mac shares the node's network,
# and the node listens on every address (the kubelet's 10250, the API, every NodePort), so
# without it any of them reaches the cluster. The chain lets back what answers the node's
# own connections, and this Mac, the network's gateway, to the API port and, when the node
# publishes it (TRACEBLOC_MAC_CT_LOCAL_API), the local API's NodePort, over IPv4 (the
# runtime's 127.0.0.1 forwards arrive from it); it drops the rest. The local API's
# NodePort is the one NodePort this Mac reaches (a decision of 2026-10-19); no other VM
# reaches it. The entrypoint sets the chain before k3s starts, on every start (the VM's
# kernel keeps no rule across one), and _mac_ct_node_walled reads it back.
TB_MAC_CT_NODE_WALL="TRACEBLOC-WALL"
# The volume's size: a sparse ext4 image, so it takes only what is written.
TB_MAC_CT_NODE_VOLUME_SIZE="64g"
# The volume's ext4 journal mode (`--opt journal=`): metadata journalled, data written
# before the metadata that names it, as Linux mounts ext4 by default.
TB_MAC_CT_NODE_VOLUME_JOURNAL="ordered"
# What a node that cannot be repaired in place needs, said by every refusal that ends there.
TB_MAC_CT_NODE_REINSTALL='run "tracebloc delete" (it removes the node and its data), then install again'
# What the node needs Rosetta for is an amd64 image; this file is there once it is installed.
TB_MAC_CT_ROSETTA_RUNTIME="/Library/Apple/usr/libexec/oah/libRosettaRuntime"
# _mac_ct_rosetta_present -- 0 when this Mac has Rosetta: TRACEBLOC_MAC_CT_ROSETTA (the
# TEST SEAM), else TB_MAC_CT_ROSETTA_RUNTIME, exists. The one answer to it: the node gets
# --rosetta exactly then (_mac_ct_node_argv), and the MySQL 5.7 gate asks the same
# (setup-macos.sh, _macos_amd64_emulation_ok).
_mac_ct_rosetta_present() { [[ -e "${TRACEBLOC_MAC_CT_ROSETTA:-$TB_MAC_CT_ROSETTA_RUNTIME}" ]]; }
# Where the entrypoint puts the join token inside the node, and the file the config's
# `token-file` names: on the container's own disk, rewritten from the argument on every
# start, so a copy a killed VM tore never reaches k3s.
TB_MAC_CT_NODE_TOKEN_FILE="/etc/rancher/k3s/tracebloc-token"
# Where the node finds the corporate CA's roots: _mac_ct_node_dir/ca, mounted read-only
# here, holding TB_MAC_CT_NODE_CA_ROOTS.
TB_MAC_CT_NODE_CA_DIR="/etc/tracebloc/ca"
TB_MAC_CT_NODE_CA_ROOTS="roots.pem"
# The trust bundle the node's containerd reads (the first of Go's system paths on
# Linux), which the entrypoint rebuilds, and the image's own copy of it, kept beside it
# once, so a restart rebuilds from that rather than adding the roots twice.
TB_MAC_CT_NODE_CA_BUNDLE="/etc/ssl/certs/ca-certificates.crt"
TB_MAC_CT_NODE_CA_BUNDLE_IMAGE="${TB_MAC_CT_NODE_CA_BUNDLE}.tracebloc-image"
# `awk "$TB_MAC_CT_CA_HELD_AWK" ROOTS BUNDLE` prints "HELD N": how many of the N PEM
# certificates in ROOTS the PEM file BUNDLE holds, compared by their base64 bodies, as
# the WSL distro's check compares them. It exits 1 when one is missing, or when ROOTS
# holds none. One program, for the CA (_mac_ct_ca_bundle, against /dev/null: N is how
# many it holds) and for the node's bundle read back (_mac_ct_node_ca_held).
TB_MAC_CT_CA_HELD_AWK='/-----BEGIN CERTIFICATE-----/ { body = ""; inside = 1; next }
/-----END CERTIFICATE-----/ { if (inside && body != "") { if (FILENAME == ARGV[1]) want[body] = 1; else held[body] = 1 }; inside = 0; next }
inside { gsub(/[ \t\r]/, ""); body = body $0 }
END { n = 0; m = 0; for (b in want) { n++; if (b in held) m++ }; print m, n; exit (n == 0 || m < n) }'
# The node's entrypoint. $1 is config.yaml, $2 the kubelet drop-in, $3 the node IP, $4
# the corporate CA roots' checksum (empty: no CA), $5 the local API's NodePort (empty:
# the node publishes no local API), $6 the join token. A token that is not one (empty,
# or not hex as _mac_ct_node_token makes and reads them), or a NodePort that is not a
# number, stops the node before k3s starts: k3s would make a new token. With a checksum, TB_MAC_CT_NODE_CA_BUNDLE
# is rebuilt from the image's copy and the roots handed in; roots that were not handed
# in stop the node, since its image pulls would fail on an unknown issuer. An address
# it cannot add, and that lo does not already carry, stops the node: k3s would
# advertise an address nothing answers on. Then it sets the packet filter
# (TB_MAC_CT_NODE_WALL), with this Mac's address read from the node's IPv4 default route
# (the VM's address changes on every start, and its network may not be the default
# one): this Mac reaches the API port and, with $5, that NodePort. A node with no such
# route within 30 s, or a rule it cannot set, stops before k3s: a node it cannot wall is
# never one other VMs can reach.
TB_MAC_CT_NODE_ENTRY='set -e
mkdir -p /etc/rancher/k3s
printf "%s\n" "$1" > /etc/rancher/k3s/config.yaml
printf "%s\n" "$2" > /etc/rancher/k3s/tracebloc-kubelet.yaml
case "$6" in ""|*[!0-9a-f]*) echo "tracebloc: the node was started without its join token" >&2; exit 1 ;; esac
case "$5" in *[!0-9]*) echo "tracebloc: the node was started with a local API port that is not a number ($5)" >&2; exit 1 ;; esac
(umask 077; printf "%s\n" "$6" > /etc/rancher/k3s/tracebloc-token)
if [ -n "$4" ]; then
  b='"$TB_MAC_CT_NODE_CA_BUNDLE"' i='"$TB_MAC_CT_NODE_CA_BUNDLE_IMAGE"' r='"$TB_MAC_CT_NODE_CA_DIR/$TB_MAC_CT_NODE_CA_ROOTS"'
  [ -r "$r" ] || { echo "tracebloc: the corporate CA roots were not handed to the node ($r)" >&2; exit 1; }
  [ -e "$i" ] || cp "$b" "$i"
  cat "$i" "$r" > "$b.tracebloc-new"
  mv "$b.tracebloc-new" "$b"
fi
ip addr add "$3/32" dev lo 2>/dev/null || case "$(ip -4 addr show dev lo)" in *"inet $3/32"*) ;; *) exit 1 ;; esac
w() { "$@" || { echo "tracebloc: the node could not set its packet filter ($*)" >&2; exit 1; }; }
e='"$TB_MAC_CT_NODE_IFACE"' c='"$TB_MAC_CT_NODE_WALL"' g="" n=0
while :; do
  r="$(ip -4 route show default 2>/dev/null)" || r=""
  case "$r" in "default via "*" dev $e"|"default via "*" dev $e "*) g="${r#default via }"; g="${g%% *}" ;; esac
  case "$g" in ""|*[!0-9.]*) g="" ;; *) break ;; esac
  n=$((n + 1))
  [ "$n" -lt 30 ] || { echo "tracebloc: the node has no IPv4 default route on $e, so its packet filter cannot tell this Mac from other VMs" >&2; exit 1; }
  sleep 1
done
for f in iptables ip6tables; do
  w "$f" -t mangle -N "$c"
  w "$f" -t mangle -A "$c" -m conntrack --ctstate ESTABLISHED,RELATED -j RETURN
done
w iptables -t mangle -A "$c" -s "$g" -p tcp --dport '"$TB_MAC_CT_NODE_API_PORT"' -j RETURN
[ -z "$5" ] || w iptables -t mangle -A "$c" -s "$g" -p tcp --dport "$5" -j RETURN
for f in iptables ip6tables; do
  w "$f" -t mangle -A "$c" -j DROP
  w "$f" -t mangle -I PREROUTING -i "$e" -j "$c"
done
exec /bin/k3s server'

# _mac_ct_installed_cluster -- the cluster name of the node this Mac has, or nothing with
# no run-args: the one run-args names, unless the install record lists nodes that came up
# and not that one. A run under another name fails while the installed node holds the
# API's port, and leaves its own name in run-args: the last node recorded is then the
# installed one. Prints why, and fails, when run-args cannot be read.
_mac_ct_installed_cluster() {
  local dir made up
  dir="$(_mac_ct_node_dir)" || { echo "Apple container: cannot tell where the node's files are (above)."; return 1; }
  [[ -e "${dir}/run-args" ]] || return 0
  made="$(awk 'found { print; exit } $0 == "--name" { found = 1 }' "${dir}/run-args" 2>/dev/null)" \
    || { echo "Apple container: ${dir}/run-args cannot be read, so this run cannot tell which node this Mac has."; return 1; }
  up="$(cat "$(tb_record_path)" 2>/dev/null | _tb_record_artefacts | sed -n 's/^{"kind": "container-node", "id": "\([^"]*\)", .*/\1/p')" || up=""
  if [[ -n "$up" ]] && ! grep -qxF -- "$made" <<<"$up"; then made="${up##*$'\n'}"; fi
  printf '%s' "${made#k3s-}"
}

# _mac_ct_keep_cluster -- the name is the node and its volume (_mac_ct_node_name), so a
# re-run under another starts an empty node and leaves the data behind. With no
# TRACEBLOC_CLUSTER_NAME, cluster_name becomes the installed node's, else the recorded
# one's; one that names another node than the installed one is refused.
_mac_ct_keep_cluster() {
  local have
  have="$(_mac_ct_installed_cluster)" || error "$have"
  if [[ -n "${TRACEBLOC_CLUSTER_NAME:-}" ]]; then
    [[ -z "$have" || "$have" == "$cluster_name" ]] \
      || error "tracebloc is installed on this Mac under the cluster name '${have}', and TRACEBLOC_CLUSTER_NAME is '${cluster_name}'. A Mac runs one, and another name would start an empty one without its data. To keep it, re-run without TRACEBLOC_CLUSTER_NAME. To start over, ${TB_MAC_CT_NODE_REINSTALL}."
    return 0
  fi
  if [[ -z "$have" ]]; then
    have="$(_tb_record_prior cluster_name "$(cat "$(tb_record_path)" 2>/dev/null)")"
    have="${have#\"}"; have="${have%\"}"; [[ "$have" != null ]] || have=""
  fi
  [[ -z "$have" ]] || cluster_name="$have"
}

# _mac_ct_refuse_host -- refuse, each by name, a host or a setting the macOS node does
# not serve, before anything is written. _native_k3s_refuse_host, the one declaration of
# where native k3s runs, calls it for a Mac (2.1 part 6), so it runs where Linux's
# refusals run, including inside main()'s k3d refusal (refuse_k3d_machine, reinstall.sh):
# it stays read-only and reads nothing step a sets. The darwin_k3s measurement (2.1 part
# 5b) calls it too.
#   - The macOS floor (refuse_unsupported_mac, host.sh, on its one declaration
#     tb_mac_floor_verdict): Apple silicon, since Apple's container runtime is
#     arm64-only, with macOS TB_MACOS_FLOOR_MAJOR or later, which the runtime needs.
# main() refuses those Macs on every path first (2.4),
#     with no way back to k3d; this is the same refusal.
#   - A TRACEBLOC_CLUSTER_NAME other than the installed node's (_mac_ct_keep_cluster, which
#     takes that node's name when none is given).
#   - A corporate CA the node cannot take (_mac_ct_ca_bundle): set but unreadable, or
#     holding no PEM certificate. One it can take is handed in by _mac_ct_ensure_node.
#   - hostPath storage and a dataset folder the node cannot mount
#     (_mac_ct_hostpath_dirs): a path that is not absolute, holds a ':' (which
#     `container run -v` splits on) or a line break, or lies in a system tree the node's
#     own files are in (_tb_system_path). One it can mount is served (_mac_ct_node_mounts).
#   - the pinned k3s version (_native_k3s_check_version).
#   - a cluster name the node's container cannot take (_mac_ct_node_name), the API's port
#     held by anything but its running node (_mac_ct_refuse_api_port, mac-runtime.sh), and
#     no GUI session for the login item (_mac_ct_refuse_no_gui, mac-login-items.sh).
_mac_ct_refuse_host() {
  [[ "${OS:-}" == "Darwin" ]] \
    || error "The macOS node runs on a Mac only, and this machine runs ${OS:-an unknown OS}."
  refuse_unsupported_mac
  _mac_ct_keep_cluster
  local why
  if declare -F _resolve_ca_bundle >/dev/null 2>&1; then why="$(_mac_ct_ca_bundle)" || error "$why"; fi
  local dirs
  dirs="$(_mac_ct_hostpath_dirs)" || error "$dirs"
  _native_k3s_check_version
  local name
  name="$(_mac_ct_node_name)" || error "$name"
  _mac_ct_refuse_api_port "$name"
  _mac_ct_refuse_no_gui
}

# _mac_ct_job_data_dir -- the macOS node's job-data folder, or nothing
# when this run keeps no job data on this Mac. Under node-local only (hostpath keeps its
# own tree). An installed release decides, once _native_k3s_release_storage has read it:
# one that names a folder (jobData.path) keeps that folder, and one that names none (a
# v1.11 Mac's: its claims are in the node and cannot move) gets none. Before the release
# is read, the node decides: one made without any frozen mounts (run-args and no
# hostpath file, a v1.11 node-local Mac's) gets none, so an upgrade neither recreates it
# nor makes a folder its claims never use. Otherwise it is <data dir>/job-data, the data
# dir read as validate_config reads host_data_dir (_tb_home_path). A caller's values file
# (TRACEBLOC_VALUES_FILE) that opens hostPath keeps job data in its own tree, so it gets
# none: the chart refuses jobData.path beside hostPath.enabled (tracebloc.jobDataRefusal).
# The rule is _mac_ct_job_data_decision's, which says why too: the runner's warning
# (_mac_ct_job_data_none_why) reads the same branch this does.
_mac_ct_job_data_dir() {
  local d
  d="$(_mac_ct_job_data_decision)"
  [[ "$d" == "dir "* ]] || return 0
  printf '%s' "${d#dir }"
}

# _mac_ct_job_data_decision -- _mac_ct_job_data_dir's rule (above), once: "dir FOLDER" when
# this run keeps its job data in FOLDER on this Mac, or "none WHY" when it keeps none, WHY
# a clause that names the branch that decided it, in the words of the copy catalog
# (scripts/testdata/golden/03-mac-gpu-no-training-folder.golden).
_mac_ct_job_data_decision() {
  if [[ "${TB_STORAGE_MODE:-node-local}" != "node-local" ]]; then
    printf 'none %s' "this secure environment keeps its data in hostPath volumes (storage mode ${TB_STORAGE_MODE})"
    return 0
  fi
  case "${TRACEBLOC_JOB_DATA_KEPT:-}" in
    1) printf 'dir %s' "${TRACEBLOC_JOB_DATA_KEPT_DIR:-}"; return 0 ;;
    0) printf 'none %s' "this secure environment was installed before version 1.12, which added the folder, and its storage can't move"; return 0 ;;
  esac
  local base dir
  if [[ -r "${TRACEBLOC_VALUES_FILE:-}" ]] && declare -F _values_hostpath_storage >/dev/null \
     && _values_hostpath_storage <"$TRACEBLOC_VALUES_FILE" | grep -x 'enabled=true' >/dev/null; then
    printf 'none %s' "the values file ${TRACEBLOC_VALUES_FILE} (TRACEBLOC_VALUES_FILE) turns on hostPath (hostPath.enabled: true), and hostPath storage keeps no such folder"
    return 0
  fi
  if dir="$(_mac_ct_node_dir 2>/dev/null)" && [[ -e "${dir}/run-args" && ! -e "${dir}/hostpath" ]]; then
    printf 'none %s' "the VM that runs tracebloc on this Mac was made before version 1.12, which added the folder, and its mounts can't change"
    return 0
  fi
  base="$(_tb_home_path "${host_data_dir:-}")"
  if [[ -z "$base" ]]; then
    printf 'none %s' "TRACEBLOC_HOST_DATA_DIR is empty, so there is nowhere to keep it"
    return 0
  fi
  printf 'dir %s/job-data' "${base%/}"
}

# _mac_ct_job_data_none_why -- why this run keeps no job-data folder on this Mac, from
# _mac_ct_job_data_decision; fails when it keeps one.
_mac_ct_job_data_none_why() {
  local d
  d="$(_mac_ct_job_data_decision)"
  [[ "$d" == "none "* ]] || return 1
  printf '%s' "${d#none }"
}

# _mac_ct_job_data_none_said WHY -- the sentence a person reads for _mac_ct_job_data_none_why's
# WHY (the GPU warning's second line): each of _mac_ct_job_data_decision's reasons, short.
# A reason with no short form is said whole.
_mac_ct_job_data_none_said() {
  case "$1" in
    *"(TRACEBLOC_VALUES_FILE) turns on hostPath"*)
      printf 'Your values file %s turns on hostPath storage.' "${TRACEBLOC_VALUES_FILE:-}" ;;
    *"keeps its data in hostPath volumes"*)
      printf 'This secure environment keeps its data in hostPath storage.' ;;
    "this secure environment was installed before version 1.12"*)
      printf 'This secure environment was installed before version 1.12.' ;;
    "the VM that runs tracebloc on this Mac was made before version 1.12"*)
      printf 'The VM that runs tracebloc on this Mac was made before version 1.12.' ;;
    *) printf '%s.' "$(printf '%s' "${1:0:1}" | tr '[:lower:]' '[:upper:]')${1:1}" ;;
  esac
}

# _mac_ct_job_data_private DIR -- DIR is a folder of this user's at mode 0700, or prints
# why and fails. A missing one is made (its parents as mkdir -p makes them) at 0700, and
# one at another mode is set to it: never world-writable (the reason for leaving
# hostpath), and nothing in the node needs more (see Part 3). A symbolic link, or a
# folder that is not this user's, is refused, never chmodded: it is not a folder this
# installer made. The checks are find's -user and -perm, which BSD and GNU read alike.
_mac_ct_job_data_private() {
  local d="$1" uid
  uid="$(id -u)" || { echo "Apple container: cannot tell this user's uid (id -u), so whether ${d} is theirs cannot be told."; return 1; }
  if [[ -L "$d" ]]; then
    echo "The job-data folder ${d} is a symbolic link. It must be a folder of your own, so that training data on this Mac stays private to you. Remove the link, or point TRACEBLOC_HOST_DATA_DIR at another folder, then re-run."
    return 1
  fi
  if [[ ! -e "$d" ]]; then
    { mkdir -p "${d%/*}" && mkdir -m 0700 "$d"; } \
      || { echo "Apple container: the job-data folder ${d} could not be made, so the node cannot mount it."; return 1; }
  fi
  [[ -d "$d" ]] || { echo "The job-data folder ${d} is there and is not a folder. Move it aside, or point TRACEBLOC_HOST_DATA_DIR at another folder, then re-run."; return 1; }
  [[ -n "$(find "$d" -prune -user "$uid" 2>/dev/null)" ]] \
    || { echo "The job-data folder ${d} is not yours (uid ${uid}), so training data in it would not be private to you. Point TRACEBLOC_HOST_DATA_DIR at a folder of your own, then re-run."; return 1; }
  chmod 0700 "$d" 2>/dev/null \
    || { echo "Apple container: could not set the job-data folder ${d} to mode 0700 (yours only)."; return 1; }
  [[ -n "$(find "$d" -prune -perm 700 2>/dev/null)" ]] \
    || { echo "Apple container: the job-data folder ${d} is not at mode 0700 after chmod, so whether it is private to you cannot be told."; return 1; }
}

# _mac_ct_hostpath_dirs -- the folders this run's storage asks the node to mount, one a
# line. hostpath: the hostPath root (_hostpath_root, host_data_dir read as
# validate_config reads it, unless a release's own is kept) and the dataset folder (an
# installed release's, else HOST_DATASET_DIR) when there is one. node-local: the
# job-data folder (_mac_ct_job_data_dir), when there is one. Prints why, and fails, for
# a folder the node cannot mount at its own path: one that is not absolute, holds a ':'
# (`container run -v` splits on it) or a line break, or lies in a system tree
# (_tb_system_path), where it would cover the node's own files.
_mac_ct_hostpath_dirs() {
  local root ds d nl=$'\n'
  if [[ "${TB_STORAGE_MODE:-node-local}" != "hostpath" ]]; then
    # node-local: the job-data folder, when this run keeps one.
    root="$(_mac_ct_job_data_dir)"; ds=""
    [[ -n "$root" ]] || return 0
  else
    root="$(_hostpath_root)"
    # The refusal runs before validate_config: read this run's root as it will
    # (_tb_home_path), so ~/data or a $HOME-relative one is not refused as relative.
    [[ "${TB_HOSTPATH_KEPT:-}" == 1 ]] || root="$(_tb_home_path "$root")"
    ds="${HOST_DATASET_DIR:-}"
    [[ "${TB_HOSTPATH_KEPT:-}" != 1 ]] || ds="${TB_HOSTPATH_DATASET:-}"
  fi
  for d in "$root" "$ds"; do
    [[ -n "$d" ]] || continue
    if [[ "$d" != /* || "$d" == *:* || "$d" == *"$nl"* ]] || _tb_system_path "$d"; then
      echo "'${d}' is a hostPath folder the macOS node cannot mount at its own path: it must be an absolute path with no ':', outside the system folders (/etc, /usr, /var and the like). Point TRACEBLOC_HOST_DATA_DIR or TRACEBLOC_HOST_DATASET_DIR at another folder, then re-run."
      return 1
    fi
    printf '%s\n' "$d"
  done
}

# _mac_ct_node_mounts DIR -- the hostPath folders the node mounts, one a line, frozen in
# DIR/hostpath. A node with none frozen takes this run's (_mac_ct_hostpath_dirs), and
# keeps them: every run after mounts the same folders, whatever it asks for, since an
# installed release's PVs name them, and a run that asks for others is told they are
# not used. Each folder is made if it is missing (as _ensure_release_dirs makes them
# on Linux): the runtime mounts only a folder that is there. Nothing when the node has
# none frozen and this run is node-local. Prints why, and fails, when a folder cannot
# be mounted, made, read back from DIR/hostpath, or frozen.
_mac_ct_node_mounts() {
  local file="${1}/hostpath" want got d off="" jd why
  want="$(_mac_ct_hostpath_dirs)" || { printf '%s' "$want"; return 1; }
  jd="$(_mac_ct_job_data_dir)"
  if [[ -e "$file" ]]; then
    got="$(cat "$file")" || { echo "Apple container: ${file} cannot be read, so this run cannot tell which hostPath folders the node mounts."; return 1; }
    # A job-data folder the node lacks is not named here: whether this release needs it
    # is decided once the release is read, and _mac_ct_hostpath_mounted stops it then.
    while IFS= read -r d; do
      [[ -z "$d" || "$d" == "$jd" ]] || grep -qxF -- "$d" <<<"$got" || off="${off:+${off}, }${d}"
    done <<<"$want"
    if [[ -n "$off" ]]; then
      warn "The macOS node mounts the hostPath folders it was made with (${got//$'\n'/, }), and this run asked for ${off}, which it does not mount: hostPath volumes can't move. To use another folder, remove tracebloc from this Mac, then install again with it." >&2
    fi
  else
    got="$want"
    [[ -n "$got" ]] || return 0
    printf '%s\n' "$got" > "${file}.tmp" && mv "${file}.tmp" "$file" \
      || { rm -f "${file}.tmp"; echo "Apple container: could not write ${file}."; return 1; }
  fi
  while IFS= read -r d; do
    [[ -n "$d" ]] || continue
    if [[ -n "$jd" && "$d" == "$jd" ]]; then
      why="$(_mac_ct_job_data_private "$d")" || { printf '%s' "$why"; return 1; }
      continue
    fi
    mkdir -p "$d" || { echo "Apple container: the hostPath folder ${d} is not there and could not be made, so the node cannot mount it. Make it (or mount the volume it is on), then re-run."; return 1; }
  done <<<"$got"
  printf '%s' "$got"
}

# _mac_ct_hostpath_mounted -- the folders the release's PVs will name (_mac_ct_hostpath_dirs,
# after _native_k3s_release_storage has read the release: hostpath's, or the job-data
# folder) are among the node's frozen mounts (_mac_ct_node_dir/hostpath), or the run stops
# by name before the values are written: a PV naming a folder the node does not mount
# would put its data inside the VM, not on this Mac. The job-data folder is held private
# again first (_mac_ct_job_data_private). A frozen file that cannot be read is cannot
# tell, and stops it too. Nothing to check when the release names no folder.
_mac_ct_hostpath_mounted() {
  local want got dir d jd why
  want="$(_mac_ct_hostpath_dirs)" || error "$want"
  [[ -n "$want" ]] || return 0
  jd="$(_mac_ct_job_data_dir)"
  if [[ -n "$jd" ]]; then why="$(_mac_ct_job_data_private "$jd")" || error "$why"; fi
  dir="$(_mac_ct_node_dir)" || error "Apple container: cannot tell where the node's files are (above)."
  got="$(cat "${dir}/hostpath" 2>/dev/null)" \
    || error "Apple container: ${dir}/hostpath cannot be read, so this run cannot tell which hostPath folders the node mounts. It's safe to re-run this installer."
  while IFS= read -r d; do
    [[ -n "$d" ]] || continue
    [[ "$d" != "$jd" ]] || grep -qxF -- "$d" <<<"$got" \
      || error "The tracebloc release's job data is in ${d}, and the macOS node does not mount it (it mounts ${got:-nothing}): its data would land inside the node's VM, not on this Mac. Remove tracebloc from this Mac, then install again."
    grep -qxF -- "$d" <<<"$got" \
      || error "The tracebloc release's hostPath volumes are in ${d}, and the macOS node does not mount it (it mounts ${got//$'\n'/, }): its data would land inside the node's VM, not on this Mac. hostPath volumes can't move: re-run with the folders the node mounts, or remove tracebloc from this Mac, then install again."
  done <<<"$want"
}

# _mac_ct_job_data_record -- records the job-data folder (install-record kind job-data),
# id = the node that mounts it, once the release's storage is decided
# and the node is known to mount the folder (_mac_ct_hostpath_mounted). Only a release
# that keeps its job data there records one, so the entry is also the Apple-GPU runner's
# marker that it does. Nothing without one.
_mac_ct_job_data_record() {
  local jd name
  jd="$(_mac_ct_job_data_dir)"
  [[ -n "$jd" ]] || return 0
  name="$(_mac_ct_node_name)" || error "$name"
  tb_record_write job-data "$name" "$jd"
}

# _mac_ct_node_name -- the node container's name, and its volume's: the kube context's
# name (_native_k3s_context), so `container list` and kubectl name the node alike.
_mac_ct_node_name() {
  local n; n="$(_native_k3s_context)"
  if [[ ! "$n" =~ ^[a-z0-9][a-z0-9_.-]*$ ]]; then
    echo "Apple container: '${n}' is not a name the node's container can take (lowercase letters, digits, '.', '_', '-'); set TRACEBLOC_CLUSTER_NAME to one."
    return 1
  fi
  printf '%s' "$n"
}

# _mac_ct_node_dir -- the host's copies of what the node runs on (see above).
_mac_ct_node_dir() { local home; home="$(_mac_ct_home)" || return 1; printf '%s/node' "$home"; }

# _mac_ct_node_image -- rancher/k3s at the pinned K8S_VERSION, by its linux/arm64
# digest: the repository from _native_k3s_image_ref, the one derivation check-facts.sh
# resolves the digest through, and no tag, so the digest alone decides what runs.
_mac_ct_node_image() {
  local digest="${TB_K3S_IMAGE_ARM64_DIGEST:-}" ref
  if [[ ! "$digest" =~ ^sha256:[0-9a-f]{64}$ ]]; then
    echo "Apple container: the stamped k3s node image digest is '${digest}', not sha256:<64 hex> (run tooling/check-facts.sh --write)."
    return 1
  fi
  ref="$(_native_k3s_image_ref "${TB_K3S_PIN_K8S_VERSION:-}" 2>&1)" \
    || { echo "Apple container: no k3s node image for the pinned version: ${ref}"; return 1; }
  printf '%s@%s' "${ref%:*}" "$digest"
}

# _mac_ct_node_cidrs CONFIG -- the node's "<cluster-cidr> <service-cidr>": the pair
# CONFIG froze, else the first of TRACEBLOC_K3S_CIDR_PAIRS. Unlike Linux, no host route
# is read: the pod and service routes live in the VM, never on the Mac, so they cannot
# misroute the Mac's own traffic (the reason _native_k3s_pick_cidrs reads them).
_mac_ct_node_cidrs() {
  local cfg="$1" c s rc=0
  c="$(_native_k3s_config_value cluster-cidr "$cfg")" || rc=$?
  [[ "$rc" -eq 0 ]] && { s="$(_native_k3s_config_value service-cidr "$cfg")" || rc=$?; }
  [[ "$rc" -eq 0 ]] || error "Apple container: ${cfg} exists but could not be read, so the pod and service ranges it holds cannot be kept. Check it, then re-run."
  if [[ -n "$c" && -n "${s:-}" ]]; then printf '%s %s\n' "$c" "$s"; return 0; fi
  printf '%s\n' "${TRACEBLOC_K3S_CIDR_PAIRS[0]}"
}

# _mac_ct_node_config NAME CIDRS -- the node's config.yaml: _native_k3s_render_config's
# (node-local storage on the volume, cgroup v2, the kubeconfig root's only), then the
# Mac's own keys, the join token's file among them.
_mac_ct_node_config() {
  _native_k3s_render_config node-local "$1" "$2" "" v2 "" || return 1
  printf 'node-ip: "%s"\n' "$TB_MAC_CT_NODE_IP"
  printf 'advertise-address: "%s"\n' "$TB_MAC_CT_NODE_IP"
  printf 'tls-san: ["127.0.0.1"]\n'
  printf 'flannel-iface: "%s"\n' "$TB_MAC_CT_NODE_IFACE"
  printf 'token-file: "%s"\n' "$TB_MAC_CT_NODE_TOKEN_FILE"
}

# _mac_ct_node_size -- "<cpus> <memory>" for the node.
#   Memory: the installer's one macOS VM rule, preflight.sh's _macos_vm_mem_gb, on the
#           Mac's RAM as preflight reads it (_pf_host_mem_gb). Asked, never restated:
#           preflight grades the Mac against the same size. Decided on 2026-10-11,
# departing from the earlier proposal, a quarter of
#           the RAM between 4 and 16 GB.
#   CPUs:   the Mac's cores less the VM's own (TB_MAC_CT_VM_OWN_CPUS), at least 1, so
#           the node advertises the Mac's cores.
# The VM never returns memory (no balloon), so this is what the Mac gives up while the
# node runs.
#
# TB_MAC_CT_VM_OWN_CPUS: the vCPUs Apple's VM adds to the --cpus it is given, as the node
# advertises them. One was measured on the spike Mac, and the e2e EC2 Mac again on
# 2026-10-14 (--cpus 2 advertised 3, --cpus 9 advertised 10). The one declaration: the
# node's size keeps that many of the Mac's cores back, and preflight's CPU reader
# (_pf_runtime_ncpu) adds them again, so the fit gate budgets what the node advertises.
TB_MAC_CT_VM_OWN_CPUS=1
_mac_ct_node_size() {
  local spare="$TB_MAC_CT_VM_OWN_CPUS" phys ncpu cpus re='^[1-9][0-9]*$'
  if ! declare -F _macos_vm_mem_gb _pf_host_mem_gb >/dev/null 2>&1; then
    echo "Apple container: the installer's macOS VM sizing (preflight.sh) is not loaded, so this run cannot size the node."
    return 1
  fi
  phys="$(_pf_host_mem_gb)" || phys=""
  if [[ ! "$phys" =~ $re ]]; then
    echo "Apple container: sysctl did not say how much memory this Mac has (hw.memsize), so this run cannot size the node."
    return 1
  fi
  ncpu="$(sysctl -n hw.ncpu 2>/dev/null)" || ncpu=""
  if [[ ! "$ncpu" =~ $re ]]; then
    echo "Apple container: sysctl did not say how many cores this Mac has (hw.ncpu), so this run cannot size the node."
    return 1
  fi
  cpus=$(( ncpu - spare ))
  (( cpus >= 1 )) || cpus=1
  printf '%s %sg' "$cpus" "$(_macos_vm_mem_gb "$phys")"
}

# _mac_ct_node_proxy_env -- the proxy environment the node runs with, one NAME=VALUE a
# line, into stdout: cluster.sh's _node_proxy_env, the one definition native k3s
# takes, with TB_MAC_CT_NODE_IP added to this Mac's NO_PROXY (or no_proxy).
# Nothing when this Mac sets no HTTP(S) proxy. Prints why, and fails, when cluster.sh,
# which holds it, is not loaded: a node run without the proxy would pull direct and
# fail late, naming nothing of ours. A proxy value with a line break in it is refused by
# the variable's name, never its value: it would end its line in the env file early.
# _mac_ct_node_proxy_env runs with bash -x held off, the secret it holds out of the trace (output.sh);
# _tb_untraced__mac_ct_node_proxy_env below is the function itself.
_mac_ct_node_proxy_env() { { _tb_trace_off; } 2>/dev/null; _tb_untraced__mac_ct_node_proxy_env "$@"; local _tb_rc=$?; _tb_trace_on; return "$_tb_rc"; }
_tb_untraced__mac_ct_node_proxy_env() {
  if ! declare -F _node_proxy_env >/dev/null 2>&1; then
    echo "Apple container: the installer's proxy reader (cluster.sh) is not loaded, so this run cannot tell whether the node needs a proxy."
    return 1
  fi
  local np="${NO_PROXY:-${no_proxy:-}}" var
  for var in HTTP_PROXY HTTPS_PROXY http_proxy https_proxy; do
    if [[ "${!var:-}" == *$'\n'* ]]; then
      echo "${var} is set, but its value has a line break in it, so the macOS node cannot take it as a proxy. Set ${var} to your proxy's address, like http://proxy.example.com:3128, or remove it, then re-run."
      return 1
    fi
  done
  ( NO_PROXY="${np:+${np},}${TB_MAC_CT_NODE_IP}"; _node_proxy_env )
}

# _mac_ct_node_argv NAME IMAGE CONFIG KUBELET SIZE TOKEN [CADIR CASUM] -- the `container
# run` argv, into TB_MAC_CT_NODE_ARGV (an array: the config holds newlines and quotes).
# --rosetta is in it when this Mac has Rosetta (_mac_ct_rosetta_present), a
# `-v FOLDER:FOLDER` for each line of TB_MAC_CT_NODE_MOUNTS (the hostPath folders,
# _mac_ct_node_mounts's, which _mac_ct_ensure_node sets), and `--env-file` naming
# TB_MAC_CT_NODE_PROXY_FILE when it is set (the proxy's file, which _mac_ct_ensure_node
# sets: a path, never a value). TOKEN is the join token, the entrypoint's last argument:
# it makes the argv a secret, so run-args is kept 0600. CASUM is the corporate CA roots'
# checksum (_mac_ct_node_ca): with one, CADIR, the folder on this Mac that holds them, is
# mounted read-only at TB_MAC_CT_NODE_CA_DIR, and the checksum reaches the entrypoint, so
# that new roots make a new argv. With TRACEBLOC_MAC_CT_LOCAL_API set ("HOST NODE", which
# _mac_ct_local_api decides), 127.0.0.1:HOST is published to the local API's NodePort
# beside the API, and NODE reaches the entrypoint, whose packet filter lets this Mac
# reach it; without, neither.
TB_MAC_CT_NODE_ARGV=()
TB_MAC_CT_NODE_MOUNTS=""
TB_MAC_CT_NODE_PROXY=""
TB_MAC_CT_NODE_PROXY_FILE=""
TRACEBLOC_MAC_CT_LOCAL_API=""
_mac_ct_node_argv() {
  local name="$1" image="$2" cfg="$3" kubelet="$4" cpus="${5%% *}" mem="${5#* }" token="$6" cadir="${7:-}" casum="${8:-}" d
  TB_MAC_CT_NODE_ARGV=(run -d --name "$name"
    --cap-add ALL --read-only-path NONE --masked-path NONE)
  ! _mac_ct_rosetta_present || TB_MAC_CT_NODE_ARGV+=(--rosetta)
  TB_MAC_CT_NODE_ARGV+=(--cpus "$cpus" --memory "$mem"
    -v "${name}:/var/lib/rancher/k3s" --tmpfs /run --tmpfs /var/run)
  [[ -z "$casum" ]] || TB_MAC_CT_NODE_ARGV+=(-v "${cadir}:${TB_MAC_CT_NODE_CA_DIR}:ro")
  while IFS= read -r d; do
    [[ -z "$d" ]] || TB_MAC_CT_NODE_ARGV+=(-v "${d}:${d}")
  done <<<"$TB_MAC_CT_NODE_MOUNTS"
  [[ -z "$TB_MAC_CT_NODE_PROXY_FILE" ]] || TB_MAC_CT_NODE_ARGV+=(--env-file "$TB_MAC_CT_NODE_PROXY_FILE")
  TB_MAC_CT_NODE_ARGV+=(-p "127.0.0.1:${TB_MAC_CT_NODE_API_PORT}:${TB_MAC_CT_NODE_API_PORT}")
  local lport=""
  if [[ -n "$TRACEBLOC_MAC_CT_LOCAL_API" ]]; then
    lport="${TRACEBLOC_MAC_CT_LOCAL_API#* }"
    TB_MAC_CT_NODE_ARGV+=(-p "127.0.0.1:${TRACEBLOC_MAC_CT_LOCAL_API%% *}:${lport}")
  fi
  TB_MAC_CT_NODE_ARGV+=(--entrypoint /bin/sh "$image" -c "$TB_MAC_CT_NODE_ENTRY"
    sh "$cfg" "$kubelet" "$TB_MAC_CT_NODE_IP" "$casum" "$lport" "$token")
}

# _mac_ct_local_api HAVE -- whether this run's node publishes the local API into TRACEBLOC_MAC_CT_LOCAL_API, "HOST NODE" (TRACEBLOC_LOCAL_API_HOST_PORT
# and TRACEBLOC_LOCAL_API_NODE_PORT, cluster.sh's one declaration of them), or "" when it
# does not. Fail-soft, as cluster.sh's helpers are: TRACEBLOC_LOCAL_API=off opts out
# (_local_api_wanted), ports the chart would refuse turn it off with their warning
# (_local_api_port_valid), and so does a host port something else on this Mac already
# listens on (_local_api_host_port_busy), or the API's own port. HAVE is the argv the node was
# created with (run-args): a node that already publishes the host port, to whichever
# NodePort, is what holds it, so it is never read as busy, and recreating that node
# frees it first.
_mac_ct_local_api() {
  local have="${1:-}" hp="$TRACEBLOC_LOCAL_API_HOST_PORT"
  TRACEBLOC_MAC_CT_LOCAL_API=""
  _local_api_wanted || return 0
  _local_api_port_valid || { _local_api_invalid_warn; return 0; }
  if (( 10#$hp == 10#$TB_MAC_CT_NODE_API_PORT )) \
      || { ! grep -qE "^127[.]0[.]0[.]1:${hp}:[0-9]+\$" <<<"$have" && _local_api_host_port_busy; }; then
    _local_api_busy_warn
    return 0
  fi
  TRACEBLOC_MAC_CT_LOCAL_API="${TRACEBLOC_LOCAL_API_HOST_PORT} ${TRACEBLOC_LOCAL_API_NODE_PORT}"
}

# _mac_ct_node_running CT NAME -- 0 when `container list` (running containers only)
# has NAME in its first column; 1 when it does not; 2 when the list fails (cannot tell).
_mac_ct_node_running() {
  local out
  out="$(_bounded 30 "$1" list </dev/null 2>/dev/null)" || return 2
  awk -v n="$2" 'NR > 1 && $1 == n { found = 1 } END { exit !found }' <<<"$out"
}

# _mac_ct_node_exists CT NAME -- 0 when container NAME exists (running or not); 1 when it
# does not; 2 when this run cannot tell. A failed `inspect` is not "absent": it may be a
# timeout or a runtime hiccup beside a node that is there, so it is settled by the
# list of all containers, and a list that fails is cannot tell.
_mac_ct_node_exists() {
  local out
  _bounded 30 "$1" inspect "$2" </dev/null >/dev/null 2>&1 && return 0
  out="$(_bounded 30 "$1" list --all </dev/null 2>/dev/null)" || return 2
  awk -v n="$2" 'NR > 1 && $1 == n { found = 1 } END { exit !found }' <<<"$out"
}

# _mac_ct_volume_exists CT NAME -- 0 when volume NAME exists; 1 when it does not; 2 when
# this run cannot tell. As for the container: a failed `volume inspect` may be a timeout
# beside a volume that is there, so it is settled by the list of volumes, and a list that
# fails is cannot tell.
_mac_ct_volume_exists() {
  local out
  _bounded 30 "$1" volume inspect "$2" </dev/null >/dev/null 2>&1 && return 0
  out="$(_bounded 30 "$1" volume list </dev/null 2>/dev/null)" || return 2
  awk -v n="$2" 'NR > 1 && $1 == n { found = 1 } END { exit !found }' <<<"$out"
}

# _mac_ct_volume_journaled CT NAME -- 0 when volume NAME was made with an ext4 journal:
# its options, as `volume inspect` prints them, name one; 1 when they name none; 2 when
# this run cannot tell (the inspect failed, or printed no options at all).
_mac_ct_volume_journaled() {
  local out
  out="$(_bounded 30 "$1" volume inspect "$2" </dev/null 2>/dev/null)" || return 2
  grep -q '"options"' <<<"$out" || return 2
  grep -Eq '"journal"[[:space:]]*:[[:space:]]*"[a-z]' <<<"$out"
}

# _mac_ct_node_ready_since CT NAME NODE SINCE -- 0 when node NODE's Ready condition is
# True with a heartbeat at or after SINCE (UTC, %Y-%m-%dT%H:%M:%SZ), asked inside the
# node. Both times are that format, so their digits compare as numbers. The heartbeat
# it read is left in TB_MAC_CT_NODE_HB, for the log, and the condition, as
# STATUS|REASON|MESSAGE, in TB_MAC_CT_NODE_READY, for the refusal.
# The message comes last, because it may hold spaces.
TB_MAC_CT_NODE_HB=""
TB_MAC_CT_NODE_READY=""
_mac_ct_node_ready_since() {
  local out hb st rest why=""
  out="$(_bounded 15 "$1" exec "$2" kubectl get node "$3" --request-timeout=5s \
    -o 'jsonpath={.status.conditions[?(@.type=="Ready")].lastHeartbeatTime} {.status.conditions[?(@.type=="Ready")].status} {.status.conditions[?(@.type=="Ready")].reason}|{.status.conditions[?(@.type=="Ready")].message}' \
    </dev/null 2>/dev/null)" || return 1
  hb="${out%% *}"; rest="${out#* }"; st="${rest%% *}"; TB_MAC_CT_NODE_HB="$hb"
  [[ "$rest" != *" "* ]] || why="${rest#* }"
  [[ -z "$st" ]] || TB_MAC_CT_NODE_READY="${st}${why:+|${why}}"
  [[ "$st" == True && "$hb" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]] || return 1
  (( 10#${hb//[^0-9]/} >= 10#${4//[^0-9]/} ))
}

# _mac_ct_running_node_name -- the name of the one node the macOS node's k3s runs,
# asked inside the node (`container exec NAME kubectl`, as _mac_ct_node_ready_since
# asks): the Mac has no k3s of its own. Fails when the node does not answer (stopped,
# or no runtime). k3s-config.sh's _native_k3s_running_node_name asks it when the Mac's
# config.yaml no longer names the node.
_mac_ct_running_node_name() {
  local root name
  root="$(_mac_ct_install_root 2>/dev/null)" && name="$(_mac_ct_node_name 2>/dev/null)" || return 1
  _bounded 15 "${root}/bin/container" exec "$name" kubectl get nodes --request-timeout=5s \
    -o 'jsonpath={.items[*].metadata.name}' </dev/null 2>/dev/null
}

# _mac_ct_ready_why CT NAME SINCE -- why the macOS node's Ready wait was refused: the
# last Ready condition it read (k3s-kubeconfig.sh _native_k3s_ready_said) with its heartbeat, and
# whether the node container still runs. Where Linux counts k3s's restarts, the Mac
# cannot: k3s is the container's PID 1 and Apple's runtime has no restart policy, so a
# k3s that exited is a node container that stopped.
_mac_ct_ready_why() {
  local rc=0
  _native_k3s_ready_said "$TB_MAC_CT_NODE_READY"
  [[ -z "$TB_MAC_CT_NODE_READY" ]] || printf ' Its heartbeat was %s, and the wait needs one at or after %s.' "${TB_MAC_CT_NODE_HB:-none}" "$3"
  _mac_ct_node_running "$1" "$2" || rc=$?
  case "$rc" in
    0) printf ' The node container is running.' ;;
    1) printf ' The node container has stopped, so k3s exited.' ;;
    *) printf " Whether the node container still runs could not be read ('%s list' did not answer)." "$1" ;;
  esac
}

# _mac_ct_wait_node_ready CT NAME NODE SINCE -- wait on the API budget the Linux waits
# share (_native_k3s_budget_left) for _mac_ct_node_ready_since.
_mac_ct_wait_node_ready() {
  local budget
  budget="$(_api_wait_budget_s)"
  TB_MAC_CT_NODE_READY=""
  log "Waiting for node '${3}' to be Ready..."
  until _mac_ct_node_ready_since "$@"; do
    _native_k3s_budget_left "$budget" \
      || error "Node '${3}' did not become Ready within ${budget}s. $(_mac_ct_ready_why "$1" "$2" "$4") It's safe to re-run this installer; on a slow machine, extend the wait with TRACEBLOC_API_WAIT_S=<seconds>. \"${1}\" logs ${2} says why k3s is not up."
    sleep 2
    TB_K3S_WAITED_S=$(( TB_K3S_WAITED_S + 2 ))
  done
  log "Node '${3}' is Ready (heartbeat ${TB_MAC_CT_NODE_HB}, asked for one at or after ${4})."
}

# The join token as _mac_ct_node_token makes and reads it: 16 random bytes in hex, the
# shape k3s's own util.Random(16) gives the token it makes when none is passed.
TB_MAC_CT_NODE_TOKEN_RE='^[0-9a-f]{32}$'

# _mac_ct_node_token CT NAME DIR STATE -- the node's join token, into
# TB_MAC_CT_NODE_TOKEN, pinned in DIR/token (0600) before the argv that carries it is
# kept. STATE is what _mac_ct_ensure_node found of NAME: fresh (no
# container and no volume), container, or volume (a volume without its container).
#   - DIR/token there: it is the token, whatever STATE says. A re-run never makes
#     another: one that cannot be read, or is not a token, is refused by name and left
#     as it is.
#   - none, on a fresh node: 16 new random bytes, written once.
#   - none, on a node this installer made before it pinned the token: the token the
#     node already has, read from it while it runs (a stopped one is started for it).
#     k3s keeps it twice, as the user "server" in server/cred/passwd and after
#     "::server:" in server/token, and the two must say the same.
#   Anything else is refused by name, never answered with a new token: a node whose
#   data was encrypted with another token never starts again. A node that cannot hand
#   its token over (one k3s already refuses to start is this case) can only be
#   reinstalled, and the refusal says how.
TB_MAC_CT_NODE_TOKEN=""
# _mac_ct_node_token runs with bash -x held off, the secret it holds out of the trace (output.sh);
# _tb_untraced__mac_ct_node_token below is the function itself.
_mac_ct_node_token() { { _tb_trace_off; } 2>/dev/null; _tb_untraced__mac_ct_node_token "$@"; local _tb_rc=$?; _tb_trace_on; return "$_tb_rc"; }
_tb_untraced__mac_ct_node_token() {
  local ct="$1" name="$2" dir="$3" state="$4" file="${3}/token" t="" passwd="" tok="" p="" rc
  local how="$TB_MAC_CT_NODE_REINSTALL"
  TB_MAC_CT_NODE_TOKEN=""
  if [[ -e "$file" ]]; then
    t="$(cat "$file")" \
      || error "Apple container: ${file} cannot be read, so this run cannot tell the node's join token, and it never makes a new one. Make the file readable, then re-run."
    [[ "$t" =~ $TB_MAC_CT_NODE_TOKEN_RE ]] \
      || error "Apple container: ${file} does not hold a join token this installer wrote, and this run never replaces it. Remove it (rm \"${file}\") and re-run with the node running: the run then reads the token back from the node."
    TB_MAC_CT_NODE_TOKEN="$t"
    return 0
  fi
  case "$state" in
    fresh)
      t="$(od -An -tx1 -N16 /dev/urandom | tr -d ' \n')" || t=""
      [[ "$t" =~ $TB_MAC_CT_NODE_TOKEN_RE ]] || error "Apple container: /dev/urandom gave no join token for the node." ;;
    container)
      rc=0; _mac_ct_node_running "$ct" "$name" || rc=$?
      [[ "$rc" -ne 1 ]] || _mac_ct_run_started "$ct" "$name"
      case "$rc" in
        0) ;;
        1) _bounded 120 "$ct" start "$name" </dev/null >>"${LOG_FILE:-/dev/null}" 2>&1 || true ;;
        *) error "Apple container: the container system did not list its containers, so this run cannot tell whether the node ${name} runs to read its join token." ;;
      esac
      passwd="$(_bounded 30 "$ct" exec "$name" cat /var/lib/rancher/k3s/server/cred/passwd </dev/null 2>/dev/null)" || passwd=""
      tok="$(_bounded 30 "$ct" exec "$name" cat /var/lib/rancher/k3s/server/token </dev/null 2>/dev/null)" || tok=""
      p="$(awk -F, '$2 == "server" { print $1; exit }' <<<"$passwd")"
      if [[ "$tok" == *::server:* ]]; then t="${tok##*::server:}"; fi
      [[ -n "$p" && -n "$t" ]] \
        || error "Apple container: the node ${name} was made before this installer pinned its join token, and the token could not be read from it (k3s's server/cred/passwd and server/token, inside the node). This run never gives it a new one: k3s would then refuse the node's own data. Start the node (\"${ct}\" start ${name}) and re-run. If it does not stay up, k3s is refusing its own data, and the node cannot be recovered without a reinstall: ${how}."
      [[ "$p" == "$t" && "$t" =~ $TB_MAC_CT_NODE_TOKEN_RE ]] \
        || error "Apple container: the node ${name} holds two different join tokens (k3s's server/cred/passwd and server/token), so this run cannot tell which one its data is encrypted with, and pins neither. \"${ct}\" logs ${name} says whether k3s starts. If it does not stay up, k3s is refusing its own data, and the node cannot be recovered without a reinstall: ${how}." ;;
    *)
      error "Apple container: a volume named ${name} is there without its node, and no join token is pinned for it (${file}), so this run cannot tell the token its data is encrypted with, and it never makes a new one for it. It cannot be recovered without a reinstall: ${how}." ;;
  esac
  (umask 077; printf '%s\n' "$t" > "${file}.tmp") && mv "${file}.tmp" "$file" \
    || { rm -f "${file}.tmp"; error "Apple container: could not write ${file}."; }
  TB_MAC_CT_NODE_TOKEN="$t"
}

# _mac_ct_ca_bundle -- the corporate CA the node takes: _resolve_ca_bundle's file
# (TRACEBLOC_CA_BUNDLE, else CURL_CA_BUNDLE), printed when it holds a PEM certificate,
# nothing when none is set. Prints why, and fails, when the bundle is set but cannot be
# read, when it holds no PEM certificate (a DER file, say: the node would start with
# none of it), and when cluster.sh, which reads it, is not loaded (cannot tell).
_mac_ct_ca_bundle() {
  local ca="" rc=0 said=""
  if ! declare -F _resolve_ca_bundle >/dev/null 2>&1; then
    echo "Apple container: the installer's CA reader (cluster.sh) is not loaded, so this run cannot tell whether a corporate CA is set."
    return 1
  fi
  ca="$(_resolve_ca_bundle)" || rc=$?
  if [[ "$rc" -ne 0 ]]; then
    echo "${ca} is set but its CA bundle file can't be read — fix its path/permissions and re-run."
    return 1
  fi
  [[ -n "$ca" ]] || return 0
  said="$(awk "$TB_MAC_CT_CA_HELD_AWK" "$ca" /dev/null)" || true
  if [[ ! "${said#* }" =~ ^[1-9][0-9]*$ ]]; then
    echo "${ca}, the corporate CA bundle (TRACEBLOC_CA_BUNDLE or CURL_CA_BUNDLE), holds no PEM certificate (-----BEGIN CERTIFICATE-----), so the macOS node could not trust it. Point it at the bundle in PEM form, then re-run."
    return 1
  fi
  printf '%s' "$ca"
}

# _mac_ct_node_ca CADIR -- hand the corporate CA to the node: _mac_ct_ca_bundle's file
# copied to CADIR/TB_MAC_CT_NODE_CA_ROOTS (0644; rewritten only when it changed), and
# its checksum printed for the argv (`cksum`'s CRC and size). Prints nothing when no CA
# is set: an earlier copy stays until the node runs without it (_mac_ct_ensure_node).
# Prints why, and fails, when the CA cannot be taken, when CADIR has a ':' in it, which
# `container run -v` splits on, and when the copy cannot be written.
_mac_ct_node_ca() {
  local cadir="$1" ca roots sum
  ca="$(_mac_ct_ca_bundle)" || { printf '%s' "$ca"; return 1; }
  [[ -n "$ca" ]] || return 0
  if [[ "$cadir" == *:* ]]; then
    echo "Apple container: ${cadir} has a ':' in it, and the node's mounts cannot take one, so the corporate CA cannot be handed to the node. Set TRACEBLOC_CA_BUNDLE only on a Mac whose home folder path has no ':'."
    return 1
  fi
  roots="${cadir}/${TB_MAC_CT_NODE_CA_ROOTS}"
  if ! cmp -s "$ca" "$roots"; then
    { mkdir -p "$cadir" && cp "$ca" "${roots}.tmp" && chmod 0644 "${roots}.tmp" && mv "${roots}.tmp" "$roots"; } || {
      rm -f "${roots}.tmp"
      echo "Apple container: could not copy the corporate CA (${ca}) to ${roots}, where the node reads it."
      return 1
    }
  fi
  sum="$(cksum < "$roots")" || sum=""
  if [[ ! "$sum" =~ ^[0-9]+[[:space:]]+[0-9]+$ ]]; then
    echo "Apple container: cksum gave no checksum for ${roots}, so this run cannot tell whether the node holds these roots."
    return 1
  fi
  printf '%s-%s' "${sum%%[[:space:]]*}" "${sum##*[[:space:]]}"
}

# _mac_ct_node_ca_held CT NAME DIR -- the node's trust bundle, read back, holds every
# corporate CA root handed in (DIR/ca/TB_MAC_CT_NODE_CA_ROOTS), or the run stops,
# saying how many it holds. A bundle that cannot be read back is cannot tell, and stops
# it too: it is never read as held.
_mac_ct_node_ca_held() {
  local ct="$1" name="$2" roots="${3}/ca/${TB_MAC_CT_NODE_CA_ROOTS}" bundle="${3}/node-ca-bundle.tmp" said="" rc=0
  local re='^[0-9]+ [0-9]+$' cannot="could not be read back, so whether it holds the corporate CA's roots cannot be told. It's safe to re-run this installer."
  if ! _bounded 30 "$ct" exec "$name" cat "$TB_MAC_CT_NODE_CA_BUNDLE" </dev/null >"$bundle" 2>/dev/null || [[ ! -s "$bundle" ]]; then
    rm -f "$bundle"
    error "Apple container: the node's trust bundle (${TB_MAC_CT_NODE_CA_BUNDLE} in ${name}) ${cannot}"
  fi
  said="$(awk "$TB_MAC_CT_CA_HELD_AWK" "$roots" "$bundle")" || rc=$?
  rm -f "$bundle"
  [[ "$said" =~ $re ]] \
    || error "Apple container: the corporate CA's roots (${roots}) or the node's trust bundle ${cannot}"
  [[ "$rc" -eq 0 ]] \
    || error "Apple container: the node's trust bundle (${TB_MAC_CT_NODE_CA_BUNDLE} in ${name}) holds ${said% *} of the ${said#* } corporate CA root(s) in ${roots}, so its image pulls would fail on an unknown certificate issuer. Run this installer again; if it keeps failing, share this output with tracebloc support."
  log "Apple container: the node trusts the corporate CA's ${said#* } root(s)."
}

# _mac_ct_node_walled CT NAME -- the node's packet filter, read back from the mangle
# table of both IP families: PREROUTING's first rule sends TB_MAC_CT_NODE_IFACE through
# TB_MAC_CT_NODE_WALL, and that chain's last rule drops. With the local API published
# (TRACEBLOC_MAC_CT_LOCAL_API), the IPv4 chain also lets one address, this Mac's, to its
# NodePort: without that rule the dashboard's handshake never reaches the node. Anything
# else stops the run, saying which family is open or which rule is missing; a table that
# cannot be read back is cannot tell, and stops it too: it is never read as walled.
_mac_ct_node_walled() {
  local ct="$1" name="$2" f out said err lport=""
  err="$(mktemp)" || error "Apple container: cannot make a scratch file to read the node's packet filter back."
  local jump="-A PREROUTING -i ${TB_MAC_CT_NODE_IFACE} -j ${TB_MAC_CT_NODE_WALL}" drop="-A ${TB_MAC_CT_NODE_WALL} -j DROP"
  [[ -z "$TRACEBLOC_MAC_CT_LOCAL_API" ]] || lport="${TRACEBLOC_MAC_CT_LOCAL_API#* }"
  for f in iptables ip6tables; do
    out="$(_bounded 30 "$ct" exec "$name" "$f" -w 10 -t mangle -S </dev/null 2>"$err")" && [[ -n "$out" ]] \
      || { said="$(head -c 300 "$err" 2>/dev/null | tr '\n' ' ')"; rm -f "$err"; error "Apple container: the node's packet filter (${f} in ${name}) could not be read back${said:+ (${said% })}, so whether other VMs on this Mac can reach the cluster cannot be told. It's safe to re-run this installer."; }
    rm -f "$err"
    awk -v jump="$jump" -v chain="-A ${TB_MAC_CT_NODE_WALL} " -v drop="$drop" '
      /^-A PREROUTING / && first == "" { first = $0 }
      index($0, chain) == 1 { last = $0 }
      END { exit !(first == jump && last == drop) }' <<<"$out" \
      || error "Apple container: the node's packet filter is not set (${f} in ${name}: PREROUTING's first rule is not \"${jump}\", or the chain does not end in \"${drop}\"), so other VMs on this Mac could reach the cluster. Run this installer again; if it keeps failing, share this output with tracebloc support."
    [[ "$f" == iptables && -n "$lport" ]] || continue
    awk -v chain="-A ${TB_MAC_CT_NODE_WALL} " -v port="$lport" '
      index($0, chain) == 1 && $3 == "-s" && $4 ~ /^[0-9.]+\/32$/ && $0 ~ (" --dport " port " -j RETURN$") { found = 1 }
      END { exit !found }' <<<"$out" \
      || error "Apple container: the node's packet filter does not let this Mac reach the local API (${f} in ${name}: no rule lets one address to port ${lport}), so the dashboard cannot tell it is on this machine. Run this installer again; if it keeps failing, share this output with tracebloc support."
  done
  if [[ -n "$lport" ]]; then
    log "Apple container: the node's packet filter holds: other VMs on this Mac cannot reach it, and this Mac reaches its API and the local API only."
  else
    log "Apple container: the node's packet filter holds: other VMs on this Mac cannot reach it, and this Mac reaches its API only."
  fi
}

# _mac_ct_node_drop_local_api CT NAME VERB RC -- the node's VERB (run or start) exited RC
# with the local API published: say so, remove the node it left and clear
# TRACEBLOC_MAC_CT_LOCAL_API, so the caller makes the node again without it on its volume.
# The local API is optional: the free-port probe is a
# snapshot, and the runtime's own bind can still lose the port.
_mac_ct_node_drop_local_api() {
  local ct="$1" name="$2" verb="$3" rc="$4" gone
  warn "The node did not start with the local dashboard port 127.0.0.1:${TRACEBLOC_MAC_CT_LOCAL_API%% *} published (\"${ct}\" ${verb} exited ${rc}), so it is started again without it, and the dashboard won't be able to tell it is on this machine. Everything else works; free the port and re-run the installer to turn it on."
  # A failed start may leave a node, stopped or not: stop it, then remove it, and a node
  # that is still there is no node to make again beside.
  _bounded 120 "$ct" stop "$name" </dev/null >>"${LOG_FILE:-/dev/null}" 2>&1 || true
  if ! _bounded 60 "$ct" delete "$name" </dev/null >>"${LOG_FILE:-/dev/null}" 2>&1; then
    gone=0; _mac_ct_node_exists "$ct" "$name" || gone=$?
    [[ "$gone" -eq 1 ]] \
      || error "Apple container: could not remove the node ${name} the failed start left, to start it again without the local dashboard port. Its volume is untouched. Run \"${ct}\" delete --force ${name}, then re-run."
  fi
  TRACEBLOC_MAC_CT_LOCAL_API=""
}

# _mac_ct_node_settle -- what is there of the node, settled before its token is read from
# it, then the token, CA, mounts, proxy and local API it runs with (_mac_ct_ensure_node).
_mac_ct_node_settle() {
  rc=0; _mac_ct_node_exists "$ct" "$name" || rc=$?
  [[ "$rc" != 2 ]] \
    || error "Apple container: the container system did not answer whether a container named ${name} exists, so this run cannot tell. It's safe to re-run this installer."
  if [[ "$rc" == 0 ]]; then
    [[ -n "$have" ]] \
      || error "Apple container: a container named ${name} already exists, and nothing shows this installer created it (${dir}/run-args is missing). This installer does not delete it: remove it yourself (\"${ct}\" delete --force ${name}), then re-run."
    state=container
  else
    rc=0; _mac_ct_volume_exists "$ct" "$name" || rc=$?
    [[ "$rc" != 2 ]] \
      || error "Apple container: the container system did not answer whether a volume named ${name} exists, so this run cannot tell. It's safe to re-run this installer."
    if [[ "$rc" == 0 ]]; then
      [[ -n "$have" ]] \
        || error "Apple container: a volume named ${name} already exists, and nothing shows this installer created it, so a new node would silently take over its data. This installer does not delete it: remove it yourself (\"${ct}\" volume delete ${name}), then re-run."
      state=volume
    else
      mkvol=1; state=fresh
    fi
  fi
  # A volume an earlier installer made without a journal is kept: it cannot gain one in
  # place, and the node on it runs. The run says what it risks and how to get one.
  if [[ "$state" != fresh ]]; then
    rc=0; _mac_ct_volume_journaled "$ct" "$name" || rc=$?
    case "$rc" in
      0) ;;
      1) warn "Apple container: the node's volume ${name} was made without an ext4 journal, by an earlier installer. A crash or power loss while the node runs can corrupt it, and the node then never starts again. It cannot be given one in place (the node's image carries no e2fsprogs). To get a volume with a journal, ${TB_MAC_CT_NODE_REINSTALL}." ;;
      *) warn "Apple container: this run cannot tell whether the node's volume ${name} has an ext4 journal (\"${ct}\" volume inspect ${name} did not say). Without one, a crash or power loss while the node runs can corrupt it." ;;
    esac
  fi
  # The token goes first, before run-args: whatever a run cut off half-way leaves, a
  # re-run must start with the token the node's data is encrypted with.
  _mac_ct_node_token "$ct" "$name" "$dir" "$state"
  casum="$(_mac_ct_node_ca "${dir}/ca")" || error "$casum"
  TB_MAC_CT_NODE_MOUNTS="$(_mac_ct_node_mounts "$dir")" || error "$TB_MAC_CT_NODE_MOUNTS"
  # The proxy: its values in a 0600 file the argv names, never in the argv. The file the
  # node was made with says whether they changed; one that cannot be read is cannot tell.
  TB_MAC_CT_NODE_PROXY="$(_mac_ct_node_proxy_env)" || error "$TB_MAC_CT_NODE_PROXY"
  penv="${dir}/proxy.env"; TB_MAC_CT_NODE_PROXY_FILE=""
  if [[ -n "$TB_MAC_CT_NODE_PROXY" ]]; then
    TB_MAC_CT_NODE_PROXY_FILE="$penv"
    if [[ -e "$penv" ]]; then
      pold="$(cat "$penv")" || error "Apple container: ${penv} cannot be read, so this run cannot tell which proxy the node runs with. It's safe to re-run this installer."
    fi
    [[ "$pold" == "$TB_MAC_CT_NODE_PROXY" ]] || pchanged=1
  fi
  # The node holds the local API's host port only while it runs. One that is stopped, or a
  # run cut off before its node started, holds nothing, so its run-args says nothing about
  # who holds the port, and the port is probed as on a fresh node. This one read also
  # decides below whether a kept node is started.
  if [[ "$state" == container ]]; then
    rc=0; _mac_ct_node_running "$ct" "$name" || rc=$?
    case "$rc" in
      0) running=1 ;;
      1) ;;
      *) error "Apple container: the container system did not list its containers, so this run cannot tell whether the node ${name} is running." ;;
    esac
  fi
  _mac_ct_local_api "${running:+$have}"
}

# _mac_ct_node_pull CT IMAGE -- pull the node image, or stop the run naming the registry.
# Every path that will run a new container calls it before it stops or deletes the old
# one: with the registry unreachable, the node that is there stays.
# Reusing or starting a node never calls it.
_mac_ct_node_pull() {
  log "Apple container: pulling the k3s node image ${2}..."
  _bounded 900 "$1" image pull --platform linux/arm64 --progress none "$2" </dev/null >>"${LOG_FILE:-/dev/null}" 2>&1 \
    || error "Couldn't pull the k3s node image ${2}. Check that this machine can reach registry-1.docker.io, then re-run."
}

# _mac_ct_ensure_node -- the node on the running system (part 2), Ready, its packet
# filter read back (_mac_ct_node_walled), recorded, and its kubeconfig copied to
# _mac_ct_node_dir/k3s.yaml. Reuses a running node created with this argv, starts a
# stopped one, recreates one created with another argv on its volume, and refuses a
# container or a volume of its name that nothing shows this installer made.
# _mac_ct_ensure_node runs with bash -x held off, the secret it holds out of the trace (output.sh);
# _tb_untraced__mac_ct_ensure_node below is the function itself.
_mac_ct_ensure_node() { { _tb_trace_off; } 2>/dev/null; _tb_untraced__mac_ct_ensure_node "$@"; local _tb_rc=$?; _tb_trace_on; return "$_tb_rc"; }
_tb_untraced__mac_ct_ensure_node() {
  local root ct name dir image cfgfile cidrs node cfg kubelet size want have="" rc since start="" mkvol="" state casum running=""
  local penv pold="" pchanged=""
  _native_k3s_check_version
  TB_K3S_ON_MAC=1
  root="$(_mac_ct_install_root)" && dir="$(_mac_ct_node_dir)" \
    || error "Apple container: cannot tell where the runtime lives (above)."
  ct="${root}/bin/container"
  name="$(_mac_ct_node_name)" || error "$name"
  image="$(_mac_ct_node_image)" || error "$image"
  size="$(_mac_ct_node_size)" || error "$size"
  mkdir -p "$dir" || error "Apple container: could not create ${dir}."
  cfgfile="${dir}/config.yaml"
  cidrs="$(_mac_ct_node_cidrs "$cfgfile")" || exit 1
  node="$(_native_k3s_node_name "$cfgfile")" || _native_k3s_node_name_stop "$?" "$cfgfile"
  cfg="$(_mac_ct_node_config "$node" "$cidrs")" || error "Apple container: could not render the node's k3s config (above)."
  # The node is k3s whatever this run resolved, so it gets darwin_k3s's reservation.
  kubelet="$(TRACEBLOC_SUBSTRATE_RESOLVED=k3s _render_kubelet_config)" || error "Apple container: could not render the node's kubelet drop-in."
  if [[ -e "${dir}/run-args" ]]; then
    have="$(cat "${dir}/run-args")" || error "Apple container: ${dir}/run-args cannot be read, so this run cannot tell how the node was created."
  fi
  # The config is frozen before the node first reads it, as on Linux.
  printf '%s\n' "$cfg" > "${cfgfile}.tmp" && mv "${cfgfile}.tmp" "$cfgfile" \
    || { rm -f "${cfgfile}.tmp"; error "Apple container: could not write ${cfgfile}."; }
  _mac_ct_node_settle
  _mac_ct_node_argv "$name" "$image" "$cfg" "$kubelet" "$size" "$TB_MAC_CT_NODE_TOKEN" "${dir}/ca" "$casum"
  want="$(printf '%s\n' "${TB_MAC_CT_NODE_ARGV[@]}")"  # set-u-safe: _mac_ct_node_argv seeds it with the run verb
  # Only a running node kept as it is leaves the login item loaded.
  [[ -n "$running" && "$have" == "$want" && -z "$pchanged" ]] || _mac_ct_pause_agent
  if [[ "$state" == container ]]; then
    if [[ "$have" != "$want" || -n "$pchanged" ]]; then
      log "Apple container: the node's settings changed since it was created, so it is recreated on its volume ${name}; its data is kept."
      _mac_ct_node_pull "$ct" "$image"
      # A stop that fails is not the end: a node that is already stopped may refuse it,
      # and the delete below is what says whether the node is gone.
      _bounded 120 "$ct" stop "$name" </dev/null >>"${LOG_FILE:-/dev/null}" 2>&1 || true
      _bounded 60 "$ct" delete "$name" </dev/null >>"${LOG_FILE:-/dev/null}" 2>&1 \
        || error "Apple container: could not remove the node ${name} to recreate it. Its volume is untouched. Run \"${ct}\" delete --force ${name}, then re-run."
      start=run; running=""   # the node that ran is gone: the one started below is this run's
    else
      [[ -n "$running" ]] || start=start
    fi
  else
    _mac_ct_node_pull "$ct" "$image"
    start=run
  fi
  # A run without a proxy keeps no proxy file: this node's argv names none (one made
  # with it was removed above, to be made again without).
  [[ -n "$TB_MAC_CT_NODE_PROXY" ]] || rm -f "$penv"
  since="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  [[ -z "$start" || -n "$running" ]] || _mac_ct_run_started "$ct" "$name"
  if [[ "$start" == start ]]; then
    rc=0; _bounded 120 "$ct" start "$name" </dev/null >>"${LOG_FILE:-/dev/null}" 2>&1 || rc=$?
    if [[ "$rc" -ne 0 && -n "$TRACEBLOC_MAC_CT_LOCAL_API" ]]; then
      _mac_ct_node_pull "$ct" "$image"
      _mac_ct_node_drop_local_api "$ct" "$name" start "$rc"
      _mac_ct_node_argv "$name" "$image" "$cfg" "$kubelet" "$size" "$TB_MAC_CT_NODE_TOKEN" "${dir}/ca" "$casum"
      want="$(printf '%s\n' "${TB_MAC_CT_NODE_ARGV[@]}")"  # set-u-safe: _mac_ct_node_argv seeds it with the run verb
      start=run
    else
      [[ "$rc" -eq 0 ]] \
        || error "Apple container: the node ${name} did not start. \"${ct}\" logs ${name} says why. It's safe to re-run this installer."
    fi
  fi
  case "$start" in
    run)
      # run-args goes first, before the volume and the container: whatever a run cut off
      # half-way leaves, a re-run must recognise as this installer's.
      # 0600: the argv carries the join token, and the proxy's file can carry a password.
      if [[ -n "$TB_MAC_CT_NODE_PROXY" ]]; then
        (umask 077; printf '%s\n' "$TB_MAC_CT_NODE_PROXY" > "${penv}.tmp") && mv "${penv}.tmp" "$penv" \
          || { rm -f "${penv}.tmp"; error "Apple container: could not write ${penv}."; }
      fi
      (umask 077; printf '%s\n' "$want" > "${dir}/run-args.tmp") && mv "${dir}/run-args.tmp" "${dir}/run-args" \
        || { rm -f "${dir}/run-args.tmp"; error "Apple container: could not write ${dir}/run-args."; }
      [[ -z "$mkvol" ]] || _bounded 60 "$ct" volume create --opt "size=${TB_MAC_CT_NODE_VOLUME_SIZE}" --opt "journal=${TB_MAC_CT_NODE_VOLUME_JOURNAL}" "$name" </dev/null >>"${LOG_FILE:-/dev/null}" 2>&1 \
        || error "Apple container: could not create the node's volume ${name}."
      # set-u-safe: _mac_ct_node_argv seeds it with the run verb
      rc=0; _bounded 300 "$ct" "${TB_MAC_CT_NODE_ARGV[@]}" </dev/null >>"${LOG_FILE:-/dev/null}" 2>&1 || rc=$?
      # A run that carried the local API and failed is made once more without it
      # (_mac_ct_node_drop_local_api), and run-args says so first, so a re-run probes the
      # port afresh. A node that fails again fails the run.
      if [[ "$rc" -ne 0 && -n "$TRACEBLOC_MAC_CT_LOCAL_API" ]]; then
        _mac_ct_node_drop_local_api "$ct" "$name" run "$rc"
        _mac_ct_node_argv "$name" "$image" "$cfg" "$kubelet" "$size" "$TB_MAC_CT_NODE_TOKEN" "${dir}/ca" "$casum"
        want="$(printf '%s\n' "${TB_MAC_CT_NODE_ARGV[@]}")"  # set-u-safe: _mac_ct_node_argv seeds it with the run verb
        (umask 077; printf '%s\n' "$want" > "${dir}/run-args.tmp") && mv "${dir}/run-args.tmp" "${dir}/run-args" \
          || { rm -f "${dir}/run-args.tmp"; error "Apple container: could not write ${dir}/run-args."; }
        rc=0; _bounded 300 "$ct" "${TB_MAC_CT_NODE_ARGV[@]}" </dev/null >>"${LOG_FILE:-/dev/null}" 2>&1 || rc=$?  # set-u-safe: as above
      fi
      [[ "$rc" -eq 0 ]] \
        || error "Apple container: the node ${name} did not start. \"${ct}\" logs ${name} says why. It's safe to re-run this installer." ;;
    start) ;;
    *) since="" ;;
  esac
  _mac_ct_resume_agent
  tb_record_write container-node "$name" "$(_mac_ct_home)"
  tb_live_next "Configuring your secure environment..."
  # A node this run did not start is Ready on its current status; one it started must
  # say so with a heartbeat newer than the start.
  # Each wait spends its own budget: _native_k3s_budget_left reads these two as it
  # goes, and a second call in one process (the live test makes three) would
  # otherwise inherit the first wait's elapsed time and time out at once.
  TB_K3S_WAITED_S=0; TB_K3S_WAIT_T0="$(date +%s)"
  _mac_ct_wait_node_ready "$ct" "$name" "$node" "${since:-0000-00-00T00:00:00Z}"
  # Roots a run without a CA leaves behind go once the node runs without them.
  if [[ -n "$casum" ]]; then
    _mac_ct_node_ca_held "$ct" "$name" "$dir"
  else
    rm -f "${dir}/ca/${TB_MAC_CT_NODE_CA_ROOTS}"
  fi
  _mac_ct_node_walled "$ct" "$name"
  # The chart opens the local API only when the node publishes it and the wall lets this
  # Mac to it (install-client-helm.sh).
  [[ -z "$TRACEBLOC_MAC_CT_LOCAL_API" ]] || TB_LOCAL_API_MAPPED=1
  (umask 077; _bounded 30 "$ct" exec "$name" cat /etc/rancher/k3s/k3s.yaml </dev/null > "${dir}/k3s.yaml.tmp") \
    && [[ -s "${dir}/k3s.yaml.tmp" ]] && mv "${dir}/k3s.yaml.tmp" "${dir}/k3s.yaml" \
    || { rm -f "${dir}/k3s.yaml.tmp"; error "Apple container: could not copy the node's kubeconfig out of ${name}. It's safe to re-run this installer."; }
  log "Apple container: node '${node}' is Ready in ${name}, its API on 127.0.0.1:${TB_MAC_CT_NODE_API_PORT}${TRACEBLOC_MAC_CT_LOCAL_API:+, the local API on 127.0.0.1:${TRACEBLOC_MAC_CT_LOCAL_API%% *}}."
}

# _mac_ct_merge_kubeconfig -- the node's kubeconfig merged into the user's, as a
# kube-context, by the Linux merge (_native_k3s_merge_kubeconfig), from the copy
# _mac_ct_ensure_node took. It needs a kubectl on PATH: step b installs the pinned one
# (_mac_ct_install_macos).
_mac_ct_merge_kubeconfig() {
  local dir
  dir="$(_mac_ct_node_dir)" || error "Apple container: cannot tell where the node's kubeconfig is (above)."
  TB_K3S_ON_MAC=1
  _native_k3s_merge_kubeconfig "${dir}/k3s.yaml"
  tb_record_write kube-context "$(_native_k3s_context)" "$(_native_k3s_kubeconfig_target)"
}


# ── Part 6: every Mac's install ─────────────────────────────────────────────
#  _native_k3s_refuse_host (k3s.sh), the one declaration of where native k3s runs, lets
#  a Mac through to _mac_ct_refuse_host. Step b's install_macos (setup-macos.sh) is
#  _mac_ct_install_macos, and step c's _native_k3s_create_cluster routes a Mac to
#  _mac_ct_create_cluster (k3s.sh). Every run on a Mac comes here: a Mac has one
#  substrate, the one not retired there (tb_substrate_resolve, slim client 4.1).

# _mac_ct_kubectl_version -- the kubectl the macOS node is driven with: the pinned k3s
# version's Kubernetes release (v1.36.5-k3s1 -> v1.36.5), so client and node never skew.
# Exit 1, printing why, when the pin has another shape.
_mac_ct_kubectl_version() {
  local v="${TB_K3S_PIN_K8S_VERSION:-}" re='^v[0-9]+\.[0-9]+\.[0-9]+$'
  v="${v%%-k3s*}"
  [[ "$v" =~ $re ]] \
    || { echo "Apple container: the pinned k3s version '${TB_K3S_PIN_K8S_VERSION:-}' names no Kubernetes release (like v1.36.5-k3s1)."; return 1; }
  printf '%s' "$v"
}

# _mac_ct_install_macos -- step b on the macOS node. Nothing here needs an
# administrator: the runtime unpacks into the user's own folder and kubectl and helm go
# to ~/.local/bin, so the run is Tier 0. kubectl is the node's release (_mac_ct_kubectl_version),
# helm HELM_VERSION as on Linux. Then the runtime is unpacked and checked, and its system
# started, so step c has only the node to run. It refuses nothing itself: a Mac the node
# does not serve never gets here, because main()'s refuse_k3d_machine
# (reinstall.sh) runs _native_k3s_refuse_host before step a on every run on a Mac.
# reinstall.bats holds that order.
_mac_ct_install_macos() {
  local kver saved_umask
  # shellcheck disable=SC2034  # consumed cross-file (setup-linux.sh's tools target, diagnose.sh)
  INSTALL_TIER=0
  # shellcheck disable=SC2034  # consumed cross-file by diagnose.sh
  INSTALL_TIER_REASON="mac-node"
  log "step b: macOS node: tier 0 (Apple's container runtime in your own folder; no administrator rights)"
  tb_live_quiet "Installing system tools..."
  kver="$(_mac_ct_kubectl_version)" || error "$kver"
  # shellcheck disable=SC2034  # consumed cross-file by setup-linux.sh's _fetch_* (the download's OS)
  OS_DL=darwin
  _set_tools_target
  _mac_ct_expect_downloads "$kver"
  saved_umask="$(umask)"
  umask 022
  install_kubectl "$kver"
  install_helm
  umask "$saved_umask"
  _persist_tools_on_path
  log "step b: macOS node: kubectl ${kver} and helm ready"
  _mac_ct_ensure_runtime
  _mac_ct_start_system
  tb_live_done "System tools ready"
}

# _mac_ct_expect_downloads KVER -- on a terminal, tell step b's live line what it will
# download before the first byte (tb_live_expect), so it shows the share that arrived:
# kubectl KVER, Helm, Apple's container package and the kernel, each only where the
# step fetches it, by the same test the step asks. The kernel's size is asked with a
# pull token of its own; with none, its size is unknown and the line shows the bytes.
_mac_ct_expect_downloads() {
  local dest file token=""
  tb_live_watching || return 0
  _kubectl_expect "$1"
  _helm_expect
  if dest="$(_mac_ct_install_root 2>/dev/null)" && _mac_ct_pkg_due "$dest"; then
    tb_live_expect "$(_mac_ct_pkg_url)"
  fi
  if file="$(_mac_ct_kernel_dir 2>/dev/null)" && file="$(_mac_ct_kernel_file "$file")" && _mac_ct_kernel_due "$file"; then
    if token="$(_mac_ct_registry_token "${TRACEBLOC_MAC_KERNEL_IMAGE#ghcr.io/}" 2>/dev/null)"; then
      tb_live_expect "$(_mac_ct_kernel_url)" -H "Authorization: Bearer ${token}"
    else
      tb_live_expect ""
    fi
  fi
  return 0
}

# _mac_ct_create_cluster -- step c on the macOS node: the k3s node in Apple's VM, Ready, its
# kubeconfig merged as a kube-context, NO_PROXY for this process (before the Local Network
# gate's first curl of the API), and the login item that keeps it running. As on Linux, the
# host is refused first, and a Mac with no node yet meets the fit gate before one is
# created, sized from the node (preflight's readers, 2.1 part 5a). A node of this
# installer's keeps its volume and its data, and a container or volume nothing shows this
# installer made is refused (_mac_ct_ensure_node): that is this path's leftover guard (D5).
# The login item runs the CLI step b installed (TRACEBLOC_CLI_BIN, install-cli.sh). Without it
# the node would not come back after a restart, so a run without it stops first.
_mac_ct_create_cluster() {
  local dir
  log "Setting up the macOS node for '${cluster_name}'"
  _native_k3s_refuse_host
  dir="$(_mac_ct_node_dir)" || error "Apple container: cannot tell where the node's files are (above)."
  if [[ ! -e "${dir}/run-args" ]] && declare -F _precreate_fit_gate >/dev/null 2>&1; then
    _precreate_fit_gate
  fi
  [[ -n "${TRACEBLOC_CLI_BIN:-}" ]] \
    || error "The macOS node's login item runs the tracebloc CLI, and step b did not install it (above). Without the login item the node would not come back after a restart. Install the tracebloc CLI, then re-run this installer."
  # _mac_ct_ensure_node moves the live line on once the node runs (tb_live_next).
  tb_live "Preparing local container runtime..."
  _mac_ct_ensure_node
  _mac_ct_merge_kubeconfig
  # No line of its own: its result is step c's "✔ Secure environment created".
  tb_live_stop
  # NO_PROXY before the gate, for the kubectl calls after it: the gate's
  # own probe of 127.0.0.1:6443 bypasses every proxy itself.
  _export_host_no_proxy
  _mac_ct_local_network_gate
  _mac_ct_ensure_agent "$TRACEBLOC_CLI_BIN"
}

# ── The Local Network prompt (option a) ──────────────────────────
#  The node's API reaches this Mac through Apple's container-runtime-linux helper, which
#  forwards 127.0.0.1:6443 into the VM. It is a launchd agent, so macOS's Local Network
#  privacy gates it (TN3179). Until the user allows it (TB_MAC_CT_LAN_DIALOG) in
#  System Settings › Privacy & Security › Local Network, every connection to the port is
#  accepted and then reset (curl exit 35, or 56 once a TLS session was open), while the
#  API answers inside the node. Measured on the e2e Mac: a grant turned 31 resets into
#  an answer 0 s after the node's Ready, and the grant is kept per bundle id, so a
#  fresh unpack, or any later install, is not asked again.
#  So before the first API call from this Mac, the installer says the prompt may come
#  and what the helper is for, makes the call, and waits for the answer. A reset that
#  outlasts the wait is the missing permission, refused by name with where to allow it.
#  The node is Ready by then: the installer never reports it as a broken cluster.
#  The same helper forwards the local API's 127.0.0.1 port (TRACEBLOC_MAC_CT_LOCAL_API),
#  under the same grant: it is kept per bundle id, not per port. So
#  the wait reads the API's port alone; nothing answers on the local API's until the
#  chart has installed jobs-manager.

TB_MAC_CT_LAN_HELPER="container-runtime-linux"
# macOS's dialog truncates the process name to this; the prompt and the refusal quote it.
TB_MAC_CT_LAN_DIALOG="container-runti…"
TB_MAC_CT_LAN_SETTINGS="System Settings › Privacy & Security › Local Network"
# How long the first call waits for the user to answer the prompt.
TB_MAC_CT_LAN_WAIT_S=120

# _mac_ct_api_try KUBECONFIG -- one /readyz on 127.0.0.1:6443 from this Mac, with the
# node's own CA and client certificate read from KUBECONFIG (the copy _mac_ct_ensure_node
# took), as the live proof asks it (mac-container-live.sh _live_api_readyz). Prints the
# body and returns curl's exit code; 100, printing why, when KUBECONFIG cannot be read,
# lacks one of them, or holds one that does not decode.
# --noproxy '*': the port is this Mac's own loopback, so no proxy is ever asked, ALL_PROXY
# included, which NO_PROXY's export does not cover. A proxy's own refusal is a curl 56, the
# gate's reading of the Local Network refusal.
# Capture-then-slice, never `sed | head -n 1`: head closes the pipe early, which
# pipefail turns into a failure. base64's own status is read, so a value that
# does not decode is refused by name rather than handed to curl as a partial file.
# _mac_ct_api_try runs with bash -x held off, the secret it holds out of the trace (output.sh);
# _tb_untraced__mac_ct_api_try below is the function itself.
_mac_ct_api_try() { { _tb_trace_off; } 2>/dev/null; _tb_untraced__mac_ct_api_try "$@"; local _tb_rc=$?; _tb_trace_on; return "$_tb_rc"; }
_tb_untraced__mac_ct_api_try() {
  local kc="$1" d f v rc=0
  d="$(mktemp -d "${TMPDIR:-/tmp}/tracebloc-api-XXXXXX")" || { echo "could not create a temporary folder"; return 100; }
  for f in certificate-authority-data client-certificate-data client-key-data; do
    v="$(sed -n "s/^ *${f}: *//p" "$kc" 2>/dev/null)" || { rm -rf "$d"; echo "${kc} cannot be read"; return 100; }
    v="${v%%$'\n'*}"
    [[ -n "$v" ]] || { rm -rf "$d"; echo "${kc} holds no ${f}"; return 100; }
    printf '%s' "$v" | base64 --decode > "${d}/${f}" 2>/dev/null && [[ -s "${d}/${f}" ]] \
      || { rm -rf "$d"; echo "${kc} holds a ${f} that does not decode"; return 100; }
  done
  curl_secure -sS --max-time 15 --noproxy '*' --cacert "${d}/certificate-authority-data" \
    --cert "${d}/client-certificate-data" --key "${d}/client-key-data" \
    https://127.0.0.1:6443/readyz 2>/dev/null || rc=$?
  rm -rf "$d"
  return "$rc"
}

# _mac_ct_local_network_gate -- the node's API answering from this Mac, or a refusal that
# names what stops it. Says the prompt may come before the first call, then calls until
# /readyz says ok or TB_MAC_CT_LAN_WAIT_S have passed. A last answer that was a reset
# (curl 35 or 56) is the Local Network permission; any other is the port, said as it is.
_mac_ct_local_network_gate() {
  local dir kc body="" rc t0
  dir="$(_mac_ct_node_dir)" || error "Apple container: cannot tell where the node's kubeconfig is (above)."
  kc="${dir}/k3s.yaml"
  # The helper by the name macOS's dialog shows, so nobody denies a name they don't know.
  info_note "macOS may ask whether \"${TB_MAC_CT_LAN_DIALOG}\" can find devices on your" \
    "local network. It is Apple's ${TB_MAC_CT_LAN_HELPER}. Select Allow to continue."
  echo ""
  log "Local Network: macOS may ask whether \"${TB_MAC_CT_LAN_DIALOG}\" can find devices on your local network. It is Apple's ${TB_MAC_CT_LAN_HELPER}, part of Apple's container runtime: it makes the cluster's API reachable from this Mac only, on 127.0.0.1:${TB_MAC_CT_NODE_API_PORT}${TRACEBLOC_MAC_CT_LOCAL_API:+, and the local API the dashboard asks, on 127.0.0.1:${TRACEBLOC_MAC_CT_LOCAL_API%% *}}. This waits up to $(( TB_MAC_CT_LAN_WAIT_S / 60 )) minutes for the answer."
  tb_live_quiet "Waiting for local network permission..."
  t0=$SECONDS
  while :; do
    rc=0; body="$(_mac_ct_api_try "$kc")" || rc=$?
    [[ "$rc" -ne 100 ]] \
      || error "Apple container: the node's kubeconfig cannot be used to ask its API from this Mac: ${body}. It's safe to re-run this installer."
    if [[ "$rc" -eq 0 && "$body" == ok ]]; then
      tb_live_done
      log "Apple container: the node's API answers from this Mac on 127.0.0.1:6443."
      return 0
    fi
    (( SECONDS - t0 < TB_MAC_CT_LAN_WAIT_S )) || break
    sleep 3
  done
  tb_live_stop
  case "$rc" in
    35|56)
      # A refusal: nothing changes until the user allows it, so the end block names the
      # setting, never a bare "try again".
      # shellcheck disable=SC2034  # consumed cross-file by install_cleanup (errors.sh)
      TB_EXIT_REFUSED=1
      tb_fail_next "Your secure environment keeps its data. Allow \"${TB_MAC_CT_LAN_DIALOG}\" in\n${TB_MAC_CT_LAN_SETTINGS}, then run the installer again:"
      error_said "This Mac blocks the cluster's API: Local Network access is not allowed for \"${TB_MAC_CT_LAN_DIALOG}\" (Apple's ${TB_MAC_CT_LAN_HELPER})" \
        "This Mac blocks the cluster's API: Local Network access is not allowed for \"${TB_MAC_CT_LAN_DIALOG}\" (Apple's ${TB_MAC_CT_LAN_HELPER}), the part of Apple's container runtime that makes the API reachable from this Mac. Allow it in ${TB_MAC_CT_LAN_SETTINGS}, then re-run this installer. Your secure environment keeps its data." ;;
    *)
      error "The node is Ready, but its API on 127.0.0.1:6443 did not answer from this Mac within ${TB_MAC_CT_LAN_WAIT_S}s (the last try exited ${rc}${body:+ and said: ${body}}). It's safe to re-run this installer." ;;
  esac
}
