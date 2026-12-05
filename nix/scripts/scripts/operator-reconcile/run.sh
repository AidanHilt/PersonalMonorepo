#!/bin/bash
#include printing-and-output
set -euo pipefail
shopt -s nullglob

# PKG_crane is a flake runtime-dependency placeholder (see
# nix/scripts/IMPLEMENTERS.md's "Runtime dependencies" section) substituted at
# build time. The declaration below avoids a shellcheck SC2154 warning without
# needing a disable directive. It cannot be EXE_crane: the nixpkgs
# go-containerregistry package ships two binaries (crane, gcrane) and sets no
# meta.mainProgram, so lib.getExe has no single executable to pick -- name the
# one we want.
#
# crane rather than regctl: `crane registry serve` is a real in-memory registry
# server (contents are lost when the process exits, which is exactly the
# disposable lifecycle this wants -- nothing it serves is meant to outlive the
# loop session that started it), while regclient -- the tool this used to
# call -- ships no registry server at all (its three binaries are regctl,
# regsync and regbot; there is no `regctl registry serve`), so every cycle
# died on an unknown flag before the registry was ever listening.
: "${PKG_crane:=}" # runtime-dependency placeholder, substituted at build time
readonly CRANE="${PKG_crane}/bin/crane"

# The disposable registry's port is FIXED, not a flag. cluster-setup names the
# same 5000 in the containerd hosts.toml file it writes into the cluster's node
# after creation (nix/mono-flake/modules/roles/universal/kubernetes-admin.nix,
# where the mirror is unconditional), and the two live in different flakes with
# no shared constant, so this is a hand-synchronized pair. Port 5000 is the
# registry convention; nothing else about the number is load-bearing.
readonly REGISTRY_PORT=5000

# PID of the registry started BY THIS PROCESS, empty when none is running.
# Global (not a local of the function that starts it) so stop_registry can be
# reached from a trap, and so that "non-empty" means "this process owns it": a
# sync cycle reusing the loop session's registry leaves it empty and therefore
# never kills a registry it did not start.
REGISTRY_PID=""

show_help() {
  echo "Usage: $0 <operator-name> [OPTIONS]"
  echo ""
  echo "Watches \$PERSONAL_MONOREPO_LOCATION/kubernetes/operators/operators/<operator-name>"
  echo "(plus the shared nix/, flake.nix, and flake.lock) for changes. On any"
  echo "change, rebuilds that operator, delivers its image to a kind"
  echo "cluster, and helm-upgrades it into a dev namespace."
  echo "Uninstalls it when the loop exits."
  echo ""
  echo "Image delivery defaults to 'kind load image-archive', which only works"
  echo "for a kind cluster running on THIS machine. --registry-mode delivers"
  echo "over the network instead, so it also reaches a cluster created on"
  echo "another host by 'cluster-setup --remote', via a disposable in-memory"
  echo "registry served from this machine."
  echo ""
  echo "Every helm/kubectl call follows the ambient kubeconfig current-context"
  echo "(whatever 'kubectl config current-context' reports, so set it with"
  echo "'kubectl config use-context' -- or KUBECONFIG -- before starting this"
  echo "loop). There is deliberately no context flag: the loop talks to the"
  echo "cluster you are already pointed at."
  echo ""
  echo "The image is built for the architecture of the CLUSTER's node, not for"
  echo "this machine's: each cycle reads it from that same cluster"
  echo "('kubectl get nodes -o jsonpath={.items[0].status.nodeInfo.architecture}',"
  echo "amd64 or arm64) and builds <operator>-image-amd64 or -image-arm64"
  echo "accordingly, so an arm64 laptop can drive an x86_64 cluster. Both"
  echo "delivery modes do this; if the node architecture cannot be read, the"
  echo "cycle fails rather than build an image the node could not execute."
  echo ""
  echo "ARGUMENTS:"
  echo "  <operator-name>             Name of the operator to sync (required)"
  echo ""
  echo "OPTIONS:"
  echo "  --namespace <namespace>    Install the operator into this namespace instead of <operator>-dev"
  echo "  --cluster-name <name>      kind cluster name that 'kind load image-archive'"
  echo "                             addresses, used by the default (non-registry)"
  echo "                             delivery path only; it is NOT a kube context"
  echo "                             selector and is ignored by --registry-mode,"
  echo "                             whose target is the current-context"
  echo "                             (default: qa-cluster)"
  echo "  --registry-mode            push the image to a disposable LAN registry on"
  echo "                             this machine (fixed port 5000) instead of"
  echo "                             'kind load'; the registry runs for the whole"
  echo "                             loop session and is reused by every sync, so"
  echo "                             a pod restarting between syncs still finds"
  echo "                             it, and it stops (with its contents) when the"
  echo "                             loop exits. A standalone --sync run starts and"
  echo "                             stops its own registry per cycle. The"
  echo "                             cluster's node needs the plain-HTTP mirror"
  echo "                             'cluster-setup' now writes into every cluster"
  echo "                             it creates, so a cluster created before that"
  echo "                             default has to be recreated to gain it"
  echo "  --help, -h                 Show this help"
}

