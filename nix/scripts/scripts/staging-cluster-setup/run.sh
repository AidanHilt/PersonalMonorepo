#!/bin/bash

#include printing-and-output
#include args-and-help
#include env-checks

set -euo pipefail

# EXE_git is a flake runtime-dependency placeholder (see
# nix/scripts/IMPLEMENTERS.md's "Runtime dependencies" section) substituted at
# build time. The declaration below avoids a shellcheck SC2154 warning without
# needing a disable directive.
: "${EXE_git:=}" # runtime-dependency placeholder, substituted at build time
readonly GIT="${EXE_git}"

# Brings up the single-node RKE2 server that carries the staging cluster on the
# host running nix/mono-flake/modules/roles/nixos/server/staging-rke2.nix. All
# the root work happens through that module's helper (/etc/<name>, one
# passwordless sudo rule); this script only drives it over SSH and waits for a
# usable cluster, so nothing here needs a privileged local account.
#
# It is the counterpart of `cluster-setup` (kind) and deliberately separate
# from it: a kind cluster cannot run Longhorn's V1 engine at all (see the
# module's header), so the two are not interchangeable. Like `cluster-setup`,
# a successful start also (re)writes the agent sandbox's RBAC-scoped
# kubeconfig for this cluster -- see generate_sandbox_kubeconfig below.
#
# Because every teardown + setup generation mints a NEW cluster CA, that
# success also rewrites the single `staging-cluster` cluster entry in the
# caller's own kubeconfig -- server and CA -- through `kubectl config
# set-cluster` (see refresh_ambient_kubeconfig below). Without it, `kctx
# staging-cluster` (a kubecm switch, which refreshes nothing) keeps the
# previous generation's CA and `kgp` fails with "certificate signed by unknown
# authority" until someone fixes the entry by hand. The refresh is limited to
# exactly that one entry: it never switches or creates a context (kubecm add /
# `kctx-add` stay the user's tool for that), never reads, enumerates or prints
# anything about the other clusters in that file (prod among them), and never
# echoes kubeconfig material anywhere.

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
# Where gen-kubeconfig puts the sandbox's per-cluster kubeconfig file and the
# merged view it rebuilds. Same default and env override as
# nix/agentic-ai-stack/scripts/gen-kubeconfig.sh (which owns the directory);
# this script only reports the path it wrote.
readonly SANDBOX_KUBECONFIG_DIR="${PI_SANDBOX__KUBECONFIG_DIR:-$HOME/.config/pi-sandbox/kubeconfigs}"
# A cold RKE2 server spends its first start pulling images and converging
# etcd, so the wait is generous -- a too-short wait turns a healthy cluster
# into a confusing failure. 60 x 5s = 5 minutes.
readonly READY_ATTEMPTS=60
readonly READY_SECONDS=5
# ArgoCD only exists once RKE2's Helm controller has applied the bootstrap
# manifests and ArgoCD has installed itself, which happens a minute or two
# after the node reports Ready -- so the master-stack Application can be
# missing (and its CRD with it) for a while after the cluster is up.
# 24 x 10s = 4 minutes of patience for it to appear and accept the patch; the
# script then warns instead of failing a cluster that is otherwise healthy.
readonly ARGOCD_PATCH_ATTEMPTS=24
readonly ARGOCD_PATCH_SECONDS=10
# ConnectTimeout bounds a host that is not answering at all instead of hanging
# the wait loop. No BatchMode on purpose: this runs from a human's shell, and
# password-based ssh auth should keep working (unlike a scheduled job).
readonly SSH_OPTS=(-o ConnectTimeout=10)

TARGET="$DEFAULT_TARGET"

args_description "Start the staging cluster (single-node RKE2 on big-boi-desktop, see nix/mono-flake's staging-rke2 module), wait for its node to report Ready, generate the agent sandbox's RBAC-scoped kubeconfig for it (with gen-kubeconfig, as cluster-setup does for kind), then point its ArgoCD master-stack Application at your current monorepo branch. Every root operation happens through the host's staging-rke2-helper, so nothing privileged runs here."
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

  # Existence only, deliberately not executability: the module installs the
  # helper as an environment.etc file with mode 0750 root:root, so this
  # unprivileged SSH user sees no permission bits on it and a `test -x` here
  # would fail even on a correctly rebuilt host. Presence is still stat-visible
  # to any user (stat needs +x on /etc, nothing on the file itself), so that is
  # the question this check can answer. Executability through the only
  # sanctioned caller is proven by the sudo -n check below, which is the gate
  # that matters anyway.
  if ! ssh "${SSH_OPTS[@]}" "$TARGET" test -e "$HELPER_PATH"; then
    print_error "$HELPER_PATH is not installed on $TARGET"
    print_error "the cluster is a NixOS module: set kubernetesAdmin.stagingRke2.enable = true in that host's configuration.nix, rebuild the host, then re-run this"
    print_error "if that host has already been rebuilt, the rebuild may not have finished yet or the helper's mode changed"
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

