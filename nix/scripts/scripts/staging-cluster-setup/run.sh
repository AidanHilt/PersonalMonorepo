#!/bin/bash

#include printing-and-output
#include args-and-help
#include env-checks

set -euo pipefail

# EXE_git, EXE_jq and EXE_yq_go are flake runtime-dependency placeholders (see
# nix/scripts/IMPLEMENTERS.md's "Runtime dependencies" section) substituted at
# build time. The declarations below avoid a shellcheck SC2154 warning without
# needing a disable directive.
: "${EXE_git:=}"   # runtime-dependency placeholder, substituted at build time
: "${EXE_jq:=}"    # runtime-dependency placeholder, substituted at build time
: "${EXE_yq_go:=}" # runtime-dependency placeholder, substituted at build time
readonly GIT="${EXE_git}"
# jq counts the master-stack Application's sources locally (see
# update_master_stack_branch): the count has to be computed on this side of the
# ssh hop, because every argument the helper passes travels as a word the
# remote shell re-tokenizes.
readonly JQ="${EXE_jq}"
# yq-go is mikefarah/yq (the `eval`-subcommand tool), not the jq-clone python
# `yq` package of the same base name: only the former can rewrite a fetched
# kubeconfig in place with a YAML expression.
readonly YQ="${EXE_yq_go}"

