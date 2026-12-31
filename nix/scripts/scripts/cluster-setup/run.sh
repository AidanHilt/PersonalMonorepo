#!/bin/bash

#include printing-and-output
#include args-and-help
#include env-checks

set -euo pipefail

# Creates the LOCAL kind dev cluster this repo's qa-cluster terragrunt stack and
# the agent sandbox talk to.
#
# Lived in nix/mono-flake's kubernetes-admin module as an embedded bash heredoc
# until it moved here (the module still installs this command, from this flake,
# so the invocation stays `cluster-setup` on PATH). Only local mode survives the
# move: the staging cluster is RKE2 on big-boi-desktop now (nix/mono-flake's
# staging-rke2 module, driven by nix/scripts' staging-cluster-setup and
# staging-cluster-teardown), so the old `--remote <ssh-target>` flow is gone --
# with it the apiServerAddress 0.0.0.0 pin, the apiServerCertSANs patch, the
# kubeconfig fetch/merge, and the LoadBalancer intent-file write that only a
# remote cluster needed.
#
# It is the counterpart of `staging-cluster-setup` (RKE2) and deliberately
# separate from it: a kind cluster cannot run Longhorn's V1 engine at all (the
# iSCSI netlink path is not network-namespace aware), which is why staging moved
# off kind in the first place.
#
# The cluster name deliberately defaults to "qa-cluster" rather than kind's bare
# default ("kind" / context "kind-kind"): terragrunt/qa-cluster's
# kubeconfig_context inputs hardcode "qa-cluster" to match, and
# nix/agentic-ai-stack/README.md's "Kubernetes access against a local `kind`
# cluster" section documents it. `--cluster-name <name>` overrides it.
#
# kind always writes its own kubeconfig cluster/user/context entries under
# "kind-<name>". This script renames those to the BARE cluster name right after
# creation (see strip_kind_prefix below), so the context everyone types is
# "qa-cluster", never "kind-qa-cluster".
CLUSTER_NAME="qa-cluster"

# The port the disposable registry (`operator-reconcile --registry-mode`) serves
# on is a fixed convention, not a flag: this script and nix/scripts'
# operator-reconcile share no constant, so the number is hand-synchronized
# between them (both say so in comments). It is also the port the registry
# convention (and `crane registry serve`) uses.
readonly REGISTRY_PORT=5000