# Generate the agent sandbox's RBAC-scoped kubeconfig for this cluster, the
# same way `cluster-setup` does for kind. Two things differ from the kind path,
# both about where the credentials and the address come from:
#
#   * the cluster's admin kubeconfig is root-only on the host
#     (--write-kubeconfig-mode=0640) and names 127.0.0.1:6443 as its API
#     server, so it is fetched through the helper's kubectl into an owner-only
#     temporary file. That file is only what gen-kubeconfig runs its
#     ServiceAccount/ClusterRole/ClusterRoleBinding/token steps against;
#   * the kubeconfig the sandbox gets carries --server with the LAN address
#     instead, which the module always puts on the API server's certificate
#     (tlsSan, plus the host's own address), and takes the cluster CA from
#     that same admin kubeconfig.
#
# Everything else -- the RBAC definitions, the token, the per-cluster file and
# the merged view over every cluster -- stays owned by
# nix/agentic-ai-stack/scripts/gen-kubeconfig.sh.
#
# A failure here is reported and then fails the script (after the summary has
# told the user the cluster itself is up): the sandbox kubeconfig is the point
# of this step, so it must not pass silently.
generate_sandbox_kubeconfig() {
  local host="${TARGET#*@}"
  local admin_kubeconfig

  if ! admin_kubeconfig="$(mktemp)"; then
    print_error "could not create a temporary file to hold the admin kubeconfig"
    return 1
  fi

  # It holds the cluster's admin credentials until it is deleted below, so it
  # is removed on every exit path, an interrupt included. mktemp already
  # creates it owner-only.
  # shellcheck disable=SC2064 # intentional: expand the path now, not at exit
  trap "rm -f -- '$admin_kubeconfig'" EXIT INT TERM

  print_status "generating the sandbox's RBAC-scoped kubeconfig for $CLUSTER_NAME"

  # --raw keeps the sensitive fields in the output; only the cluster CA data is
  # ever copied out of it, by gen-kubeconfig.
  if ! helper_ssh kubectl config view --raw >"$admin_kubeconfig"; then
    print_error "could not read the admin kubeconfig from $TARGET through $HELPER_PATH"
    print_error "check that the cluster is still up: ssh $TARGET $SUDO_PATH -n $HELPER_PATH kubectl get nodes"
    return 1
  fi

  # --yes skips gen-kubeconfig's dev/staging confirmation prompt; this cluster
  # is one of the two the docs call dev/staging, and the prompt exists to catch
  # someone pointing it at production.
  if ! nix run "$PERSONAL_MONOREPO_LOCATION/nix/agentic-ai-stack#gen-kubeconfig" -- \
    --yes \
    --kubeconfig-file "$admin_kubeconfig" \
    --server "https://${host}:6443" \
    "$CLUSTER_NAME"; then
    print_error "gen-kubeconfig could not generate the sandbox kubeconfig for $CLUSTER_NAME"
    print_error "the cluster itself is up; fix the cause above, then re-run this script to retry just this step"
    return 1
  fi

  rm -f -- "$admin_kubeconfig"
  return 0
}

# Print the exact command that performs the ambient refresh by hand, for the
# failure paths above and below. The CA is piped in through a process
# substitution rather than named as a file, so the hint stays copy-pasteable
# (in bash or zsh, which is what the caller runs) without ever printing a
# credential -- kubeconfig material never reaches a terminal or a log.
print_ambient_refresh_hint() {
  local host="${TARGET#*@}"
  local sandbox_kubeconfig="$SANDBOX_KUBECONFIG_DIR/kubeconfig-$CLUSTER_NAME.yaml"

  print_warning "refresh the ambient $CLUSTER_NAME cluster entry by hand with:"
  print_warning "  kubectl config set-cluster $CLUSTER_NAME --server https://${host}:6443 --certificate-authority <(kubectl --kubeconfig $sandbox_kubeconfig config view --raw -o jsonpath='{.clusters[0].cluster.certificate-authority-data}' | openssl base64 -d -A) --embed-certs=true"
}