# Brings up the single-node RKE2 server that carries the staging cluster on the
# host running nix/mono-flake/modules/roles/nixos/server/staging-rke2.nix. All
# the root work happens through that module's helper (/etc/<name>, one
# passwordless sudo rule); this script only drives it over SSH and waits for a
# usable cluster, so nothing here needs a privileged local account.
#
# It is the counterpart of `cluster-setup` (kind) and deliberately separate
# from it: a kind cluster cannot run Longhorn's V1 engine at all (see the
# module's header), so the two are not interchangeable.
#
# A successful start therefore leaves this cluster reachable through TWO
# kubeconfigs, with deliberately different powers:
#
#   * the caller's own (main, ambient) kubeconfig gets the FULL-admin context
#     named `staging-cluster`, imported with `kubecm add` -- see
#     refresh_main_kubeconfig below. Unmediated access is the intent: kubectl
#     against that context is as powerful as the cluster's admin, so `kctx
#     staging-cluster` is a full-access switch, not a sandbox one;
#   * the agent sandbox keeps exactly the RBAC-scoped view it always had,
#     minted by gen-kubeconfig -- see generate_sandbox_kubeconfig below.
#
# Both come out of ONE read of the host's root-only
# /etc/rancher/rke2/rke2.yaml, through the helper, into an owner-only temporary
# file. That fetched file names the loopback 6443 address, which is only valid
# on the cluster host, so its server is rewritten to the LAN address before the
# import; its entry names are ALSO renamed to the ones this script wants before
# the import (context and cluster `staging-cluster`, user
# `staging-cluster-admin`), because kubecm suffixes entry names it reads as
# colliding and that shows up as a context called `staging-cluster-default`.
# Naming the entries correctly in the file is what keeps kubecm's suffix logic
# out of the way; it changes nothing about the file's lifetime, which never
# outlives the run. kubecm's `add` also asks an interactive rename question
# whenever the ambient kubeconfig already holds a context of the incoming name,
# and --cover does not silence that question, so the import is preceded by an
# exact-name delete of the three entries this flow owns -- context and cluster
# $CLUSTER_NAME, user ${CLUSTER_NAME}-admin -- leaving no collision for kubecm
# to ask about. kubecm -- the user's own kctx/kgp tool -- still owns every merge
# decision that remains (the --cover overwrite in the ambient kubeconfig): this
# script does not hand-roll writes into a user kubeconfig.
#
# That import also names its merge TARGET explicitly (`kubecm add --config`), at
# the kubeconfig kubectl itself reads. Left to itself, kubecm resolves the target
# through its own candidate selection (SelectKubeconfigFile) and silently chose
# the temporary file handed to it as the merge SOURCE: the import then reported
# success, naming that temp path, while writing nothing into the ambient file --
# which is exactly how three setup generations left the context carrying a
# three-generations-old admin certificate. Naming the target is what closes that
# class of silent wrong-file write (see refresh_main_kubeconfig).
#
# Because every teardown + setup generation mints a NEW cluster CA, that import
# also refreshes the CA and server of that one context; without it, `kctx
# staging-cluster` (a kubecm switch, which refreshes nothing) would keep the
# previous generation's CA and `kgp` would fail with "certificate signed by
# unknown authority". Restraint, encoded here as behavior rather than
# convention: the import never switches the current context and never creates
# one, deletes nothing beyond the three entry names it owns (exact-name deletes
# derived from $CLUSTER_NAME; prod and every other cluster hold different names
# by construction, so none of them can be matched), never reads, enumerates or
# prints anything about the other clusters in that file (prod among them), and
# never echoes kubeconfig material anywhere.
#
# The last step points the ArgoCD master-stack Application at the caller's
# branch (see update_master_stack_branch), and it waits for ArgoCD itself rather
# than for the node: RKE2's Helm controller installs the argocd chart after the
# node is Ready, so the Application (and its CRD) cannot exist before that, and
# a live run showed it appearing ~3.5 minutes after Ready. Node Ready is
# therefore a false start for a patch window; the argocd pods coming up is the
# real one. The wait does not make the step fatal -- a cluster that is up stays
# a successful start, and the warning says the Application kept the branch the
# host build baked in.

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
# The names the fetched admin kubeconfig's entries are renamed to BEFORE kubecm
# ever sees it (see refresh_main_kubeconfig): kubecm suffixes entry names it
# reads as colliding with what the ambient kubeconfig already holds, which is
# how a context called `staging-cluster-default` appeared. With the final names
# already in the file there is nothing to dedup, so the import carries them
# verbatim. One expression, shared with print_main_kubeconfig_hint so the
# hand-run equivalent cannot drift from what the script does.
readonly KUBECONFIG_RENAME_EXPR=".clusters[].name = \"$CLUSTER_NAME\" \
| .contexts[].name = \"$CLUSTER_NAME\" \
| .contexts[].context.cluster = \"$CLUSTER_NAME\" \
| .contexts[].context.user = \"${CLUSTER_NAME}-admin\" \
| .users[].name = \"${CLUSTER_NAME}-admin\" \
| .current-context = \"$CLUSTER_NAME\""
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
# manifests and ArgoCD has installed itself, which happens minutes after the
# node reports Ready -- so the master-stack Application can be missing (and its
# CRD with it) for a while after the cluster is up. Node Ready is a false start
# for a patch window, which is why wait_for_argocd_server runs before this
# budget rather than only this budget covering the whole thing: once the argocd
# pods are Ready the Application appears promptly, and 24 x 10s = 4 minutes of
# patience for it to accept the patch is then generous. The script warns
# instead of failing a cluster that is otherwise healthy either way.
readonly ARGOCD_PATCH_ATTEMPTS=36
readonly ARGOCD_PATCH_SECONDS=10
# The argocd chart's own install, waited for on its own budget so the patch
# window above starts when it can actually succeed: on a live run the argocd
# pods were created ~3.5 minutes after the node reported Ready, i.e. after the
# patch budget had already expired. 60 x 5s = 5 minutes, matching the Ready
# wait's patience -- installing a chart is quick once the node is up, but image
# pulls on a cold host are not.
readonly ARGOCD_SERVER_WAIT_ATTEMPTS=60
readonly ARGOCD_SERVER_WAIT_SECONDS=5
# ConnectTimeout bounds a host that is not answering at all instead of hanging
# the wait loop. No BatchMode on purpose: this runs from a human's shell, and
# password-based ssh auth should keep working (unlike a scheduled job).
readonly SSH_OPTS=(-o ConnectTimeout=10)

TARGET="$DEFAULT_TARGET"

args_description "Start the staging cluster (single-node RKE2 on big-boi-desktop, see nix/mono-flake's staging-rke2 module), wait for its node to report Ready, then write both kubeconfigs for it: the full-admin context staging-cluster in your own kubeconfig (renamed to that name -- cluster staging-cluster, user staging-cluster-admin -- before kubecm imports it, so nothing lands under a kubecm suffix), and the agent sandbox's RBAC-scoped view (with gen-kubeconfig, as cluster-setup does for kind). Then wait for ArgoCD itself to come up and point its master-stack Application at your current monorepo branch. Every root operation happens through the host's staging-rke2-helper, so nothing privileged runs here."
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