resolve_namespace() {
  local NAME=$1
  if [[ -n "$NAMESPACE_OVERRIDE" ]]; then
    echo "$NAMESPACE_OVERRIDE"
  else
    echo "${NAME}-dev"
  fi
}

# Candidate global IPv4 addresses of THIS machine, one per line, best guess
# first. Unprivileged and read-only: route(8)+ipconfig(8) (then ifconfig(8))
# on macOS, whose default-route interface is the segment the kind node dials,
# and iproute2 on Linux -- the same `ip -4 -o addr show scope global` form
# cluster-setup's probe uses.
list_caller_ipv4() {
  case "$(uname -s)" in
  Darwin)
    local iface
    iface="$(route -n get default 2>/dev/null | awk '$1 == "interface:" { print $2; exit }')"
    if [[ -n "$iface" ]]; then
      ipconfig getifaddr "$iface" 2>/dev/null || true
    fi
    # Every other configured interface, as a fallback: the default route is
    # not necessarily the segment the cluster is on (a VPN can be up, or the
    # machine can be on Wi-Fi while the cluster's host is on Ethernet).
    ifconfig 2>/dev/null | awk '/^[[:space:]]*inet / { print $2 }'
    ;;
  *)
    ip -4 -o addr show scope global 2>/dev/null | awk '{ print $4 }'
    ;;
  esac
}

# Same filtering rule cluster-setup applies: an IPv4 address that is loopback,
# link-local or unspecified reaches some machine's own stack, never the LAN, so
# it can never be the address a kind node pulls from.
is_unusable_registry_ip() {
  local candidate=$1
  printf '%s\n' "$candidate" | grep -Eq '^[0-9]{1,3}(\.[0-9]{1,3}){3}$' || return 0
  case "$candidate" in
  0.0.0.0 | 127.* | 169.254.*) return 0 ;;
  esac
  return 1
}

# This machine's LAN IPv4, i.e. the address the registry is served on and the
# cluster pulls from. Deliberately duplicates cluster-setup's mirror-address
# discovery (nix/mono-flake/modules/roles/universal/kubernetes-admin.nix):
# keep the probe shape and the fixed port in sync with that copy, because the
# containerd hosts.toml is written there from the same discovered address
# (after the cluster is created). If the two disagree, the push lands on an
# address the node never looks at.
discover_registry_ip() {
  local candidate
  while IFS= read -r candidate; do
    candidate="${candidate%%/*}" # `ip -o` prints 192.168.86.40/24
    is_unusable_registry_ip "$candidate" && continue
    printf '%s\n' "$candidate"
    return 0
  done < <(list_caller_ipv4)
  return 1
}

# discover_registry_ip() with the failure already reported, because no caller
# can do anything else useful without the address (the same two-line message
# used to be copy-pasted into each of them).
discover_registry_ip_or_fail() {
  local ip
  if ! ip="$(discover_registry_ip)"; then
    print_error "Could not discover this machine's LAN IPv4 address, which is what --registry-mode names the registry by"
    print_error "probed route(8)+ipconfig(8)+ifconfig(8) on macOS, 'ip -4 -o addr show scope global' on Linux; every candidate was loopback, link-local or absent"
    return 1
  fi
  printf '%s\n' "$ip"
}

