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
#     named `staging-cluster`, written straight into it with three
#     `kubectl config set-*` calls -- see refresh_main_kubeconfig below.
#     Unmediated access is the intent: kubectl against that context is as
#     powerful as the cluster's admin, so `kctx staging-cluster` (a kubecm
#     switch, and kubecm is the user's own tool) is a full-access switch, not a
#     sandbox one. Nothing here imports with kubecm any more;
#   * the agent sandbox keeps exactly the RBAC-scoped view it always had,
#     minted by gen-kubeconfig -- see generate_sandbox_kubeconfig below.
#
# Both come out of ONE read of the host's root-only
# /etc/rancher/rke2/rke2.yaml, through the helper, into an owner-only temporary
# file. That fetched file names the loopback 6443 address, which is only valid
# on the cluster host, so its server is rewritten to the LAN address before
# anything is written out of it; its entry names are ALSO renamed to the final
# ones (context and cluster `staging-cluster`, user `staging-cluster-admin`),
# because the server rewrite and the post-import smoke test both address those
# names, and because they are the names this flow writes into the caller's
# kubeconfig. It changes nothing about the file's lifetime, which never
# outlives the run.
#
# The import writes those entries directly instead of handing the merge to a
# tool: three `kubectl config set-*` calls (cluster, credentials, context), each
# naming the ambient file with an explicit --kubeconfig. `kubecm add` cannot
# perform that write in the installed version (0.35.1): it merges against and
# writes to its own merge SOURCE -- the temporary file it is handed -- rather
# than the ambient kubeconfig, with or without its global --config flag and
# --cover. Its success line named the temp path as what it had written, while the
# ambient context kept one three-generations-old admin certificate (md5
# 03:A3:AD:F0:F9:63:01:D6:53:6C:07:6C:07:5B:0A:80) across three consecutive
# teardown + setup cycles in which the host rotated its admin cert every cycle.
# Every import was therefore a disguised no-op, and the context then presented a
# credential the rebuilt API server rejects: a fully TLS-valid "You must be
# logged in (Unauthorized)". Three set-* calls have no merge source to confuse,
# no candidate path to resolve, no prompt and no output (see
# refresh_main_kubeconfig).
#
# Because every teardown + setup generation mints a NEW cluster CA, that write
# also refreshes the CA and server of that one context; without it, `kctx
# staging-cluster` (a kubecm switch, which refreshes nothing) would keep the
# previous generation's CA and `kgp` would fail with "certificate signed by
# unknown authority". A post-import smoke test (`kubectl auth whoami` against
# the rewritten temp file) supersedes that silent-stale-context class entirely:
# a credential that does not authenticate fails this run's main-kubeconfig
# accounting loudly instead of being left in place. Restraint, encoded here as
# behavior rather than convention: the import never switches the current context
# (nothing carries --current) and never creates one, deletes nothing beyond the
# three entry names it owns (exact-name deletes derived from $CLUSTER_NAME; prod
# and every other cluster hold different names by construction, so none of them
# can be matched), never reads, enumerates or prints anything about the other
# clusters in that file (prod among them), and never echoes kubeconfig material
# or the decoded credential material anywhere -- the temp PEMs are owner-only and
# removed by a trap on every exit path, an interrupt included.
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
# The names the fetched admin kubeconfig's entries are rewritten to BEFORE
# anything reads it (see refresh_main_kubeconfig): the LAN server rewrite and
# the post-import smoke test both address the cluster entry by $CLUSTER_NAME, and
# the smoke test authenticates through the file's current-context, so all of them
# have to already be the final names. Those are the same three names this flow
# writes into the caller's own kubeconfig. One expression, shared with
# print_main_kubeconfig_hint so the hand-run equivalent cannot drift from what
# the script does.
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
# The post-import smoke test asks the API server to confirm the credential just
# written into the caller's kubeconfig. A server that has only just reported
# Ready can still be a moment away from serving authenticated requests on the
# LAN address, so it retries briefly rather than failing a good import on cold-
# boot jitter. 5 x 2s = 10s.
readonly SMOKE_ATTEMPTS=5
readonly SMOKE_SECONDS=2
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

