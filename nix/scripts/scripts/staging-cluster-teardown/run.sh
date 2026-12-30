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
#
# THE IDENTITY CHECK runs first of all, because it decides which cluster the rest of
# this script is about: the context's API server host and --target have to be one
# machine, decided from what the host says about itself rather than from how the
# kubeconfig spells it, and the cluster's single node has to agree from its own end
# (see "Identity" in README.md).
#
# BEFORE EITHER, the host is asked -- read-only, through the helper's `status`
# subcommand -- what is left of the cluster: the service state, any leftover rke2
# process, and whether /var/lib/rancher/rke2 and /var/lib/longhorn are still there. A
# cluster that is confirmed gone is a successful no-op, because a second teardown has
# nothing to back up and nothing to delete. Anything else short of a running cluster
# -- a stopped server with either directory still present, a leftover process, an
# unreadable answer -- ends the run with nothing stopped and nothing deleted.
#
# THE BACKUP GATE runs next, before anything is stopped. For every bound claim
# whose volume is enrolled in an enabled `task: backup` RecurringJob it runs that
# job once, on demand, by cloning the CronJob Longhorn derives from it, and then
# proves the backup that run produced three ways: the Backup CR is `Completed`,
# names that volume and snapshot, and carries the job's own RecurringJob label;
# the environment's durable restore index records it at this claim's uid, its
# volume generation and the backupstore creation time; and the
# VolumeSnapshot/VolumeSnapshotContent pair the reconciler prepared for it
# exists exactly once, ready, naming `bak://<volume>/<backup>`. For the claim
# pvc-restore-audit watches, the audit's own ledger on the host must also carry
# the association it witnessed between that snapshot and that backup. An index
# read that comes back as unparseable JSON is never read as fresh or as evidence:
# it is read again, because the reconciler rewrites that object while it records
# backups, and only the gate's own deadline ends the retries. Any failure,
# unreadable or ambiguous answer, identity drift or the overall 30-minute
# deadline expiring ends the run with nothing stopped and nothing deleted.
#
# Those backups are taken from LIVE volumes with every application still running.
# What this proves is that a copy of each volume's current contents reached the
# backup target -- not application consistency, which no script can promise while
# a database keeps writing.
#
# --skip-backup REPLACES THE GATE with an explicit opt-in that says so. The identity
# check and the host status check still run; the teardown then stops and deletes as
# usual, but no backup is taken and no restore index, snapshot pair or audit ledger
# is verified, so every PVC's data -- including every claim an enabled backup job
# protects -- is destroyed unbacked. It is never a fallback for a gate that failed:
# a failed backup is a refusal, not a skip. It is also a bare token: every valued
# spelling, --skip-backup=false included, is refused before parsing, because the
# shared parser reads a --long=value as the flag being set and drops the value.

# kubectl and jq are flake runtime-dependency placeholders (see
# nix/scripts/IMPLEMENTERS.md's "Runtime dependencies"): the declarations below
# keep SC2154 quiet and are rewritten at build time.
: "${EXE_kubectl:=}" # runtime-dependency placeholder, substituted at build time
: "${EXE_jq:=}"      # runtime-dependency placeholder, substituted at build time
# STAGING_CLUSTER_TEARDOWN_KUBECTL redirects every API call at a stub, which is
# how the sibling test.sh harness drives the gate without a cluster.
readonly KUBECTL="${STAGING_CLUSTER_TEARDOWN_KUBECTL:-${EXE_kubectl}}"
readonly JQ="${EXE_jq}"

# Same defaults as staging-cluster-setup; see the notes there.
readonly DEFAULT_TARGET="aidan@big-boi-desktop.lan"
readonly HELPER_PATH="/etc/staging-rke2-helper"
readonly SUDO_PATH="/run/wrappers/bin/sudo"
readonly CLUSTER_NAME="staging-cluster"
readonly SSH_OPTS=(-o ConnectTimeout=10)
# staging-cluster-setup writes exactly this context name into the caller's own
# kubeconfig, so naming it is naming the staging cluster rather than whatever
# context happens to be current.
readonly DEFAULT_KUBE_CONTEXT="$CLUSTER_NAME"

# Longhorn's own vocabulary, which the gate reads and never writes.
readonly LONGHORN_NS="longhorn-system"
readonly LONGHORN_DRIVER="driver.longhorn.io"
readonly GROUP_LABEL_PREFIX="recurring-job-group.longhorn.io"
readonly JOB_LABEL_PREFIX="recurring-job.longhorn.io"
# The one key under the job prefix that is not a job name: the claim-to-volume
# sync marker. A RecurringJob selects volumes, so no volume label carries it.
readonly JOB_SOURCE_NAME="source"
# Longhorn's automatic group: applied to every volume that carries no recurring-job
# label, so it is never an enrollment.
readonly DEFAULT_JOB_GROUP="default"
readonly BACKUP_TASK="backup"
# Every other Backup state is either still running or a failure.
readonly BACKUP_TERMINAL_STATES="Completed Error Failed Unknown"
# Longhorn derives one CronJob per RecurringJob, named after it, and that
# CronJob's jobTemplate is the only supported way to run the job on demand:
# cloning it keeps the job's image, arguments, parameters and retention instead
# of guessing them here.
readonly CRONJOB_NAME_PREFIX="recurring-job-"
# kubectl marks a Job created with --from=cronjob/<name> with a controller owner
# reference to that CronJob (batch/v1, its name and uid). That reference is what ties
# the run this gate started to the template it came from, so it is required literally
# and any other owner -- none, one that is not this CronJob, or more than one -- is a
# Job this gate cannot account for.
readonly CLONE_OWNER_API_VERSION="batch/v1"
readonly CLONE_OWNER_KIND="CronJob"

# restore-scanner's CSI half: the durable restore index and the prepared
# wrappers, both of them the reconciler's, never this script's.
readonly MIURA_NS="miura"
readonly CSI_CONFIGMAP="restore-csi-config"
readonly CSI_SECRET="restore-csi-credentials"
readonly CSI_ACCESS_KEY_ID="RESTORE_CSI_ACCESS_KEY_ID"
readonly CSI_SECRET_ACCESS_KEY="RESTORE_CSI_SECRET_ACCESS_KEY"
readonly CSI_MANAGED_LABEL="restore-csi.miura.io/managed"
readonly CSI_ENVIRONMENT_LABEL="restore-csi.miura.io/environment"
readonly CSI_CLAIM_LABEL="restore-csi.miura.io/claim"
readonly CSI_BACKUP_LABEL="restore-csi.miura.io/backup"
readonly CSI_SOURCE_VOLUME_ANNOTATION="restore-csi.miura.io/source-volume"
readonly CSI_MANAGED_BY="restore-scanner"
readonly CSI_RETAIN_POLICY="Retain"
readonly CSI_HANDLE_SCHEME="bak://"
# restoreindex.Version, the only document schema version the reconciler writes.
readonly CSI_INDEX_VERSION="1"

# pvc-restore-audit: staging-only, and the half of the evidence a teardown
# cannot delete.
readonly AUDIT_NS="restore-audit"
readonly AUDIT_DEPLOYMENT="pvc-restore-audit"
readonly AUDIT_LEDGER_FILE="ledger.json"
readonly AUDIT_BLOCK_FILE="block.json"

# The gate's one overall deadline, and the cadence every wait polls at. Both are
# overridable so the harness can expire a wait in seconds.
readonly GATE_DEADLINE="${STAGING_CLUSTER_TEARDOWN_GATE_DEADLINE:-1800}"
readonly POLL_INTERVAL="${STAGING_CLUSTER_TEARDOWN_POLL_INTERVAL:-5}"
# One index read schedules one pod; it never gets to eat the whole deadline.
readonly INDEX_READ_BUDGET=180
readonly INDEX_IMAGE="${STAGING_CLUSTER_TEARDOWN_INDEX_IMAGE:-rclone/rclone:1.75.1}"

TARGET="$DEFAULT_TARGET"
KUBE_CONTEXT="$DEFAULT_KUBE_CONTEXT"
# The gate is the default. --skip-backup is the only way past it, and only by asking
# for it: nothing here turns a gate failure into one.
SKIP_BACKUP=false

args_description "Stop and tear down the staging cluster (single-node RKE2 on big-boi-desktop), deleting its data directories: every Longhorn volume and every PVC's data on it is lost. Every root operation happens through the host's staging-rke2-helper, so nothing privileged runs here. The helper's read-only status subcommand is asked first: a host that reports no running server, no leftover rke2 process and neither data directory is already torn down, so that run succeeds without touching anything. A fail-closed gate runs next: for every bound claim whose volume is enrolled in an enabled task=backup RecurringJob it runs that job once, on demand, by cloning the CronJob Longhorn derives from it, and proves the backup that run produced against the backup target's restore index, the snapshot pair prepared for it and (for the audited claim) the pvc-restore-audit ledger. Any failure, or the 30-minute deadline expiring, stops the run with nothing stopped and nothing deleted. With --skip-backup the backup gate does not run at all: the identity and host-status checks still do, and the teardown then deletes every PVC's data, including every claim an enabled backup job protects, without any backup or restore readiness being verified."
args_example "$(basename "$0")"
args_example "$(basename "$0") --target aidan@192.168.86.40"
args_value "-t" "--target" TARGET "SSH-TARGET" "user@host of the NixOS machine that carries the cluster (default: $DEFAULT_TARGET)"
args_value "-c" "--kube-context" KUBE_CONTEXT "CONTEXT" "kubeconfig context with admin access to the cluster being torn down (default: $DEFAULT_KUBE_CONTEXT, the name staging-cluster-setup writes). Every API call the backup gate makes names it explicitly, so the ambient current context is never used, and its API server and node have to match --target"
args_flag "" "--skip-backup" SKIP_BACKUP "Stop and delete without taking or verifying a backup first. Every PVC's data, including every claim an enabled Longhorn backup job protects, is destroyed unbacked and nothing recovers it. The identity and host-status checks still run, and a failed backup gate is never turned into a skip. It takes no value: any --skip-backup=<value> spelling, =false included, is refused rather than read as a skip"

# refuse_valued_skip_backup ARG... - --skip-backup is a bare token. A --long=value
# spelling sets the flag anyway and drops the value, so `--skip-backup=false` arms the
# bypass too: every valued spelling is refused before parsing.
refuse_valued_skip_backup() {
  local arg
  for arg in "$@"; do
    case "$arg" in
    --skip-backup=*)
      print_error "--skip-backup takes no value, so '${arg}' is refused: it is a bare opt-in that skips the backup gate, and '=false' or any other value would skip it all the same"
      print_error "pass --skip-backup on its own to skip the gate, or leave it out to run it"
      return 1
      ;;
    esac
  done
  return 0
}

if ! refuse_valued_skip_backup "$@"; then
  exit 2
fi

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

#--- What the host still carries ---------------------------------------------

# The helper's last status report, once read_helper_status has accepted one.
HELPER_STATUS_SERVICE=""
HELPER_STATUS_PROCESSES=""
HELPER_STATUS_RKE2_DATA=""
HELPER_STATUS_LONGHORN_DATA=""
HELPER_STATUS_STATE=""

# CLUSTER_ALREADY_GONE - the host answered that nothing of the cluster is left, so
# this run has nothing to stop, back up or delete.
CLUSTER_ALREADY_GONE=false

# refuse_helper_status - the one message every unusable status report gets.
refuse_helper_status() {
  print_error "$HELPER_PATH status on $TARGET did not answer the five key=value lines this script reads, so there is no way to tell whether the cluster is already gone"
  print_error "a helper installed before it gained the status subcommand looks exactly like this: rebuild $TARGET with kubernetesAdmin.stagingRke2.enable = true, then re-run this"
  print_error "nothing was stopped and nothing was deleted"
}

# read_helper_status REPORT - accept the helper's read-only status report, or refuse
# it. The shape is fixed on purpose: five key=value lines in this order, service,
# processes, data-dir-rke2, data-dir-longhorn, state. A helper this script did not
# drive, or one that answered something else, is never read as "torn down".
read_helper_status() {
  local report="$1"
  local -a keys=(service processes data-dir-rke2 data-dir-longhorn state)
  local -a lines=()
  local index

  mapfile -t lines <<<"$report"
  if [[ "${#lines[@]}" -ne "${#keys[@]}" ]]; then
    refuse_helper_status
    return 1
  fi
  for index in "${!keys[@]}"; do
    if [[ "${lines[index]}" != "${keys[index]}="* ]]; then
      refuse_helper_status
      return 1
    fi
  done

  HELPER_STATUS_SERVICE="${lines[0]#service=}"
  HELPER_STATUS_PROCESSES="${lines[1]#processes=}"
  HELPER_STATUS_RKE2_DATA="${lines[2]#data-dir-rke2=}"
  HELPER_STATUS_LONGHORN_DATA="${lines[3]#data-dir-longhorn=}"
  HELPER_STATUS_STATE="${lines[4]#state=}"

  case "$HELPER_STATUS_STATE" in
  present | absent | incomplete) ;;
  *)
    print_error "$HELPER_PATH status on $TARGET reported state='${HELPER_STATUS_STATE}', which this script does not know: nothing was stopped and nothing was deleted"
    return 1
    ;;
  esac
}

# cluster_is_gone - true only when the reported facts agree that nothing of the
# cluster is left: a server that is not up, no leftover rke2 process, and neither
# data directory present. It reads the facts rather than the state word, so a report
# that contradicts itself is refused instead of believed.
cluster_is_gone() {
  case "$HELPER_STATUS_SERVICE" in
  inactive | failed) ;;
  *) return 1 ;;
  esac
  if [[ "$HELPER_STATUS_PROCESSES" != "0" ]]; then
    return 1
  fi
  if [[ "$HELPER_STATUS_RKE2_DATA" != "absent" ]]; then
    return 1
  fi
  [[ "$HELPER_STATUS_LONGHORN_DATA" == "absent" ]]
}

# report_leftovers - name what the helper reported and what to do about it. Used
# only where the classification refused, so nothing has been stopped or deleted.
report_leftovers() {
  print_error "the staging cluster on $TARGET is neither running nor confirmed gone, so this refuses to guess: nothing was stopped and nothing was deleted"
  print_error "$HELPER_PATH status answered service=${HELPER_STATUS_SERVICE} processes=${HELPER_STATUS_PROCESSES} data-dir-rke2=${HELPER_STATUS_RKE2_DATA} data-dir-longhorn=${HELPER_STATUS_LONGHORN_DATA} state=${HELPER_STATUS_STATE}"
  print_error "a stopped server with either data directory still there is a half-finished teardown: bring the cluster back up with staging-cluster-setup and re-run this, so the backup gate runs before anything is deleted, or delete /var/lib/rancher/rke2 and /var/lib/longhorn on $TARGET by hand if that data is expendable"
  print_error "a leftover rke2 process, or an answer the helper could not read, is a host to look at: ssh $TARGET sudo journalctl -u rke2-server -n 100"
}