# Stop the registry this process started, if one is running. Called on the
# success path, from the --sync EXIT trap, and from the loop's cleanup trap; an
# empty REGISTRY_PID makes it a no-op. That no-op is what keeps a sync cycle
# from ever killing the loop session's registry: that one was started by a
# different process (the watchexec parent), whose own trap is the only thing
# entitled to stop it. So the decision is always "did THIS process start it",
# never "is --registry-mode on".
stop_registry() {
  if [[ -n "$REGISTRY_PID" ]]; then
    kill "$REGISTRY_PID" 2>/dev/null || true
    wait "$REGISTRY_PID" 2>/dev/null || true
    REGISTRY_PID=""
  fi
}

# True when something accepts TCP connections on <host>:<REGISTRY_PORT>. Used
# for the squatter precheck, for readiness, and to find a registry that is
# already serving this cycle's address.
registry_port_open() {
  local host=$1
  (exec 3<>"/dev/tcp/${host}/${REGISTRY_PORT}") 2>/dev/null
}

# Start the disposable in-memory registry on <lan-ipv4>:<fixed port> and leave
# its PID in REGISTRY_PID. The CALLER owns the lifetime and therefore calls
# stop_registry when the registry's job is done: the watchexec parent starts one
# for the whole loop session (so a pod restart between syncs still finds it),
# while a standalone --sync starts (and stops) one per cycle.
start_registry() {
  local REGISTRY_IP=$1
  local REGISTRY_ADDR="${REGISTRY_IP}:${REGISTRY_PORT}"

  # The port is fixed, so a squatter has to be reported rather than worked
  # around. macOS's AirPlay Receiver is the notorious one, but any other local
  # registry will do it too.
  if registry_port_open 127.0.0.1; then
    print_error "TCP port ${REGISTRY_PORT} on this machine is already in use; --registry-mode needs it for the disposable registry"
    print_error "on macOS this is usually the AirPlay Receiver (System Settings > General > AirDrop & Handoff); alternatively another local registry is running"
    return 1
  fi

  # Bound to the discovered LAN address rather than 0.0.0.0: the registry is
  # unauthenticated by design (it is LAN-gated instead), so there is no reason
  # to answer on loopback or on a second NIC.
  print_debug "Serving a disposable registry on ${REGISTRY_ADDR}"
  "${CRANE}" registry serve --address "${REGISTRY_ADDR}" &
  REGISTRY_PID=$!

  # crane needs a moment to bind, and a push to a closed port fails outright.
  # A bare /dev/tcp connect is all the readiness signal a throwaway registry
  # needs, and it doubles as the "did it actually stay up" check: a crane
  # that died (bad flag, port taken between the probe above and the bind)
  # leaves the port closed until the loop gives up.
  local attempt=0
  while [[ $attempt -lt 50 ]]; do
    if registry_port_open "$REGISTRY_IP"; then
      break
    fi
    attempt=$((attempt + 1))
    sleep 0.1
  done
  if [[ $attempt -ge 50 ]]; then
    print_error "The disposable registry on ${REGISTRY_ADDR} was not accepting connections after 5s"
    return 1
  fi
}