# Whether ArgoCD has finished installing itself. The question is asked of the
# argocd-server pod rather than of the master-stack Application on purpose: the
# Application's CRD arrives with the chart, and the server only reports Ready
# once it can serve, so the pod being up is what makes a patch attempt
# meaningful. Before the chart is applied there are no pods at all (no
# namespace, no output), which is the normal early state and not an error.
argocd_server_is_up() {
  local pods

  if ! pods="$(helper_ssh kubectl get pods --namespace argocd --no-headers 2>/dev/null)"; then
    return 1
  fi

  # kubectl's pod table is NAME READY STATUS RESTARTS AGE. Match the NAME and
  # STATUS columns rather than a substring, and read READY as its a/b counts: a
  # pod is up only when the counts are equal and non-zero, so `0/1` still
  # starting, `0/0` with no containers and `1/1 Terminating` (a stale count from
  # a previous generation) are all correctly not up.
  printf '%s\n' "$pods" | awk '
    $1 ~ /^argocd-server/ && $3 == "Running" {
      split($2, counts, "/")
      if (counts[1] == counts[2] && counts[1] > 0) { found = 1 }
    }
    END { exit(found ? 0 : 1) }'
}

wait_for_argocd_server() {
  local attempt

  for ((attempt = 1; attempt <= ARGOCD_SERVER_WAIT_ATTEMPTS; attempt += 1)); do
    if argocd_server_is_up; then
      print_status "ArgoCD reports Ready after roughly $(((attempt - 1) * ARGOCD_SERVER_WAIT_SECONDS))s"
      return 0
    fi
    print_debug "ArgoCD is not up yet (attempt $attempt/$ARGOCD_SERVER_WAIT_ATTEMPTS)"
    sleep "$ARGOCD_SERVER_WAIT_SECONDS"
  done

  return 1
}

# Generate the agent sandbox's RBAC-scoped kubeconfig for this cluster, the
# same way `cluster-setup` does for kind, and import the full-admin context into
# the caller's own kubeconfig from the same fetched admin kubeconfig. Two things
# differ from the kind path, both about where the credentials and the address
# come from:
#
#   * the cluster's admin kubeconfig is root-only on the host
#     (--write-kubeconfig-mode=0640) and names 127.0.0.1:6443 as its API
#     server, so it is fetched through the helper's kubectl into an owner-only
#     temporary file. That ONE fetch serves both consumers: gen-kubeconfig runs
#     its ServiceAccount/ClusterRole/ClusterRoleBinding/token steps against it,
#     and refresh_main_kubeconfig below imports the full-admin context from it;
#   * the kubeconfig the sandbox gets carries --server with the LAN address
#     instead, which the module always puts on the API server's certificate
#     (tlsSan, plus the host's own address), and takes the cluster CA from
#     that same admin kubeconfig.
#
# Everything else -- the RBAC definitions, the token, the per-cluster file and
# the merged view over every cluster -- stays owned by
# nix/agentic-ai-stack/scripts/gen-kubeconfig.sh, and every merge decision about
# the caller's own kubeconfig stays owned by kubecm.
#
# The two halves fail INDEPENDENTLY and are accounted for separately: a
# gen-kubeconfig failure is remembered rather than returned early, so the import
# still happens (it depends on the fetched file, not on gen-kubeconfig's
# output), and each failure is reported on its own by print_summary below while
# the script exits non-zero if either happened. Neither is fatal to the cluster:
# it is up regardless, and the exit status is what tells a caller so.
generate_sandbox_kubeconfig() {
  local host="${TARGET#*@}"
  local admin_kubeconfig
  local sandbox_failed=0

  if ! admin_kubeconfig="$(mktemp)"; then
    print_error "could not create a temporary file to hold the admin kubeconfig"
    # Nothing can be generated or imported without it, so both halves failed.
    main_kubeconfig_failed=1
    return 1
  fi

  # It holds the cluster's admin credentials until it is deleted below, so it
  # is removed on every exit path, an interrupt included. mktemp already
  # creates it owner-only.
  # shellcheck disable=SC2064 # intentional: expand the path now, not at exit
  trap "rm -f -- '$admin_kubeconfig'" EXIT INT TERM

  print_status "generating the sandbox's RBAC-scoped kubeconfig for $CLUSTER_NAME"

  # --raw keeps the sensitive fields in the output; only the cluster CA data is
  # ever copied out of it, by gen-kubeconfig, and the import below reads it
  # without echoing anything.
  if ! helper_ssh kubectl config view --raw >"$admin_kubeconfig"; then
    print_error "could not read the admin kubeconfig from $TARGET through $HELPER_PATH"
    print_error "check that the cluster is still up: ssh $TARGET $SUDO_PATH -n $HELPER_PATH kubectl get nodes"
    # Neither consumer can run without that file, so both halves failed.
    main_kubeconfig_failed=1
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
    # Remembered, not returned early: the import below reads the fetched file
    # rather than gen-kubeconfig's output, so a failure here must not skip it.
    sandbox_failed=1
  fi

  # Deliberately after the sandbox half and never fatal -- the cluster is up,
  # and refresh_main_kubeconfig warns on its own way out. Its failure is
  # recorded in main_kubeconfig_failed, which print_summary and the exit status
  # below read, so the two halves are never conflated.
  if ! refresh_main_kubeconfig "$admin_kubeconfig"; then
    main_kubeconfig_failed=1
  fi

  # Removed here as well as by the trap, so the admin credentials do not sit in
  # an owner-only temporary file for the rest of the run.
  rm -f -- "$admin_kubeconfig"

  if [ "$sandbox_failed" -eq 1 ]; then
    return 1
  fi
  return 0
}