# check_cluster_state - what the host still carries of the cluster, asked after the
# host and its helper are known to answer and before a kubeconfig or the backup gate
# is needed. Only a confirmed-absent cluster skips the gate: anything the helper could
# not read, and a stopped server with data left, ends the run with nothing touched.
check_cluster_state() {
  local report

  if ! report="$(helper_ssh status)"; then
    print_error "$HELPER_PATH status failed on $TARGET, so there is no way to tell whether the cluster is already gone"
    print_error "a helper installed before it gained the status subcommand answers 'unknown subcommand: status', which is what this looks like: rebuild $TARGET with kubernetesAdmin.stagingRke2.enable = true, then re-run this"
    print_error "nothing was stopped and nothing was deleted"
    return 1
  fi
  if ! read_helper_status "$report"; then
    return 1
  fi

  if [[ "$HELPER_STATUS_STATE" == "absent" ]]; then
    if ! cluster_is_gone; then
      report_leftovers
      return 1
    fi
    print_status "the staging cluster on $TARGET is already torn down: the server is not running, no rke2 process remains, and neither /var/lib/rancher/rke2 nor /var/lib/longhorn is on the host"
    print_status "nothing was stopped, nothing was backed up and nothing was deleted"
    CLUSTER_ALREADY_GONE=true
    return 0
  fi

  if [[ "$HELPER_STATUS_STATE" != "present" ]]; then
    report_leftovers
    return 1
  fi

  if [[ "$SKIP_BACKUP" == true ]]; then
    print_status "the staging cluster on $TARGET is still there (server ${HELPER_STATUS_SERVICE}); --skip-backup is set, so no backup runs before it is stopped"
    return 0
  fi

  print_status "the staging cluster on $TARGET is still there (server ${HELPER_STATUS_SERVICE}); the backup gate runs before anything is stopped"
  return 0
}

print_summary() {
  local values_dir="$PERSONAL_MONOREPO_LOCATION/kubernetes/argocd/configuration-data/$CLUSTER_NAME"
  local entry

  echo ""
  print_status "staging cluster torn down on $TARGET"
  echo ""
  if [[ "$SKIP_BACKUP" == true ]]; then
    echo "  No backup was taken and no restore readiness was verified: --skip-backup"
    echo "  skipped the backup gate, so nothing recovers any data deleted with this"
    echo "  cluster, including claims an enabled Longhorn backup job protects."
    echo ""
  elif [[ "${#VERIFIED_BACKUPS[@]}" -gt 0 ]]; then
    echo "  Backed up and verified before the stop, from the live volume:"
    for entry in "${VERIFIED_BACKUPS[@]}"; do
      echo "    $entry"
    done
    echo "  Those backups are in the backup target, their prepared snapshots are"
    echo "  retained, and the restore index records them."
    echo ""
  fi
  echo "  Deleted on the host: /var/lib/rancher/rke2 (etcd data, manifests, kubeconfig)"
  echo "                       /var/lib/longhorn    (every Longhorn replica and volume)"
  echo ""
  echo "  Gone with them: every PVC's data on $CLUSTER_NAME. This was intentional --"
  echo "  the cluster is treated as ephemeral, so nothing recovers that data."
  echo ""
  if [[ "$AUDIT_PRESENT" == true ]]; then
    echo "  Kept: ${AUDIT_DIR_PATH}, the pvc-restore-audit ledger the restore of"
    echo "  ${AUDIT_NS}/${AUDIT_CLAIM} is checked against."
    echo ""
  fi
  echo "  Comes back on the next staging-cluster-setup: the RKE2 server itself, ArgoCD"
  echo "  (bootstrapped from the manifests the module writes) and everything the"
  echo "  master-stack Application declares in"
  echo "  $values_dir"
  echo ""
}

#--- kubectl plumbing -------------------------------------------------------

# kc - kubectl against the named context, with a request timeout so no single
# API call can hang the gate on a wedged apiserver.
kc() {
  "$KUBECTL" --context "$KUBE_CONTEXT" --request-timeout=30s "$@"
}

# target_host - the host part of --target, which is the host staging-cluster-setup
# writes into the API server URL of the context this gate addresses.
target_host() {
  printf '%s' "${TARGET#*@}"
}

# normalize_host - lowercase, minus one trailing root label: the only two
# spellings of a name that DNS itself treats as one name. Nothing else is folded,
# so no name is ever shortened into, or extended out of, another.
normalize_host() {
  local host="${1,,}"
  printf '%s' "${host%.}"
}

# is_ip_literal - a dotted-quad IPv4 or a colon-bearing IPv6 address: an address
# belongs to a machine or it does not, with no resolver in between.
is_ip_literal() {
  local value="$1"
  if [[ "$value" == *:* ]]; then
    return 0
  fi
  [[ "$value" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]]
}

# array_has WORD WORD... - WORD is exactly one of the words that follow, compared
# as host names are (see normalize_host).
array_has() {
  local needle word
  needle="$(normalize_host "$1")"
  shift
  for word in "$@"; do
    if [[ "$(normalize_host "$word")" == "$needle" ]]; then
      return 0
    fi
  done
  return 1
}

# The machine at --target is the only authority on what it is called: an ssh config
# alias, a search domain and a stale record all leave ssh's own target string
# something other than the machine's name. So the host is asked, over the same ssh
# command the helper runs through, for the names it answers to and the addresses it
# holds -- `name` and `addr` lines, nothing else. /proc/sys/kernel/hostname is the one
# name that is always there; hostname(1) adds the domain form a resolver would use.
REMOTE_IDENTITY_PROBE=$(
  cat <<'PROBE'
for name in "$(cat /proc/sys/kernel/hostname 2>/dev/null)" "$(hostname 2>/dev/null)" "$(hostname -f 2>/dev/null)"; do
  [ -n "$name" ] && printf "name %s\n" "$name"
done
ip -o addr show scope global 2>/dev/null | while read -r index device family address remainder; do
  printf "addr %s\n" "${address%%/*}"
done
PROBE
)
readonly REMOTE_IDENTITY_PROBE

# What --target last said about itself, filled by remote_identity.
REMOTE_NAMES=()
REMOTE_ADDRS=()

# remote_identity - read the machine's own names and addresses. Fails when the host
# cannot be asked, or answers with nothing to compare: a name this check could not
# confirm against the machine is exactly what it refuses.
remote_identity() {
  local out kind value
  REMOTE_NAMES=()
  REMOTE_ADDRS=()
  # shellcheck disable=SC2029 # expanded locally on purpose: the remote shell is handed the whole assembled probe
  if ! out="$(ssh "${SSH_OPTS[@]}" "$TARGET" "$REMOTE_IDENTITY_PROBE" 2>/dev/null)"; then
    print_error "could not ask $TARGET what it calls itself over ssh, so no name other than its own can be shown to be that machine"
    print_error "check that ssh $TARGET runs a command from this machine, then re-run"
    return 1
  fi
  while IFS=' ' read -r kind value; do
    case "${kind:-}" in
    name)
      if [[ -n "${value:-}" ]]; then
        REMOTE_NAMES+=("$value")
      fi
      ;;
    addr)
      if [[ -n "${value:-}" ]]; then
        REMOTE_ADDRS+=("$value")
      fi
      ;;
    esac
  done <<<"$out"
  if [[ "${#REMOTE_NAMES[@]}" -eq 0 ]]; then
    print_error "$TARGET answered the identity check with no hostname, so the API server's name has no name of the machine's own to be checked against"
    return 1
  fi
  if [[ "${#REMOTE_ADDRS[@]}" -eq 0 ]]; then
    print_error "$TARGET reported no address of its own ('ip -o addr show scope global' printed none), so an API server address cannot be shown to be that machine"
    print_error "an answer with no address is unproven rather than a mismatch: fix that host's networking, or address it by a name it answers to"
    return 1
  fi
  return 0
}

# api_server_matches_target HOST - HOST, the host of the API server URL the context
# names, is the machine at --target. It is that machine when the machine itself
# answers to that name or holds that address, which are the only two things this
# gate accepts as one machine. A name that would have to be shortened, given a
# domain, or handed to a resolver to become one of those is refused: a second
# machine can answer to the shortened form, and this is the check that separates
# them.
api_server_matches_target() {
  local host="$1"
  if ! remote_identity; then
    return 1
  fi
  if array_has "$host" "${REMOTE_NAMES[@]}"; then
    print_status "cluster identity: ${TARGET} reports '${host}' as a name of its own"
    return 0
  fi
  if is_ip_literal "$host"; then
    if array_has "$host" "${REMOTE_ADDRS[@]}"; then
      print_status "cluster identity: ${TARGET} holds address ${host}"
      return 0
    fi
  fi
  print_error "context '${KUBE_CONTEXT}' points at ${host}, but ${TARGET} reports itself as '${REMOTE_NAMES[*]}' holding '${REMOTE_ADDRS[*]}': those are different machines, and this gate will not decide which cluster to destroy from a mismatched pair"
  print_error "pass --target as the machine the context addresses (staging-cluster-setup writes https://<target host>:6443), or --kube-context for the context of the cluster you do mean"
  return 1
}

