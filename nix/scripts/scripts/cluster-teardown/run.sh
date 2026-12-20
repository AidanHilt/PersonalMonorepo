#!/bin/bash

#include printing-and-output
#include args-and-help

set -euo pipefail

# Deletes the LOCAL kind dev cluster cluster-setup created, and the kubeconfig
# entries it left in ~/.kube/config.
#
# Lived in nix/mono-flake's kubernetes-admin module as an embedded bash heredoc
# until it moved here (the module still installs this command, from this flake,
# so the invocation stays `cluster-teardown` on PATH). Only local mode survives
# the move: the staging cluster is RKE2 on big-boi-desktop now (nix/mono-flake's
# staging-rke2 module, stopped and deleted by nix/scripts'
# staging-cluster-teardown), so the old `--remote <ssh-target>` flow is gone --
# with it the ssh'd `kind delete cluster` and the LoadBalancer intent-file
# removal (nothing writes those intent files any more).
#
# The cluster name deliberately defaults to "qa-cluster", matching
# cluster-setup; `--cluster-name <name>` overrides it.
CLUSTER_NAME="qa-cluster"

args_description "Delete the local kind cluster (default qa-cluster) created by cluster-setup, then strip its cluster/user/context entries from ~/.kube/config. Local mode only: the staging cluster is RKE2, stopped and deleted with staging-cluster-teardown."
args_example "$(basename "$0")"
args_example "$(basename "$0") --cluster-name other-cluster"
args_value "" "--cluster-name" CLUSTER_NAME "NAME" "kind cluster name, which is also the bare kubeconfig context (default: qa-cluster)"

args_parse "$@" || {
  rc=$?
  exit "$(args_rc "$rc")"
}

# A non-zero delete most often just means the cluster was already gone. Warn
# instead of aborting so the local kubeconfig cleanup below still runs.
if ! kind delete cluster --name "$CLUSTER_NAME"; then
  print_warning "'kind delete cluster' exited non-zero (already gone?); cleaning up local kubeconfig entries anyway."
fi

# `kind delete cluster` removes kind's own kind-<name> entries, but NOT the bare
# <name> ones our prefix-stripping convention renamed them to, so clear both
# forms here; a caller that has not re-run cluster-setup since that convention
# landed can still carry the kind-<name> ones locally. A missing entry is not an
# error, and neither is a missing ~/.kube/config.
KUBEDIR="$HOME/.kube"
if [[ -f "$KUBEDIR/config" ]]; then
  for kubeconfig_name in "$CLUSTER_NAME" "kind-$CLUSTER_NAME"; do
    kubectl --kubeconfig "$KUBEDIR/config" config delete-cluster "$kubeconfig_name" >/dev/null 2>&1 || true
    kubectl --kubeconfig "$KUBEDIR/config" config delete-context "$kubeconfig_name" >/dev/null 2>&1 || true
    kubectl --kubeconfig "$KUBEDIR/config" config delete-user "$kubeconfig_name" >/dev/null 2>&1 || true
  done
fi

# The pi-sandbox kubeconfigs ($PI_SANDBOX__KUBECONFIG_DIR,
# ~/.config/pi-sandbox/kubeconfigs: one kubeconfig-<context>.yaml per cluster
# plus the merged agent-kubeconfig.yaml) are deliberately left alone:
# gen-kubeconfig owns that directory and every cluster-setup run rewrites this
# cluster's file, so re-run cluster-setup to regenerate it.
print_status "removed kind cluster $CLUSTER_NAME and its local kubeconfig entries; the pi-sandbox kubeconfig was left untouched (re-run cluster-setup to regenerate it)."