# Default delivery: copy the image out of the Nix store into a docker-archive
# and load it into the local kind node's containerd. Only works when the
# cluster's node is on this machine -- the archive is fed to a local `kind`
# binary -- which is exactly the gap --registry-mode fills for remote clusters.
sync_operator_via_kind_load() {
  local OPERATOR_NAME=$1
  local IMAGE_PATH=$2
  local CHART_PATH=$3
  local NAMESPACE=$4

  local ARCHIVE="${STATE_DIR}/${OPERATOR_NAME}.tar"
  rm -f "$ARCHIVE"

  print_debug "Copying ${OPERATOR_NAME} image out of the Nix store"
  if ! nix run "${MONOREPO_ROOT}#skopeo-nix2container" -- --insecure-policy copy "nix:${IMAGE_PATH}" "docker-archive:${ARCHIVE}:${OPERATOR_NAME}:${DEV_TAG}"; then
    rm -f "$ARCHIVE"
    print_error "Image copy out of the Nix store failed for ${OPERATOR_NAME}"
    return 1
  fi

  print_debug "Loading ${OPERATOR_NAME} image into kind cluster ${CLUSTER_NAME}"
  if ! kind load image-archive "$ARCHIVE" --name "$CLUSTER_NAME"; then
    rm -f "$ARCHIVE"
    print_error "kind load image-archive failed for ${OPERATOR_NAME}"
    return 1
  fi
  rm -f "$ARCHIVE"

  print_debug "Installing ${OPERATOR_NAME} into namespace ${NAMESPACE}"
  # No --kube-context here, and none on the kubectl calls below: helm and
  # kubectl follow the ambient kubeconfig current-context, exactly as an
  # interactive user's commands would. Pinning them to ${CLUSTER_NAME} looked
  # safe but silently coupled two unrelated things -- the kube context
  # commands run against, and the kind cluster name 'kind load' above
  # addresses -- and it neither prevented a wrong-cluster deploy (helm obeyed
  # the pinned context, so a --cluster-name that did not match what the user
  # had selected deployed to the wrong place without complaint) nor followed
  # the cluster the user had actually chosen. So: do not re-derive which
  # cluster to talk to; read it the way every other kubectl/helm invocation
  # does.
  #
  # kind load stores loaded images under the docker.io/library/ prefix
  # regardless of how they were tagged locally, so the chart's default
  # image.repository (the bare chart name) won't resolve once the image is
  # inside the kind node. This is a dev-only workaround specific to this
  # loop; it has no bearing on how the chart is otherwise published/used.
  if ! helm upgrade --install "$OPERATOR_NAME" "$CHART_PATH" \
    --namespace "$NAMESPACE" \
    --create-namespace \
    --set-string image.repository="docker.io/library/${OPERATOR_NAME}" \
    --set-string image.tag="$DEV_TAG" \
    --set-string image.pullPolicy=Never; then
    print_error "helm upgrade --install failed for ${OPERATOR_NAME}"
    return 1
  fi

  # kind load overwrites the image content in containerd under the same
  # tag, but a running pod won't notice on its own; force it to pick up
  # the freshly loaded bits.
  if ! kubectl rollout restart "deployment/${OPERATOR_NAME}-controller-manager" --namespace "$NAMESPACE"; then
    print_error "kubectl rollout restart failed for ${OPERATOR_NAME}"
    return 1
  fi
  if ! kubectl rollout status "deployment/${OPERATOR_NAME}-controller-manager" --namespace "$NAMESPACE" --timeout=60s; then
    print_error "kubectl rollout status failed for ${OPERATOR_NAME}"
    return 1
  fi
}

