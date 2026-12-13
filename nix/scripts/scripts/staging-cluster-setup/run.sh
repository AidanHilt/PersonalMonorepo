#!/bin/bash

#include printing-and-output
#include args-and-help
#include env-checks

set -euo pipefail

# Brings up the single-node RKE2 server that carries the staging cluster on the
# host running nix/mono-flake/modules/roles/nixos/server/staging-rke2.nix. All
# the root work happens through that module's helper (/etc/<name>, one
# passwordless sudo rule); this script only drives it over SSH and waits for a
# usable cluster, so nothing here needs a privileged local account.
#
# It is the counterpart of `cluster-setup` (kind) and deliberately separate
# from it: a kind cluster cannot run Longhorn's V1 engine at all (see the
# module's header), so the two are not interchangeable.

# The .lan name is what the module's tlsSan option puts on the API server's
# certificate, so kubeconfigs built from it validate without an override.
# Overriding --target with an address is fine too: the module always adds
# machine-config.networking.address to the SANs.
readonly DEFAULT_TARGET="aidan@big-boi-desktop.lan"
# The helper's path is fixed by the module; it is the command the host's sudo
# rule names, so it has to match exactly.
readonly HELPER_PATH="/etc/staging-rke2-helper"
# sudo's NixOS wrapper, named absolutely: this is the only privileged binary
# the script needs, and it must be the one the sudoers rule applies to.
readonly SUDO_PATH="/run/wrappers/bin/sudo"
readonly CLUSTER_NAME="staging-cluster"
# A cold RKE2 server spends its first start pulling images and converging
# etcd, so the wait is generous -- a too-short wait turns a healthy cluster
# into a confusing failure. 60 x 5s = 5 minutes.
readonly READY_ATTEMPTS=60
readonly READY_SECONDS=5
# ConnectTimeout bounds a host that is not answering at all instead of hanging
# the wait loop. No BatchMode on purpose: this runs from a human's shell, and
# password-based ssh auth should keep working (unlike a scheduled job).
readonly SSH_OPTS=(-o ConnectTimeout=10)

TARGET="$DEFAULT_TARGET"

args_description "Start the staging cluster (single-node RKE2 on big-boi-desktop, see nix/mono-flake's staging-rke2 module) and wait for its node to report Ready. Every root operation happens through the host's staging-rke2-helper, so nothing privileged runs here."
args_example "$(basename "$0")"
args_example "$(basename "$0") --target aidan@192.168.86.40"
args_value "-t" "--target" TARGET "SSH-TARGET" "user@host of the NixOS machine that carries the cluster (default: $DEFAULT_TARGET)"

args_parse "$@" || {
  rc=$?
  exit "$(args_rc "$rc")"
}

require_monorepo

# ssh joins its remaining arguments and hands the result to the remote user's
# shell, so the helper receives exactly the arguments this machine passed.
helper_ssh() {
  # shellcheck disable=SC2029
  ssh "${SSH_OPTS[@]}" "$TARGET" "$SUDO_PATH" "$HELPER_PATH" "$@"
}

# Refuse to start if the host cannot be reached, has not been rebuilt with the
# module enabled, or does not grant the helper passwordlessly. All three fail
# immediately rather than somewhere in the middle of the wait loop, where the
# cause is much harder to read.
check_target() {
  if ! ssh "${SSH_OPTS[@]}" "$TARGET" true; then
    print_error "cannot run a command over ssh on $TARGET"
    print_error "check that the host is up, that the name resolves, and that ssh to it works from this machine"
    return 1
  fi

  if ! ssh "${SSH_OPTS[@]}" "$TARGET" test -x "$HELPER_PATH"; then
    print_error "$HELPER_PATH is not installed on $TARGET"
    print_error "the cluster is a NixOS module: set kubernetesAdmin.stagingRke2.enable = true in that host's configuration.nix, rebuild the host, then re-run this"
    return 1
  fi

  # -n makes a missing passwordless rule fail here instead of prompting for a
  # password in the middle of the start below (and hanging a piped run).
  if ! ssh "${SSH_OPTS[@]}" "$TARGET" "$SUDO_PATH" -n "$HELPER_PATH" help >/dev/null; then
    print_error "sudo on $TARGET does not permit running $HELPER_PATH without a password"
    print_error "the module's sudo rule covers this path only; re-check it with: ssh $TARGET sudo -l"
    return 1
  fi
}

# One node, one STATUS column: Ready is the whole readiness question, and the
# kubectl subcommand is the only accessor that can be trusted here -- the admin
# kubeconfig is root-only by design (--write-kubeconfig-mode=0640).
node_is_ready() {
  local status

  if ! status="$(helper_ssh kubectl get nodes --no-headers 2>/dev/null)"; then
    return 1
  fi

  # Match the STATUS field, not a substring: the first line can legitimately
  # read "big-boi-desktop NotReady ..." and a grep would call that ready.
  printf '%s\n' "$status" | awk '$2 == "Ready" { found = 1 } END { exit(found ? 0 : 1) }'
}

wait_for_node_ready() {
  local attempt

  for ((attempt = 1; attempt <= READY_ATTEMPTS; attempt += 1)); do
    if node_is_ready; then
      print_status "node reports Ready after roughly $(((attempt - 1) * READY_SECONDS))s"
      return 0
    fi
    print_debug "node is not Ready yet (attempt $attempt/$READY_ATTEMPTS)"
    sleep "$READY_SECONDS"
  done

  return 1
}

print_summary() {
  local host="$TARGET"
  host="${host#*@}"
  local values_dir="$PERSONAL_MONOREPO_LOCATION/kubernetes/argocd/configuration-data/$CLUSTER_NAME"

  echo ""
  print_status "staging cluster is up on $TARGET"
  echo ""
  echo "  API server:   https://${host}:6443"
  echo "  kubeconfig:   root-only, at /etc/rancher/rke2/rke2.yaml on the host"
  echo "                (read it through the helper: ssh $TARGET $SUDO_PATH -n $HELPER_PATH kubectl get nodes)"
  echo "  ArgoCD:       bootstrapping now -- RKE2's Helm controller applies"
  echo "                /var/lib/rancher/rke2/server/manifests/argocd-helm.yaml, then"
  echo "                ArgoCD syncs the master-stack Application from $values_dir"
  echo "  Longhorn:     installs from that same Application with the single-node values in"
  echo "                $values_dir/longhorn.yaml; its data directory is /var/lib/longhorn"
  echo ""
  echo "  The cluster is ephemeral by design: staging-cluster-teardown deletes"
  echo "  /var/lib/rancher/rke2 and /var/lib/longhorn, so every PVC's data goes with it."
  echo ""

  if [[ ! -d "$values_dir" ]]; then
    print_warning "$values_dir does not exist"
    print_warning "the master-stack Application will sync with no values for $CLUSTER_NAME; check that the module's clusterName option and the values directory agree"
  fi
}

print_status "starting the staging cluster on $TARGET"
if ! check_target; then
  exit 1
fi

if ! helper_ssh start; then
  print_error "the helper could not start the RKE2 server on $TARGET"
  print_error "read the server's log there with: ssh -t $TARGET sudo journalctl -u rke2-server -n 100"
  exit 1
fi

print_status "waiting for the node to report Ready (up to $((READY_ATTEMPTS * READY_SECONDS))s)"
if ! wait_for_node_ready; then
  print_error "the node did not report Ready within $((READY_ATTEMPTS * READY_SECONDS))s"
  print_error "the server is still starting, or it failed; check it with: ssh -t $TARGET sudo journalctl -u rke2-server -n 100"
  exit 1
fi

print_summary