# kubecm -- the `kctx` alias -- only ever switches contexts; switching to a
# cluster never refreshes that cluster's entry. gen-kubeconfig, meanwhile,
# rebuilds the sandbox's per-cluster kubeconfig from scratch on every run, so
# after a teardown and a fresh setup the ambient `staging-cluster` entry still
# carries the PREVIOUS cluster generation's CA while the API server presents the
# new one. This rewrites that one entry from the sandbox kubeconfig this run
# just generated, which is what makes kctx/kgp usable immediately afterwards.
#
# Deliberate restraint, encoded here as behavior rather than convention:
#
#   * exactly one cluster entry is written; the same ambient kubeconfig also
#     holds prod and whatever else, and none of it is read, enumerated or
#     printed;
#   * the current context is never touched (the caller may be pointed at prod)
#     and no context entry is created -- kubecm add / `kctx-add` remain the
#     user's tool for that, and set-cluster alone is enough for kctx to switch
#     and for kgp to work;
#   * no kubeconfig content is ever echoed: the CA travels from the sandbox file
#     into an owner-only temporary file and then into kubectl, never to stdout;
#   * a failure is never fatal: the cluster itself is up, exactly like
#     update_master_stack_branch below, so this warns and returns instead.
#
# No --kubeconfig flag on purpose, so kubectl writes the ambient file it would
# use anyway (KUBECONFIG if the caller sets it, ~/.kube/config otherwise) --
# the same file kctx switches. Not needing the entry to pre-exist either:
# set-cluster creates it.
refresh_ambient_kubeconfig() {
  local host="${TARGET#*@}"
  local sandbox_kubeconfig="$SANDBOX_KUBECONFIG_DIR/kubeconfig-$CLUSTER_NAME.yaml"
  local ca_data ca_file

  # The cluster CA can only come from the sandbox kubeconfig this run generated.
  if [ ! -f "$sandbox_kubeconfig" ]; then
    print_warning "not refreshing the ambient kubeconfig's $CLUSTER_NAME entry: $sandbox_kubeconfig does not exist"
    print_warning "the cluster itself is up; re-run this script to regenerate that file and refresh the entry"
    return 1
  fi

  if ! command -v kubectl >/dev/null 2>&1; then
    print_warning "not refreshing the ambient kubeconfig's $CLUSTER_NAME entry: kubectl is not on PATH"
    print_ambient_refresh_hint
    return 1
  fi

  # The per-cluster file gen-kubeconfig writes holds exactly one cluster, named
  # $CLUSTER_NAME, so this reads that entry's CA and nothing else.
  ca_data=""
  if ! ca_data="$(kubectl --kubeconfig "$sandbox_kubeconfig" config view --raw -o jsonpath="{.clusters[?(@.name=='$CLUSTER_NAME')].cluster.certificate-authority-data}" 2>/dev/null)"; then
    ca_data=""
  fi

  if [ -z "$ca_data" ]; then
    print_warning "could not read the cluster CA for $CLUSTER_NAME out of $sandbox_kubeconfig"
    print_ambient_refresh_hint
    return 1
  fi

  if ! ca_file="$(mktemp)"; then
    print_warning "could not create a temporary file to hold the cluster CA"
    print_ambient_refresh_hint
    return 1
  fi

  # It holds the cluster's CA until it is deleted below, so it is removed on
  # every exit path, an interrupt included. mktemp already creates it
  # owner-only. Replacing the trap is safe: this only runs when
  # generate_sandbox_kubeconfig succeeded, and that path deletes the admin
  # kubeconfig before it returns.
  # shellcheck disable=SC2064 # intentional: expand the path now, not at exit
  trap "rm -f -- '$ca_file'" EXIT INT TERM

  # -A decodes the single-line base64 kubectl prints, and openssl is what both
  # macOS and Linux ship (GNU base64 spells the flag --decode).
  if ! printf '%s' "$ca_data" | openssl base64 -d -A >"$ca_file"; then
    print_warning "could not decode the cluster CA from $sandbox_kubeconfig"
    print_ambient_refresh_hint
    return 1
  fi

  # --embed-certs=true inlines the CA, so the ambient entry stays self-contained
  # once the temporary file is gone.
  if ! kubectl config set-cluster "$CLUSTER_NAME" \
    --server "https://${host}:6443" \
    --certificate-authority "$ca_file" \
    --embed-certs=true >/dev/null; then
    print_warning "could not write the $CLUSTER_NAME cluster entry into the ambient kubeconfig"
    print_ambient_refresh_hint
    return 1
  fi

  rm -f -- "$ca_file"

  # The only line this step prints: the ambient file's contents stay unread, so
  # nothing about prod or any other cluster can leak into output or scrollback.
  print_status "refreshed the ambient kubeconfig's $CLUSTER_NAME cluster entry (server and CA), so kctx/kgp are now valid against this cluster"
  return 0
}