# The kubeconfig kubectl itself reads, which is therefore the file the import
# has to write to: the first component of $KUBECONFIG when that is set and
# non-empty (kubectl documents it as a ':'-separated list of files to merge, so
# the first entry is the one a plain `kubectl config` write lands in, and the one
# a running kubectl trace loads), otherwise kubectl's own per-user default,
# ~/.kube/config. Shared by refresh_main_kubeconfig and
# print_main_kubeconfig_hint so the import and the hand-run equivalent cannot
# resolve different targets.
main_kubeconfig_path() {
  local path="${KUBECONFIG:-}"

  path="${path%%:*}"
  if [ -z "$path" ]; then
    path="$HOME/.kube/config"
  fi

  printf '%s\n' "$path"
}

# Print the exact commands that perform the main-kubeconfig import by hand, for
# the failure paths below. They mirror what refresh_main_kubeconfig does, one to
# one, and the final line deletes the credential file again -- so the hint stays
# copy-pasteable without any kubeconfig material ever reaching a terminal, a log
# or a longer-lived file than the run itself.
#
# The three `kubectl config delete-*` lines sit immediately before the import
# because they are what keeps kubecm from asking about a same-named entry a
# previous run left behind: `kubecm add` raises that question on a context-name
# collision regardless of --cover, and answering no would skip the merge. They
# name only the entries this flow owns and tolerate an absent entry.
print_main_kubeconfig_hint() {
  local host="${TARGET#*@}"
  local admin_kubeconfig="/tmp/${CLUSTER_NAME}-admin.yaml"
  local main_kubeconfig

  # Resolved, not spelled out: the hint has to pin the same merge target the
  # script does, or a hand-run import reproduces the silent wrong-file write
  # that --config exists to prevent (see main_kubeconfig_path).
  main_kubeconfig="$(main_kubeconfig_path)"

  print_warning "import the full-admin $CLUSTER_NAME context into your own kubeconfig by hand with:"
  print_warning "  ssh $TARGET $SUDO_PATH -n $HELPER_PATH kubectl config view --raw > $admin_kubeconfig"
  print_warning "  yq eval -i '$KUBECONFIG_RENAME_EXPR' $admin_kubeconfig"
  print_warning "  kubectl --kubeconfig $admin_kubeconfig config set-cluster $CLUSTER_NAME --server https://${host}:6443"
  print_warning "  kubectl config delete-context $CLUSTER_NAME 2>/dev/null || true"
  print_warning "  kubectl config delete-cluster $CLUSTER_NAME 2>/dev/null || true"
  print_warning "  kubectl config delete-credentials ${CLUSTER_NAME}-admin 2>/dev/null || true"
  print_warning "  kubecm add --config $main_kubeconfig -f $admin_kubeconfig --cover -s && rm -f $admin_kubeconfig"
}