# jq programs for strip_kind_prefix below, kept as variables rather than inline
# single-quoted arguments so that the `$old`/`$new`/`$x` in them are plainly jq
# syntax and not shell expansion (the disable is shellcheck's SC2016, which
# flags single-quoted `$names`).
#
# JQ_KIND_PREFIXED answers "does this kubeconfig still hold kind's own
# kind-<name> entries?": a no is the function's no-op case.
# shellcheck disable=SC2016 # single-quoted on purpose: this is jq syntax, not shell
readonly JQ_KIND_PREFIXED='
  (.clusters // [] | any(.name == $old))
  or (.users // [] | any(.name == $old))
  or (.contexts // [] | any(.name == $old))
  or ."current-context" == $old
'

# JQ_STRIP_KIND_PREFIX renames them, in the JSON form (kubectl reads a JSON
# kubeconfig fine); kubectl then re-serializes it as YAML, so the file keeps the
# format kind and every other consumer wrote it in. `lastwins` collapses a
# duplicate name onto its LAST occurrence: re-running cluster-setup appends
# kind-<name> entries to a file that already holds the previously renamed <name>
# ones, and a kubeconfig with two entries of the same name is not usable -- the
# freshly created entry (appended last) is the one to keep.
# shellcheck disable=SC2016 # single-quoted on purpose: this is jq syntax, not shell
readonly JQ_STRIP_KIND_PREFIX='
  def lastwins:
    reduce .[] as $x ([];
      if any(.[]; .name == $x.name) then map(if .name == $x.name then $x else . end)
      else . + [$x] end);

  .clusters = ((.clusters // []) | map(if .name == $old then .name = $new else . end) | lastwins)
  | .users = ((.users // []) | map(if .name == $old then .name = $new else . end) | lastwins)
  | .contexts = ((.contexts // []) | map(
      (if .name == $old then .name = $new else . end)
      | (if .context.cluster == $old then .context.cluster = $new else . end)
      | (if .context.user == $old then .context.user = $new else . end)
    ) | lastwins)
  | (if ."current-context" == $old then ."current-context" = $new else . end)
'

args_description "Create the local kind cluster (default qa-cluster) that the qa-cluster terragrunt stack and the agent sandbox talk to, then install the disposable-registry containerd mirror, enable the node's iSCSI daemon, strip kind's kubeconfig prefix and StorageClass default annotation, and (re)write the sandbox's scoped kubeconfig with gen-kubeconfig. Local mode only: the staging cluster is RKE2, started with staging-cluster-setup."
args_example "$(basename "$0")"
args_example "$(basename "$0") --cluster-name other-cluster"
args_value "" "--cluster-name" CLUSTER_NAME "NAME" "kind cluster name, which is also the bare kubeconfig context (default: qa-cluster)"

args_parse "$@" || {
  rc=$?
  exit "$(args_rc "$rc")"
}

# gen-kubeconfig lives in nix/agentic-ai-stack, which is found through this.
require_monorepo

# ---- disposable LAN registry mirror (always on) --------------------
# The registry itself is not created here: `operator-reconcile --registry-mode`
# serves one from THIS machine for the length of a single sync cycle. All this
# script contributes is the containerd mirror that lets a node pull from it over
# plain HTTP, because containerd only trusts unencrypted HTTP for localhost by
# default.
#
# The mirror is a hosts.toml file dropped into the node's containerd hosts
# directory AFTER the cluster is up (see install_registry_hostsmirror below),
# never a containerdConfigPatches entry in the kind config: kind v0.27+ node
# images already set /etc/containerd/certs.d as containerd's registry
# config_path, and the node images this creates (kindest/node v1.35.0) run
# containerd 2.x, which REMOVED the containerd 1.x registry config scheme
# ([plugins."io.containerd.grpc.v1.cri".registry.*]) that a patch would have to
# target. A patch in that scheme is not merely ignored -- it keeps containerd
# from starting at all, and `kubeadm init` then times out waiting for the
# kubelet. The hosts-dir file avoids the whole problem and is the mechanism
# containerd 2.x documents and kind's own local-registry guide uses; containerd
# picks files in that directory up live, so nothing has to be restarted.
#
# It is installed unconditionally, with no opt-in flag, so that a cluster is
# always ready for a registry-mode dev loop -- a flag would just be one more
# thing to forget before discovering the cluster has no mirror. The cost of
# having it on is one unused file in a cluster that never runs the loop.
REGISTRY_ADDR=""
REGISTRY_SUMMARY="omitted (no usable caller LAN IPv4 discovered)"

# Candidate global IPv4 addresses of THIS machine, one per line, best guess
# first. Unprivileged and read-only, and deliberately the same probe shape as
# operator-reconcile's copy of this logic: route(8)+ipconfig(8) (then
# ifconfig(8)) on macOS, whose default-route interface is the segment the kind
# node dials, and iproute2 on Linux.
list_caller_ipv4() {
  case "$(uname -s)" in
  Darwin)
    local iface
    iface="$(route -n get default 2>/dev/null | awk '$1 == "interface:" { print $2; exit }')"
    if [[ -n "$iface" ]]; then
      ipconfig getifaddr "$iface" 2>/dev/null || true
    fi
    # Every other configured interface, as a fallback: the default route is not
    # necessarily the segment the cluster is on (a VPN can be up, or this
    # machine can be on Wi-Fi while the cluster's host is wired).
    ifconfig 2>/dev/null | awk '/^[[:space:]]*inet / { print $2 }'
    ;;
  *)
    ip -4 -o addr show scope global 2>/dev/null | awk '{ print $4 }'
    ;;
  esac
}

# An address that is loopback, link-local or unspecified reaches some machine's
# own stack, never the LAN, so it can never be the address a kind node pulls
# from. IPv6 is rejected too: the mirror is written as a bare host:port.
is_unusable_registry_ip() {
  case "$1" in
  "" | 0.0.0.0 | "::" | ::1 | 127.* | 169.254.*) return 0 ;;
  esac
  printf '%s\n' "$1" | grep -Eq '^[0-9]{1,3}(\.[0-9]{1,3}){3}$' || return 0
  return 1
}

# The first usable candidate as addr:port, or nothing (and a non-zero return).
discover_registry_addr() {
  local candidate

  while IFS= read -r candidate; do
    candidate="${candidate%%/*}" # `ip -o` prints 192.168.86.40/24
    is_unusable_registry_ip "$candidate" && continue
    printf '%s\n' "${candidate}:${REGISTRY_PORT}"
    return 0
  done < <(list_caller_ipv4)
  return 1
}

# A missing address is NOT fatal. The mirror is on by default, so aborting would
# make cluster creation impossible on a machine whose LAN interface is
# momentarily down -- for a feature most clusters never use. Warn loudly with
# the reasoning and everything that was probed, then carry on and create the
# cluster without a mirror file: the only thing lost is
# `operator-reconcile --registry-mode` against this cluster, and that can be had
# later by recreating the cluster once the address is discoverable (the file is
# written straight after creation).
REGISTRY_ADDR="$(discover_registry_addr || true)"
if [[ -z "$REGISTRY_ADDR" ]]; then
  print_warning "could not discover a global IPv4 address on this machine, so the disposable-registry containerd mirror is being OMITTED: no hosts.toml will be written into $CLUSTER_NAME's node."
  print_warning "probed 'route -n get default' + 'ipconfig getifaddr <iface>' + 'ifconfig' on macOS, and 'ip -4 -o addr show scope global' on Linux; every candidate was loopback, link-local, IPv6 or absent."
  print_warning "consequences: 'operator-reconcile --registry-mode' cannot deliver to this cluster (its nodes have nowhere to pull from). kind-load delivery is unaffected. To fix it later, bring up the interface on the same LAN as the kind node and recreate the cluster (cluster-teardown, then cluster-setup) -- the file is written into the node right after creation."
else
  REGISTRY_SUMMARY="$REGISTRY_ADDR (plain-HTTP containerd mirror via a hosts.toml written into the node after creation)"
  print_status "disposable registry address $REGISTRY_ADDR (port $REGISTRY_PORT is fixed; the mirror is written into the node after creation)."
fi

# The hosts.toml body, in exactly the shape kind's local-registry guide and the
# containerd 2.x docs use for a plain-HTTP registry: one host entry and no TLS
# material. Printed rather than written inline so it can be piped into
# `docker exec -i ... cp /dev/stdin` unchanged, and so the indentation of the
# second line is exactly what lands in the file.
print_registry_hosts_toml() {
  printf '[host."http://%s"]\n' "$REGISTRY_ADDR"
  printf '  capabilities = ["pull", "resolve"]\n'
}

# Write that file into the cluster's control-plane node container, which is the
# whole mirror installation -- see the "disposable LAN registry mirror" comment
# above for why it is a hosts-dir file and not a kind config patch.
#
# kind names node containers <cluster>-control-plane and this flow always
# creates exactly one control-plane node, so the file only has to land in that
# one.
#
# A failure here is NEVER fatal: a cluster without the mirror file is still a
# created cluster, and every other delivery path (kind load) is unaffected. It
# warns with the consequences and leaves the retry to a recreate (kind refuses
# to create over an existing cluster, so there is no cheaper way to re-run this
# write until cluster-teardown has run).
install_registry_hostsmirror() {
  local node_container hosts_dir installed

  # Discovery already warned when this is empty; nothing to install.
  [[ -n "$REGISTRY_ADDR" ]] || return 0

  node_container="$CLUSTER_NAME-control-plane"
  hosts_dir="/etc/containerd/certs.d/$REGISTRY_ADDR"
  installed=0

  if docker exec "$node_container" mkdir -p "$hosts_dir" &&
    print_registry_hosts_toml |
    docker exec -i "$node_container" cp /dev/stdin "$hosts_dir/hosts.toml"; then
    installed=1
  fi

  if [[ "$installed" -eq 1 ]]; then
    REGISTRY_SUMMARY="$REGISTRY_ADDR (hosts.toml written into the node at $hosts_dir/hosts.toml after creation)"
    print_status "Registry mirror for $REGISTRY_ADDR installed in $node_container at $hosts_dir/hosts.toml."
    print_status "containerd watches that hosts directory, so it picks the file up live (no restart). No registry runs on it right now: 'operator-reconcile --registry-mode' serves a disposable one for each sync cycle."
  else
    REGISTRY_SUMMARY="$REGISTRY_ADDR (hosts.toml NOT written into the node; 'operator-reconcile --registry-mode' pulls will not resolve)"
    print_warning "could not write $hosts_dir/hosts.toml into $node_container, so $CLUSTER_NAME has no plain-HTTP registry mirror."
    print_warning "'operator-reconcile --registry-mode' pulls will not resolve against it (containerd refuses plain HTTP for a non-loopback registry); kind-load delivery is unaffected, and the cluster itself is fine."
    print_warning "recreate the cluster (cluster-teardown, then cluster-setup) to write the file once 'docker exec' works on the node."
  fi
}

# kindest/node images have shipped open-iscsi (iscsiadm, iscsid and an
# /etc/iscsi/initiatorname.iscsi) since kind v0.16.0, but nothing ever enables
# the daemon: the Debian debconf install that puts it there does not mark
# iscsid.service wanted by multi-user.target (only containerd and kubelet are).
# Longhorn's V1 engine brings its frontend up over iSCSI, so without iscsid
# running the engine exits at startup with "can not connect to iSCSI daemon
# (111)" and every volume on the cluster cycles attach ->
# DetachedUnexpectedly -> remount -> pod deleted forever.
#
# Starting it in the node container right after creation is the whole fix, and
# there is no cheaper moment: kind refuses to create over an existing cluster,
# so a cluster that comes up without it needs a manual `docker exec` or a
# recreate.
#
# A failure here is NEVER fatal, exactly like the registry mirror: the cluster
# is still a created cluster, and the daemon only has to be up by the time
# Longhorn's first engine starts.
enable_node_iscsid() {
  local node_container started active

  node_container="$CLUSTER_NAME-control-plane"
  started=0
  active=0

  # open-iscsi is what puts iscsid in the image, so the binary is the feature
  # probe. A node without it (a pre-0.16 kindest/node, or a custom image) has
  # nothing to enable: no-op quietly, no warning.
  if ! docker exec "$node_container" sh -c 'command -v iscsid >/dev/null 2>&1'; then
    return 0
  fi

  # enable --now does both halves in one shot: it wires the units into
  # multi-user.target (so a restarted node comes back with the daemon already
  # running) and starts them for this boot.
  if docker exec "$node_container" systemctl enable --now iscsid.socket iscsid.service >/dev/null 2>&1; then
    started=1
  fi

  # `docker exec` can land while the node is still activating its own
  # default.target, and the enable half then takes the whole call down with it.
  # One plain `start` retry covers that ordering; if it fails too, the warning
  # below is the honest answer.
  if [[ "$started" -eq 0 ]]; then
    if docker exec "$node_container" systemctl start iscsid.socket iscsid.service >/dev/null 2>&1; then
      started=1
    fi
  fi

  # Verify rather than trust the exit status: what Longhorn needs is a daemon it
  # can talk to, so ask systemd whether the unit is active (its runtime
  # directory is the fallback for the beat between socket activation and the
  # service).
  if [[ "$started" -eq 1 ]]; then
    if docker exec "$node_container" sh -c 'systemctl is-active iscsid >/dev/null 2>&1 || [ -e /run/iscsid ]'; then
      active=1
    fi
  fi

  if [[ "$active" -eq 1 ]]; then
    print_status "iSCSI daemon (iscsid.socket + iscsid.service) enabled and running in $node_container, so Longhorn engines in $CLUSTER_NAME can bring their iSCSI frontend up and attach volumes."
  else
    print_warning "iscsid is installed in $node_container but could not be started, so Longhorn V1 engines in $CLUSTER_NAME will exit while bringing up their iSCSI frontend and every volume mount will crash-loop (can not connect to iSCSI daemon)."
    print_warning "start it by hand ('systemctl start iscsid.socket iscsid.service' inside the node container), or recreate the cluster (cluster-teardown, then cluster-setup) so this runs right after creation."
  fi
}

# kind writes its own cluster/user/context entries under "kind-<name>" (all
# three share that name). Rename them to the bare cluster name, so the context
# people type -- and the one terragrunt/<cluster>'s kubeconfig_context inputs
# name -- carries no kind- prefix. No-op (exit 0, file untouched) when there are
# no "kind-<name>" entries, so it is safe on an already-renamed kubeconfig. Uses
# kubectl and jq, both installed by the kubernetes-admin role.
strip_kind_prefix() {
  local kubeconfig_file="$1"
  local prefixed="kind-$CLUSTER_NAME"
  local current stripped rewritten

  [[ -f "$kubeconfig_file" ]] || return 0

  current="$(kubectl --kubeconfig "$kubeconfig_file" config view --raw -o json)"
  if ! printf '%s' "$current" | jq -e --arg old "$prefixed" "$JQ_KIND_PREFIXED" >/dev/null; then
    return 0
  fi

  stripped="$(mktemp)"
  rewritten="$(mktemp)"
  printf '%s' "$current" | jq --arg old "$prefixed" --arg new "$CLUSTER_NAME" "$JQ_STRIP_KIND_PREFIX" >"$stripped"
  kubectl --kubeconfig "$stripped" config view --raw -o yaml >"$rewritten"
  mv "$rewritten" "$kubeconfig_file"
  rm -f "$stripped"

  print_status "Renamed kubeconfig entries $prefixed -> $CLUSTER_NAME in $kubeconfig_file."
}

# ---- default StorageClass: kind's own has to lose the annotation ----
# kind creates StorageClass "standard" (rancher.io/local-path) already marked
# default, and Longhorn -- which every cluster in this repo runs as THE default
# class (configuration-data/<cluster>/longhorn.yaml sets
# persistence.defaultClass) -- creates a second default. Two defaults on one
# cluster mean an unqualified PVC binds to whichever class the controller
# happened to pick, which is the sort of thing that works until it does not.
# Longhorn keeps the default (the repo-wide convention, and rclone-bridge's
# cache volume and other charts leave storageClassName unset because the default
# has to be RWX-capable), so strip kind's annotation right after creation, while
# the cluster still holds nothing.
#
# Longhorn is wave -10 in master-stack, so the window in which no class is
# default is short. This only runs for a cluster created by this script: kind
# refuses to create over an existing cluster, so a cluster that already has the
# overlap has to be patched by hand (same payload as below), or recreated with
# cluster-teardown + cluster-setup.
strip_kind_default_storageclass() {
  local kubeconfig="$1"
  local kctx="$2"

  # A cluster without "standard" is not an error (something already removed it),
  # so a missing class is a no-op rather than a failed creation.
  if ! kubectl --kubeconfig "$kubeconfig" --context "$kctx" get storageclass standard >/dev/null 2>&1; then
    return 0
  fi

  if kubectl --kubeconfig "$kubeconfig" --context "$kctx" patch storageclass standard \
    --type=merge \
    -p '{"metadata":{"annotations":{"storageclass.kubernetes.io/is-default-class":null}}}' >/dev/null; then
    print_status "Removed the default-class annotation from StorageClass 'standard' in $kctx, leaving Longhorn's class as the only default (see strip_kind_default_storageclass above)."
  else
    # Never fatal, same as the registry mirror: the cluster is up and usable, and
    # the only consequence is an ambiguous default class.
    print_warning "could not remove the default-class annotation from StorageClass 'standard' in $kctx, so $kctx now has two default StorageClasses and unqualified PVCs may bind to either."
    print_warning "patch it by hand, or recreate the cluster (cluster-teardown, then cluster-setup) so this runs with a working kubectl."
  fi
}

print_status "creating kind cluster $CLUSTER_NAME"
kind create cluster --name "$CLUSTER_NAME" --config=- <<'EOF'
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
# Pin the API server to a fixed loopback port so the sandbox's
# network.open_port grant in nix/agentic-ai-stack/personas/work/profile.base.json
# matches it. Without this stanza kind random-picks the port on every
# cluster creation, which breaks sandboxed kubectl access.
networking:
  apiServerAddress: 127.0.0.1
  apiServerPort: 6443
nodes:
- role: control-plane
  kubeadmConfigPatches:
  - |
    kind: InitConfiguration
    nodeRegistration:
      kubeletExtraArgs:
        node-labels: "ingress-ready=true"
  extraPortMappings:
  - containerPort: 80
    hostPort: 80
    protocol: TCP
  - containerPort: 443
    hostPort: 443
    protocol: TCP
  # Longhorn storage engines need the host kernel modules (iscsi_tcp and
  # friends) inside the node for iSCSI. kind already bind-mounts the
  # host's /lib/modules into linux node containers by itself; the NixOS
  # kernel module packages are symlink webs into /nix/store, so the store
  # must be mounted for those symlinks to resolve (mounted read-write;
  # kind extraMounts has no read-only flag).
  extraMounts:
  - hostPath: /nix/store
    containerPath: /nix/store
EOF

# The cluster exists now, so the plain-HTTP registry mirror can be written into
# its node -- a hosts.toml file dropped into the node's containerd hosts
# directory, never a kind config patch (see install_registry_hostsmirror above).
# Never fatal.
install_registry_hostsmirror

# The node is up, so its iSCSI daemon can be enabled and started -- the frontend
# Longhorn's V1 engines attach through (see enable_node_iscsid above). Never
# fatal.
enable_node_iscsid

# Rewrite the freshly created kubeconfig's "kind-<name>" entries to the bare
# cluster name before generating the sandbox kubeconfig, so both carry the
# stripped context. kind wrote them to whatever file its own kubeconfig path
# resolves to ($KUBECONFIG, else ~/.kube/config); take the first KUBECONFIG
# component so a colon-separated list still resolves to that single file.
LOCAL_KUBECONFIG="${KUBECONFIG:-$HOME/.kube/config}"
LOCAL_KUBECONFIG="${LOCAL_KUBECONFIG%%:*}"
strip_kind_prefix "$LOCAL_KUBECONFIG"

# Now that the context is reachable under its bare name, drop kind's
# default-StorageClass annotation (see strip_kind_default_storageclass above).
# Never fatal.
strip_kind_default_storageclass "$LOCAL_KUBECONFIG" "$CLUSTER_NAME"

# After the cluster is up, write an RBAC-scoped kubeconfig to the
# agentic-ai-stack's default kubeconfig directory, using the target context's
# own API server address (host-resolvable, with certificate SANs that already
# cover loopback). This replaces only this cluster's per-cluster file and
# rebuilds the merged view -- gen-kubeconfig.sh owns $PI_SANDBOX__KUBECONFIG_DIR
# (default ~/.config/pi-sandbox/kubeconfigs) and keeps the other clusters'
# entries.
nix run "$PERSONAL_MONOREPO_LOCATION/nix/agentic-ai-stack#gen-kubeconfig" -- "$CLUSTER_NAME" --yes

echo ""
print_status "kind cluster $CLUSTER_NAME is up"
echo ""
echo "  API server:            https://127.0.0.1:6443"
echo "  Context:               $CLUSTER_NAME (stripped of kind's own kind- prefix)"
echo "  Registry mirror:       $REGISTRY_SUMMARY"
echo "  pi-sandbox kubeconfig: rewritten by gen-kubeconfig above"
echo ""
print_status "recreate the cluster (cluster-teardown, then cluster-setup) to refresh either node-level piece above: both are written into the node at creation time."