# The ArgoCD master-stack Application the module's bootstrap manifests install
# pins every one of its sources to the module's own
# globals.personalMonorepoBranch ("main"), a host-build-time value: the module
# cannot know which branch the caller has checked out. The kind flow's
# equivalent is
# nix/scripts/scripts/argocd/argocd-update-master-stack-revision/run.sh, which
# rewrites each source's targetRevision to `git rev-parse --abbrev-ref HEAD`; this
# does the same here, so the staging cluster serves the code the user is
# actually working on.
#
# Everything goes through the helper's kubectl (root, admin credentials),
# rather than a kubectl context on the caller -- the caller has none for this
# cluster, and the sandbox's scoped ServiceAccount has no write access to
# argoproj CRs anyway. The patch is fed on stdin
# (`--patch-file=/dev/stdin`), because it carries double quotes and a local
# value and ssh hands every argv element it is given to the remote user's
# shell for re-parsing.
#
# Bounded, and never fatal: the Application (and the CRD behind it) can be
# absent for the first minute or two, and a cluster that is up and ready must
# not be reported as a failed start just because ArgoCD is still installing.
update_master_stack_branch() {
  local branch attempt count i ops patch ls_remote_status

  if ! branch="$("$GIT" -C "$PERSONAL_MONOREPO_LOCATION" rev-parse --abbrev-ref HEAD 2>/dev/null)"; then
    print_warning "could not read the checked-out branch of $PERSONAL_MONOREPO_LOCATION"
    print_warning "the master-stack Application keeps tracking the branch baked into the host's module; patch it with nix/scripts' argocd-update-master-stack-revision if that is not what you want"
    return 0
  fi

  if [ "$branch" = "HEAD" ]; then
    print_warning "$PERSONAL_MONOREPO_LOCATION is on a detached HEAD, so there is no branch for the cluster to track"
    print_warning "the master-stack Application keeps tracking the branch baked into the host's module"
    return 0
  fi

  # Same semantics as the kind flow: the Application is pointed at whatever
  # branch is checked out, and ArgoCD can only serve what that branch's remote
  # actually contains. A branch that was never pushed is the most common reason
  # a fresh cluster syncs nothing at all, so it is called out here, before the
  # wait.
  ls_remote_status=0
  "$GIT" -C "$PERSONAL_MONOREPO_LOCATION" ls-remote --exit-code --heads origin "$branch" >/dev/null 2>&1 || ls_remote_status=$?
  case "$ls_remote_status" in
  0) ;;
  2)
    print_warning "branch '$branch' does not exist on origin, so ArgoCD will serve only what was last pushed for it (nothing at all, if it was never pushed)"
    print_warning "push it (git push -u origin $branch) for the cluster to sync your working tree"
    ;;
  *)
    print_warning "could not ask origin whether branch '$branch' exists (git ls-remote exited $ls_remote_status)"
    print_warning "if it is not pushed, ArgoCD will serve only what was last pushed for it"
    ;;
  esac

  print_status "pointing the ArgoCD master-stack Application at branch $branch (waiting for ArgoCD, up to $((ARGOCD_PATCH_ATTEMPTS * ARGOCD_PATCH_SECONDS))s)"
  for ((attempt = 1; attempt <= ARGOCD_PATCH_ATTEMPTS; attempt += 1)); do
    if helper_ssh kubectl get application master-stack --namespace argocd >/dev/null 2>&1; then
      # How many sources the Application has is asked of the Application
      # itself: the values repo can add or drop one without this script
      # knowing. The go-template carries no quotation and no shell metacharacter,
      # so it survives the trip through ssh's remote-shell re-parsing.
      count=""
      if ! count="$(helper_ssh kubectl get application master-stack --namespace argocd -o 'go-template={{len .spec.sources}}' 2>/dev/null)"; then
        count=""
      fi
      if [[ "$count" =~ ^[0-9]+$ ]] && [ "$count" -gt 0 ]; then
        # ONE json patch that replaces every source's targetRevision, exactly
        # like the kind flow's loop, just batched.
        ops=""
        for ((i = 0; i < count; i += 1)); do
          ops="${ops:+$ops,}{\"op\": \"replace\", \"path\": \"/spec/sources/$i/targetRevision\", \"value\": \"$branch\"}"
        done
        patch="[$ops]"
        if printf '%s' "$patch" |
          helper_ssh kubectl patch application master-stack --namespace argocd --type=json --patch-file=/dev/stdin >/dev/null; then
          print_status "master-stack Application now tracks branch $branch ($count source(s) patched)"
          return 0
        fi
      fi
    fi
    sleep "$ARGOCD_PATCH_SECONDS"
  done

  print_warning "the master-stack Application could not be pointed at branch '$branch' within $((ARGOCD_PATCH_ATTEMPTS * ARGOCD_PATCH_SECONDS))s"
  print_warning "it keeps tracking the branch the host build baked in until ArgoCD is up; then re-run this script, or run nix/scripts' argocd-update-master-stack-revision against this cluster"
  return 0
}