# Import the FULL-admin context for this cluster into the caller's own (main,
# ambient) kubeconfig, from the admin kubeconfig generate_sandbox_kubeconfig
# just fetched into an owner-only temporary file. The user's own access is meant
# to be unmediated; the sandbox's limited view is the other half of that design
# and is unaffected by anything here.
#
# Four things are deliberate about how it is done:
#
#   * the temporary file is rewritten FIRST, before kubecm ever reads it. That
#     file is this run's own fetched artifact, not a user config, so editing it
#     is not a write into the caller's kubeconfig -- and it is deleted when this
#     returns (mktemp + trap in generate_sandbox_kubeconfig), so nothing done
#     here can reach the ambient file. Two rewrites, both needed:
#       - its entry names become the final ones: context and cluster to
#         $CLUSTER_NAME, its user to ${CLUSTER_NAME}-admin, with the context's
#         cluster/user references and current-context repointed to match. kubecm
#         suffixes entry names it reads as colliding with what the ambient
#         kubeconfig already holds (observed as a context called
#         `staging-cluster-default`), so the import has to carry the final names
#         already; naming them here is what keeps kubecm's suffix logic out of
#         the way. This sets current-context in the FETCHED FILE only -- the
#         import's own source; the ambient file's current context is never
#         touched;
#       - its server address is repointed at the LAN address: rke2.yaml names
#         127.0.0.1:6443, which is only valid on the cluster host. Done after the
#         rename, so it targets $CLUSTER_NAME;
#   * the three entries this flow owns the names of are then deleted from the
#     ambient kubeconfig, immediately before the import: `kubectl config
#     delete-context`, `delete-cluster` and `delete-credentials`, exact names,
#     and no --kubeconfig flag so they resolve the ambient default themselves --
#     the same file the --config on the import below pins. That is what makes the import unattended -- `kubecm add` asks
#     an interactive rename question whenever the target file already holds a
#     context of the incoming name, and --cover does not apply to that question
#     (see the flag notes below), so the collision has to not exist rather than
#     be overwritten. Deletion is exact-name and limited to $CLUSTER_NAME and
#     ${CLUSTER_NAME}-admin, the only names this script ever writes; prod and
#     every other cluster hold different names by construction, so no exact-name
#     delete can reach them. An entry left under any other name (a stale user
#     entry from an old import, say) is deliberately left as harmless clutter
#     instead of being guessed at: kubecm owns merge semantics, this script only
#     clears its own names;
#   * everything after that is kubecm's job: `kubecm add` owns every remaining
#     merge decision (dedup against the ambient kubeconfig) by explicit user
#     decision, rather than this script hand-rolling a subset of them with
#     kubectl config writes into a user's kubeconfig. There is deliberately no
#     --context-name: the fetched context already carries its final name after
#     the rename, and naming it twice would be a second source of truth;
#   * the merge target is named explicitly (`kubecm add --config`, resolved by
#     main_kubeconfig_path to the file kubectl itself reads). This is a fix, not
#     a preference: with no --config, kubecm picked its target among candidate
#     paths (upstream SelectKubeconfigFile) and chose the very temporary file it
#     was handed as the merge SOURCE, so the import reported success against a
#     file that was deleted moments later while the ambient kubeconfig kept its
#     old credentials. The comment on the import below carries the evidence.
#
# Why the flags, and the restraint encoded here as behavior rather than
# convention:
#
#   * --cover is what makes a re-run idempotent: each setup replaces that one
#     context in place instead of asking kubecm's own overwrite question. It does
#     NOT suppress the rename question described above -- that one is driven by
#     the pre-existing same-name context in the target file and is independent of
#     Cover -- which is why the delete step runs first. Entries kubecm does not
#     collide with are left alone on purpose;
#   * -s keeps kubecm's context table -- credential-adjacent output -- out of
#     the transcript;
#   * --config pins the merge target at the ambient main kubeconfig -- the file
#     kctx switches, and the file kubectl reads (first KUBECONFIG component when
#     set and non-empty, else kubectl's per-user default). Without it kubecm
#     chose the temporary merge source as its target and wrote nothing where
#     kubectl looks, success message and all. The current context is never
#     switched and never created (import does not switch), and nothing about any
#     other cluster in that file (prod among them) is read, enumerated or
#     printed -- no kubeconfig content is ever echoed.
#
# A failure is never fatal: the cluster itself is up, exactly like
# update_master_stack_branch below, so this warns, prints how to do it by hand
# and returns instead. The caller records that in main_kubeconfig_failed.
refresh_main_kubeconfig() {
  local admin_kubeconfig="$1"
  local host="${TARGET#*@}"
  local temp_context temp_cluster temp_user main_kubeconfig

  if ! command -v kubectl >/dev/null 2>&1; then
    print_warning "not importing the full-admin $CLUSTER_NAME context into your own kubeconfig: kubectl is not on PATH"
    print_main_kubeconfig_hint
    return 1
  fi

  if ! command -v kubecm >/dev/null 2>&1; then
    print_warning "not importing the full-admin $CLUSTER_NAME context into your own kubeconfig: kubecm is not on PATH"
    print_main_kubeconfig_hint
    return 1
  fi

  # The entry names come from the fetched file rather than being assumed:
  # today rke2.yaml's one current-context, context, cluster and user are all
  # called `default`, and nothing here should depend on that staying true. Only
  # names are read. The file is single-context by construction, so a
  # current-context that does not name its one context means something
  # unexpected produced it, and the import stops rather than guess.
  temp_context=""
  if ! temp_context="$(kubectl --kubeconfig "$admin_kubeconfig" config view -o jsonpath='{.contexts[0].name}' 2>/dev/null)"; then
    temp_context=""
  fi
  temp_cluster=""
  if ! temp_cluster="$(kubectl --kubeconfig "$admin_kubeconfig" config view -o jsonpath='{.contexts[0].context.cluster}' 2>/dev/null)"; then
    temp_cluster=""
  fi
  temp_user=""
  if ! temp_user="$(kubectl --kubeconfig "$admin_kubeconfig" config view -o jsonpath='{.contexts[0].context.user}' 2>/dev/null)"; then
    temp_user=""
  fi
  if [ -z "$temp_context" ] || [ -z "$temp_cluster" ] || [ -z "$temp_user" ]; then
    print_warning "could not read the context, cluster and user names out of the fetched admin kubeconfig, so the $CLUSTER_NAME context was not imported into your own kubeconfig"
    print_main_kubeconfig_hint
    return 1
  fi

  # One yq expression (KUBECONFIG_RENAME_EXPR, shared with the hand-run hint)
  # renames every entry in the fetched file to the names the import must land
  # under. The file is one-context by construction, so "every entry" and "that
  # context's entry" are the same thing, and rewriting all of them cannot reach
  # past this run's own temporary file. Nothing is printed: only names change.
  if ! "$YQ" eval -i "$KUBECONFIG_RENAME_EXPR" "$admin_kubeconfig"; then
    print_warning "could not rename the fetched admin kubeconfig's entries to $CLUSTER_NAME / ${CLUSTER_NAME}-admin"
    print_main_kubeconfig_hint
    return 1
  fi

  # The loopback address the fetched file carries is only valid on the cluster
  # host; the LAN address is the one the module puts on the API server's
  # certificate (tlsSan, plus the host's own address). Same derivation as the
  # sandbox --server above, and it targets the cluster entry the rename just
  # created.
  if ! kubectl --kubeconfig "$admin_kubeconfig" config set-cluster "$CLUSTER_NAME" \
    --server "https://${host}:6443" >/dev/null; then
    print_warning "could not point the fetched admin kubeconfig's $CLUSTER_NAME entry at https://${host}:6443"
    print_main_kubeconfig_hint
    return 1
  fi

  # kubecm's `add` asks an interactive rename question whenever the ambient
  # kubeconfig already holds a context with the name of the one being imported,
  # and --cover does not silence it: upstream's cmd/add.go raises that question
  # from its context-collision check, independently of Cover (answering no skips
  # the merge and leaves the stale entry in place; answering yes goes
  # interactive for a new name), and `add` has no force/assume-yes flag. Making
  # those entries not exist is therefore the only way to import without a
  # prompt. Each delete is guarded, so an entry that is already absent is a
  # no-op rather than a failure.
  #
  # Only the three names this flow owns are touched: context $CLUSTER_NAME,
  # cluster $CLUSTER_NAME, user ${CLUSTER_NAME}-admin -- all derived from
  # CLUSTER_NAME rather than spelled out, and identical to what the rename above
  # wrote into the fetched file. Prod and every other cluster reference
  # different names by construction, so an exact-name delete cannot reach them;
  # kubecm still owns merge semantics, and anything left behind under some other
  # name is harmless clutter rather than a guess to make here. No --kubeconfig
  # flag: these resolve the ambient default themselves, which is the same file
  # the --config on the import below pins (see main_kubeconfig_path).
  #
  # A cleanup failure does not abort the import -- kubecm may still succeed --
  # and the non-fatal accounting below plus the warning and hint path absorb a
  # genuine failure. A failed cleanup and a silent successful import can only
  # coexist when there was no collision to begin with, so a cleanup error here
  # matters for diagnostics rather than for the import's outcome.
  kubectl config delete-context "$CLUSTER_NAME" 2>/dev/null || true
  kubectl config delete-cluster "$CLUSTER_NAME" 2>/dev/null || true
  kubectl config delete-credentials "${CLUSTER_NAME}-admin" 2>/dev/null || true

  # The merge TARGET is named explicitly, because without it kubecm resolves one
  # through its own candidate selection (upstream SelectKubeconfigFile) and
  # silently landed on the very temporary file this script hands it as the merge
  # SOURCE: the merged result was then written to that temp file, which is
  # deleted before the script returns, while the file kubectl actually reads was
  # never touched. The evidence for that was doubly visible -- kubecm's success
  # line named the temp path as what it had written, and an inventory of the
  # ambient file showed no entry holding the current generation's admin
  # certificate at all (its staging-cluster context still carried one three
  # generations old, so kubectl authenticated with a certificate the rebuilt API
  # server rejects: 401 on a well-formed, TLS-valid request). The global --config
  # flag (upstream cmd/root.go, cfgFile) is the documented knob that defines the
  # target path; naming one explicit path leaves kubecm no candidates to pick
  # among. The path is kubectl's own resolution (see main_kubeconfig_path), i.e.
  # the file the deletes above and a plain `kubectl config` write land in, so
  # every step of this import agrees on one file.
  main_kubeconfig="$(main_kubeconfig_path)"

  # No --context-name: the context already carries the final name, so kubecm has
  # nothing to rename and no colliding names to suffix.
  if ! kubecm add --config "$main_kubeconfig" -f "$admin_kubeconfig" --cover -s; then
    print_warning "kubecm could not import the $CLUSTER_NAME context into your own kubeconfig"
    print_main_kubeconfig_hint
    return 1
  fi

  # The only line this step prints: the ambient file's contents stay unread, so
  # nothing about prod or any other cluster can leak into output or scrollback.
  print_status "imported the full-admin $CLUSTER_NAME context into your own kubeconfig, so kctx $CLUSTER_NAME then kgp now have unmediated access"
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
# Bounded, and never fatal: the Application (and the CRD behind it) cannot
# exist until ArgoCD installs itself, and a cluster that is up and ready must
# not be reported as a failed start just because ArgoCD is still installing.
# The wait below is what keeps that framing honest: node Ready is a false start
# for the patch window (RKE2's Helm controller installs the argocd chart after
# it, ~3.5 minutes after Ready on a live run, straight past the patch budget),
# so the argocd pods coming up is the signal the patch loop is allowed to
# start on.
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

  # ArgoCD is installed by RKE2's Helm controller, not by RKE2 itself, so it
  # arrives minutes after the node reports Ready -- and the master-stack
  # Application, with its CRD, only exists once it has. Waiting for the pods
  # here, before the patch window opens, is what makes that window meaningful:
  # with the wait skipped, the budget below expires while the Application is
  # still being created, and the cluster then serves the branch the host build
  # baked in. Still never fatal: this warns and falls through to the patch loop,
  # which is generous enough to catch an ArgoCD that came up just too late.
  print_status "waiting for ArgoCD to come up before pointing the master-stack Application at branch $branch (up to $((ARGOCD_SERVER_WAIT_ATTEMPTS * ARGOCD_SERVER_WAIT_SECONDS))s)"
  if ! wait_for_argocd_server; then
    print_warning "ArgoCD did not come up within $((ARGOCD_SERVER_WAIT_ATTEMPTS * ARGOCD_SERVER_WAIT_SECONDS))s"
    print_warning "trying the patch anyway; the cluster itself is healthy either way"
  fi

  print_status "pointing the ArgoCD master-stack Application at branch $branch (waiting for it to accept the patch, up to $((ARGOCD_PATCH_ATTEMPTS * ARGOCD_PATCH_SECONDS))s)"
  for ((attempt = 1; attempt <= ARGOCD_PATCH_ATTEMPTS; attempt += 1)); do
    if helper_ssh kubectl get application master-stack --namespace argocd >/dev/null 2>&1; then
      # How many sources the Application has is asked of the Application
      # itself: the values repo can add or drop one without this script
      # knowing. The count is deliberately computed HERE rather than remotely:
      # ssh joins its remaining arguments with spaces and hands the result to
      # the remote user's shell, which re-tokenizes it -- so any single argument
      # containing a space silently splits into two, the remote command fails,
      # and the redirected stderr makes that failure invisible (which is exactly
      # how this loop once burned its whole window with zero spec updates: a
      # `-o 'go-template={{len .spec.sources}}'` arrived remotely as
      # `go-template={{len` and `.spec.sources}}`). `-o json` keeps every
      # argument the helper receives space-free, and the local jq does the
      # counting, so nothing this line sends can be re-split. A failure here
      # leaves the count empty, which the numeric guard below treats as "not
      # ready yet" and retries.
      count=""
      if ! count="$(helper_ssh kubectl get application master-stack --namespace argocd -o json 2>/dev/null |
        "$JQ" -r '.spec.sources | length' 2>/dev/null)"; then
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
  local main_kubeconfig_failed="$3"
  local values_dir="$PERSONAL_MONOREPO_LOCATION/kubernetes/argocd/configuration-data/$CLUSTER_NAME"

  echo ""
  print_status "staging cluster is up on $TARGET"
  echo ""
  echo "  API server:   https://${host}:6443"
  echo "  admin:        root-only, at /etc/rancher/rke2/rke2.yaml on the host"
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
    echo ""
  fi

  if [ "$main_kubeconfig_failed" -eq 0 ]; then
    echo "  Your own kubeconfig now has the full-admin $CLUSTER_NAME context, imported"
    echo "  from the host's admin kubeconfig with kubecm, so kctx $CLUSTER_NAME then kgp"
    echo "  have unmediated access to this cluster. It landed under the names it was"
    echo "  given before the import -- context $CLUSTER_NAME, cluster $CLUSTER_NAME,"
    echo "  user ${CLUSTER_NAME}-admin -- so there is no kubecm suffix on any of them."
    echo "  Only that one context was written: your current context and every other"
    echo "  cluster in there are unchanged."
    echo "  Admin client certificates do not expire per run the way the sandbox's 12h"
    echo "  token does, so the context stays valid until the next staging-cluster-teardown"
    echo "  -- the setup run after that re-imports it."
  else
    echo "  Your own kubeconfig's full-admin $CLUSTER_NAME context could NOT be imported"
    echo "  (see the warning above), so kctx $CLUSTER_NAME keeps whatever it had before."
    echo "  The cluster is fine either way; run the hinted commands once the cause is"
    echo "  fixed, or re-run this script to retry just this step."
  fi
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