args_description "Start the staging cluster (single-node RKE2 on big-boi-desktop, see nix/mono-flake's staging-rke2 module), wait for its node to report Ready, then write both kubeconfigs for it: the full-admin context staging-cluster in your own kubeconfig (written straight into it with kubectl config as cluster staging-cluster and user staging-cluster-admin, then smoke-tested against the cluster), and the agent sandbox's RBAC-scoped view (with gen-kubeconfig, as cluster-setup does for kind). Then wait for ArgoCD itself to come up and point its master-stack Application at your current monorepo branch. Every root operation happens through the host's staging-rke2-helper, so nothing privileged runs here."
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
# same way `cluster-setup` does for kind, and write the full-admin context into
# the caller's own kubeconfig from the same fetched admin kubeconfig. Two things
# differ from the kind path, both about where the credentials and the address
# come from:
#
#   * the cluster's admin kubeconfig is root-only on the host
#     (--write-kubeconfig-mode=0640) and names 127.0.0.1:6443 as its API
#     server, so it is fetched through the helper's kubectl into an owner-only
#     temporary file. That ONE fetch serves both consumers: gen-kubeconfig runs
#     its ServiceAccount/ClusterRole/ClusterRoleBinding/token steps against it,
#     and refresh_main_kubeconfig below writes the full-admin context out of it;
#   * the kubeconfig the sandbox gets carries --server with the LAN address
#     instead, which the module always puts on the API server's certificate
#     (tlsSan, plus the host's own address), and takes the cluster CA from
#     that same admin kubeconfig.
#
# Everything else -- the RBAC definitions, the token, the per-cluster file and
# the merged view over every cluster -- stays owned by
# nix/agentic-ai-stack/scripts/gen-kubeconfig.sh, and the caller's own kubeconfig
# only ever receives the three exact-name entries refresh_main_kubeconfig
# constructs (see there for why it is a direct write rather than a merge).
#
# The two halves fail INDEPENDENTLY and are accounted for separately: a
# gen-kubeconfig failure is remembered rather than returned early, so the write
# of the full-admin context still happens (it depends on the fetched file, not on
# gen-kubeconfig's output), and each failure is reported on its own by
# print_summary below while the script exits non-zero if either happened.
# Neither is fatal to the cluster: it is up regardless, and the exit status is
# what tells a caller so.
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
  # creates it owner-only. refresh_main_kubeconfig extends this trap with the
  # owner-only PEMs it decodes out of this file.
  # shellcheck disable=SC2064 # intentional: expand the path now, not at exit
  trap "rm -f -- '$admin_kubeconfig'" EXIT INT TERM

  print_status "generating the sandbox's RBAC-scoped kubeconfig for $CLUSTER_NAME"

  # --raw keeps the sensitive fields in the output; only the cluster CA data is
  # ever copied out of it into the sandbox kubeconfig, by gen-kubeconfig, and
  # the import below decodes the admin materials out of it without echoing
  # anything.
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

# The kubeconfig kubectl itself reads, which is therefore the file a write into
# the caller's own kubeconfig has to name: the first component of $KUBECONFIG
# when that is set and non-empty (kubectl documents it as a ':'-separated list
# of files to merge, so the first entry is the one a plain `kubectl config` write
# lands in, and the one a running kubectl trace loads), otherwise kubectl's own
# per-user default, ~/.kube/config. Shared by refresh_main_kubeconfig and
# print_main_kubeconfig_hint so the writes and the hand-run equivalent cannot
# resolve different targets.
main_kubeconfig_path() {
  local path="${KUBECONFIG:-}"

  path="${path%%:*}"
  if [ -z "$path" ]; then
    path="$HOME/.kube/config"
  fi

  printf '%s\n' "$path"
}