# --registry-mode delivery: no archive file and no `kind load` at all. An
# in-memory registry is served from THIS machine (for the whole loop session in
# --registry-mode, once per cycle for a standalone --sync), the image is pushed
# to it over the LAN, and the cluster's own kubelet pulls it during the rollout
# -- the only delivery path that also works when the kind node lives on another
# host (`cluster-setup --remote`).
sync_operator_via_registry() {
  local OPERATOR_NAME=$1
  local IMAGE_PATH=$2
  local CHART_PATH=$3
  local NAMESPACE=$4

  local REGISTRY_IP
  if ! REGISTRY_IP="$(discover_registry_ip_or_fail)"; then
    return 1
  fi
  local REGISTRY_ADDR="${REGISTRY_IP}:${REGISTRY_PORT}"

  # Who owns the registry this cycle? A --registry-mode loop starts ONE
  # registry for the whole session before watchexec (see the bottom of this
  # file), so a cycle normally finds it already listening here and must simply
  # reuse it -- starting a second crane would collide on the fixed port, and
  # stopping it at the end of the cycle would recreate exactly the dead window
  # (a pod restarting between syncs gets ErrImagePull) that the session
  # lifetime removes. A standalone --sync has no parent, finds the port closed
  # and starts its own, which it then stops below. The loopback probe separates
  # the session registry (bound to the LAN address only) from a squatter on the
  # fixed port such as AirPlay (bound to every interface): it fails for the
  # former, so the latter still reaches start_registry's precheck and its
  # diagnostic.
  local started_registry=false
  if registry_port_open "$REGISTRY_IP" && ! registry_port_open 127.0.0.1; then
    print_debug "Reusing the loop session's registry on ${REGISTRY_ADDR}"
  else
    if ! start_registry "$REGISTRY_IP"; then
      return 1
    fi
    started_registry=true
  fi

  print_debug "Pushing ${OPERATOR_NAME} to ${REGISTRY_ADDR}"
  # `docker://` straight to the registry: no intermediate docker-archive, and
  # --dest-tls-verify=false is what lets skopeo speak plain HTTP to it (the
  # node-side hosts.toml cluster-setup writes does the same on the pull side).
  if ! nix run "${MONOREPO_ROOT}#skopeo-nix2container" -- --insecure-policy copy "nix:${IMAGE_PATH}" "docker://${REGISTRY_ADDR}/${OPERATOR_NAME}:${DEV_TAG}" --dest-tls-verify=false; then
    print_error "Image push to ${REGISTRY_ADDR} failed for ${OPERATOR_NAME}"
    return 1
  fi

  print_debug "Installing ${OPERATOR_NAME} into namespace ${NAMESPACE}"
  # No --kube-context: same reasoning as the kind-load path (see the comment
  # there) -- the ambient current-context is the target. In this mode
  # ${CLUSTER_NAME} is not involved at all: there is no kind load to address,
  # so the cluster identity is purely "whatever context you are on".
  # No docker.io/library/ prefix here: the image really does live at
  # <lan-ip>:5000/<name>, and that is the reference the node pulls. pullPolicy
  # is Always because every cycle re-pushes the same tag with different
  # content, so a node must never trust a cached copy.
  if ! helm upgrade --install "$OPERATOR_NAME" "$CHART_PATH" \
    --namespace "$NAMESPACE" \
    --create-namespace \
    --set-string image.repository="${REGISTRY_ADDR}/${OPERATOR_NAME}" \
    --set-string image.tag="$DEV_TAG" \
    --set-string image.pullPolicy=Always; then
    print_error "helm upgrade --install failed for ${OPERATOR_NAME}"
    return 1
  fi

  # This rollout is where delivery is actually validated: nothing has pulled
  # the image yet, so a Deployment that reaches Ready proves the node reached
  # the registry with the hosts.toml mirror file in effect.
  if ! kubectl rollout restart "deployment/${OPERATOR_NAME}-controller-manager" --namespace "$NAMESPACE"; then
    print_error "kubectl rollout restart failed for ${OPERATOR_NAME}"
    return 1
  fi
  if ! kubectl rollout status "deployment/${OPERATOR_NAME}-controller-manager" --namespace "$NAMESPACE" --timeout=60s; then
    print_error "kubectl rollout status failed for ${OPERATOR_NAME}"
    print_warning "an ImagePullBackOff here usually means the node of context ${CUR_CTX} has no plain-HTTP mirror for ${REGISTRY_ADDR}: cluster-setup writes it as a containerd hosts.toml file (/etc/containerd/certs.d/${REGISTRY_ADDR}/hosts.toml) right after creating the cluster, so a cluster created before that became cluster-setup's default, or one whose mirror names a different LAN IP, has none -- recreate the cluster with cluster-setup (cluster-teardown first) to gain it"
    print_warning "otherwise check that ${REGISTRY_ADDR} is reachable from the cluster's node (inbound TCP ${REGISTRY_PORT} allowed by this machine's firewall) and that this machine's LAN IP has not changed since cluster-setup wrote the mirror"
    return 1
  fi

  # The registry has done its job for THIS cycle the moment the rollout is
  # Ready -- but only a registry this cycle started is this cycle's to stop. A
  # session registry belongs to the loop parent, which kills it when the loop
  # exits (see cleanup); a cycle that stopped it would leave the port dead
  # between syncs, which is the failure this lifetime change exists to remove.
  if [[ "$started_registry" == true ]]; then
    stop_registry
  fi
}