print_summary() {
  local host="$TARGET"
  host="${host#*@}"
  local sandbox_kubeconfig="$1"
  local sandbox_kubeconfig_failed="$2"
  local ambient_kubeconfig_refreshed="$3"
  local values_dir="$PERSONAL_MONOREPO_LOCATION/kubernetes/argocd/configuration-data/$CLUSTER_NAME"

  echo ""
  print_status "staging cluster is up on $TARGET"
  echo ""
  echo "  API server:   https://${host}:6443"
  echo "  kubeconfig:   root-only, at /etc/rancher/rke2/rke2.yaml on the host"
  echo "                (read it through the helper: ssh $TARGET $SUDO_PATH -n $HELPER_PATH kubectl get nodes)"
  echo "  pi-sandbox:   $sandbox_kubeconfig"
  echo "  ArgoCD:       bootstrapping now -- RKE2's Helm controller applies"
  echo "                /var/lib/rancher/rke2/server/manifests/argocd-helm.yaml, then"
  echo "                ArgoCD syncs the master-stack Application from $values_dir"
  echo "  Longhorn:     installs from that same Application with the single-node values in"
  echo "                $values_dir/longhorn.yaml; its data directory is /var/lib/longhorn"
  echo ""
  echo "  The cluster is ephemeral by design: staging-cluster-teardown deletes"
  echo "  /var/lib/rancher/rke2 and /var/lib/longhorn, so every PVC's data goes with it."
  echo ""

  if [ "$sandbox_kubeconfig_failed" -eq 0 ]; then
    echo "  The pi-sandbox entry is the merged kubeconfig the sandbox's kubectl reads,"
    echo "  under context pi-sandbox-agent@$CLUSTER_NAME (read-only RBAC; it can read"
    echo "  Secrets). No relaunch is needed for a running session, and the token is"
    echo "  good for 12h -- re-run this script to refresh it."
    if [ "$ambient_kubeconfig_refreshed" -eq 1 ]; then
      echo "  Your own kubeconfig's $CLUSTER_NAME cluster entry was rewritten to match"
      echo "  (server and CA), so kctx $CLUSTER_NAME then kgp work right away. Only that"
      echo "  one entry was touched: the current context and every other cluster in there"
      echo "  are unchanged."
    else
      echo "  Your own kubeconfig's $CLUSTER_NAME cluster entry could NOT be rewritten"
      echo "  (see the warning above), so kctx/kgp keep the old CA until it is."
    fi
    echo ""
  fi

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

# The cluster is up, so the sandbox kubeconfig is worth generating. A failure
# here does not undo the start: the summary below still reports the cluster as
# up and names what is missing, and the exit status is what tells a caller (or
# a shell &&-chain) that the sandbox half did not happen.
sandbox_kubeconfig="NOT generated (see the error above)"
sandbox_kubeconfig_failed=0
ambient_kubeconfig_refreshed=0
if generate_sandbox_kubeconfig; then
  sandbox_kubeconfig="$SANDBOX_KUBECONFIG_DIR/kubeconfig-$CLUSTER_NAME.yaml (+ the merged view in the same directory)"
  # Only worth doing once this run's sandbox kubeconfig exists: that file is
  # where the fresh CA comes from. Independent of the failure accounting above
  # and never fatal -- the cluster is up either way, and the warning is what
  # reports a refresh that did not happen.
  if refresh_ambient_kubeconfig; then
    ambient_kubeconfig_refreshed=1
  fi
else
  sandbox_kubeconfig_failed=1
fi

# Independent of the step above (it goes through the helper's kubectl, not the
# sandbox's scoped credentials) and never fatal: the cluster is up either way,
# and its warning is what reports a branch that could not be applied.
update_master_stack_branch

print_summary "$sandbox_kubeconfig" "$sandbox_kubeconfig_failed" "$ambient_kubeconfig_refreshed"

if [ "$sandbox_kubeconfig_failed" -eq 1 ]; then
  exit 1
fi