# Print the exact commands that perform the main-kubeconfig write by hand, for
# the failure paths below. They mirror what refresh_main_kubeconfig does, one to
# one, and the final line deletes the credential files again -- so the hint stays
# copy-pasteable without any kubeconfig material, and without the decoded
# credential material, ever reaching a terminal, a log or a longer-lived file
# than the run itself.
#
# The three `kubectl config delete-*` lines sit immediately before the writes
# because they are what makes those writes create fresh entries and the smoke
# test meaningful: they clear exactly the three names this flow owns, so a
# previous run cannot leave a stale entry for the set-* calls to edit instead of
# replace. They name only those entries and tolerate an absent one.
print_main_kubeconfig_hint() {
  local host="${TARGET#*@}"
  local admin_kubeconfig="/tmp/${CLUSTER_NAME}-admin.yaml"
  local ca_pem="/tmp/${CLUSTER_NAME}-ca.pem"
  local cert_pem="/tmp/${CLUSTER_NAME}-admin-cert.pem"
  local key_pem="/tmp/${CLUSTER_NAME}-admin-key.pem"
  local main_kubeconfig

  # Resolved, not spelled out: the hint has to write the same file the script
  # does, or a hand-run write lands somewhere kubectl never reads (see
  # main_kubeconfig_path).
  main_kubeconfig="$(main_kubeconfig_path)"

  print_warning "write the full-admin $CLUSTER_NAME context into your own kubeconfig by hand with:"
  print_warning "  umask 077"
  print_warning "  ssh $TARGET $SUDO_PATH -n $HELPER_PATH kubectl config view --raw > $admin_kubeconfig"
  print_warning "  yq eval -i '$KUBECONFIG_RENAME_EXPR' $admin_kubeconfig"
  print_warning "  kubectl --kubeconfig $admin_kubeconfig config set-cluster $CLUSTER_NAME --server https://${host}:6443"
  print_warning "  kubectl --kubeconfig $admin_kubeconfig config view --raw -o jsonpath='{.clusters[0].cluster.certificate-authority-data}' | openssl base64 -d -A > $ca_pem"
  print_warning "  kubectl --kubeconfig $admin_kubeconfig config view --raw -o jsonpath='{.users[0].user.client-certificate-data}' | openssl base64 -d -A > $cert_pem"
  print_warning "  kubectl --kubeconfig $admin_kubeconfig config view --raw -o jsonpath='{.users[0].user.client-key-data}' | openssl base64 -d -A > $key_pem"
  print_warning "  kubectl --kubeconfig $main_kubeconfig config delete-context $CLUSTER_NAME 2>/dev/null || true"
  print_warning "  kubectl --kubeconfig $main_kubeconfig config delete-cluster $CLUSTER_NAME 2>/dev/null || true"
  print_warning "  kubectl --kubeconfig $main_kubeconfig config delete-credentials ${CLUSTER_NAME}-admin 2>/dev/null || true"
  print_warning "  kubectl --kubeconfig $main_kubeconfig config set-cluster $CLUSTER_NAME --server https://${host}:6443 --certificate-authority $ca_pem --embed-certs=true"
  print_warning "  kubectl --kubeconfig $main_kubeconfig config set-credentials ${CLUSTER_NAME}-admin --client-certificate $cert_pem --client-key $key_pem --embed-certs=true"
  print_warning "  kubectl --kubeconfig $main_kubeconfig config set-context $CLUSTER_NAME --cluster $CLUSTER_NAME --user ${CLUSTER_NAME}-admin --namespace default"
  print_warning "  kubectl --kubeconfig $admin_kubeconfig auth whoami; rm -f $admin_kubeconfig $ca_pem $cert_pem $key_pem"
}