sync_operator() {
  local OPERATOR_NAME=$1

  # The nix SYSTEM to evaluate packages in: this machine's own platform. The
  # flake exposes its package set for every system it supports, so this only
  # has to name the host, not the target -- the target node's architecture is
  # a separate question, answered from the cluster itself below. All four
  # mappings match systems the operators flake actually exposes; a darwin host
  # resolves natively because the image is cross-compiled by the Go toolchain,
  # not by a Linux builder.
  local ARCH
  ARCH="$(uname -m)"
  local OS
  OS="$(uname -s)"

  local SYSTEM
  case "${OS}/${ARCH}" in
  Linux/x86_64) SYSTEM="x86_64-linux" ;;
  Linux/*) SYSTEM="aarch64-linux" ;;
  Darwin/arm64) SYSTEM="aarch64-darwin" ;;
  Darwin/*) SYSTEM="x86_64-darwin" ;;
  *)
    print_error "Unsupported host platform '${OS} ${ARCH}': the operators flake exposes x86_64-linux, aarch64-linux, x86_64-darwin and aarch64-darwin only"
    return 1
    ;;
  esac

  # The image has to match the architecture of the NODE that will run it, not
  # the architecture of this machine: an aarch64 laptop talking to an x86_64
  # node (which is exactly how the 'exec /nix/store/.../bin/cmd: no such file
  # or directory' failure looked) would otherwise push an image the node can
  # pull but never execute. So ask the cluster -- the ambient current-context
  # target, like every other kubectl call here -- and pick the matching image
  # package. Guessing from `uname -m` is what got this wrong.
  local NODE_ARCH
  if ! NODE_ARCH="$(kubectl get nodes -o jsonpath='{.items[0].status.nodeInfo.architecture}')"; then
    print_error "Could not read the architecture of the cluster's nodes (kubectl get nodes -o jsonpath={.items[0].status.nodeInfo.architecture} failed); the image has to match the node, so there is nothing safe to build"
    return 1
  fi

  local IMAGE_SUFFIX
  case "$NODE_ARCH" in
  amd64) IMAGE_SUFFIX="-amd64" ;;
  arm64) IMAGE_SUFFIX="-arm64" ;;
  "")
    print_error "Could not determine the architecture of the cluster's nodes ('kubectl get nodes -o jsonpath={.items[0].status.nodeInfo.architecture}' returned nothing); the image has to match the node, so there is nothing safe to build"
    return 1
    ;;
  *)
    print_error "Cluster node architecture '${NODE_ARCH}' has no matching operator image (expected amd64 or arm64)"
    return 1
    ;;
  esac

  print_debug "Host platform ${SYSTEM}; target node architecture ${NODE_ARCH} (${OPERATOR_NAME}-image${IMAGE_SUFFIX})"

  local IMAGE_PATH
  if ! IMAGE_PATH=$(nix build "${PERSONAL_MONOREPO_LOCATION}/kubernetes/operators#packages.${SYSTEM}.${OPERATOR_NAME}-image${IMAGE_SUFFIX}" --no-link --print-out-paths); then
    print_error "Image build failed for ${OPERATOR_NAME}"
    return 1
  fi

  local CHART_PATH
  if ! CHART_PATH=$(nix build "${PERSONAL_MONOREPO_LOCATION}/kubernetes/operators#packages.${SYSTEM}.${OPERATOR_NAME}-chart" --no-link --print-out-paths); then
    print_error "Chart build failed for ${OPERATOR_NAME}"
    return 1
  fi

  local IMAGE_STATE_FILE="${STATE_DIR}/${OPERATOR_NAME}.image"
  local CHART_STATE_FILE="${STATE_DIR}/${OPERATOR_NAME}.chart"
  local PREVIOUS_IMAGE_PATH
  PREVIOUS_IMAGE_PATH=$(cat "$IMAGE_STATE_FILE" 2>/dev/null || echo "")
  local PREVIOUS_CHART_PATH
  PREVIOUS_CHART_PATH=$(cat "$CHART_STATE_FILE" 2>/dev/null || echo "")

  # nix build returns the same store path when nothing relevant changed, so
  # this only redeploys the operator when it's actually affected by the edit.
  # The image attribute is architecture-specific, so switching the target
  # node's architecture changes IMAGE_PATH (the chart itself is
  # architecture-independent and stays put); the AND below still notices a
  # new image on its own, and the state-file keys stay per operator.
  if [[ "$IMAGE_PATH" == "$PREVIOUS_IMAGE_PATH" && "$CHART_PATH" == "$PREVIOUS_CHART_PATH" ]]; then
    print_debug "${OPERATOR_NAME} unchanged"
    return 0
  fi

  local NAMESPACE
  NAMESPACE=$(resolve_namespace "$OPERATOR_NAME")

  if [[ "$REGISTRY_MODE" == true ]]; then
    sync_operator_via_registry "$OPERATOR_NAME" "$IMAGE_PATH" "$CHART_PATH" "$NAMESPACE" || return 1
  else
    sync_operator_via_kind_load "$OPERATOR_NAME" "$IMAGE_PATH" "$CHART_PATH" "$NAMESPACE" || return 1
  fi

  printf '%s' "$IMAGE_PATH" >"$IMAGE_STATE_FILE"
  printf '%s' "$CHART_PATH" >"$CHART_STATE_FILE"

  print_status "${OPERATOR_NAME} deployed to namespace ${NAMESPACE}"
}

cleanup() {
  local NAMESPACE
  NAMESPACE=$(resolve_namespace "$OPERATOR_NAME")
  # A --registry-mode session registry is loop state, not cycle state: it has to
  # die with the loop so nothing is left listening on the fixed port once this
  # process is gone (its in-memory contents vanish with it, which is the
  # zero-footprint guarantee). No-op when --registry-mode was not used.
  stop_registry
  # Ambient context, like every other helm call: whatever you are pointed at
  # is what the loop installed into, so it is what it uninstalls from.
  helm uninstall "$OPERATOR_NAME" --namespace "$NAMESPACE" >/dev/null 2>&1 || true
  rm -rf "$STATE_DIR"
  print_status "Dev loop stopped, ${OPERATOR_NAME} release uninstalled"
}

NAMESPACE_OVERRIDE=""
CLUSTER_NAME="qa-cluster"
SYNC_MODE=false
REGISTRY_MODE=false
STATE_DIR=""
OPERATOR_NAME=""

while [[ $# -gt 0 ]]; do
  case "$1" in
  --namespace)
    NAMESPACE_OVERRIDE=$2
    shift 2
    ;;
  --cluster-name)
    CLUSTER_NAME=$2
    shift 2
    ;;
  --state-dir)
    STATE_DIR=$2
    shift 2
    ;;
  --sync)
    SYNC_MODE=true
    shift
    ;;
  --registry-mode)
    REGISTRY_MODE=true
    shift
    ;;
  --help | -h)
    show_help
    exit 0
    ;;
  --*)
    print_error "Unknown option: $1"
    exit 1
    ;;
  *)
    if [[ -n "$OPERATOR_NAME" ]]; then
      print_error "Unexpected argument: $1 (operator-name already set to '${OPERATOR_NAME}')"
      exit 1
    fi
    OPERATOR_NAME=$1
    shift
    ;;
  esac
done

if [[ -z "$OPERATOR_NAME" ]]; then
  print_error "operator-name is required"
  show_help
  exit 1
fi

# Display-only: the context helm/kubectl will actually talk to, resolved the
# same way they resolve it (KUBECONFIG, then the config merge). Read once here
# purely so messages can name the real cluster; it is never passed to a
# command. A machine with no usable kubeconfig still runs the loop -- the
# commands themselves report the problem -- so the fallback is a plain string.
CUR_CTX="$(kubectl config current-context 2>/dev/null || true)"
if [[ -z "$CUR_CTX" ]]; then
  CUR_CTX="(no current-context)"
fi

readonly NAMESPACE_OVERRIDE
readonly CLUSTER_NAME
readonly CUR_CTX
readonly SYNC_MODE
readonly REGISTRY_MODE

if [[ -z "${PERSONAL_MONOREPO_LOCATION:-}" ]]; then
  print_error "PERSONAL_MONOREPO_LOCATION is not set"
  exit 1
fi

readonly MONOREPO_ROOT="${PERSONAL_MONOREPO_LOCATION}/kubernetes/operators"
readonly OPERATORS_DIR="${MONOREPO_ROOT}/operators"
readonly OPERATOR_DIR="${OPERATORS_DIR}/${OPERATOR_NAME}"
readonly NIX_DIR="${MONOREPO_ROOT}/nix"
readonly FLAKE_FILE="${MONOREPO_ROOT}/flake.nix"
readonly FLAKE_LOCK="${MONOREPO_ROOT}/flake.lock"
readonly DEV_TAG="dev"

if [[ ! -f "${OPERATOR_DIR}/go.mod" ]]; then
  print_error "No operator named '${OPERATOR_NAME}' found at ${OPERATOR_DIR}"
  exit 1
fi

if [[ "$SYNC_MODE" == true ]]; then
  readonly STATE_DIR
  # One-shot cycle spawned by watchexec: a registry this process started must not
  # outlive it, no matter which path this process returns through. This is safe
  # by construction -- REGISTRY_PID is only ever set by start_registry in THIS
  # process, so a registry the loop parent started (the session registry the
  # cycle reuses) is never this trap's to kill.
  trap stop_registry EXIT INT TERM
  sync_operator "$OPERATOR_NAME" || print_warning "Skipping ${OPERATOR_NAME} this cycle"
  exit 0
fi

if [[ -z "$STATE_DIR" ]]; then
  STATE_DIR=$(mktemp -d)
fi
readonly STATE_DIR

trap cleanup EXIT INT TERM

NAMESPACE=$(resolve_namespace "$OPERATOR_NAME")

print_debug "Watching ${OPERATOR_DIR} for changes"

# --registry-mode keeps ONE registry for the whole loop session, started here in
# the watching process and stopped by cleanup (see its trap) when the loop
# exits. Per-cycle registries used to be the rule, which left the fixed port
# dead between syncs and made a pod restarting in that window fail with
# ErrImagePull until the next edit triggered a sync. Session lifetime keeps the
# zero-footprint guarantee (nothing listening once the loop is gone; the
# in-memory contents vanish with the process) while removing that window. The
# registry is started before watchexec so no cycle can ever race it, and the
# sync cycles then find it already listening and reuse it (see
# sync_operator_via_registry).
if [[ "$REGISTRY_MODE" == true ]]; then
  SESSION_REGISTRY_IP="$(discover_registry_ip_or_fail)" || exit 1
  start_registry "$SESSION_REGISTRY_IP" || exit 1
  print_status "Serving the disposable registry on ${SESSION_REGISTRY_IP}:${REGISTRY_PORT} for this loop session; it is reused by every sync and stops when the loop exits"
fi

# --registry-mode is a valueless flag, so it is threaded through as an array
# member rather than appended to a string that would then be word-split.
SYNC_ARGS=("$0" "$OPERATOR_NAME" --sync --state-dir "$STATE_DIR" --namespace "$NAMESPACE" --cluster-name "$CLUSTER_NAME")
if [[ "$REGISTRY_MODE" == true ]]; then
  SYNC_ARGS+=(--registry-mode)
fi

watchexec \
  --watch "$OPERATOR_DIR" \
  --watch "$NIX_DIR" \
  --watch "$FLAKE_FILE" \
  --watch "$FLAKE_LOCK" \
  -- "${SYNC_ARGS[@]}"