# verify_node_identity NODE_JSON NODE_NAME - the cluster behind the context runs on
# the machine at --target. Its one node has to agree from its own end: the name
# kubelet registered for it has to be a name the machine answers to, and at least one
# of the addresses it reports has to be one the machine holds. A node that reports no
# address is unproven, not a match.
verify_node_identity() {
  local node_json="$1" node_name="$2" node_ident found
  local -a node_names=() node_addrs=()
  mapfile -t node_names < <(
    printf '%s' "$node_json" | "$JQ" -r '
      [ .items[0].metadata.name // "",
        ( (.items[0].status.addresses // [])[] | select(.type == "Hostname") | .address // "" ) ]
      | .[] | select(. != "")'
  )
  mapfile -t node_addrs < <(
    printf '%s' "$node_json" | "$JQ" -r '
      [ (.items[0].status.addresses // [])[]
        | select(.type == "InternalIP" or .type == "ExternalIP") | .address // "" ]
      | .[] | select(. != "")'
  )
  found=false
  for node_ident in "${node_names[@]}"; do
    if array_has "$node_ident" "${REMOTE_NAMES[@]}"; then
      found=true
      break
    fi
  done
  if [[ "$found" != true ]]; then
    print_error "context '${KUBE_CONTEXT}' holds node '${node_name}', which is not a name ${TARGET} answers to ('${REMOTE_NAMES[*]}'): the cluster behind this context is not the one running on $TARGET"
    return 1
  fi
  found=false
  for node_ident in "${node_addrs[@]}"; do
    if array_has "$node_ident" "${REMOTE_ADDRS[@]}"; then
      found=true
      break
    fi
  done
  if [[ "$found" != true ]]; then
    print_error "context '${KUBE_CONTEXT}' holds node '${node_name}', which reports the address(es) '${node_addrs[*]:-none}', and none of those is one ${TARGET} holds ('${REMOTE_ADDRS[*]}'): the cluster behind this context is not the one running on $TARGET"
    return 1
  fi
  return 0
}

# context_server - the API server URL of --kube-context's own cluster. Fails
# when the context is absent or repeated, because one name is what this gate
# addresses and a guess is what it refuses. Its value is read through a command
# substitution, so what it reports goes to stderr: on stdout it would be captured
# as the value and never reach the operator.
context_server() {
  local view count cluster
  if ! view="$("$KUBECTL" config view -o json 2>/dev/null)"; then
    print_error "could not read the kubeconfig with $KUBECTL config view" >&2
    return 1
  fi
  # shellcheck disable=SC2016 # single-quoted on purpose: this is jq syntax, not shell
  count="$(printf '%s' "$view" | "$JQ" -r --arg ctx "$KUBE_CONTEXT" \
    '[ .contexts[]? | select(.name == $ctx) ] | length')" || return 1
  if [[ "$count" -ne 1 ]]; then
    print_error "the kubeconfig holds ${count} contexts named '${KUBE_CONTEXT}': this gate addresses one context by name and will not guess the cluster of a missing or repeated entry" >&2
    return 1
  fi
  # shellcheck disable=SC2016 # single-quoted on purpose: this is jq syntax, not shell
  cluster="$(printf '%s' "$view" | "$JQ" -r --arg ctx "$KUBE_CONTEXT" \
    '[ .contexts[] | select(.name == $ctx) | .context.cluster ] | first // ""')" || return 1
  if [[ -z "$cluster" ]]; then
    print_error "context '${KUBE_CONTEXT}' names no cluster" >&2
    return 1
  fi
  # shellcheck disable=SC2016 # single-quoted on purpose: this is jq syntax, not shell
  printf '%s' "$view" | "$JQ" -r --arg cluster "$cluster" \
    '[ .clusters[]? | select(.name == $cluster) | .cluster.server ] | first // ""'
}

# verify_cluster_identity - the gate talks to one cluster, named by context and
# pinned to --target: the context's API server has to be that machine, and the
# cluster's single node has to be that machine's. Anything else is a cluster the
# caller did not ask to destroy.
verify_cluster_identity() {
  local server host node_json node_count node_name
  if ! server="$(context_server)"; then
    return 1
  fi
  if [[ -z "$server" ]]; then
    print_error "context '${KUBE_CONTEXT}' names a cluster with no server URL, so there is nothing to compare against $TARGET"
    return 1
  fi
  host="${server#*://}"
  host="${host%%/*}"
  host="${host%%:*}"
  if [[ -z "$host" || "$host" == *"["* ]]; then
    print_error "the API server of context '${KUBE_CONTEXT}' is '${server}', whose host this gate cannot compare with $(target_host)"
    return 1
  fi
  host="$(normalize_host "$host")"
  if ! api_server_matches_target "$host"; then
    return 1
  fi

  if ! node_json="$(kc get nodes -o json 2>/dev/null)"; then
    print_error "the API server of context '${KUBE_CONTEXT}' (${server}) did not answer: the cluster may be down, or its credential may be stale"
    print_error "there is nothing to back up either way, so nothing is stopped; re-run staging-cluster-setup if the cluster is meant to be up"
    return 1
  fi
  node_count="$(printf '%s' "$node_json" | "$JQ" -r '(.items // []) | length')" || return 1
  if [[ "$node_count" -ne 1 ]]; then
    print_error "context '${KUBE_CONTEXT}' holds ${node_count} nodes: ${CLUSTER_NAME} is a single-node cluster, so this is not the cluster this script tears down"
    return 1
  fi
  node_name="$(printf '%s' "$node_json" | "$JQ" -r '.items[0].metadata.name // ""')" || return 1
  if ! verify_node_identity "$node_json" "$node_name"; then
    return 1
  fi
  print_status "cluster identity: context '${KUBE_CONTEXT}' answers at ${server}, and the node it holds (${node_name}) is the machine ${TARGET} names"
  return 0
}

#--- The gate's one deadline ------------------------------------------------

GATE_STARTED=0
RUN_ID=""
GATE_STATE_FILE=""

# remaining_seconds - whole seconds left of the gate's one overall budget.
remaining_seconds() {
  printf '%s' "$((GATE_DEADLINE - (SECONDS - GATE_STARTED)))"
}

# deadline_expired - true once the gate's budget is spent. Every wait goes
# through this, so a slow backup, a slow reconciler tick and a slow ledger write
# all draw on the same 30 minutes instead of adding up.
deadline_expired() {
  [[ "$(remaining_seconds)" -le 0 ]]
}

#--- Discovery: which claims are backed up, and by which job ---------------

PVC_LIST=""
PV_LIST=""
VOLUME_LIST=""
JOB_LIST=""

JQ_PRELUDE=$(
  cat <<'JQ'
def byName($items): reduce $items[] as $item ({}; .[$item.metadata.name] = $item);
def prefixed($labels; $prefix):
  [ $labels | to_entries[]
    | select(.key | startswith($prefix))
    | { name: (.key | ltrimstr($prefix)), value: .value } ];
def usable($job): (($job.spec.task // "") == $task) and (($job.spec.enabled // true) != false);
def groupJobs($groups; $jobsByName):
  [ $jobsByName | to_entries[]
    | .value as $job
    | select(usable($job))
    | select(any(($job.spec.groups // [])[]; . as $group | $groups | index($group) != null))
    | $job.metadata.name ];
def pinnedJobs($pinned; $jobsByName):
  [ $pinned[] as $name
    | ($jobsByName[$name] // null)
    | select(. != null)
    | select(usable(.))
    | .metadata.name ];
def pinnedProblems($pinned; $jobsByName):
  [ $pinned[] as $name
    | ($jobsByName[$name] // null) as $job
    | if $job == null then
        "it pins RecurringJob \($name), which is not in \($longhorn_ns)"
      elif ($job.spec.task // "") != $task then
        "it pins RecurringJob \($name), which is task \($job.spec.task // "none"), not \($task)"
      elif ($job.spec.enabled // true) == false then
        "it pins RecurringJob \($name), which is disabled"
      else empty end ];
JQ
)
readonly JQ_PRELUDE

CLAIM_SELECTION=$(
  cat <<'JQ'

(.[0].items) as $claims
| (.[1].items) as $pvs
| (.[2].items) as $volumes
| (.[3].items) as $jobs
| byName($pvs) as $pvByName
| byName($volumes) as $volumesByName
| byName($jobs) as $jobsByName
| $claims[]
| select(.status.phase == "Bound")
| select((.spec.volumeName // "") != "")
| . as $claim
| ($pvByName[$claim.spec.volumeName] // null) as $pv
| (if $pv == null then {} else ($pv.spec.csi // {}) end) as $csi
| (if $pv == null then "unreadable"
   elif ($csi.driver // "") == $driver then "longhorn"
   else "other" end) as $kind
| select($kind != "other")
| ($csi.volumeHandle // "") as $volume
| ($volumesByName[$volume] // null) as $volumeCR
| (if $volumeCR == null then {} else ($volumeCR.metadata.labels // {}) end) as $labels
| prefixed($labels; $group_prefix) as $groupEntries
| [ prefixed($labels; $job_prefix)[] | select(.name != $source_name) ] as $jobEntries
| [ $groupEntries[] | select(.name != $default_group) ] as $explicitGroupEntries
| [ $groupEntries[] | select(.name == $default_group) ] as $defaultGroupEntries
| [ $explicitGroupEntries[] | select(.value == "enabled") | .name ] as $groups
| [ $jobEntries[] | select(.value == "enabled") | .name ] as $pinned
| [ $explicitGroupEntries[] | select(.value != "enabled") ] as $disabledGroups
| [ $jobEntries[] | select(.value != "enabled") ] as $disabledJobs
| [ (if $kind == "unreadable" then
       "its PersistentVolume \($claim.spec.volumeName) is not in the cluster's PV list, so its storage driver cannot be read"
     else empty end),
    (if $kind == "longhorn" and $volume == "" then
       "its Longhorn PersistentVolume carries no CSI volume handle"
     else empty end),
    (if $kind != "unreadable" and $volume != "" and $volumeCR == null then
       "its Longhorn volume \($volume) is not in \($longhorn_ns), so what selects it cannot be read"
     else empty end),
    (pinnedProblems($pinned; $jobsByName)[]),
    ([ $groups[] as $group
       | select((groupJobs([$group]; $jobsByName) | length) == 0)
       | "its volume is in group \($group), which holds no enabled task=\($task) RecurringJob" ][])
  ] as $problems
| ((groupJobs($groups; $jobsByName) + pinnedJobs($pinned; $jobsByName)) | unique) as $attached
| (if $kind == "unreadable" then "error"
   elif ($problems | length) > 0 then "error"
   elif ($attached | length) > 1 then "error"
   elif ($attached | length) == 1 then "enrolled"
   elif (($explicitGroupEntries | length) + ($jobEntries | length)) == 0 then "unenrolled"
   else "opted-out" end) as $decision
| (if $decision == "enrolled" then ""
   elif $decision == "unenrolled" then
     (if ($defaultGroupEntries | length) > 0 then
        "its volume carries only the \($default_group) recurring-job group, which Longhorn applies to every volume with no recurring-job label and which is never enrollment"
      else
        "its volume carries no recurring-job label, so no backup job selects it"
      end)
   elif $decision == "opted-out" then
     "every recurring-job label on its volume is disabled (\(($disabledGroups + $disabledJobs) | map("\(.name)=\(.value)") | join(", ")))"
   elif ($problems | length) > 0 then
     ($problems | join("; "))
   elif ($attached | length) > 1 then
     "it is enrolled in \($attached | length) backup jobs (\($attached | join(", "))), so an on-demand backup cannot be attributed to exactly one of them"
   else
     "its recurring-job labels name no enabled task=\($task) RecurringJob"
   end) as $detail
| (if $decision == "enrolled" then
     "cron \($jobsByName[$attached[0]].spec.cron // "none"), retain \($jobsByName[$attached[0]].spec.retain // 0)"
     + (if ($defaultGroupEntries | length) > 0 then
          "; its volume also carries the \($default_group) recurring-job group, which Longhorn applies to every volume with no recurring-job label and which is never enrollment"
        else "" end)
   else "" end) as $summary
| [ $decision,
    $claim.metadata.namespace,
    $claim.metadata.name,
    ($claim.metadata.uid // ""),
    $volume,
    ($attached | join(",")),
    $detail,
    ($volumeCR.status.state // "unknown"),
    $summary
  ]
| join("\u001f")
JQ
)
readonly CLAIM_SELECTION

ORPHAN_SELECTION=$(
  cat <<'JQ'

def byName($items): reduce $items[] as $item ({}; .[$item.metadata.name] = $item);
(.[0].items) as $claims
| (.[1].items) as $pvs
| byName($pvs) as $pvByName
| ([ $claims[] | select(.status.phase == "Bound") | .spec.volumeName ] | unique) as $boundPvs
| ([ $pvs[] | select(.metadata.name as $name | $boundPvs | index($name)) | .spec.csi.volumeHandle // empty ] | unique) as $boundVolumes
| .[2].items[]
| select((.metadata.name as $name | $boundVolumes | index($name)) == null)
| [ ((.metadata.labels // {}) | to_entries[]
     | select((.key | startswith($group_prefix) or startswith($job_prefix))
              and .key != ($group_prefix + $default_group)))] as $backupLabels
| select(($backupLabels | length) > 0)
| [ .metadata.name,
    ($backupLabels | map("\(.key)=\(.value)") | join(", ")) ]
| @tsv
JQ
)
readonly ORPHAN_SELECTION

# collect_cluster_state - the four reads the selection is computed from, one
# each: a claim is judged against one moment, not against a volume list that
# moved underneath it.
collect_cluster_state() {
  if ! PVC_LIST="$(kc get pvc --all-namespaces -o json 2>/dev/null)"; then
    print_error "could not list the cluster's PVCs: without them there is no way to tell which volumes are protected, so nothing is torn down"
    return 1
  fi
  if ! PV_LIST="$(kc get pv -o json 2>/dev/null)"; then
    print_error "could not list the cluster's PersistentVolumes, so no claim's storage driver can be established"
    return 1
  fi
  if ! VOLUME_LIST="$(kc -n "$LONGHORN_NS" get volumes.longhorn.io -o json 2>/dev/null)"; then
    print_error "could not list Longhorn volumes in ${LONGHORN_NS}: their recurring-job labels are what decide coverage, and an unreadable list would silently skip every protected volume"
    print_error "a cluster whose Longhorn API is not serving cannot be gated: bring it back far enough to read its volumes, or delete /var/lib/rancher/rke2 and /var/lib/longhorn on $TARGET by hand if it is past saving"
    return 1
  fi
  if ! JOB_LIST="$(kc -n "$LONGHORN_NS" get recurringjobs.longhorn.io -o json 2>/dev/null)"; then
    print_error "could not list Longhorn RecurringJobs in ${LONGHORN_NS}: without them a group label cannot be resolved to a job that actually runs"
    print_error "a cluster whose Longhorn API is not serving cannot be gated: bring it back far enough to read its jobs, or delete /var/lib/rancher/rke2 and /var/lib/longhorn on $TARGET by hand if it is past saving"
    return 1
  fi
  return 0
}

# global_job_problems - inconsistencies in the RecurringJob set itself, one per
# line. A backup job in the default group would select every volume with no
# recurring-job label, so "not enrolled" could not be established for anything.
global_job_problems() {
  # shellcheck disable=SC2016 # single-quoted on purpose: this is jq syntax, not shell
  printf '%s' "$JOB_LIST" | "$JQ" -r \
    --arg task "$BACKUP_TASK" --arg default_group "$DEFAULT_JOB_GROUP" '
    .items[]
    | select((.spec.task // "") == $task)
    | select((.spec.enabled // true) != false)
    | if (.spec.name // "") != .metadata.name then
        "RecurringJob \(.metadata.name) carries spec.name \(.spec.name // "" | tojson), which Longhorn rejects, so its group would back nothing up"
      elif ([ (.spec.groups // [])[] | select(. == $default_group) ] | length) > 0 then
        "RecurringJob \(.metadata.name) is an enabled \($task) job in the \($default_group) group, which Longhorn applies to every volume with no recurring-job label"
      else empty end'
}

# report_selection - print exactly what the gate will back up, and refuse an
# enrollment it cannot resolve to one existing backup job.
SELECTED=()

report_selection() {
  local rows decision namespace claim uid volume jobs detail state summary
  local gate_failed=0

  if ! rows="$(printf '%s\n%s\n%s\n%s\n' "$PVC_LIST" "$PV_LIST" "$VOLUME_LIST" "$JOB_LIST" |
    "$JQ" -s -r \
      --arg driver "$LONGHORN_DRIVER" \
      --arg group_prefix "${GROUP_LABEL_PREFIX}/" \
      --arg job_prefix "${JOB_LABEL_PREFIX}/" \
      --arg source_name "$JOB_SOURCE_NAME" \
      --arg task "$BACKUP_TASK" \
      --arg default_group "$DEFAULT_JOB_GROUP" \
      --arg longhorn_ns "$LONGHORN_NS" \
      "${JQ_PRELUDE}${CLAIM_SELECTION}")"; then
    print_error "could not compute which claims are enrolled in a Longhorn backup job"
    return 1
  fi

  SELECTED=()
  while IFS=$'\x1f' read -r decision namespace claim uid volume jobs detail state summary; do
    if [[ -z "$decision" ]]; then
      continue
    fi
    case "$decision" in
    enrolled)
      print_status "backup gate: ${namespace}/${claim} (volume ${volume}) is backed up by RecurringJob ${jobs} (${summary}); it is backed up once more before the teardown"
      SELECTED+=("${namespace}|${claim}|${uid}|${volume}|${jobs}")
      ;;
    unenrolled | opted-out)
      print_warning "backup gate: ${namespace}/${claim} (volume ${volume}) is not backed up by any Longhorn job: ${detail}. Its data is deleted with this teardown and nothing brings it back"
      ;;
    *)
      print_error "backup gate: ${namespace}/${claim} (volume ${volume}, state ${state}) has an enrollment this gate cannot resolve: ${detail}"
      gate_failed=1
      ;;
    esac
  done <<<"$rows"

  if [[ "$gate_failed" -ne 0 ]]; then
    print_error "nothing is stopped while a protected volume's backup coverage is ambiguous or broken: fix the enrollment above (or take the backup by hand) and re-run"
    return 1
  fi

  if [[ "${#SELECTED[@]}" -eq 0 ]]; then
    print_warning "backup gate: no bound claim on ${CLUSTER_NAME} is enrolled in an enabled Longhorn backup job, so this gate has nothing to prove and the teardown has nothing of its own to protect"
  fi
  return 0
}

# report_orphan_volumes - Longhorn volumes labelled for backup that no bound claim
# references. They are not gated (no claim will ask for them back), but they are
# never skipped silently either. The automatic default group is not a backup label,
# so a volume carrying only it is not reported as one.
report_orphan_volumes() {
  local rows volume labels
  if ! rows="$(printf '%s\n%s\n%s\n' "$PVC_LIST" "$PV_LIST" "$VOLUME_LIST" |
    "$JQ" -s -r \
      --arg group_prefix "${GROUP_LABEL_PREFIX}/" \
      --arg job_prefix "${JOB_LABEL_PREFIX}/" \
      --arg default_group "$DEFAULT_JOB_GROUP" \
      "${ORPHAN_SELECTION}")"; then
    print_warning "backup gate: could not work out which Longhorn volumes are behind no bound claim; every claim's own coverage is still gated"
    return 0
  fi
  while IFS=$'\t' read -r volume labels; do
    if [[ -z "$volume" ]]; then
      continue
    fi
    print_warning "backup gate: Longhorn volume ${volume} is labelled for backup (${labels}) but no bound claim of this cluster uses it: it is deleted with the rest, and only its newest completed backup could ever come back"
  done <<<"$rows"
  return 0
}

#--- Longhorn backups of the selected volumes ------------------------------

# volume_state VOLUME - the Longhorn Volume CR's own state, or "" when unreadable.
volume_state() {
  kc -n "$LONGHORN_NS" get volumes.longhorn.io "$1" -o jsonpath='{.status.state}' 2>/dev/null
}

# volume_backup_names VOLUME - every Backup CR that names VOLUME, one per line as
# `name<TAB>state<TAB>creationTimestamp`. A CR whose status is still empty is
# matched by the `backup-volume` label Longhorn sets when it creates it.
volume_backup_names() {
  local document
  if ! document="$(kc -n "$LONGHORN_NS" get backups.longhorn.io -o json 2>/dev/null)"; then
    return 1
  fi
  # shellcheck disable=SC2016 # single-quoted on purpose: this is jq syntax, not shell
  printf '%s' "$document" | "$JQ" -r --arg volume "$1" '
    (.items // [])[]
    | select((.status.volumeName // "") == $volume
             or (.metadata.labels["backup-volume"] // "") == $volume)
    | "\(.metadata.name)\t\(.status.state // "")\t\(.metadata.creationTimestamp // "")"'
}

# running_backups VOLUME - the names of VOLUME's backups that are neither
# completed nor failed, comma-separated.
running_backups() {
  local rows name state
  if ! rows="$(volume_backup_names "$1")"; then
    return 1
  fi
  local -a running=()
  while IFS=$'\t' read -r name state _; do
    if [[ -z "$name" ]]; then
      continue
    fi
    case " $BACKUP_TERMINAL_STATES " in
    *" $state "*) ;;
    *) running+=("$name") ;;
    esac
  done <<<"$rows"
  local IFS=','
  printf '%s' "${running[*]}"
}

# backup_json BACKUP - one Backup CR, or "" when the API cannot serve it.
backup_json() {
  kc -n "$LONGHORN_NS" get backups.longhorn.io "$1" -o json 2>/dev/null
}

BACKUP_PROBLEM=$(
  cat <<'JQ'
def jobOf($labels):
  [ (($labels // {})["RecurringJob"] // empty),
    (($labels // {}) | to_entries[]
     | select(.key | startswith("recurring-job.longhorn.io/"))
     | select(.value == "enabled")
     | (.key | ltrimstr("recurring-job.longhorn.io/"))) ]
  | first // "";
def backupJob:
  (jobOf(.status.labels // {})) as $reported
  | if $reported != "" then $reported else jobOf(.metadata.labels // {}) end;
def want(what; got; expected):
  if got == expected then empty else "\(what) is \(got | tojson), want \(expected | tojson)" end;
[ want("its state"; (.status.state // ""); "Completed"),
  want("its volume"; (.status.volumeName // .metadata.labels["backup-volume"] // ""); $volume),
  want("its RecurringJob label"; backupJob; $job),
  (if (.status.snapshotName // "") == "" then "it names no snapshot" else empty end),
  (if (.status.backupCreatedAt // "") == "" then "it names no backupstore creation time" else empty end),
  (if ((.metadata.creationTimestamp // "") < $since) then
     "it was created at \(.metadata.creationTimestamp // "no recorded time"), before this gate's job run started at \($since)"
   else empty end) ]
| first // ""
JQ
)
readonly BACKUP_PROBLEM

# backup_problem BACKUP VOLUME JOB SINCE - the first fact a completed Backup CR
# contradicts, or "" when it carries every one of them. The job label is required
# rather than tolerated: it is the job's own attribution of a run to itself, set
# by Longhorn and read by both the restore path and the audit, and no run of this
# gate writes it. SINCE is the moment this gate's job run began, so a backup that
# predates the run can never be mistaken for the run's result.
backup_problem() {
  local document
  if ! document="$(backup_json "$1")"; then
    printf 'it could not be read back from the API'
    return 0
  fi
  if [[ -z "$document" ]]; then
    printf 'it does not exist'
    return 0
  fi
  printf '%s' "$document" | "$JQ" -r \
    --arg volume "$2" --arg job "$3" --arg since "$4" "$BACKUP_PROBLEM"
}

# backup_field BACKUP FILTER - one jq filter's value out of one Backup CR.
backup_field() {
  local document
  if ! document="$(backup_json "$1")"; then
    return 1
  fi
  printf '%s' "$document" | "$JQ" -r "$2"
}

#--- Running a RecurringJob on demand --------------------------------------

# This gate never writes a Snapshot or a Backup CR. Longhorn 1.8 has no "run this
# RecurringJob now" field either, so the run is the job's own: Longhorn derives one
# CronJob per RecurringJob, and one Job cloned from that CronJob's jobTemplate runs
# the same image, arguments, parameters and retention a scheduled tick would. The
# RecurringJob label a backup carries is then Longhorn's own attribution of that run
# to its job -- the one label the restore path and the audit read -- and nothing
# here writes or adjusts it.
#
# The clone is not left to trust the name it was given: kubectl marks it with a
# controller owner reference to that CronJob, and the Job read back has to carry
# exactly that reference and, apart from the API server's own defaults, exactly that
# jobTemplate spec. A Job owned by something else, by nothing, or by more than one
# object is not this run's, and its backups prove nothing about the job.

CRONJOB_LIST=""
CRONJOB_NAME=""
CRONJOB_UID=""
CRONJOB_TEMPLATE=""
JOB_SINCE=""
JOB_NAME=""
JOB_RUN=0

# load_cronjobs - every CronJob in Longhorn's namespace, read once. They are the
# runnable form of the RecurringJobs, so a list this gate cannot read is a job it
# cannot run and a backup it cannot prove.
load_cronjobs() {
  if ! CRONJOB_LIST="$(kc -n "$LONGHORN_NS" get cronjobs -o json 2>/dev/null)"; then
    print_error "backup gate: could not list the CronJobs in ${LONGHORN_NS}: they are how a RecurringJob runs, and a job this gate cannot run is a backup it cannot prove"
    return 1
  fi
  return 0
}

# resolve_cronjob JOB - the one CronJob Longhorn derives from RecurringJob JOB.
# Ownership is the link when Longhorn records it; otherwise the name Longhorn gives
# it is the only link there is. Two candidates, or none, is a run this gate cannot
# address: the template a backup would come from has to be exactly one object.
resolve_cronjob() {
  local job="$1" rows count
  # shellcheck disable=SC2016 # single-quoted on purpose: this is jq syntax, not shell
  if ! rows="$(printf '%s' "$CRONJOB_LIST" | "$JQ" -r \
    --arg job "$job" --arg prefix "$CRONJOB_NAME_PREFIX" '
    .items[]
    | [ (.metadata.ownerReferences // [])[] | select(.kind == "RecurringJob") ] as $links
    | select( ([ $links[] | select(.name == $job) ] | length) > 0
              or (($links | length) == 0 and .metadata.name == ($prefix + $job)) )
    | [ .metadata.name, (.metadata.uid // ""), (.spec.jobTemplate.spec | tojson) ] | @tsv')"; then
    print_error "backup gate: could not read the CronJobs in ${LONGHORN_NS}"
    return 1
  fi
  count="$(printf '%s\n' "$rows" | grep -c . || true)"
  if [[ "$count" -eq 0 ]]; then
    print_error "backup gate: no CronJob in ${LONGHORN_NS} is ${CRONJOB_NAME_PREFIX}${job} or owned by RecurringJob ${job}, so that job has no runnable form and this gate cannot take its backup"
    print_error "an enabled RecurringJob Longhorn has not rendered into a CronJob is a job that backs nothing up: check longhorn-manager's recurring-job controller, then re-run"
    return 1
  fi
  if [[ "$count" -gt 1 ]]; then
    print_error "backup gate: ${count} CronJobs in ${LONGHORN_NS} claim RecurringJob ${job}, so this gate cannot tell which template a backup would come from"
    return 1
  fi
  IFS=$'\t' read -r CRONJOB_NAME CRONJOB_UID CRONJOB_TEMPLATE <<<"$rows"
  if [[ -z "$CRONJOB_NAME" || -z "$CRONJOB_UID" || -z "$CRONJOB_TEMPLATE" ]]; then
    print_error "backup gate: CronJob ${CRONJOB_NAME:-of RecurringJob ${job}} carries no uid or no job template, so it cannot run the job and the Job cloned from it could not be told from any other run"
    return 1
  fi
  print_status "backup gate: RecurringJob ${job} runs as CronJob ${LONGHORN_NS}/${CRONJOB_NAME}"
  return 0
}

# start_job NAME CRONJOB - create one Job from CRONJOB's own jobTemplate and mark
# it as this run's. The clone is kubectl's, so the template is copied rather than
# retyped here; the labels are metadata only and change nothing the job runs.
start_job() {
  local name="$1" cronjob="$2"
  if ! kc -n "$LONGHORN_NS" create job --from="cronjob/${cronjob}" "$name" >/dev/null; then
    print_error "backup gate: the API server rejected Job ${LONGHORN_NS}/${name} cloned from CronJob ${cronjob} (its error is above)"
    return 1
  fi
  if ! kc -n "$LONGHORN_NS" label --overwrite job "$name" \
    "app.kubernetes.io/managed-by=staging-cluster-teardown" \
    "staging-cluster-teardown/run=${RUN_ID}" >/dev/null; then
    print_error "backup gate: Job ${LONGHORN_NS}/${name} was created but could not be labelled with this run, so it could not be told apart from any other run's"
    return 1
  fi
  return 0
}

JOB_OWNER_PROBLEM=$(
  cat <<'JQ'
def want(what; got; expected):
  if got == expected then empty else "\(what) is \(got | tojson), want \(expected | tojson)" end;
(.metadata.ownerReferences // []) as $owners
| if ($owners | length) == 0 then
    "it carries no owner reference, so nothing ties it to the CronJob this gate cloned"
  elif ($owners | length) > 1 then
    "it carries \($owners | length) owner references, so which CronJob it was cloned from is ambiguous"
  else
    $owners[0] as $owner
    | [ want("its owner apiVersion"; ($owner.apiVersion // ""); $api_version),
        want("its owner kind"; ($owner.kind // ""); $kind),
        want("its owner name"; ($owner.name // ""); $cronjob),
        want("its owner uid"; ($owner.uid // ""); $cronjob_uid),
        want("its owner controller flag"; (($owner.controller // false) | tostring); "true") ]
    | first // ""
  end
JQ
)
readonly JOB_OWNER_PROBLEM

JOB_SPEC_PROBLEM=$(
  cat <<'JQ'
def strip: walk(if type == "object" then del(.creationTimestamp) else . end);
# The identity the API server stamps into every Job it admits: pod-template labels built
# from the Job's own name and uid, and a selector naming the controller-uid label of that
# uid. No job template carries them, and they say which pods the Job owns rather than
# what it runs, so both sides drop them -- but only after the Job's own copy has been
# checked against that identity, so a selector or label naming anything else is refused
# rather than read as generated.
def controller_uid_keys: ["batch.kubernetes.io/controller-uid", "controller-uid"];
def job_name_keys: ["batch.kubernetes.io/job-name", "job-name"];
def generated_keys: controller_uid_keys + job_name_keys;
# generated_value KEY NAME UID - the value the API server gives KEY on a Job of this
# name and uid, or null for a label it never stamps.
def generated_value($key; $name; $uid):
  if (controller_uid_keys | index($key)) != null then $uid
  elif (job_name_keys | index($key)) != null then $name
  else null end;
def drop_generated:
  del(.selector)
  | if (.template.metadata.labels // null) == null then .
    else .template.metadata.labels |= del(.["batch.kubernetes.io/controller-uid"],
                                         .["batch.kubernetes.io/job-name"],
                                         .["controller-uid"], .["job-name"])
    end;
def pull_policy($image):
  (($image // "") | split("/") | last | tostring) as $tail
  | if ($tail | test(":")) and (($tail | split(":") | last) != "latest") then "IfNotPresent"
    else "Always" end;
# The defaults the API server fills into a Job and its pod template. Filling them into
# both sides is what keeps normal defaulting from reading as drift. A field beyond this
# list that only the Job carries is refused and named, so a server default added later
# is one line here rather than a silent pass.
def defaults:
  .completions //= 1
  | .parallelism //= 1
  | .backoffLimit //= 6
  | .suspend //= false
  | .completionMode //= "NonIndexed"
  | .podReplacementPolicy //= "TerminatingOrFailed"
  | .manualSelector //= false
  | (.template.spec.restartPolicy) //= "Always"
  | (.template.spec.dnsPolicy) //= "ClusterFirst"
  | (.template.spec.schedulerName) //= "default-scheduler"
  | (.template.spec.terminationGracePeriodSeconds) //= 30
  | (.template.spec.securityContext) //= {}
  | (.template.spec.containers) |= map(
      (.resources) //= {}
      | (.terminationMessagePath) //= "/dev/termination-log"
      | (.terminationMessagePolicy) //= "File"
      | (.imagePullPolicy) //= pull_policy(.image));
def normalize: strip | drop_generated | defaults;
# selector_problem SELECTOR LABELS NAME UID - the reason the Job's selector is not the
# one the API server generates for it, or "". With manualSelector=false the server derives
# it from the Job's own identity: the controller-uid label of this uid, in whichever form
# that server writes it, and nothing else. A selector naming another uid, another label or
# matchExpressions would choose the Job's pods by something other than the identity the
# server stamps, so it is refused rather than read past.
def selector_problem($selector; $labels; $name; $uid):
  if ($selector | type) != "object" then
    "it carries spec.selector \($selector | tojson), want the label selector the API server generates for its own identity"
  else
    ($selector.matchLabels // {}) as $match
    | [ (if ((($selector | keys) - ["matchLabels", "matchExpressions"]) | length) > 0 then
           "spec.selector carries \(($selector | keys) - ["matchLabels", "matchExpressions"] | tojson), which the API server never generates for a Job"
         else empty end),
        (if (($selector.matchExpressions // []) | length) > 0 then
           "spec.selector carries matchExpressions \($selector.matchExpressions | tojson), which the API server never generates for a Job"
         else empty end),
        ([ $match | to_entries[]
           | (generated_value(.key; $name; $uid)) as $want
           | select($want == null or $want != .value)
           | if $want == null then
               "spec.selector.matchLabels names \(.key)=\(.value | tojson), which the API server never generates for a Job"
             else
               "spec.selector.matchLabels names \(.key)=\(.value | tojson), want \($want | tojson)"
             end ] | first // ""),
        (if ([ controller_uid_keys[] | select($match[.] == $uid) ] | length) == 0 then
           "spec.selector names no controller-uid label of this Job's uid \($uid), so it does not select the pods the API server labels for it"
         else empty end),
        ([ $match | to_entries[]
           | select(($labels // {})[.key] != .value)
           | "spec.selector.matchLabels names \(.key)=\(.value | tojson), which its pod template does not label" ] | first // "") ]
    | map(select(length > 0)) | first // ""
  end;
# label_problem LABELS NAME UID - the reason the Job's generated pod-template labels are
# not the ones its own name and uid imply, or "". Only the labels the server stamps are
# checked here; a job template's own labels are compared as usual afterwards.
def label_problem($labels; $name; $uid):
  [ generated_keys[] as $key
    | select(($labels // {}) | has($key))
    | select($labels[$key] != generated_value($key; $name; $uid))
    | "its pod template labels \($key)=\($labels[$key] | tojson), want \(generated_value($key; $name; $uid) | tojson) for the Job's own identity" ]
  | first // "";
# template_identity_problem TEMPLATE - the reason a job template declaring the identity
# the API server generates cannot be compared at all, or "". The Job's copy of those
# fields is the server's, not the template's, so a template carrying one of them is a
# template whose pods would be selected by something this gate cannot check.
def template_identity_problem($template):
  if ($template | type) != "object" then
    "the CronJob's job template is \($template | tojson), not a job spec"
  else
    [ (if ($template | has("selector")) then
         "the CronJob's job template declares spec.selector \($template.selector | tojson), which the API server generates for each Job rather than copying from the template"
       else empty end),
      ([ generated_keys[] as $key
         | select(($template.template.metadata.labels // {}) | has($key))
         | $key ] as $keys
       | if ($keys | length) > 0 then
           "the CronJob's job template declares the pod-template label(s) \($keys | join(", ")), which the API server stamps for each Job rather than copying from the template"
         else empty end) ]
    | map(select(length > 0)) | first // ""
  end;
def diffs($template; $job; $path):
  if ($template | type) != ($job | type) then
    "\($path) is \($job | tojson) in the Job, \($template | tojson) in the CronJob's job template"
  elif ($template | type) == "object" then
    (($template | keys) - ($job | keys)) as $missing
    | (($job | keys) - ($template | keys)) as $extra
    | if ($missing | length) > 0 then
        "the Job omits \($path).\($missing[0]) = \($template[$missing[0]] | tojson)"
      elif ($extra | length) > 0 then
        "the Job carries \($path).\($extra[0]) = \($job[$extra[0]] | tojson), which the job template does not declare and this gate does not know as a server default"
      else [ ($template | keys[]) as $key
             | diffs($template[$key]; $job[$key]; "\($path).\($key)") ]
           | map(select(length > 0)) | first // ""
      end
  elif ($template | type) == "array" then
    if ($template | length) != ($job | length) then
      "\($path) holds \($job | length) entries in the Job and \($template | length) in the CronJob's job template"
    else [ range(0; ($template | length)) as $index
           | diffs($template[$index]; $job[$index]; "\($path)[\($index)]") ]
         | map(select(length > 0)) | first // ""
    end
  elif $template != $job then
    "\($path) is \($job | tojson) in the Job, \($template | tojson) in the CronJob's job template"
  else "" end;
. as $job
| ($job.metadata.name // "") as $name
| ($job.metadata.uid // "") as $uid
| ($job.spec.template.metadata.labels // {}) as $labels
| [ (if $uid == "" then
       "it carries no uid, so the selector and pod-template labels the API server stamps for it cannot be checked"
     else empty end),
    (if ($job.spec.manualSelector // false) then
       "its spec.manualSelector is true, so its pods are selected by a declared selector rather than the identity the API server generates for it"
     else empty end),
    template_identity_problem($template),
    label_problem($labels; $name; $uid),
    selector_problem($job.spec.selector; $labels; $name; $uid) ]
| (map(select(length > 0)) | first // "") as $identity_problem
| if $identity_problem != "" then $identity_problem
  else
    ($job.spec | normalize) as $job_spec
    | ($template | normalize) as $template_spec
    | if $job_spec == $template_spec then ""
      else diffs($template_spec; $job_spec; "spec") end
  end
JQ
)
readonly JOB_SPEC_PROBLEM

# verify_job_template NAME - two readings of the Job this run created, both from the
# API rather than from what kubectl was asked to do: it carries exactly the controller
# owner reference to this run's CronJob (name and uid), and its spec is that CronJob's
# jobTemplate spec. The owner reference is kubectl's own marking of a --from clone, so
# requiring it is what makes the Job provably this run's run of this job. The spec
# comparison allows only the API server's documented defaulting and the identity it
# stamps into a Job (its selector and pod-template labels), and that identity is first
# checked against the Job's own name and uid: a Job selecting or labelling the pods of
# anything else, or a declared (manualSelector=true) selector, is refused. Any other
# difference is drift and is refused rather than read past.
verify_job_template() {
  local document problem
  if ! document="$(kc -n "$LONGHORN_NS" get job "$1" -o json 2>/dev/null)"; then
    print_error "backup gate: could not read Job ${LONGHORN_NS}/${1} back from the API"
    return 1
  fi
  if [[ -z "$document" ]]; then
    print_error "backup gate: Job ${LONGHORN_NS}/${1} disappeared right after it was created"
    return 1
  fi
  if ! problem="$(printf '%s' "$document" | "$JQ" -r \
    --arg api_version "$CLONE_OWNER_API_VERSION" --arg kind "$CLONE_OWNER_KIND" \
    --arg cronjob "$CRONJOB_NAME" --arg cronjob_uid "$CRONJOB_UID" \
    "$JOB_OWNER_PROBLEM")"; then
    print_error "backup gate: could not read the owner references of Job ${LONGHORN_NS}/${1}"
    return 1
  fi
  if [[ -n "$problem" ]]; then
    print_error "backup gate: Job ${LONGHORN_NS}/${1} is not ${CLONE_OWNER_KIND} ${CRONJOB_NAME}'s own clone (uid ${CRONJOB_UID}): ${problem}"
    print_error "only a Job kubectl cloned from that CronJob is a run of the job this gate took a backup with; a missing, foreign or ambiguous owner is refused"
    return 1
  fi
  if ! problem="$(printf '%s' "$document" | "$JQ" -r \
    --argjson template "$CRONJOB_TEMPLATE" "$JOB_SPEC_PROBLEM")"; then
    print_error "backup gate: could not compare Job ${LONGHORN_NS}/${1} with CronJob ${CRONJOB_NAME}"
    return 1
  fi
  if [[ -n "$problem" ]]; then
    print_error "backup gate: Job ${LONGHORN_NS}/${1} is not CronJob ${CRONJOB_NAME}'s own job template: ${problem}"
    return 1
  fi
  print_status "backup gate: Job ${LONGHORN_NS}/${1} carries CronJob ${CRONJOB_NAME}'s controller owner reference (uid ${CRONJOB_UID}) and its job template spec, so it is that job's own run"
  return 0
}

# job_outcome NAME - "complete", "failed: <why>" or "running"; fails when the Job
# cannot be read at all.
job_outcome() {
  local document
  if ! document="$(kc -n "$LONGHORN_NS" get job "$1" -o json 2>/dev/null)"; then
    return 1
  fi
  if [[ -z "$document" ]]; then
    return 1
  fi
  # shellcheck disable=SC2016 # single-quoted on purpose: this is jq syntax, not shell
  printf '%s' "$document" | "$JQ" -r '
    (.status.conditions // []) as $conditions
    | if ([ $conditions[] | select(.type == "Complete" and .status == "True") ] | length) > 0 then "complete"
      elif ([ $conditions[] | select(.type == "Failed" and .status == "True") ] | length) > 0 then
        "failed: " + ([ $conditions[] | select(.type == "Failed") | ((.reason // "") + " " + (.message // "")) ] | join("; "))
      else "running" end'
}

# foreign_job_problem - the reason a run of this gate cannot be told apart from a
# scheduled or hand-cloned one, or "" when it can. A CronJob's concurrencyPolicy covers
# only the Jobs the CronJob itself creates, so a tick that fires while this gate's own
# Job is running is not held back by it: any *other* Job of that CronJob active or
# created at or after this run began is a second run of the same job over the same
# volumes. This gate's own Job is excluded by name, because kubectl gives it the same
# owner reference a scheduled tick's Job carries, and creation time alone would read
# it as a concurrent run.
foreign_job_problem() {
  local rows
  # shellcheck disable=SC2016 # single-quoted on purpose: this is jq syntax, not shell
  if ! rows="$(kc -n "$LONGHORN_NS" get jobs -o json 2>/dev/null | "$JQ" -r \
    --arg uid "$CRONJOB_UID" --arg since "$JOB_SINCE" --arg own "$JOB_NAME" '
    (.items // [])[]
    | select(.metadata.name != $own)
    | select([ (.metadata.ownerReferences // [])[] | select(.uid == $uid) ] | length > 0)
    | select((.status.active // 0) > 0 or ((.metadata.creationTimestamp // "") >= $since))
    | .metadata.name')"; then
    printf 'the Jobs of CronJob %s could not be listed, so a scheduled run this gate cannot see could be backing up the same volumes' "$CRONJOB_NAME"
    return 0
  fi
  if [[ -n "$rows" ]]; then
    printf 'CronJob %s also has Job(s) %s active or created at or after this gate started its own run (%s), so a backup of those volumes could belong to either run' \
      "$CRONJOB_NAME" "$(printf '%s' "$rows" | tr '\n' ' ')" "$JOB_SINCE"
  fi
  return 0
}

# job_logs NAME - the newest lines of the Job's pods, as the reason a run failed.
# Best effort and bounded: a Job whose pods are gone says nothing here.
job_logs() {
  local pod line
  while IFS= read -r pod; do
    if [[ -z "$pod" ]]; then
      continue
    fi
    print_error "backup gate: newest lines of ${LONGHORN_NS}/${pod}:"
    while IFS= read -r line; do
      print_error "  ${line}"
    done < <(kc -n "$LONGHORN_NS" logs "$pod" --tail=20 2>/dev/null || true)
    return 0
  done < <(kc -n "$LONGHORN_NS" get pods -l "job-name=${1}" -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null || true)
  return 0
}

# wait_for_job NAME - poll this gate's Job, and any scheduled run of the same
# CronJob, until the Job completes or the gate's deadline expires.
wait_for_job() {
  local name="$1" outcome
  while :; do
    if ! outcome="$(job_outcome "$name")"; then
      print_error "backup gate: could not read Job ${LONGHORN_NS}/${name} back from the API: its outcome is unknown, so nothing is stopped"
      return 1
    fi
    case "$outcome" in
    complete)
      outcome="$(foreign_job_problem)"
      if [[ -n "$outcome" ]]; then
        print_error "backup gate: ${outcome}"
        return 1
      fi
      return 0
      ;;
    failed:*)
      print_error "backup gate: Job ${LONGHORN_NS}/${name}, the run of CronJob ${CRONJOB_NAME}, failed: ${outcome#failed: }"
      job_logs "$name"
      return 1
      ;;
    esac
    outcome="$(foreign_job_problem)"
    if [[ -n "$outcome" ]]; then
      print_error "backup gate: ${outcome}"
      return 1
    fi
    if deadline_expired; then
      print_error "the ${GATE_DEADLINE}s backup-gate deadline expired waiting for Job ${LONGHORN_NS}/${name} of CronJob ${CRONJOB_NAME} to finish"
      job_logs "$name"
      return 1
    fi
    sleep "$POLL_INTERVAL"
  done
}

ATTRIBUTED_BACKUP=""
ATTRIBUTED_SNAPSHOT=""
ATTRIBUTED_STORE=""
ATTRIBUTED_CREATED=""

# wait_for_job_backup JOB VOLUME BASELINE - poll until exactly one backup of VOLUME
# that BASELINE did not hold exists, it is Completed, and it names that volume, a
# snapshot, a backupstore name and JOB's own attribution. Sets the ATTRIBUTED_*
# fields. Two new backups of one volume are two runs of the job, and neither result
# can be pinned on this gate's, so that is a refusal rather than a wait.
wait_for_job_backup() {
  local job="$1" volume="$2" baseline="$3"
  local names name st created problem store snapshot state
  local -a new_backups

  while :; do
    if ! names="$(volume_backup_names "$volume")"; then
      print_error "backup gate: could not list the backups of volume ${volume} after the run of RecurringJob ${job}"
      return 1
    fi
    new_backups=()
    state=""
    while IFS=$'\t' read -r name st created; do
      if [[ -z "$name" ]]; then
        continue
      fi
      if ! grep -qxF -- "$name" <<<"$baseline"; then
        new_backups+=("$name")
        state="$st"
      fi
    done <<<"$names"

    if [[ "${#new_backups[@]}" -gt 1 ]]; then
      print_error "backup gate: ${#new_backups[@]} backups of volume ${volume} (${new_backups[*]}) appeared during this gate's run of RecurringJob ${job}, so its result cannot be attributed to that run"
      print_error "nothing is stopped; wait for the other run to finish and re-run"
      return 1
    fi
    if [[ "${#new_backups[@]}" -eq 1 ]]; then
      state="$(backup_field "${new_backups[0]}" '.status.state // ""')"
      case "$state" in
      Completed)
        problem="$(backup_problem "${new_backups[0]}" "$volume" "$job" "$JOB_SINCE")"
        if [[ -z "$problem" ]]; then
          if ! store="$(backup_field "${new_backups[0]}" '.metadata.labels["backup-name"] // .metadata.name // ""')"; then
            print_error "backup gate: could not read the backupstore name of Backup ${new_backups[0]}"
            return 1
          fi
          if ! snapshot="$(backup_field "${new_backups[0]}" '.status.snapshotName // ""')"; then
            print_error "backup gate: could not read the snapshot of Backup ${new_backups[0]}"
            return 1
          fi
          if ! created="$(backup_field "${new_backups[0]}" '.status.backupCreatedAt // ""')"; then
            print_error "backup gate: could not read the backupstore creation time of Backup ${new_backups[0]}"
            return 1
          fi
          if [[ -z "$store" || -z "$snapshot" || -z "$created" ]]; then
            print_error "backup gate: Backup ${new_backups[0]} names no backupstore backup, no snapshot or no creation time"
            return 1
          fi
          ATTRIBUTED_BACKUP="${new_backups[0]}"
          ATTRIBUTED_SNAPSHOT="$snapshot"
          ATTRIBUTED_STORE="$store"
          ATTRIBUTED_CREATED="$created"
          return 0
        fi
        print_error "backup gate: Backup ${new_backups[0]} of volume ${volume} completed but is not the backup this gate's run took: ${problem}"
        return 1
        ;;
      Error | Failed)
        if ! problem="$(backup_field "${new_backups[0]}" '.status.error // "no reason recorded"')"; then
          problem="no reason recorded"
        fi
        print_error "backup gate: Backup ${new_backups[0]} of volume ${volume} ended '${state}': ${problem:-no reason recorded}"
        return 1
        ;;
      esac
    fi

    problem="$(foreign_job_problem)"
    if [[ -n "$problem" ]]; then
      print_error "backup gate: ${problem}"
      return 1
    fi
    if deadline_expired; then
      print_error "the ${GATE_DEADLINE}s backup-gate deadline expired waiting for the run of RecurringJob ${job} to complete a backup of volume ${volume} (${#new_backups[@]} new backup(s), state '${state:-none}')"
      return 1
    fi
    sleep "$POLL_INTERVAL"
  done
}

# run_one_job JOB ENTRY... - run JOB once on demand and prove that run produced a
# new completed backup of every entry's volume, attributed to JOB by Longhorn's own
# label. An ENTRY is `namespace|claim|uid|volume`, one per claim the job selects.
#
# One run covers every volume of the job at once, which is what the job itself
# does; the backup plane serves the uploads one at a time regardless. Retention is
# the job's own and is never touched here: a run adds one backup per volume, which
# counts against the same `retain` the job enforces, and the newest backup is never
# the one a prune removes.
run_one_job() {
  local job="$1"
  shift
  local -a entries=("$@")
  local entry namespace claim uid volume state others names job_name
  local -A known=()

  if ! resolve_cronjob "$job"; then
    return 1
  fi

  # Every volume is checked before the run starts, so a volume this job cannot
  # back up stops the gate before a single object is created.
  for entry in "${entries[@]}"; do
    IFS='|' read -r namespace claim uid volume <<<"$entry"
    if ! state="$(volume_state "$volume")"; then
      print_error "backup gate: could not read the state of Longhorn volume ${volume} (behind ${namespace}/${claim})"
      return 1
    fi
    if [[ "$state" != "attached" ]]; then
      print_error "backup gate: Longhorn volume ${volume} (behind ${namespace}/${claim}) is '${state:-unknown}', not attached, so the job skips it and its data would be deleted unbacked"
      print_error "this gate never attaches a volume or touches a workload: bring the claim's consumer up, or take the backup by hand, then re-run"
      return 1
    fi
    if ! names="$(volume_backup_names "$volume")"; then
      print_error "backup gate: could not list the existing backups of volume ${volume}, so a backup started now could not be told apart from one already there"
      return 1
    fi
    known[$volume]="$(printf '%s' "$names" | cut -f1)"
    if ! others="$(running_backups "$volume")"; then
      print_error "backup gate: could not list the running backups of volume ${volume}"
      return 1
    fi
    if [[ -n "$others" ]]; then
      print_error "backup gate: volume ${volume} already has backup(s) running (${others}): a scheduled or concurrent run is in flight, and a backup started now could not be attributed"
      print_error "wait for it to finish and re-run -- this gate never infers a fresh backup from an older one"
      return 1
    fi
  done

  JOB_RUN=$((JOB_RUN + 1))
  job_name="staging-teardown-run-${RUN_ID}-${JOB_RUN}"
  JOB_NAME="$job_name"
  JOB_SINCE="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  print_status "backup gate: running Job ${LONGHORN_NS}/${job_name}, cloned from CronJob ${CRONJOB_NAME} for RecurringJob ${job} over ${#entries[@]} claim(s)"
  if ! start_job "$job_name" "$CRONJOB_NAME"; then
    return 1
  fi
  if ! verify_job_template "$job_name"; then
    return 1
  fi
  if ! wait_for_job "$job_name"; then
    return 1
  fi

  for entry in "${entries[@]}"; do
    IFS='|' read -r namespace claim uid volume <<<"$entry"
    if ! wait_for_job_backup "$job" "$volume" "${known[$volume]-}"; then
      return 1
    fi
    print_status "backup gate: ${namespace}/${claim} is backed up as ${ATTRIBUTED_STORE} (created ${ATTRIBUTED_CREATED}), attributed to RecurringJob ${job}"
    printf '%s|%s|%s|%s|%s|%s|%s|%s|%s\n' \
      "$namespace" "$claim" "$uid" "$volume" "$job" \
      "$ATTRIBUTED_SNAPSHOT" "$ATTRIBUTED_BACKUP" "$ATTRIBUTED_STORE" "$ATTRIBUTED_CREATED" \
      >>"$GATE_STATE_FILE"
  done

  # The run is over and every backup it produced is recorded. The Job is this
  # gate's own object, so it is removed again instead of being left in Longhorn's
  # namespace; a failure above returns first and leaves it for a human to read.
  kc -n "$LONGHORN_NS" delete job "$job_name" --ignore-not-found --wait=false >/dev/null 2>&1 || true
  return 0
}

VERIFIED_BACKUPS=()

# back_up_selected_claims - one run per RecurringJob, in discovery order. A job
# selects its volumes itself, so one run covers every claim it backs up, and each
# of them is then proved on its own backup. Each verified backup appends one state
# line; a run that did not produce one of them ends the gate.
back_up_selected_claims() {
  local entry job line
  local -a jobs=() entries=()
  : >"$GATE_STATE_FILE"
  for entry in "${SELECTED[@]}"; do
    IFS='|' read -r _ _ _ _ job <<<"$entry"
    if [[ " ${jobs[*]} " != *" ${job} "* ]]; then
      jobs+=("$job")
    fi
  done
  if ! load_cronjobs; then
    return 1
  fi
  for job in "${jobs[@]}"; do
    entries=()
    while IFS= read -r entry; do
      if [[ -z "$entry" ]]; then
        continue
      fi
      if [[ "$(cut -d'|' -f5 <<<"$entry")" == "$job" ]]; then
        entries+=("$(cut -d'|' -f1-4 <<<"$entry")")
      fi
    done < <(printf '%s\n' "${SELECTED[@]}")
    print_status "backup gate: RecurringJob ${job} covers ${#entries[@]} claim(s), which one run of its CronJob backs up together"
    if ! run_one_job "$job" "${entries[@]}"; then
      return 1
    fi
  done
  if [[ ! -s "$GATE_STATE_FILE" ]]; then
    print_error "backup gate: no backup was recorded as verified"
    return 1
  fi
  while IFS= read -r line; do
    if [[ -z "$line" ]]; then
      continue
    fi
    state_entry_read "$line"
    VERIFIED_BACKUPS+=("${STATE_NAMESPACE}/${STATE_CLAIM} volume ${STATE_VOLUME} -> RecurringJob ${STATE_JOB}, backup ${STATE_STORE} (created ${STATE_CREATED})")
  done <"$GATE_STATE_FILE"
  return 0
}

#--- The environment's durable restore index and prepared wrappers ---------

CSI_ENVIRONMENT=""
CSI_SNAPSHOT_CLASS=""
CSI_ENDPOINT=""
CSI_BUCKET=""
CSI_INDEX_KEY=""

# csi_config_key KEY - one key of the reconciler's configuration ConfigMap, or "".
csi_config_key() {
  # shellcheck disable=SC2016 # single-quoted on purpose: this is jq syntax, not shell
  kc -n "$MIURA_NS" get configmap "$CSI_CONFIGMAP" -o json 2>/dev/null |
    "$JQ" -r --arg key "$1" '.data[$key] // ""'
}

# load_csi_config - read the environment's CSI restore configuration. Without it
# there is no index and no prepared snapshot, and a backup nothing records is not
# something the next cluster can restore a claim from.
load_csi_config() {
  local key prefix
  local -a missing=()
  if ! kc -n "$MIURA_NS" get configmap "$CSI_CONFIGMAP" >/dev/null 2>&1; then
    print_error "backup gate: ConfigMap ${MIURA_NS}/${CSI_CONFIGMAP} does not exist, so this environment keeps no restore index and prepares no snapshot: nothing on the next cluster could restore these claims (applications/rclone-bridge values restoreCSI.enabled)"
    return 1
  fi
  if [[ "$(csi_config_key RESTORE_CSI_ENABLED)" != "true" ]]; then
    print_error "backup gate: ConfigMap ${MIURA_NS}/${CSI_CONFIGMAP} does not set RESTORE_CSI_ENABLED=true, so the reconciler runs neither the index nor the wrapper half"
    return 1
  fi
  CSI_ENVIRONMENT="$(csi_config_key RESTORE_CSI_ENVIRONMENT)"
  CSI_SNAPSHOT_CLASS="$(csi_config_key RESTORE_CSI_SNAPSHOT_CLASS)"
  CSI_ENDPOINT="$(csi_config_key RESTORE_CSI_BACKUP_ENDPOINT)"
  CSI_BUCKET="$(csi_config_key RESTORE_CSI_BACKUP_BUCKET)"
  for key in CSI_ENVIRONMENT CSI_SNAPSHOT_CLASS CSI_ENDPOINT CSI_BUCKET; do
    if [[ -z "${!key}" ]]; then
      missing+=("$key")
    fi
  done
  if [[ "${#missing[@]}" -gt 0 ]]; then
    print_error "backup gate: ConfigMap ${MIURA_NS}/${CSI_CONFIGMAP} leaves ${missing[*]} unset, so the restore index cannot be verified"
    return 1
  fi
  prefix="$(csi_config_key RESTORE_CSI_BACKUP_PREFIX)"
  CSI_INDEX_KEY="restore-index-${CSI_ENVIRONMENT}.json"
  if [[ -n "$prefix" ]]; then
    CSI_INDEX_KEY="${prefix%/}/${CSI_INDEX_KEY}"
  fi
  if ! kc -n "$MIURA_NS" get secret "$CSI_SECRET" >/dev/null 2>&1; then
    print_error "backup gate: Secret ${MIURA_NS}/${CSI_SECRET} does not exist, so the restore index object cannot be read"
    return 1
  fi
  return 0
}

INDEX_CANARY_SCRIPT=$(
  cat <<'CANARY'
set -eu
: "${BUCKET:?}" "${KEY:?}" "${AWS_ENDPOINTS:?}"
: "${AWS_ACCESS_KEY_ID:?missing access key id}"
: "${AWS_SECRET_ACCESS_KEY:?missing secret access key}"
export RCLONE_CONFIG_BRIDGE_TYPE=s3
export RCLONE_CONFIG_BRIDGE_PROVIDER=Other
export RCLONE_CONFIG_BRIDGE_ENDPOINT="$AWS_ENDPOINTS"
export RCLONE_CONFIG_BRIDGE_ACCESS_KEY_ID="$AWS_ACCESS_KEY_ID"
export RCLONE_CONFIG_BRIDGE_SECRET_ACCESS_KEY="$AWS_SECRET_ACCESS_KEY"
export RCLONE_CONFIG_BRIDGE_FORCE_PATH_STYLE=true
export RCLONE_CONFIG_BRIDGE_NO_CHECK_BUCKET=true
echo INDEX-BEGIN
if ! document="$(rclone cat --retries 2 "bridge:${BUCKET}/${KEY}")"; then
  echo INDEX-READ-FAILED
  exit 1
fi
printf 'INDEX-DOCUMENT %s\n' "$document"
echo INDEX-END
CANARY
)
readonly INDEX_CANARY_SCRIPT

# pod_terminal NAMESPACE POD TIMEOUT - wait for a one-shot pod to reach a
# terminal phase, bounded by TIMEOUT and by the gate's own deadline.
pod_terminal() {
  local namespace="$1"
  local pod="$2"
  local timeout="$3"
  local phase
  local deadline=$((SECONDS + timeout))
  while :; do
    phase="$(kc -n "$namespace" get pod "$pod" -o jsonpath='{.status.phase}' 2>/dev/null || true)"
    case "$phase" in
    Succeeded) return 0 ;;
    Failed) return 1 ;;
    esac
    if [[ "$SECONDS" -ge "$deadline" ]] || deadline_expired; then
      return 1
    fi
    sleep "$POLL_INTERVAL"
  done
}

# index_read_pod - start the pod that reads the restore index object with the
# reconciler's own credential Secret, next to it in miura, and print its name.
index_read_pod() {
  local pod="staging-teardown-index-${RANDOM}${RANDOM}"
  if ! kc apply -f - >/dev/null <<EOF; then
apiVersion: v1
kind: Pod
metadata:
  name: ${pod}
  namespace: ${MIURA_NS}
  labels:
    app.kubernetes.io/managed-by: staging-cluster-teardown
    staging-cluster-teardown/run: ${RUN_ID}
    sidecar.istio.io/inject: "false"
spec:
  restartPolicy: Never
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 65534
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: canary
      image: ${INDEX_IMAGE}
      command:
        - /bin/sh
        - -c
        - $(printf '%s' "$INDEX_CANARY_SCRIPT" | "$JQ" -Rs .)
      env:
        - name: BUCKET
          value: ${CSI_BUCKET}
        - name: KEY
          value: ${CSI_INDEX_KEY}
        - name: AWS_ENDPOINTS
          value: ${CSI_ENDPOINT}
        - name: TMPDIR
          value: /tmp
        - name: HOME
          value: /tmp
        - name: AWS_ACCESS_KEY_ID
          valueFrom:
            secretKeyRef:
              name: ${CSI_SECRET}
              key: ${CSI_ACCESS_KEY_ID}
        - name: AWS_SECRET_ACCESS_KEY
          valueFrom:
            secretKeyRef:
              name: ${CSI_SECRET}
              key: ${CSI_SECRET_ACCESS_KEY}
      resources:
        requests:
          cpu: 10m
          memory: 32Mi
        limits:
          memory: 192Mi
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities:
          drop:
            - ALL
      volumeMounts:
        - name: tmp
          mountPath: /tmp
  volumes:
    - name: tmp
      emptyDir: {}
EOF
    return 1
  fi
  if ! kc -n "$MIURA_NS" get pod "$pod" >/dev/null 2>&1; then
    return 1
  fi
  printf '%s' "$pod"
}

INDEX_READ_ERROR=""

# index_document OUTVAR - read restore-index-<environment>.json through the backup
# plane into OUTVAR. Sets INDEX_READ_ERROR to what went wrong on failure, which is why
# the document is assigned to a named variable instead of being printed: a command
# substitution would run this in a subshell and lose the reason on the way back.
index_document() {
  local out="$1" pod output
  INDEX_READ_ERROR=""
  if ! pod="$(index_read_pod)"; then
    INDEX_READ_ERROR="the pod that reads ${CSI_BUCKET}/${CSI_INDEX_KEY} could not be created"
    return 1
  fi
  if ! pod_terminal "$MIURA_NS" "$pod" "$INDEX_READ_BUDGET"; then
    INDEX_READ_ERROR="the pod ${MIURA_NS}/${pod} did not read ${CSI_BUCKET}/${CSI_INDEX_KEY}: the backup plane or the restore credential Secret is unavailable"
    kc -n "$MIURA_NS" delete pod "$pod" --ignore-not-found --wait=false >/dev/null 2>&1 || true
    return 1
  fi
  output="$(kc -n "$MIURA_NS" logs "$pod" 2>/dev/null | grep -m 1 '^INDEX-DOCUMENT ' || true)"
  kc -n "$MIURA_NS" delete pod "$pod" --ignore-not-found --wait=false >/dev/null 2>&1 || true
  if [[ -z "$output" ]]; then
    INDEX_READ_ERROR="the read of ${CSI_BUCKET}/${CSI_INDEX_KEY} produced no document: the object is absent, or the backup plane refused it"
    return 1
  fi
  printf -v "$out" '%s' "${output#INDEX-DOCUMENT }"
}

INDEX_HEADER_PROBLEM=$(
  cat <<'JQ'
def want(what; got; expected):
  if got == expected then empty else "\(what) is \(got | tojson), want \(expected | tojson)" end;
if type != "object" then "the document is not a JSON object"
else
  [ want("the schema version"; (.version // null); ($version | tonumber)),
    want("the environment"; (.environment // null); $environment),
    (if (.claims | type) != "array" then "the document has no claims array" else empty end) ]
  | first // ""
end
JQ
)
readonly INDEX_HEADER_PROBLEM

INDEX_RECORD_PROBLEM=$(
  cat <<'JQ'
def known: ["namespace", "claim", "claimUID", "sourceVolume", "sourceVolumes", "backups"];
def seconds(t): (t | tostring) | sub("\\.[0-9]+"; "");
([ .claims[] | select(.namespace == $namespace and .claim == $claim) ]) as $records
| if ($records | length) == 0 then
    "wait\tthe index holds no record for \($namespace)/\($claim) yet"
  elif ($records | length) > 1 then
    "fatal\tthe index holds \($records | length) records for \($namespace)/\($claim)"
  else
    $records[0] as $record
    | ([ $record.backups[]? | select(.volumeName == $volume and .backupName == $backup) ]) as $matches
    | [ (if (($record | keys) - known) != [] then
           "fatal\tthe record names fields this script does not know: \(($record | keys) - known | join(", "))"
         else empty end),
        (if ($record.claimUID // null) == null then
           "fatal\tthe record carries no claim uid"
         elif $record.claimUID != $uid then
           "wait\tthe record's claim uid is \($record.claimUID | tojson), want \($uid | tojson)"
         else empty end),
        (if ($record.sourceVolume // null) == null then
           "fatal\tthe record carries no source volume"
         elif $record.sourceVolume != $volume then
           "wait\tthe record's source volume is \($record.sourceVolume | tojson), want \($volume | tojson)"
         else empty end),
        (if ($record.sourceVolumes | type) != "array" then
           "fatal\tthe record has no source volume list"
         elif ($record.sourceVolumes | index($record.sourceVolume)) == null then
           "fatal\tthe record does not list its own source volume \($record.sourceVolume)"
         else empty end),
        (if ($record.backups | type) != "array" then
           "fatal\tthe record has no backups list"
         elif ($matches | length) > 1 then
           "fatal\tthe record holds backup \($backup) of volume \($volume) \($matches | length) times"
         elif ($matches | length) == 0 then
           "wait\tthe record holds no backup \($backup) of volume \($volume) yet"
         elif seconds($matches[0].createdAt) != seconds($created) then
           "fatal\tthe record dates backup \($backup) at \($matches[0].createdAt), the Backup CR at \($created)"
         else empty end)
      ] | first // ""
  end
JQ
)
readonly INDEX_RECORD_PROBLEM

INDEX_REJECT_REASON=""
INDEX_REJECT_FATAL=false
INDEX_REJECT_MALFORMED=false

# state_entry_read LINE - split one verified-backup state line into the
# variables STATE_NAMESPACE ... STATE_CREATED.
state_entry_read() {
  IFS='|' read -r STATE_NAMESPACE STATE_CLAIM STATE_UID STATE_VOLUME STATE_JOB \
    STATE_SNAPSHOT STATE_BACKUP STATE_STORE STATE_CREATED <<<"$1"
}

# index_record_ok LINE - one poll of the index for one verified backup. A failed
# read and a document that does not parse are observations, not answers: the pod
# reads the object while the reconciler may be rewriting it, so either can come
# back torn and is only ever a reason to keep polling. A document that parses but
# contradicts itself, its environment or this backup never corrects itself and is
# reported at once, and nothing here ever accepts an unparseable read as fresh or
# as evidence.
index_record_ok() {
  local document problem category
  state_entry_read "$1"
  INDEX_REJECT_REASON=""
  INDEX_REJECT_FATAL=false
  INDEX_REJECT_MALFORMED=false

  if ! index_document document; then
    INDEX_REJECT_REASON="$INDEX_READ_ERROR"
    return 1
  fi
  if ! problem="$(printf '%s' "$document" | "$JQ" -r \
    --arg version "$CSI_INDEX_VERSION" --arg environment "$CSI_ENVIRONMENT" \
    "$INDEX_HEADER_PROBLEM")"; then
    INDEX_REJECT_REASON="${CSI_INDEX_KEY} is not parseable JSON"
    INDEX_REJECT_MALFORMED=true
    return 1
  fi
  if [[ -n "$problem" ]]; then
    INDEX_REJECT_REASON="${CSI_INDEX_KEY} is unusable: ${problem}"
    INDEX_REJECT_FATAL=true
    return 1
  fi
  if ! problem="$(printf '%s' "$document" | "$JQ" -r \
    --arg namespace "$STATE_NAMESPACE" --arg claim "$STATE_CLAIM" \
    --arg uid "$STATE_UID" --arg volume "$STATE_VOLUME" \
    --arg backup "$STATE_STORE" --arg created "$STATE_CREATED" \
    "$INDEX_RECORD_PROBLEM" 2>/dev/null)"; then
    INDEX_REJECT_REASON="the record of ${STATE_NAMESPACE}/${STATE_CLAIM} in ${CSI_INDEX_KEY} could not be read"
    INDEX_REJECT_FATAL=true
    return 1
  fi
  if [[ -z "$problem" ]]; then
    return 0
  fi
  IFS=$'\t' read -r category INDEX_REJECT_REASON <<<"$problem"
  if [[ "$category" != "wait" ]]; then
    INDEX_REJECT_FATAL=true
  fi
  return 1
}

# wait_for_index_record LINE - poll until the index records exactly this backup at
# this claim's uid, volume generation and creation time. An unparseable read is
# retried within the gate's one deadline, and warned about once so a persistent
# one is visible in the log without one warning per poll.
wait_for_index_record() {
  local line="$1"
  local deadline=$((SECONDS + $(remaining_seconds)))
  local malformed_warned=false
  while :; do
    if index_record_ok "$line"; then
      return 0
    fi
    if [[ "$INDEX_REJECT_MALFORMED" == true && "$malformed_warned" != true ]]; then
      print_warning "backup gate: the read of ${CSI_BUCKET}/${CSI_INDEX_KEY} was not parseable JSON; reading it again until the gate's deadline, because the reconciler rewrites that object as it records backups"
      malformed_warned=true
    fi
    if [[ "$INDEX_REJECT_FATAL" == true ]]; then
      print_error "backup gate: ${CSI_INDEX_KEY} is present but does not record this backup correctly: ${INDEX_REJECT_REASON}"
      return 1
    fi
    if [[ "$SECONDS" -ge "$deadline" ]] || deadline_expired; then
      print_error "the ${GATE_DEADLINE}s backup-gate deadline expired waiting for ${CSI_BUCKET}/${CSI_INDEX_KEY} to record ${STATE_CLAIM:-the claim}: ${INDEX_REJECT_REASON:-no reason recorded}"
      return 1
    fi
    sleep "$POLL_INTERVAL"
  done
}

PAIR_PROBLEM=$(
  cat <<'JQ'
def want(what; got; expected):
  if got == expected then empty else "\(what) is \(got | tojson), want \(expected | tojson)" end;
($snapshot) as $snap
| ($content) as $cont
| ($snap.metadata.name // "") as $snapshot_name
| ($cont.metadata.name // "") as $content_name
| [ want("the snapshot's namespace"; ($snap.metadata.namespace // ""); $namespace),
    want("the snapshot's managed label"; ($snap.metadata.labels[$managed_label] // ""); "true"),
    want("the snapshot's managed-by label"; ($snap.metadata.labels["app.kubernetes.io/managed-by"] // ""); $managed_by),
    want("the snapshot's environment label"; ($snap.metadata.labels[$environment_label] // ""); $environment),
    want("the snapshot's claim label"; ($snap.metadata.labels[$claim_label] // ""); $claim),
    want("the snapshot's backup label"; ($snap.metadata.labels[$backup_label] // ""); $backup),
    want("the snapshot's source-volume annotation"; ($snap.metadata.annotations[$source_volume_annotation] // ""); $volume),
    want("the snapshot's class"; ($snap.spec.volumeSnapshotClassName // ""); $class),
    want("the snapshot's source content"; ($snap.spec.source.volumeSnapshotContentName // ""); $content_name),
    want("the content's name"; $content_name; "\($snapshot_name)-content"),
    want("the content's managed label"; ($cont.metadata.labels[$managed_label] // ""); "true"),
    want("the content's managed-by label"; ($cont.metadata.labels["app.kubernetes.io/managed-by"] // ""); $managed_by),
    want("the content's environment label"; ($cont.metadata.labels[$environment_label] // ""); $environment),
    want("the content's claim label"; ($cont.metadata.labels[$claim_label] // ""); $claim),
    want("the content's backup label"; ($cont.metadata.labels[$backup_label] // ""); $backup),
    want("the content's source-volume annotation"; ($cont.metadata.annotations[$source_volume_annotation] // ""); $volume),
    want("the content's driver"; ($cont.spec.driver // ""); $driver),
    want("the content's deletion policy"; ($cont.spec.deletionPolicy // ""); $retain),
    want("the content's class"; ($cont.spec.volumeSnapshotClassName // ""); $class),
    want("the content's snapshot handle"; ($cont.spec.source.snapshotHandle // ""); "\($scheme)\($volume)/\($backup)"),
    want("the content's snapshot reference namespace"; ($cont.spec.volumeSnapshotRef.namespace // ""); $namespace),
    want("the content's snapshot reference"; ($cont.spec.volumeSnapshotRef.name // ""); $snapshot_name),
    want("the snapshot's bound content"; ($snap.status.boundVolumeSnapshotContentName // ""); $content_name),
    want("the snapshot's readiness"; (($snap.status.readyToUse // false) | tostring); "true"),
    want("the content's readiness"; (($cont.status.readyToUse // false) | tostring); "true") ]
| first // ""
JQ
)
readonly PAIR_PROBLEM

PAIR_REASON=""
PAIR_FATAL=false

# pair_ok LINE - one poll for the wrapper pair the reconciler prepared for this
# exact backup: exactly one VolumeSnapshot and one VolumeSnapshotContent carry
# this environment's, this claim's and this backup's labels, and the pair is bound
# to each other, ready, and pointing at bak://<volume>/<backup>.
pair_ok() {
  local snapshots contents snapshot_count content_count selector problem
  state_entry_read "$1"
  PAIR_REASON=""
  PAIR_FATAL=false

  selector="$(printf '%s=true,%s=%s,%s=%s,%s=%s' \
    "$CSI_MANAGED_LABEL" "$CSI_ENVIRONMENT_LABEL" "$CSI_ENVIRONMENT" \
    "$CSI_CLAIM_LABEL" "$STATE_CLAIM" "$CSI_BACKUP_LABEL" "$STATE_STORE")"

  if ! snapshots="$(kc -n "$STATE_NAMESPACE" get volumesnapshots -l "$selector" -o json 2>/dev/null)"; then
    PAIR_REASON="the managed VolumeSnapshots of ${STATE_NAMESPACE} are unreadable"
    return 1
  fi
  if ! contents="$(kc get volumesnapshotcontents -l "$selector" -o json 2>/dev/null)"; then
    PAIR_REASON="the managed VolumeSnapshotContents are unreadable"
    return 1
  fi
  snapshot_count="$(printf '%s' "$snapshots" | "$JQ" -r '(.items // []) | length')"
  content_count="$(printf '%s' "$contents" | "$JQ" -r '(.items // []) | length')"
  if [[ -z "$snapshot_count" || -z "$content_count" ]]; then
    PAIR_REASON="the managed snapshot objects are not readable lists"
    return 1
  fi
  if [[ "$snapshot_count" -eq 0 || "$content_count" -eq 0 ]]; then
    PAIR_REASON="no managed VolumeSnapshot/VolumeSnapshotContent carries this claim's and this backup's labels yet"
    return 1
  fi
  if [[ "$snapshot_count" -gt 1 || "$content_count" -gt 1 ]]; then
    PAIR_FATAL=true
    PAIR_REASON="${snapshot_count} VolumeSnapshot(s) and ${content_count} VolumeSnapshotContent(s) carry this claim's and this backup's labels, so the pair is ambiguous"
    return 1
  fi

  if ! problem="$("$JQ" -r -n \
    --argjson snapshot "$(printf '%s' "$snapshots" | "$JQ" -c '.items[0]')" \
    --argjson content "$(printf '%s' "$contents" | "$JQ" -c '.items[0]')" \
    --arg namespace "$STATE_NAMESPACE" --arg claim "$STATE_CLAIM" \
    --arg backup "$STATE_STORE" --arg volume "$STATE_VOLUME" \
    --arg class "$CSI_SNAPSHOT_CLASS" --arg environment "$CSI_ENVIRONMENT" \
    --arg managed_label "$CSI_MANAGED_LABEL" --arg environment_label "$CSI_ENVIRONMENT_LABEL" \
    --arg claim_label "$CSI_CLAIM_LABEL" --arg backup_label "$CSI_BACKUP_LABEL" \
    --arg source_volume_annotation "$CSI_SOURCE_VOLUME_ANNOTATION" \
    --arg managed_by "$CSI_MANAGED_BY" --arg driver "$LONGHORN_DRIVER" \
    --arg retain "$CSI_RETAIN_POLICY" --arg scheme "$CSI_HANDLE_SCHEME" \
    "$PAIR_PROBLEM")"; then
    PAIR_REASON="the managed snapshot objects could not be read"
    return 1
  fi
  if [[ -n "$problem" ]]; then
    PAIR_FATAL=true
    PAIR_REASON="the managed wrapper pair for backup ${STATE_STORE} is not this claim's prepared pair: ${problem}"
    return 1
  fi
  return 0
}

# wait_for_pair LINE - poll until the pair is present exactly once and consistent.
wait_for_pair() {
  local line="$1"
  local deadline=$((SECONDS + $(remaining_seconds)))
  while :; do
    if pair_ok "$line"; then
      return 0
    fi
    if [[ "$PAIR_FATAL" == true ]]; then
      print_error "backup gate: ${PAIR_REASON}"
      return 1
    fi
    if [[ "$SECONDS" -ge "$deadline" ]] || deadline_expired; then
      print_error "the ${GATE_DEADLINE}s backup-gate deadline expired waiting for the prepared snapshot pair of ${STATE_CLAIM:-the claim}'s backup: ${PAIR_REASON:-no reason recorded}"
      return 1
    fi
    sleep "$POLL_INTERVAL"
  done
}

#--- pvc-restore-audit: the ledger a teardown cannot delete ----------------

AUDIT_PRESENT=false
AUDIT_CLAIM=""
AUDIT_JOB=""
AUDIT_DIR_PATH=""

AUDIT_TARGET_PROBLEM=$(
  cat <<'JQ'
def env($name): [ (.spec.template.spec.containers[]?.env[]? | select(.name == $name) | .value) ] | first // "";
def volume_of($mount):
  [ (.spec.template.spec.containers[]?.volumeMounts[]? | select(.mountPath == $mount) | .name) ] | first // "";
def hostpath($volume):
  [ (.spec.template.spec.volumes[]? | select(.name == $volume) | .hostPath.path) ] | first // "";
(env("PVC_NAME")) as $claim
| (env("RECURRING_JOB")) as $job
| (env("AUDIT_DIR")) as $audit_dir
| [ (if ($claim | length) == 0 then "the audit Deployment names no PVC_NAME" else empty end),
    (if ($job | length) == 0 then "the audit Deployment names no RECURRING_JOB" else empty end),
    (if ($audit_dir | length) == 0 then "the audit Deployment names no AUDIT_DIR" else empty end),
    (if (hostpath(volume_of($audit_dir)) | length) == 0 then
       "the audit Deployment mounts no hostPath at \($audit_dir), so its ledger is not on the host where a teardown cannot delete it"
     else empty end),
    (if ((.status.readyReplicas // 0) | tonumber) < 1 then
       "the audit pod is not ready, so nothing is witnessing this claim's backups"
     else empty end) ]
| first // ""
JQ
)
readonly AUDIT_TARGET_PROBLEM

# audit_deployment - the audit Deployment of this cluster, or "" when this cluster
# runs no audit at all. A namespace without its Deployment is a half state the
# gate refuses rather than reads past.
audit_deployment() {
  local document
  if ! kc get namespace "$AUDIT_NS" >/dev/null 2>&1; then
    return 0
  fi
  if ! document="$(kc -n "$AUDIT_NS" get deployment "$AUDIT_DEPLOYMENT" -o json 2>/dev/null)"; then
    print_error "backup gate: namespace ${AUDIT_NS} exists but its Deployment ${AUDIT_DEPLOYMENT} cannot be read: the audited claim's backup is not being witnessed, and this gate will not guess whether that matters" >&2
    return 1
  fi
  printf '%s' "$document"
}

# load_audit_target - resolve what the audit watches out of its own Deployment,
# never from a name assumed here.
load_audit_target() {
  AUDIT_PRESENT=false
  local document problem
  if ! document="$(audit_deployment)"; then
    return 1
  fi
  if [[ -z "$document" ]]; then
    print_warning "backup gate: no ${AUDIT_NS}/${AUDIT_DEPLOYMENT} on this cluster, so no claim is under pvc-restore-audit's witness and no ledger is required"
    return 0
  fi
  if ! problem="$(printf '%s' "$document" | "$JQ" -r "$AUDIT_TARGET_PROBLEM")"; then
    print_error "backup gate: could not read the audit Deployment ${AUDIT_NS}/${AUDIT_DEPLOYMENT}"
    return 1
  fi
  if [[ -n "$problem" ]]; then
    print_error "backup gate: ${problem}"
    return 1
  fi
  AUDIT_CLAIM="$(printf '%s' "$document" | "$JQ" -r '[ (.spec.template.spec.containers[]?.env[]? | select(.name == "PVC_NAME") | .value) ] | first // ""')"
  AUDIT_JOB="$(printf '%s' "$document" | "$JQ" -r '[ (.spec.template.spec.containers[]?.env[]? | select(.name == "RECURRING_JOB") | .value) ] | first // ""')"
  # shellcheck disable=SC2016 # single-quoted on purpose: this is jq syntax, not shell
  AUDIT_DIR_PATH="$(printf '%s' "$document" | "$JQ" -r '
    ([ (.spec.template.spec.containers[]?.env[]? | select(.name == "AUDIT_DIR") | .value) ] | first // "") as $mount
    | ([ (.spec.template.spec.containers[]?.volumeMounts[]? | select(.mountPath == $mount) | .name) ] | first // "") as $volume
    | ([ (.spec.template.spec.volumes[]? | select(.name == $volume) | .hostPath.path) ] | first // "")')"
  if [[ -z "$AUDIT_CLAIM" || -z "$AUDIT_JOB" ]]; then
    print_error "backup gate: the audit Deployment ${AUDIT_NS}/${AUDIT_DEPLOYMENT} names no claim or no RecurringJob"
    return 1
  fi
  if [[ ! "$AUDIT_DIR_PATH" =~ ^/[A-Za-z0-9._/-]+$ ]]; then
    print_error "backup gate: the audit's host directory is '${AUDIT_DIR_PATH}', which is not a plain path this script will read over ssh"
    return 1
  fi
  AUDIT_PRESENT=true
  print_status "backup gate: ${AUDIT_NS}/${AUDIT_DEPLOYMENT} audits ${AUDIT_NS}/${AUDIT_CLAIM} against RecurringJob ${AUDIT_JOB}, ledger at ${AUDIT_DIR_PATH} on $TARGET"
  return 0
}

# audit_host - run one command against the audited host directory over ssh. The
# path is validated as a plain path before any command is built from it.
audit_host() {
  # shellcheck disable=SC2029 # the remote command is built here, from a validated path
  ssh "${SSH_OPTS[@]}" "$TARGET" "$1"
}

AUDIT_LEDGER_PROBLEM=$(
  cat <<'JQ'
([ (.associations // [])[] | select(.snapshot == $snapshot and .backup == $backup and .volume == $volume) ]) as $matches
| if ((.pvc.namespace // "") != $namespace) or ((.pvc.name // "") != $claim) then
    "fatal\tthe ledger audits \((.pvc.namespace // "none") + "/" + (.pvc.name // "none")), not \($namespace)/\($claim)"
  elif (.volume // "") != $volume then
    "fatal\tthe ledger records volume \(.volume // "none" | tojson), not \($volume | tojson)"
  elif (.recurringJob // "") != $job then
    "fatal\tthe ledger enforces RecurringJob \(.recurringJob // "none" | tojson), not \($job | tojson), so it would never witness this backup"
  elif ($matches | length) > 1 then
    "fatal\tthe ledger holds the association of snapshot \($snapshot) with backup \($backup) \($matches | length) times"
  elif ($matches | length) == 0 then
    "wait\tthe ledger holds no witnessed association of snapshot \($snapshot) with backup \($backup) yet"
  else empty end
JQ
)
readonly AUDIT_LEDGER_PROBLEM

AUDIT_REASON=""
AUDIT_FATAL=false

# audit_witnessed LINE - one poll of the ledger on the host: it has to carry the
# association between this gate's snapshot and this gate's backup for this
# volume, under the job the audit enforces.
audit_witnessed() {
  local document problem category
  state_entry_read "$1"
  AUDIT_REASON=""
  AUDIT_FATAL=false

  if audit_host "test -e ${AUDIT_DIR_PATH}/${AUDIT_BLOCK_FILE}"; then
    AUDIT_REASON="${AUDIT_DIR_PATH}/${AUDIT_BLOCK_FILE} is present: the audit is blocked by a finding of its own, so it cannot witness this backup"
    AUDIT_FATAL=true
    return 1
  fi
  if ! document="$(audit_host "cat ${AUDIT_DIR_PATH}/${AUDIT_LEDGER_FILE}" 2>/dev/null)"; then
    AUDIT_REASON="the audit ledger ${AUDIT_DIR_PATH}/${AUDIT_LEDGER_FILE} could not be read over ssh from ${TARGET}"
    return 1
  fi
  if ! problem="$(printf '%s' "$document" | "$JQ" -r \
    --arg namespace "$STATE_NAMESPACE" --arg claim "$STATE_CLAIM" \
    --arg volume "$STATE_VOLUME" --arg job "$STATE_JOB" \
    --arg snapshot "$STATE_SNAPSHOT" --arg backup "$STATE_BACKUP" \
    "$AUDIT_LEDGER_PROBLEM" 2>/dev/null)"; then
    AUDIT_REASON="the audit ledger ${AUDIT_DIR_PATH}/${AUDIT_LEDGER_FILE} is not a readable ledger"
    AUDIT_FATAL=true
    return 1
  fi
  if [[ -z "$problem" ]]; then
    return 0
  fi
  IFS=$'\t' read -r category AUDIT_REASON <<<"$problem"
  if [[ "$category" != "wait" ]]; then
    AUDIT_FATAL=true
  fi
  return 1
}

# wait_for_audit_witness LINE - poll the ledger until it holds the association.
wait_for_audit_witness() {
  local line="$1"
  local deadline=$((SECONDS + $(remaining_seconds)))
  while :; do
    if audit_witnessed "$line"; then
      return 0
    fi
    if [[ "$AUDIT_FATAL" == true ]]; then
      print_error "backup gate: ${AUDIT_REASON}"
      return 1
    fi
    if [[ "$SECONDS" -ge "$deadline" ]] || deadline_expired; then
      print_error "the ${GATE_DEADLINE}s backup-gate deadline expired waiting for ${AUDIT_NS}'s ledger to witness ${STATE_CLAIM:-the audited claim}'s backup: ${AUDIT_REASON:-no reason recorded}"
      return 1
    fi
    sleep "$POLL_INTERVAL"
  done
}

# audit_covers_selection - the claim pvc-restore-audit watches has to be one of the
# claims this gate backs up, under the job the audit enforces.
audit_covers_selection() {
  local entry namespace claim uid volume job count=0 matched=""
  for entry in "${SELECTED[@]}"; do
    IFS='|' read -r namespace claim uid volume job <<<"$entry"
    if [[ "$namespace" == "$AUDIT_NS" && "$claim" == "$AUDIT_CLAIM" ]]; then
      count=$((count + 1))
      matched="$entry"
    fi
  done
  if [[ "$count" -eq 0 ]]; then
    print_error "backup gate: ${AUDIT_NS}/${AUDIT_DEPLOYMENT} audits ${AUDIT_NS}/${AUDIT_CLAIM}, but that claim is not enrolled in an enabled backup job, so there would be no backup of it to witness"
    return 1
  fi
  if [[ "$count" -gt 1 ]]; then
    print_error "backup gate: ${AUDIT_NS}/${AUDIT_CLAIM} appears ${count} times in the selection, which cannot describe one claim"
    return 1
  fi
  IFS='|' read -r namespace claim uid volume job <<<"$matched"
  if [[ "$job" != "$AUDIT_JOB" ]]; then
    print_error "backup gate: ${AUDIT_NS}/${AUDIT_CLAIM} is enrolled in RecurringJob ${job}, but its audit enforces ${AUDIT_JOB}: the audit would never witness a backup this gate took"
    return 1
  fi
  return 0
}

# verify_cluster_target - the tools the identity check needs, and the identity check
# itself: the context's API server and its single node have to be the machine at
# --target. The backup gate and --skip-backup both ask this, and neither stops a
# cluster it could not identify.
verify_cluster_target() {
  if [[ ! -x "$KUBECTL" ]]; then
    print_error "kubectl is not runnable at '${KUBECTL}', so the cluster behind --kube-context cannot be identified"
    return 1
  fi
  if [[ ! -x "$JQ" ]]; then
    print_error "jq is not runnable at '${JQ}'"
    return 1
  fi
  verify_cluster_identity
}

#--- The gate --------------------------------------------------------------

# verify_identity_unchanged - re-read every selected claim and the backup this gate
# verified. A claim that was re-created (new uid), a claim whose volume changed and
# a backup that is gone are all identity drift, and the teardown stops on them.
verify_identity_unchanged() {
  local line pv state current_uid current_handle document
  while IFS= read -r line; do
    if [[ -z "$line" ]]; then
      continue
    fi
    state_entry_read "$line"
    current_uid="$(kc -n "$STATE_NAMESPACE" get pvc "$STATE_CLAIM" -o jsonpath='{.metadata.uid}' 2>/dev/null || true)"
    if [[ -z "$current_uid" ]]; then
      print_error "backup gate: ${STATE_NAMESPACE}/${STATE_CLAIM} no longer exists: it was deleted after its backup was verified"
      return 1
    fi
    if [[ "$current_uid" != "$STATE_UID" ]]; then
      print_error "backup gate: ${STATE_NAMESPACE}/${STATE_CLAIM} now has uid '${current_uid}', not '${STATE_UID}': it was deleted and re-created after its backup was verified, so that backup no longer describes it"
      return 1
    fi
    pv="$(kc -n "$STATE_NAMESPACE" get pvc "$STATE_CLAIM" -o jsonpath='{.spec.volumeName}' 2>/dev/null || true)"
    if [[ -z "$pv" ]]; then
      print_error "backup gate: ${STATE_NAMESPACE}/${STATE_CLAIM} has no volume any more, so its verified backup no longer describes it"
      return 1
    fi
    current_handle="$(kc get pv "$pv" -o jsonpath='{.spec.csi.volumeHandle}' 2>/dev/null || true)"
    if [[ "$current_handle" != "$STATE_VOLUME" ]]; then
      print_error "backup gate: ${STATE_NAMESPACE}/${STATE_CLAIM} is now bound to volume '${current_handle:-none}', not '${STATE_VOLUME}': its data moved after the backup was verified"
      return 1
    fi
    if ! document="$(backup_json "$STATE_BACKUP")"; then
      print_error "backup gate: could not re-read Backup ${STATE_BACKUP}, so ${STATE_NAMESPACE}/${STATE_CLAIM}'s data is not proven to be in the backup target"
      return 1
    fi
    if [[ -z "$document" ]]; then
      print_error "backup gate: Backup ${STATE_BACKUP} of ${STATE_NAMESPACE}/${STATE_CLAIM} is gone: a retention sweep or another run removed it"
      return 1
    fi
    state="$(printf '%s' "$document" | "$JQ" -r '.status.state // ""')"
    if [[ "$state" != "Completed" ]]; then
      print_error "backup gate: Backup ${STATE_BACKUP} of ${STATE_NAMESPACE}/${STATE_CLAIM} is now '${state:-unknown}', not Completed"
      return 1
    fi
  done <"$GATE_STATE_FILE"
  return 0
}

# matching_state_line CLAIM - the verified-backup state line of one claim.
matching_state_line() {
  local line
  while IFS= read -r line; do
    if [[ -z "$line" ]]; then
      continue
    fi
    if [[ "$(printf '%s' "$line" | cut -d'|' -f2)" == "$1" && "$(printf '%s' "$line" | cut -d'|' -f1)" == "$AUDIT_NS" ]]; then
      printf '%s' "$line"
      return 0
    fi
  done <"$GATE_STATE_FILE"
  return 1
}

# run_backup_gate - the whole preflight. Nothing in here runs the helper's stop or
# teardown: a non-zero return means the cluster is left exactly as it was.
run_backup_gate() {
  local line job_problems index

  GATE_STARTED=$SECONDS
  RUN_ID="$(date +%Y%m%d%H%M%S)-${RANDOM}"

  print_status "backup gate: ${GATE_DEADLINE}s budget, run ${RUN_ID}"
  if ! verify_cluster_target; then
    return 1
  fi
  if ! collect_cluster_state; then
    return 1
  fi

  if ! job_problems="$(global_job_problems)"; then
    print_error "backup gate: could not read the RecurringJobs in ${LONGHORN_NS}"
    return 1
  fi
  if [[ -n "$job_problems" ]]; then
    while IFS= read -r line; do
      print_error "backup gate: ${line}"
    done <<<"$job_problems"
    print_error "nothing is stopped while a RecurringJob could back up volumes this gate cannot enumerate"
    return 1
  fi

  if ! report_selection; then
    return 1
  fi
  report_orphan_volumes

  if [[ "${#SELECTED[@]}" -eq 0 ]]; then
    print_status "backup gate: nothing to prove; the teardown may proceed"
    return 0
  fi

  GATE_STATE_FILE="$(mktemp)"
  # shellcheck disable=SC2064 # intentional: expand the path now, not at exit
  trap "rm -f -- '$GATE_STATE_FILE'" EXIT

  if ! load_csi_config; then
    print_error "nothing is stopped: a backup this environment keeps no restore index of is not a backup the next cluster can restore from"
    return 1
  fi
  if ! load_audit_target; then
    return 1
  fi
  if [[ "$AUDIT_PRESENT" == true ]] && ! audit_covers_selection; then
    return 1
  fi

  if ! back_up_selected_claims; then
    print_error "nothing is stopped and nothing is deleted: the backup gate did not get every protected volume into the backup target"
    return 1
  fi

  index=0
  while IFS= read -r line; do
    if [[ -z "$line" ]]; then
      continue
    fi
    index=$((index + 1))
    print_status "backup gate: proving backup ${index}/${#SELECTED[@]} against ${CSI_BUCKET}/${CSI_INDEX_KEY} and its prepared snapshot"
    if ! wait_for_index_record "$line"; then
      return 1
    fi
    if ! wait_for_pair "$line"; then
      return 1
    fi
  done <"$GATE_STATE_FILE"

  if [[ "$AUDIT_PRESENT" == true ]]; then
    if ! line="$(matching_state_line "$AUDIT_CLAIM")"; then
      print_error "backup gate: no verified backup of the audited claim ${AUDIT_NS}/${AUDIT_CLAIM} was recorded"
      return 1
    fi
    print_status "backup gate: waiting for ${AUDIT_NS}'s ledger to witness the association of ${AUDIT_CLAIM}'s snapshot with its backup"
    if ! wait_for_audit_witness "$line"; then
      return 1
    fi
  fi

  if ! verify_identity_unchanged; then
    return 1
  fi

  print_status "backup gate: every protected volume is in the backup target and the restore index records it; the teardown may proceed"
  return 0
}

# run_skip_backup_preflight - everything --skip-backup keeps: the same identity check
# the gate starts with, and neither a backup nor a proof of one. It reads no restore
# index, no snapshot pair and no audit ledger, and no gate failure is reachable from
# here: the flag has to be given, and the identity check still refuses.
run_skip_backup_preflight() {
  if ! verify_cluster_target; then
    return 1
  fi
  print_warning "--skip-backup: no backup was taken and no restore readiness was verified for ${CLUSTER_NAME} on ${TARGET}"
  print_warning "--skip-backup: every PVC's data on ${CLUSTER_NAME} is deleted unbacked, including every claim an enabled Longhorn backup job protects"
  print_warning "--skip-backup: nothing in this run records a volume in the restore index, prepares a snapshot pair, or has the pvc-restore-audit ledger witness a backup, so no claim on the next cluster can be restored from them"
  return 0
}

print_warning "tearing down $CLUSTER_NAME on $TARGET destroys all of its PVC data (every Longhorn volume)"
if ! check_target; then
  exit 1
fi

# Asked before a kubeconfig or the gate is needed: a host the cluster is already gone
# from has nothing to back up and nothing to delete.
if ! check_cluster_state; then
  exit 1
fi
if [[ "$CLUSTER_ALREADY_GONE" == true ]]; then
  exit 0
fi

if [[ "$SKIP_BACKUP" == true ]]; then
  if ! run_skip_backup_preflight; then
    print_error "the cluster could not be identified, so it was left running: nothing was stopped and nothing was deleted, and --skip-backup does not skip this check"
    exit 1
  fi
elif ! run_backup_gate; then
  print_error "the backup gate did not pass, so the cluster was left running: nothing was stopped and nothing was deleted"
  print_error "--skip-backup is the only way past the gate, and it has to be asked for: a failed backup is refused, never skipped"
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