# Import the FULL-admin context for this cluster into the caller's own (main,
# ambient) kubeconfig, from the admin kubeconfig generate_sandbox_kubeconfig
# just fetched into an owner-only temporary file. The user's own access is meant
# to be unmediated; the sandbox's limited view is the other half of that design
# and is unaffected by anything here.
#
# Five things are deliberate about how it is done:
#
#   * it is a direct `kubectl config` construction, not a merge tool's import,
#     and that is a fix rather than a preference. `kubecm add` in the installed
#     version (0.35.1) merges against and writes to its own merge SOURCE -- the
#     temporary file it is handed -- instead of the ambient kubeconfig, with or
#     without its global --config flag and --cover: its success line named that
#     temp path as what it had written, while the ambient staging-cluster-admin
#     user kept the SAME three-generations-old admin certificate (md5
#     03:A3:AD:F0:F9:63:01:D6:53:6C:07:6C:07:5B:0A:80) across three consecutive
#     teardown + setup cycles in which the host rotated its admin cert every
#     cycle (latest F0:09:CF:B5:CB:D5:7C:4F:E3:D9:65:CE:ED:56:BE:FE). Every
#     import was a disguised no-op, so the context presented a credential the
#     rebuilt API server rejects: "You must be logged in (Unauthorized)" with
#     TLS fully valid. Three set-* calls with explicit --kubeconfig paths have no
#     merge source to confuse, no candidate path to resolve, no prompt and no
#     output. kubecm stays where it works -- `kctx` (kubecm switch) is the user's
#     own tool and is untouched by this script;
#   * the temporary file is rewritten FIRST, and it is this run's own fetched
#     artifact, not a user config, so editing it is not a write into the caller's
#     kubeconfig -- and it is deleted when this returns (mktemp + trap in
#     generate_sandbox_kubeconfig), so nothing done here can reach the ambient
#     file. Two rewrites, both needed:
#       - its entry names become the final ones: context and cluster to
#         $CLUSTER_NAME, its user to ${CLUSTER_NAME}-admin, with the context's
#         cluster/user references and current-context repointed to match. The
#         server rewrite and the smoke test below both address those names, so
#         they have to be final before either runs. This sets current-context in
#         the FETCHED FILE only -- the smoke test authenticates through it; the
#         ambient file's current context is never touched;
#       - its server address is repointed at the LAN address: rke2.yaml names
#         127.0.0.1:6443, which is only valid on the cluster host. Done after the
#         rename, so it targets $CLUSTER_NAME;
#   * the three entries this flow owns the names of are then deleted from the
#     ambient kubeconfig, immediately before the writes: `kubectl config
#     delete-context`, `delete-cluster` and `delete-credentials`, exact names,
#     each naming the same resolved file (main_kubeconfig_path) as every write
#     below. That is what makes those writes CREATE fresh entries rather than
#     edit whatever a previous run -- or the older import mechanism -- left
#     behind: a surviving stale entry with its old credentials is exactly the
#     failure this replaced. Deletion is exact-name and limited to $CLUSTER_NAME
#     and ${CLUSTER_NAME}-admin, the only names this script ever writes; prod and
#     every other cluster hold different names by construction, so no exact-name
#     delete can reach them. An entry left under any other name (a stale user
#     entry from an old mechanism, say) is deliberately left as harmless clutter
#     instead of being guessed at, and can be removed by hand later with
#     `kubectl config delete-credentials <name>`;
#   * the credential material never reaches a terminal, a log or the process
#     table. It is decoded out of the fetched file into owner-only temp PEMs
#     (mktemp, mode 0600), and the three writes below embed it from there with
#     --embed-certs=true, so the ambient file only ever receives the embedded
#     form. The PEMs are removed as soon as the writes that needed them are
#     done, and by a trap extended in this function on every other exit path, an
#     interrupt included;
#   * every write names its target file explicitly (--kubeconfig, resolved by
#     main_kubeconfig_path to the file kubectl itself reads). Nothing is left to
#     a candidate search, which is what made the previous mechanism write
#     somewhere else entirely while reporting success. The context is set last,
#     and no call carries --current, so the current context is never switched
#     and never created; nothing about any other cluster in that file (prod among
#     them) is read, enumerated or printed -- no kubeconfig content is ever
#     echoed.
#
# A post-import smoke test closes the loop the writes themselves cannot: they are
# silent, so `kubectl auth whoami` is asked of the rewritten temp file -- the very
# credentials just embedded, at the very address they were embedded for -- and a
# credential that does not authenticate is reported loudly, with the hand-run
# hint, instead of being left behind as a context that looks configured.
#
# A failure is never fatal: the cluster itself is up, exactly like
# update_master_stack_branch below, so this warns, prints how to do it by hand
# and returns instead. The caller records that in main_kubeconfig_failed.
refresh_main_kubeconfig() {
  local admin_kubeconfig="$1"
  local host="${TARGET#*@}"
  local temp_context temp_cluster temp_user main_kubeconfig server_url
  local ca_pem cert_pem key_pem attempt smoke_ok decode_failed

  if ! command -v kubectl >/dev/null 2>&1; then
    print_warning "not writing the full-admin $CLUSTER_NAME context into your own kubeconfig: kubectl is not on PATH"
    print_main_kubeconfig_hint
    return 1
  fi

  server_url="https://${host}:6443"

  # The entry names come from the fetched file rather than being assumed:
  # today rke2.yaml's one current-context, context, cluster and user are all
  # called `default`, and nothing here should depend on that staying true. Only
  # names are read. The file is single-context by construction, so a
  # current-context that does not name its one context means something
  # unexpected produced it, and this stops rather than guess.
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
    print_warning "could not read the context, cluster and user names out of the fetched admin kubeconfig, so the $CLUSTER_NAME context was not written into your own kubeconfig"
    print_main_kubeconfig_hint
    return 1
  fi

  # One yq expression (KUBECONFIG_RENAME_EXPR, shared with the hand-run hint)
  # renames every entry in the fetched file to the final names: the server
  # rewrite and the smoke test below both address the cluster entry by
  # $CLUSTER_NAME, the smoke test authenticates through the file's
  # current-context, and those are the names the writes below put into the
  # ambient kubeconfig. The file is one-context by construction, so "every
  # entry" and "that context's entry" are the same thing, and rewriting all of
  # them cannot reach past this run's own temporary file. Nothing is printed:
  # only names change.
  if ! "$YQ" eval -i "$KUBECONFIG_RENAME_EXPR" "$admin_kubeconfig"; then
    print_warning "could not rename the fetched admin kubeconfig's entries to $CLUSTER_NAME / ${CLUSTER_NAME}-admin"
    print_main_kubeconfig_hint
    return 1
  fi

  # The loopback address the fetched file carries is only valid on the cluster
  # host; the LAN address is the one the module puts on the API server's
  # certificate (tlsSan, plus the host's own address). Same derivation as the
  # sandbox --server above, and it targets the cluster entry the rename just
  # created -- which is also what the smoke test then dials.
  if ! kubectl --kubeconfig "$admin_kubeconfig" config set-cluster "$CLUSTER_NAME" \
    --server "$server_url" >/dev/null; then
    print_warning "could not point the fetched admin kubeconfig's $CLUSTER_NAME entry at $server_url"
    print_main_kubeconfig_hint
    return 1
  fi

  # The three names this flow owns are cleared from the ambient kubeconfig
  # immediately before the writes below, so those writes CREATE fresh entries
  # instead of editing whatever a previous run -- or the older import mechanism
  # -- left behind. A surviving stale entry is exactly the failure this replaced:
  # an entry that keeps its old certificate across generations while its name
  # looks current. Each delete is guarded, so an entry that is already absent is
  # a no-op rather than a failure.
  #
  # Only the three names this flow owns are touched: context $CLUSTER_NAME,
  # cluster $CLUSTER_NAME, user ${CLUSTER_NAME}-admin -- all derived from
  # CLUSTER_NAME rather than spelled out, and identical to what the rename above
  # wrote into the fetched file. Prod and every other cluster reference
  # different names by construction, so an exact-name delete cannot reach them.
  # Anything left behind under some other name (a stale user entry from an old
  # mechanism, say) is harmless clutter rather than a guess to make here, and
  # can be removed by hand later with `kubectl config delete-credentials <name>`.
  # Each delete names the same resolved file as every write below, so every step
  # of this flow agrees on one file (see main_kubeconfig_path).
  #
  # A cleanup failure does not abort what follows -- the writes may still succeed
  # -- and the non-fatal accounting plus the warning and hint path absorb a
  # genuine failure.
  main_kubeconfig="$(main_kubeconfig_path)"

  kubectl --kubeconfig "$main_kubeconfig" config delete-context "$CLUSTER_NAME" 2>/dev/null || true
  kubectl --kubeconfig "$main_kubeconfig" config delete-cluster "$CLUSTER_NAME" 2>/dev/null || true
  kubectl --kubeconfig "$main_kubeconfig" config delete-credentials "${CLUSTER_NAME}-admin" 2>/dev/null || true

  # The credential material sits base64-encoded in the fetched kubeconfig. It is
  # decoded here, straight into three owner-only temporary files (mktemp, mode
  # 0600), so the writes below can embed it with --embed-certs=true without any
  # of it ever reaching a terminal, a log or the process table: the jsonpath
  # output is piped, never printed, and only the file names are ever echoed. A
  # material that is missing, or an openssl that is not on PATH, leaves that file
  # empty -- the failed pipeline is recorded rather than aborting here -- and the
  # guard below then refuses to write a partial entry.
  ca_pem=""
  cert_pem=""
  key_pem=""
  if ! { ca_pem="$(mktemp)" && cert_pem="$(mktemp)" && key_pem="$(mktemp)"; }; then
    rm -f -- "$ca_pem" "$cert_pem" "$key_pem"
    print_warning "could not create the owner-only temporary files for the fetched admin kubeconfig's credentials, so the $CLUSTER_NAME context was not written into your own kubeconfig"
    print_main_kubeconfig_hint
    return 1
  fi

  # These three hold credential material until the end of this function, so they
  # go with the fetched kubeconfig on every exit path, an interrupt included
  # (mktemp already creates them owner-only).
  # shellcheck disable=SC2064 # intentional: expand the paths now, not at exit
  trap "rm -f -- '$admin_kubeconfig' '$ca_pem' '$cert_pem' '$key_pem'" EXIT INT TERM

  decode_failed=0
  kubectl --kubeconfig "$admin_kubeconfig" config view --raw \
    -o jsonpath='{.clusters[0].cluster.certificate-authority-data}' 2>/dev/null |
    openssl base64 -d -A >"$ca_pem" || decode_failed=1
  kubectl --kubeconfig "$admin_kubeconfig" config view --raw \
    -o jsonpath='{.users[0].user.client-certificate-data}' 2>/dev/null |
    openssl base64 -d -A >"$cert_pem" || decode_failed=1
  kubectl --kubeconfig "$admin_kubeconfig" config view --raw \
    -o jsonpath='{.users[0].user.client-key-data}' 2>/dev/null |
    openssl base64 -d -A >"$key_pem" || decode_failed=1

  # Lengths only, checked silently: nothing about the content is ever printed.
  if [ "$decode_failed" -eq 1 ] || [ ! -s "$ca_pem" ] || [ ! -s "$cert_pem" ] || [ ! -s "$key_pem" ]; then
    print_warning "could not decode the fetched admin kubeconfig's cluster CA, client certificate and client key (openssl does the decoding; its content is never printed), so the $CLUSTER_NAME context was not written into your own kubeconfig"
    print_main_kubeconfig_hint
    return 1
  fi

  # The writes themselves. Every one of them names its target file explicitly,
  # so there is no candidate path to resolve wrongly, and each carries
  # --embed-certs=true so the ambient file receives the material itself rather
  # than a path into a temporary file that is about to disappear. The names are
  # the ones the rename above wrote into the fetched file; the server is the LAN
  # address, not the loopback address the fetched file carries.
  if ! kubectl --kubeconfig "$main_kubeconfig" config set-cluster "$CLUSTER_NAME" \
    --server "$server_url" \
    --certificate-authority "$ca_pem" \
    --embed-certs=true >/dev/null; then
    print_warning "could not write the $CLUSTER_NAME cluster entry into your own kubeconfig"
    print_main_kubeconfig_hint
    return 1
  fi

  if ! kubectl --kubeconfig "$main_kubeconfig" config set-credentials "${CLUSTER_NAME}-admin" \
    --client-certificate "$cert_pem" \
    --client-key "$key_pem" \
    --embed-certs=true >/dev/null; then
    print_warning "could not write the ${CLUSTER_NAME}-admin user entry into your own kubeconfig"
    print_main_kubeconfig_hint
    return 1
  fi

  # Last, and deliberately without --current: the ambient file's current context
  # is never switched (kctx is the user's switch), and this is the only context
  # this flow writes.
  if ! kubectl --kubeconfig "$main_kubeconfig" config set-context "$CLUSTER_NAME" \
    --cluster "$CLUSTER_NAME" \
    --user "${CLUSTER_NAME}-admin" \
    --namespace default >/dev/null; then
    print_warning "could not write the $CLUSTER_NAME context into your own kubeconfig"
    print_main_kubeconfig_hint
    return 1
  fi

  # The PEMs are now copies of material the ambient file embeds, so they are
  # removed here rather than waiting for the trap: no credential material
  # outlives the writes that needed it. The trap stays as the backstop for the
  # failure paths above.
  rm -f -- "$ca_pem" "$cert_pem" "$key_pem"

  # POST-IMPORT SMOKE TEST. The writes above are silent by design, which is what
  # made the previous mechanism's silent wrong write possible to miss for three
  # generations; this is the loud detector that closes that loop. It asks the
  # rewritten temp file -- the credentials just embedded, at the address they were
  # embedded for -- to confirm them, so a credential the API server rejects is
  # reported here instead of surfacing later as "You must be logged in
  # (Unauthorized)" from `kctx $CLUSTER_NAME`. Bounded, because a server that has
  # only just reported Ready can be a moment away from serving authenticated
  # requests on the LAN address.
  #
  # `auth whoami` (SelfSubjectReview) needs kubectl 1.27+, which this repo's 1.34
  # has; where it is missing, the probe falls back to `kubectl version`, which
  # still fails when the rewritten server cannot be reached or does not trust the
  # embedded CA. Detected once, with a --help that never contacts the cluster.
  smoke_ok=0
  if kubectl --kubeconfig "$admin_kubeconfig" auth whoami --help >/dev/null 2>&1; then
    for ((attempt = 1; attempt <= SMOKE_ATTEMPTS; attempt += 1)); do
      if kubectl --kubeconfig "$admin_kubeconfig" auth whoami >/dev/null 2>&1; then
        smoke_ok=1
        break
      fi
      print_debug "the written $CLUSTER_NAME credential has not authenticated yet (attempt $attempt/$SMOKE_ATTEMPTS)"
      sleep "$SMOKE_SECONDS"
    done
  else
    print_debug "this kubectl has no 'auth whoami'; probing the rewritten server with 'kubectl version' instead"
    for ((attempt = 1; attempt <= SMOKE_ATTEMPTS; attempt += 1)); do
      if kubectl --kubeconfig "$admin_kubeconfig" version >/dev/null 2>&1; then
        smoke_ok=1
        break
      fi
      print_debug "the rewritten server has not answered yet (attempt $attempt/$SMOKE_ATTEMPTS)"
      sleep "$SMOKE_SECONDS"
    done
  fi

  if [ "$smoke_ok" -ne 1 ]; then
    print_error "the full-admin $CLUSTER_NAME credential did not authenticate against $server_url after it was written into your own kubeconfig"
    print_error "the cluster itself is up, but kctx $CLUSTER_NAME would present a credential this API server rejects"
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
    echo "  Your own kubeconfig now has the full-admin $CLUSTER_NAME context, written"
    echo "  straight into it with kubectl config -- cluster $CLUSTER_NAME, user"
    echo "  ${CLUSTER_NAME}-admin, context $CLUSTER_NAME -- every call naming that file"
    echo "  explicitly, so kctx $CLUSTER_NAME then kgp have unmediated access to this"
    echo "  cluster. The credential was smoke-tested against the cluster after it was"
    echo "  written: a run reports loudly instead of quietly leaving a context behind"
    echo "  that cannot authenticate."
    echo "  Only those three entries were written: your current context and every other"
    echo "  cluster in there are unchanged."
    echo "  Admin client certificates do not expire per run the way the sandbox's 12h"
    echo "  token does, so the context stays valid until the next staging-cluster-teardown"
    echo "  -- the setup run after that rewrites it."
  else
    echo "  Your own kubeconfig's full-admin $CLUSTER_NAME context could NOT be written"
    echo "  (see the error above), so kctx $CLUSTER_NAME keeps whatever it had before."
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
