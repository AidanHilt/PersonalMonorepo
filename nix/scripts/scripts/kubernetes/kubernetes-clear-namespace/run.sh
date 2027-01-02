#!/bin/bash

set -euo pipefail

#include printing-and-output
#include args-and-help

: "${EXE_kubectl:=}" # runtime-dependency placeholder, substituted at build time
# KUBERNETES_CLEAR_NAMESPACE_KUBECTL redirects every call at a stub for test.sh.
readonly KUBECTL="${KUBERNETES_CLEAR_NAMESPACE_KUBECTL:-${EXE_kubectl}}"

NAMESPACE=""

args_description "Delete every deletable namespaced resource in a Kubernetes namespace, on the kubectl context that is current when the run starts. DESTRUCTIVE and irreversible: the namespace's workloads, Services, PersistentVolumeClaims and the data behind them, Secrets and ConfigMaps are all deleted, while the namespace object itself is kept. The context and the namespace are printed and have to be confirmed interactively before anything is deleted, every API call pins that context, and the run fails closed -- with nothing deleted -- on an absent context, a refused or unreadable confirmation, a namespace that cannot be read, or a resource discovery that fails."
args_example "$(basename "$0") my-namespace"
args_positional "NAMESPACE" NAMESPACE "Namespace whose resources are deleted. The namespace object itself is kept" required

args_parse "$@" || {
  rc=$?
  exit "$(args_rc "$rc")"
}

if ! CONTEXT="$("$KUBECTL" config current-context)"; then
  print_error "kubectl could not report a current context; nothing was deleted"
  exit 1
fi
if [[ -z "$CONTEXT" ]]; then
  print_error "kubectl reports an empty current context; nothing was deleted"
  exit 1
fi

print_status "Context: $CONTEXT"
print_status "Namespace: $NAMESPACE"
print_warning "Every deletable resource in '$NAMESPACE' is deleted from context '$CONTEXT'; the namespace itself is kept"

if ! read -rp "Delete every deletable resource in '$NAMESPACE' on context '$CONTEXT'? (y/N) " response; then
  print_error "No confirmation could be read; nothing was deleted"
  exit 1
fi

case "$response" in
[yY] | [yY][eE][sS]) ;;
*)
  print_warning "Refused; nothing was deleted"
  exit 1
  ;;
esac

if ! "$KUBECTL" get namespace "$NAMESPACE" --context "$CONTEXT" --output=name >/dev/null; then
  print_error "Namespace '$NAMESPACE' cannot be read on context '$CONTEXT'; nothing was deleted"
  exit 1
fi

if ! RESOURCE_TYPES="$("$KUBECTL" api-resources --verbs=delete --namespaced=true --context "$CONTEXT" --output=name | sort)"; then
  print_error "Resource discovery failed on context '$CONTEXT'; nothing was deleted"
  exit 1
fi

failed_deletions=()
while IFS= read -r resource_type; do
  [[ -n "$resource_type" ]] || continue
  print_status "Deleting all $resource_type in namespace $NAMESPACE"
  if ! "$KUBECTL" delete --all "$resource_type" --namespace "$NAMESPACE" --context "$CONTEXT"; then
    failed_deletions+=("$resource_type")
    print_error "Deleting $resource_type in namespace $NAMESPACE failed"
  fi
done <<<"$RESOURCE_TYPES"

if [[ "${#failed_deletions[@]}" -gt 0 ]]; then
  print_error "Deletion failed for: ${failed_deletions[*]}"
  exit 1
fi

print_status "Cleared namespace $NAMESPACE on context $CONTEXT"