# The cluster is up, so both kubeconfigs are worth writing: the sandbox's
# RBAC-scoped view and the full-admin context in the caller's own kubeconfig,
# both out of one helper fetch (see generate_sandbox_kubeconfig). Either half
# failing does not undo the start: the summary below still reports the cluster
# as up and names each missing half, and the exit status is what tells a caller
# (or a shell &&-chain) that part of the setup did not happen.
#
# main_kubeconfig_failed is set by generate_sandbox_kubeconfig, which owns the
# import; it is declared here because print_summary and the exit status read it.
sandbox_kubeconfig="NOT generated (see the error above)"
sandbox_kubeconfig_failed=0
main_kubeconfig_failed=0
if generate_sandbox_kubeconfig; then
  sandbox_kubeconfig="$SANDBOX_KUBECONFIG_DIR/kubeconfig-$CLUSTER_NAME.yaml (+ the merged view in the same directory)"
else
  sandbox_kubeconfig_failed=1
fi

# Independent of the step above (it goes through the helper's kubectl, not the
# sandbox's scoped credentials) and never fatal: the cluster is up either way,
# and its warning is what reports a branch that could not be applied.
update_master_stack_branch

print_summary "$sandbox_kubeconfig" "$sandbox_kubeconfig_failed" "$main_kubeconfig_failed"

# Non-zero if either half of the kubeconfig step failed, so a shell &&-chain
# does not treat a half-configured setup as success -- the summary above says
# which half it was.
if [ "$sandbox_kubeconfig_failed" -eq 1 ] || [ "$main_kubeconfig_failed" -eq 1 ]; then
  exit 1
fi
