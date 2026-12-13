#!/bin/bash

#include printing-and-output
#include args-and-help
#include env-checks

set -euo pipefail

# Tears down the single-node RKE2 cluster that nix/mono-flake's staging-rke2
# module carries on the target host, and deletes its data. All the root work
# happens through that module's helper (/etc/<name>, one passwordless sudo
# rule); this script only drives it over SSH.
#
# THIS IS DESTRUCTIVE BY DESIGN. The staging cluster is ephemeral: teardown
# deletes /var/lib/rancher/rke2 and /var/lib/longhorn, so every Longhorn volume
# and every PVC's data on the cluster goes with it. Only things declared in
# kubernetes/argocd/configuration-data/<cluster>/ come back on the next
# staging-cluster-setup -- anything stored in a PVC does not.

# Same defaults as staging-cluster-setup; see the notes there.
readonly DEFAULT_TARGET="aidan@big-boi-desktop.lan"
readonly HELPER_PATH="/etc/staging-rke2-helper"
readonly SUDO_PATH="/run/wrappers/bin/sudo"
readonly CLUSTER_NAME="staging-cluster"
readonly SSH_OPTS=(-o ConnectTimeout=10)

TARGET="$DEFAULT_TARGET"

args_description "Stop and tear down the staging cluster (single-node RKE2 on big-boi-desktop), deleting its data directories: every Longhorn volume and every PVC's data on it is lost. Every root operation happens through the host's staging-rke2-helper, so nothing privileged runs here."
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

# Both halves below need the host reachable and the helper installed, so fail
# with the actual reason instead of "command not found" from an ssh.
check_target() {
  if ! ssh "${SSH_OPTS[@]}" "$TARGET" true; then
    print_error "cannot run a command over ssh on $TARGET"
    print_error "check that the host is up, that the name resolves, and that ssh to it works from this machine"
    return 1
  fi

  # Existence only, deliberately not executability: the module installs the
  # helper as an environment.etc file with mode 0750 root:root, so this
  # unprivileged SSH user sees no permission bits on it and a `test -x` here
  # would fail even on a correctly rebuilt host. Presence is still stat-visible
  # to any user (stat needs +x on /etc, nothing on the file itself), so that is
  # the question this check can answer. Executability through the only
  # sanctioned caller is proven by the sudo -n check below, which is the gate
  # that matters anyway.
  if ! ssh "${SSH_OPTS[@]}" "$TARGET" test -e "$HELPER_PATH"; then
    print_error "$HELPER_PATH is not installed on $TARGET, so this cannot stop anything"
    print_error "the cluster's data directories may still be there: re-enable kubernetesAdmin.stagingRke2 on that host, rebuild it, then re-run this -- or delete /var/lib/rancher/rke2 and /var/lib/longhorn there by hand"
    print_error "if that host has already been rebuilt, the rebuild may not have finished yet or the helper's mode changed"
    return 1
  fi

  if ! ssh "${SSH_OPTS[@]}" "$TARGET" "$SUDO_PATH" -n "$HELPER_PATH" help >/dev/null; then
    print_error "sudo on $TARGET does not permit running $HELPER_PATH without a password"
    print_error "the module's sudo rule covers this path only; re-check it with: ssh $TARGET sudo -l"
    return 1
  fi
}

print_summary() {
  local values_dir="$PERSONAL_MONOREPO_LOCATION/kubernetes/argocd/configuration-data/$CLUSTER_NAME"

  echo ""
  print_status "staging cluster torn down on $TARGET"
  echo ""
  echo "  Deleted on the host: /var/lib/rancher/rke2 (etcd data, manifests, kubeconfig)"
  echo "                       /var/lib/longhorn    (every Longhorn replica and volume)"
  echo ""
  echo "  Gone with them: every PVC's data on $CLUSTER_NAME. This was intentional --"
  echo "  the cluster is treated as ephemeral, so nothing recovers that data."
  echo ""
  echo "  Comes back on the next staging-cluster-setup: the RKE2 server itself, ArgoCD"
  echo "  (bootstrapped from the manifests the module writes) and everything the"
  echo "  master-stack Application declares in"
  echo "  $values_dir"
  echo ""
}

print_warning "tearing down $CLUSTER_NAME on $TARGET destroys all of its PVC data (every Longhorn volume)"
if ! check_target; then
  exit 1
fi

# Stop first, so a failure to stop shows up on its own line instead of being
# buried in the teardown output (teardown stops the server itself, so this is
# safe to repeat).
if ! helper_ssh stop; then
  print_error "the helper could not stop the RKE2 server on $TARGET"
  print_error "nothing was deleted; check it with: ssh -t $TARGET sudo journalctl -u rke2-server -n 100"
  exit 1
fi

if ! helper_ssh teardown; then
  print_error "the helper could not finish the teardown on $TARGET"
  print_error "the server is stopped, but the data directories may be partially deleted; re-run this once the cause is fixed"
  exit 1
fi

print_summary
