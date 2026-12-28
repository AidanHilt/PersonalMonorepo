#!/bin/bash
# Harness for backup-stack-tests, run as the flake check
# "backup-stack-tests-test" (see mkTest in nix/scripts/flake.nix).
#
# It runs the REAL built script ($SCRIPT_PACKAGE/bin/backup-stack-tests), and
# the only thing faked is the cluster: BACKUP_STACK_TESTS_KUBECTL points the
# script at the kubectl stand-in assembled below, which logs every API call,
# keeps every manifest it is applied, and models the API behaviours the script
# has to survive:
#
#   - a RecurringJob the Longhorn 1.8 datastore rejects ("invalid job Name
#     empty"), which must fail tier1's gate and skip the dependent scratch-PVC
#     backup drill instead of waiting for a backup nothing will start;
#   - a Pod applied onto an existing name, which the API rejects because a
#     pod's env is immutable - so a fixture pod has to be named per run, or a
#     leftover one from an earlier run fails the run instead of being reused;
#   - a Longhorn volume label patch (and the readback that follows it), which
#     is how the scratch claim is associated with a recurring-job group: Longhorn
#     selects volumes, not claims, so a run that only labels the claim backs
#     nothing up;
#   - the restore-scanner's state ConfigMap and Longhorn's backup history, which
#     are what the restore drills wait on: every fixture claim is recorded and
#     archived as its own volume, each backup read reports one completed backup
#     more than the read before, and every volume carries a restore reference, so
#     the drills resolve without real scanner ticks or cron waits.
#   - a tick the scanner never received, which is what an un-injected caller the
#     mesh's allow-list does not admit looks like from the outside: the Function
#     is Ready and the state ConfigMap stays the empty map the chart renders.
#     The scanner waits have to report the delivery path and the scanner's own log
#     then, not just a ConfigMap that never changed.
#   - object deletion, which a one-shot fixture pod needs (a finished pod still
#     references its claim, so kubernetes.io/pvc-protection keeps the claim from
#     being deleted until the pod is gone), a namespace probe that starts absent,
#     a PVC list that can hold another run's claims, and a claim deletion the
#     cluster accepts but never completes (pvc-protection holding it): the run has
#     to bound that wait, name what still references the claim, and fail the drill
#     instead of waiting forever.
#   - the restore the CSI tier performs: a second claim whose data source has to be
#     the prepared wrapper, provisioned onto a longhorn volume of its own, and read
#     back to the marker data this run wrote. STUB_RESTORE_DS_NAME/_KIND/_GROUP model
#     a claim naming another snapshot, STUB_RESTORE_VOLUME_HANDLE/_DRIVER a claim bound
#     to the source volume or to another driver, STUB_RESTORE_PHASE a claim that never
#     binds, STUB_RESTORE_POD_PHASE a reader pod that never mounts, and
#     STUB_RESTORE_LOG_BLOB/_MARKER restored data that differs from the source's.
#
# The selection scenarios then drive the same stub in both modes: a default run
# exercises every consumer, and a --longhorn-only run has to reach Longhorn's
# own checks while never touching a CNPG or SeaweedFS namespace - no Secret, no
# canary, no backup, no recovery cluster, no cleanup. Destructive gating is
# checked through a --longhorn-only tier3 run without --destructive, which has
# to be refused before any API call is made.
#
# Nothing here needs a cluster, network, Nix, Git, agent-validate, or a
# project formatter or linter. Assertion helpers always return 0 and only
# count failures, so one broken expectation cannot hide the rest under the
# builder's errexit.

failures=0

if [[ -z "${SCRIPT_PACKAGE:-}" ]]; then
  printf '%s\n' 'backup-stack-tests: SCRIPT_PACKAGE is empty; this harness needs the built script' >&2
  exit 1
fi

SCRIPT="${SCRIPT_PACKAGE}/bin/backup-stack-tests"

# The script colors its verdicts (PASS/FAIL/SKIP), so assertions against its
# output compare the same text with the escape sequences stripped.
ESC=$'\033'

WORK="$(mktemp -d)"
cleanup() { rm -rf "$WORK"; }
trap cleanup EXIT

STUB="$WORK/kubectl"

# --- the kubectl stand-in --------------------------------------------------

cat >"$STUB" <<'STUB_BODY'
#!/bin/bash
# A kubectl stand-in for the harness. STUB_LOG, STUB_OBJECTS, STUB_STATE,
# STUB_COUNTER, STUB_APPLIES, STUB_LABELS and STUB_DELETED are set by the
# harness, as is STUB_CSI_READS (how many times the run has read the restore index).
# STUB_REJECT_RECURRING_JOB decides whether a RecurringJob apply comes
# back rejected, STUB_REJECT_LABEL whether a volume label patch is rejected,
# STUB_DROP_LABEL whether an accepted patch fails to show up in the readback,
# STUB_NAMESPACE_EXISTS whether the fixture namespace already exists,
# STUB_POD_PHASE the phase a pod reads back as, STUB_PODS_JSON/STUB_PVC_LIST_JSON
# the pod and claim list reads, and STUB_PVC_STUCK whether a claim deletion is
# accepted but never completes (kubernetes.io/pvc-protection). The STUB_RESTORE_*
# variables describe the restore claim and the volume a restore provisions into.
set -uo pipefail

args=()
for arg in "$@"; do
  case "$arg" in
  --request-timeout=*) ;;
  *) args+=("$arg") ;;
  esac
done

ns=""
if [[ "${args[0]:-}" == "-n" ]]; then
  ns="${args[1]:-}"
  args=("${args[@]:2}")
fi
verb="${args[0]:-}"
resource="${args[1]:-}"
name="${args[2]:-}"
case "$name" in
-o | -l | --*) name="" ;;
esac

printf 'call ns=%s verb=%s resource=%s name=%s raw=%s\n' "$ns" "$verb" "$resource" "$name" "$*" >>"$STUB_LOG"

# --- CSI restore state -----------------------------------------------------
# The restore index document and the wrapper pair the reconciler would have written
# for this run's own fixture claim. The backup identity is derived from the newest
# Backup this stand-in has reported, which is the same list the script derives its
# own expectation from, so the two agree without the harness knowing the run id.
# STUB_CSI_INDEX and STUB_CSI_PAIR select the negative states.
csi_backup_count() {
  local count
  count="$(cat "$STUB_STATE" 2>/dev/null || printf '0')"
  count="${count:-0}"
  if [[ "$count" -lt 2 ]]; then
    count=2
  fi
  printf '%s' "$count"
}

csi_backup_created_at() {
  printf '2026-01-01T00:%02d:00Z' "$1"
}

csi_newest_backup() {
  printf 'backup-%s' "$(( $(csi_backup_count) - 1 ))"
}

csi_newest_backup_created_at() {
  csi_backup_created_at "$(( $(csi_backup_count) - 1 ))"
}

csi_claim() { printf '%s' "${STUB_CSI_CLAIM:-scratch-csi}"; }
csi_namespace() { printf '%s' "${STUB_CSI_NAMESPACE:-backup-test}"; }
csi_environment() { printf '%s' "${STUB_CSI_ENVIRONMENT:-staging-cluster}"; }
csi_snapshot_name() { printf 'rs-%s-stub' "$(csi_claim)"; }
csi_content_name() { printf '%s-content' "$(csi_snapshot_name)"; }

# csi_managed_labels - the labels both prepared objects carry.
csi_managed_labels() {
  printf '"restore-csi.miura.io/managed":"true","restore-csi.miura.io/environment":"%s","restore-csi.miura.io/claim":"%s","restore-csi.miura.io/backup":"%s","app.kubernetes.io/managed-by":"restore-scanner"' \
    "$(csi_environment)" "$(csi_claim)" "$(csi_newest_backup)"
}

# csi_snapshot_item - one managed VolumeSnapshot. STUB_CSI_PAIR=unready leaves the
# binding empty and both readiness flags false, which is the state a poll has to
# keep waiting for.
csi_snapshot_item() {
  local ready=true bound
  bound="$(csi_content_name)"
  if [[ "${STUB_CSI_PAIR:-ready}" == unready ]]; then
    ready=false
    bound=""
  fi
  printf '{"metadata":{"name":"%s","namespace":"%s","labels":{%s},"annotations":{"restore-csi.miura.io/source-volume":"vol-1"}},"spec":{"volumeSnapshotClassName":"%s","source":{"volumeSnapshotContentName":"%s"}},"status":{"readyToUse":%s,"boundVolumeSnapshotContentName":"%s"}}' \
    "$(csi_snapshot_name)" "$(csi_namespace)" "$(csi_managed_labels)" \
    "${STUB_CSI_SNAPSHOT_CLASS:-restore-csi-longhorn}" "$(csi_content_name)" "$ready" "$bound"
}

# csi_content_item - one managed VolumeSnapshotContent. STUB_CSI_PAIR=mismatched
# points its snapshot handle at another backup, which no wait can correct.
csi_content_item() {
  local ready=true handle
  handle="bak://vol-1/$(csi_newest_backup)"
  if [[ "${STUB_CSI_PAIR:-ready}" == unready ]]; then
    ready=false
  fi
  if [[ "${STUB_CSI_PAIR:-ready}" == mismatched ]]; then
    handle="bak://vol-1/backup-other"
  fi
  printf '{"metadata":{"name":"%s","labels":{%s},"annotations":{"restore-csi.miura.io/source-volume":"vol-1","restore-csi.miura.io/backup-created-at":"%s"}},"spec":{"volumeSnapshotRef":{"namespace":"%s","name":"%s"},"source":{"snapshotHandle":"%s"},"driver":"driver.longhorn.io","deletionPolicy":"Retain","volumeSnapshotClassName":"%s"},"status":{"readyToUse":%s}}' \
    "$(csi_content_name)" "$(csi_managed_labels)" "$(csi_newest_backup_created_at)" \
    "$(csi_namespace)" "$(csi_snapshot_name)" "$handle" \
    "${STUB_CSI_SNAPSHOT_CLASS:-restore-csi-longhorn}" "$ready"
}

# csi_index_record UID VOLUME BACKUP CREATED_AT - one claim record of the restore
# index, for the fixture claim of the namespace the scenario is running in.
csi_index_record() {
  printf '{"namespace":"%s","claim":"%s","claimUID":"%s","sourceVolume":"%s","sourceVolumes":["%s"],"backups":[{"volumeName":"%s","backupName":"%s","createdAt":"%s"}]}' \
    "$(csi_namespace)" "$(csi_claim)" "$1" "$2" "$2" "$2" "$3" "$4"
}

# csi_index_item VOLUME BACKUP CREATED_AT - that record as the reconciler leaves it
# after observing this run's claim.
csi_index_item() {
  csi_index_record "uid-$(csi_claim)" "$@"
}

# csi_index_document READS - the document the index canary pod prints, selected by
# STUB_CSI_INDEX: ok (default), missing-record, malformed, unreadable,
# wrong-environment, wrong-volume, ambiguous-record, stale-generation, stale-backup or
# stale-backup-forever. READS is how many times the run has read the index, which is
# what lets a stale state converge on a later tick.
csi_index_document() {
  local mode="${STUB_CSI_INDEX:-ok}"
  local reads="${1:-1}"
  local environment claims
  environment="$(csi_environment)"
  case "$mode" in
  unreadable)
    printf 'INDEX-BEGIN\nINDEX-READ-FAILED\n'
    return 0
    ;;
  malformed)
    printf 'INDEX-BEGIN\nINDEX-DOCUMENT this is not a json document\nINDEX-END\n'
    return 0
    ;;
  esac
  case "$mode" in
  missing-record) claims="" ;;
  wrong-environment)
    environment="prod-cluster"
    claims="$(csi_index_item vol-1 "$(csi_newest_backup)" "$(csi_newest_backup_created_at)")"
    ;;
  wrong-volume)
    claims="$(csi_index_item vol-other "$(csi_newest_backup)" "$(csi_newest_backup_created_at)")"
    ;;
  ambiguous-record)
    claims="$(csi_index_item vol-1 "$(csi_newest_backup)" "$(csi_newest_backup_created_at)"),$(csi_index_item vol-1 "$(csi_newest_backup)" "$(csi_newest_backup_created_at)")"
    ;;
  stale-generation)
    # An earlier claim of the same name, whose uid and volume generation the retained
    # index still names until a tick has seen this run's own claim.
    if [[ "$reads" -le 1 ]]; then
      claims="$(csi_index_record "uid-$(csi_claim)-earlier" vol-earlier "$(csi_newest_backup)" "$(csi_newest_backup_created_at)")"
    else
      claims="$(csi_index_item vol-1 "$(csi_newest_backup)" "$(csi_newest_backup_created_at)")"
    fi
    ;;
  stale-backup | stale-backup-forever)
    # The claim as the index already held it, without the backup this run has just
    # completed: the reconciler records it on a later tick.
    if [[ "$mode" == stale-backup-forever || "$reads" -le 1 ]]; then
      claims="$(csi_index_record "uid-$(csi_claim)" vol-1 backup-earlier "$(csi_backup_created_at 0)")"
    else
      claims="$(csi_index_item vol-1 "$(csi_newest_backup)" "$(csi_newest_backup_created_at)")"
    fi
    ;;
  *)
    claims="$(csi_index_item vol-1 "$(csi_newest_backup)" "$(csi_newest_backup_created_at)")"
    ;;
  esac
  printf 'INDEX-BEGIN\nINDEX-DOCUMENT {"version":1,"environment":"%s","claims":[%s]}\nINDEX-END\n' \
    "$environment" "$claims"
}

case "$verb" in
version)
  echo "Client Version: v1.32.0"
  ;;
config)
  echo "stub-context"
  ;;
apply)
  count=$(($(cat "$STUB_COUNTER") + 1))
  printf '%s\n' "$count" >"$STUB_COUNTER"
  manifest="$STUB_APPLIES/$(printf '%03d' "$count").yaml"
  cat >"$manifest"
  kind="$(sed -n '/^kind: /{s/^kind: //;p;q}' "$manifest")"
  objname="$(sed -n '/^  name: /{s/^  name: //;p;q}' "$manifest")"
  objns="$(sed -n '/^  namespace: /{s/^  namespace: //;p;q}' "$manifest")"
  printf 'applied %s %s %s %s\n' "$kind" "$objns" "$objname" "$manifest" >>"$STUB_LOG"
  if [[ "$kind" == RecurringJob && "${STUB_REJECT_RECURRING_JOB:-false}" == true ]]; then
    echo "Error from server (Invalid): error when creating \"STDIN\": RecurringJob.longhorn.io \"$objname\" is invalid: invalid job Name empty" >&2
    exit 1
  fi
  if [[ "$kind" == Pod ]] && grep -qxF "Pod/$objns/$objname" "$STUB_OBJECTS"; then
    echo "The Pod \"$objname\" is invalid: spec: Forbidden: pod updates may not change fields other than spec.containers[*].image, spec.initContainers[*].image, spec.activeDeadlineSeconds, spec.tolerations (only to or from empty) or ephemeralContainers[*].image: env" >&2
    exit 1
  fi
  printf '%s\n' "$kind/$objns/$objname" >>"$STUB_OBJECTS"
  # An apply takes the object back: a claim that was deleted and re-created by a
  # restore drill is present again.
  grep -vxF "$kind/$objns/$objname" "$STUB_DELETED" >"$STUB_DELETED.tmp" 2>/dev/null || true
  mv "$STUB_DELETED.tmp" "$STUB_DELETED" 2>/dev/null || true
  ;;
delete)
  # kubectl delete <resource> <name> [--ignore-not-found] [--wait=true|false]
  if [[ "$resource" == pvc && "${STUB_PVC_STUCK:-false}" == true ]]; then
    # Accepted, and the claim stays: kubernetes.io/pvc-protection, or a storage
    # finalizer. The request is what the script has to bound.
    exit 0
  fi
  if [[ -n "$name" ]]; then
    case "$resource" in
    pvc) kind="PersistentVolumeClaim" ;;
    pod) kind="Pod" ;;
    namespace) kind="Namespace" ;;
    *) kind="$resource" ;;
    esac
    printf '%s/%s/%s\n' "$kind" "$ns" "$name" >>"$STUB_DELETED"
  fi
  ;;
label)
  # kubectl label <resource> <name> [--overwrite] key=value...
  if [[ "${STUB_REJECT_LABEL:-false}" == true ]]; then
    echo "Error from server (Forbidden): volumes.longhorn.io \"$name\" is forbidden: cannot patch resource" >&2
    exit 1
  fi
  if [[ "${STUB_DROP_LABEL:-false}" == true ]]; then
    # Accepted but never visible on a read back, i.e. the label did not stick.
    exit 0
  fi
  for assignment in "${args[@]:3}"; do
    case "$assignment" in
    *=*) printf '%s\t%s\t%s\n' "$name" "${assignment%%=*}" "${assignment#*=}" >>"$STUB_LABELS" ;;
    *) ;;
    esac
  done
  ;;
get)
  case "$resource" in
  namespace)
    # create_namespace probes it first; a namespace the script has to create
    # itself is the default, and cleanup's namespace deletion then has something
    # to remove.
    if [[ "${STUB_NAMESPACE_EXISTS:-false}" == true ]]; then
      printf '%s\n' "${name:-$ns}"
    else
      echo "Error from server (NotFound): namespaces \"${name:-$ns}\" not found" >&2
      exit 1
    fi
    ;;
  secret)
    # Every key any consumer's Secret is asserted to carry, in one object:
    # assert_secret_keys only reads key presence, never a value.
    echo '{"data":{"rclone.conf":"","authKeyDataPlane":"","authKeyBackupPlane":"","AWS_ACCESS_KEY_ID":"","AWS_SECRET_ACCESS_KEY":"","AWS_ENDPOINTS":"","ACCESS_KEY_ID":"","ACCESS_SECRET_KEY":"","RESTORE_CSI_ACCESS_KEY_ID":"","RESTORE_CSI_SECRET_ACCESS_KEY":""}}'
    ;;
  volumesnapshotclass)
    # The class the chart renders under restoreCSI: Longhorn's driver, Retain.
    printf '{"metadata":{"name":"%s"},"driver":"driver.longhorn.io","deletionPolicy":"Retain"}\n' "$name"
    ;;
  volumesnapshots)
    case "${STUB_CSI_PAIR:-ready}" in
    missing) echo '{"items":[]}' ;;
    ambiguous) printf '{"items":[%s,%s]}\n' "$(csi_snapshot_item)" "$(csi_snapshot_item)" ;;
    *) printf '{"items":[%s]}\n' "$(csi_snapshot_item)" ;;
    esac
    ;;
  volumesnapshotcontents)
    case "${STUB_CSI_PAIR:-ready}" in
    missing) echo '{"items":[]}' ;;
    ambiguous) printf '{"items":[%s,%s]}\n' "$(csi_content_item)" "$(csi_content_item)" ;;
    *) printf '{"items":[%s]}\n' "$(csi_content_item)" ;;
    esac
    ;;
  endpoints)
    echo '{"subsets":[{"addresses":[{"ip":"10.43.0.10"}]}]}'
    ;;
  functions.miura.io)
    case "$*" in
    *jsonpath*) echo "True" ;;
    *) echo "{\"metadata\":{\"name\":\"${name}\"}}" ;;
    esac
    ;;
  serviceaccount)
    echo '{"metadata":{}}'
    ;;
  events)
    # A provisioning failure is reported as a claim event; this is what the run has
    # to surface after a restore claim never binds.
    if [[ -n "${STUB_RESTORE_PROVISION_ERROR:-}" ]]; then
      printf 'Warning ProvisioningFailed %s\n' "$STUB_RESTORE_PROVISION_ERROR"
    fi
    ;;
  configmap)
    # The restore reconciler's non-secret configuration, rendered by the
    # rclone-bridge chart when restoreCSI.enabled is true. STUB_NO_CSI_CONFIG models
    # an environment that never opted in.
    if [[ "$name" == restore-csi-config ]]; then
      if [[ "${STUB_NO_CSI_CONFIG:-false}" == true ]]; then
        echo "Error from server (NotFound): configmaps \"restore-csi-config\" not found" >&2
        exit 1
      fi
      printf '{"metadata":{"name":"restore-csi-config"},"data":{"RESTORE_CSI_ENABLED":"true","RESTORE_CSI_ENVIRONMENT":"%s","RESTORE_CSI_SNAPSHOT_CLASS":"%s","RESTORE_CSI_NAMESPACE":"miura","RESTORE_CSI_LEASE_NAME":"restore-csi-reconcile","RESTORE_CSI_LONGHORN_NAMESPACE":"longhorn-system","RESTORE_CSI_BACKUP_ENDPOINT":"http://rclone-bridge-backup.backup.svc.cluster.local:8080","RESTORE_CSI_BACKUP_BUCKET":"longhorn-backups","RESTORE_CSI_BACKUP_PREFIX":"","RESTORE_CSI_BACKUP_REGION":"local"}}\n' \
        "$(csi_environment)" "${STUB_CSI_SNAPSHOT_CLASS:-restore-csi-longhorn}"
      exit 0
    fi
    # The restore-scanner's state ConfigMap, whose keys are per claim. The script
    # asks for the live (`pvc.<ns>_<claim>`) and archived (`deleted.<ns>_<claim>`)
    # key of each of its own fixtures, so the stand-in derives them from the PVCs
    # this run applied: every fixture reads back as the volume handle it reports,
    # which is what makes the scanner's record and archive waits resolve without
    # real scanner ticks. STUB_EMPTY_CONFIGMAP keeps the chart's own empty map,
    # i.e. a tick that never arrived.
    if [[ "${STUB_EMPTY_CONFIGMAP:-false}" == true ]]; then
      echo '{"metadata":{},"data":{}}'
    else
      data=""
      seen=" "
      while IFS= read -r line; do
        case "$line" in
        PersistentVolumeClaim/*) ;;
        *) continue ;;
        esac
        entry="${line#PersistentVolumeClaim/}"
        entry="${entry/\//_}"
        case "$seen" in
        *" $entry "*) continue ;;
        esac
        seen+="$entry "
        data+="${data:+,}\"pvc.${entry}\":\"vol-1\",\"deleted.${entry}\":\"vol-1\""
      done <"$STUB_OBJECTS"
      printf '{"metadata":{},"data":{%s}}\n' "$data"
    fi
    ;;
  pingsources.sources.knative.dev)
    # The child miura generates for the restore-scanner's schedule trigger.
    printf '{"items":[{"metadata":{"name":"restore-scanner-pingsource-abc12345"},"spec":{"schedule":"*/1 * * * *"},"status":{"sinkUri":"http://restore-scanner.miura.svc.cluster.local","conditions":[{"type":"Ready","status":"True","reason":"SinkProvided"}]}}]}\n'
    ;;
  recurringjobs.longhorn.io)
    if [[ -n "$name" ]]; then
      printf '{"metadata":{"name":"%s"},"spec":{"enabled":true}}\n' "$name"
    else
      echo '{"items":[]}'
    fi
    ;;
  pvc)
    if [[ -z "$name" ]]; then
      # A list read: the namespace's existing claims, which is what the
      # foreign-run fixture check looks at. Empty unless a scenario seeds one.
      if [[ -n "${STUB_PVC_LIST_JSON:-}" ]]; then
        printf '%s\n' "$STUB_PVC_LIST_JSON"
      else
        echo '{"items":[]}'
      fi
      exit 0
    fi
    if grep -qxF "PersistentVolumeClaim/$ns/$name" "$STUB_DELETED" 2>/dev/null; then
      echo "Error from server (NotFound): persistentvolumeclaims \"$name\" not found" >&2
      exit 1
    fi
    # tier-csi creates its restore claim itself and probes it first, and a claim it
    # did not create is never restored into. Every other claim read is answered as
    # before, so this only narrows the probe.
    if [[ "$name" == *restore && "$*" != *jsonpath* ]] &&
      ! grep -qxF "PersistentVolumeClaim/$ns/$name" "$STUB_OBJECTS" 2>/dev/null; then
      echo "Error from server (NotFound): persistentvolumeclaims \"$name\" not found" >&2
      exit 1
    fi
    case "$*" in
    # The volume CR of a claim is named after the CLAIM's uid, so the stand-in
    # derives a distinct uid per claim: two fixtures must never share a volume.
    *metadata.uid*) echo "uid-${name}" ;;
    # The restore claim's data source is the wrapper the reconciler prepared. A
    # restored claim also ends up on a volume of its own, so its PV name never
    # matches the source claim's.
    *dataSource.kind*) echo "${STUB_RESTORE_DS_KIND:-VolumeSnapshot}" ;;
    *dataSource.apiGroup*) echo "${STUB_RESTORE_DS_GROUP:-snapshot.storage.k8s.io}" ;;
    *dataSource.name*) echo "${STUB_RESTORE_DS_NAME:-$(csi_snapshot_name)}" ;;
    *storageClassName*) echo "${STUB_STORAGE_CLASS:-longhorn}" ;;
    *requests.storage*) echo "1Gi" ;;
    *status.phase*)
      case "$name" in
      *restore*) echo "${STUB_RESTORE_PHASE:-Bound}" ;;
      *) echo "Bound" ;;
      esac
      ;;
    *volumeName*)
      case "$name" in
      *restore*) echo "pv-restore-uid" ;;
      *) echo "pvc-claim-uid" ;;
      esac
      ;;
    *) echo "Bound" ;;
    esac
    ;;
  volumes.longhorn.io)
    labels=""
    if [[ -f "$STUB_LABELS" ]]; then
      while IFS=$'\t' read -r labelled_volume label_key label_value; do
        [[ "$labelled_volume" == "$name" ]] || continue
        labels+="${labels:+,}\"${label_key}\":\"${label_value}\""
      done <"$STUB_LABELS"
    fi
    # spec.fromBackup is always set, i.e. the volume carries a restore reference.
    # The two drills that have to see a claim left alone (opt-out, no-backup)
    # return as soon as one shows up, and their quiet window is a real two-tick
    # wait this harness cannot afford, so the reference is always present: those
    # drills report their verdict immediately and a run finishes in seconds.
    printf '{"metadata":{"name":"%s","labels":{%s}},"spec":{"fromBackup":"backup-1"}}\n' "$name" "$labels"
    ;;
  pv)
    case "$*" in
    *volumeHandle*)
      # A restored claim is provisioned from the snapshot, so it gets a volume the
      # source claim never had; STUB_RESTORE_VOLUME_HANDLE=vol-1 models a claim bound
      # to the source volume instead.
      case "$name" in
      *restore*) echo "${STUB_RESTORE_VOLUME_HANDLE:-vol-restored}" ;;
      *) echo "vol-1" ;;
      esac
      ;;
    *)
      case "$name" in
      *restore*) echo "${STUB_RESTORE_DRIVER:-driver.longhorn.io}" ;;
      *) echo "driver.longhorn.io" ;;
      esac
      ;;
    esac
    ;;
  backups.longhorn.io)
    # Every read reports one more completed backup of vol-1 than the read before,
    # starting from none. The script records the count before it takes its own
    # backup and then waits for one more, so each such wait resolves on the next
    # read, while a fixture that must have no history at all (the no-backup
    # drill) sees one as soon as anything has been counted. Each CR carries the
    # name and backupstore creation time a restore index record or a prepared
    # wrapper is expected to name.
    seen=$(($(cat "$STUB_STATE") + 1))
    printf '%s\n' "$seen" >"$STUB_STATE"
    items=""
    index=1
    while [[ "$index" -lt "$seen" ]]; do
      items+="${items:+,}{\"metadata\":{\"name\":\"backup-${index}\",\"labels\":{\"backup-volume\":\"vol-1\",\"backup-name\":\"backup-${index}\"}},\"status\":{\"volumeName\":\"vol-1\",\"state\":\"Completed\",\"backupCreatedAt\":\"$(csi_backup_created_at "$index")\"}}"
      index=$((index + 1))
    done
    printf '{"items":[%s]}\n' "$items"
    ;;
  pods)
    if [[ -n "${STUB_PODS_JSON:-}" ]]; then
      # A seeded pod list, used to model a pod that still references a claim.
      printf '%s\n' "$STUB_PODS_JSON"
      exit 0
    fi
    case "$ns" in
    seaweedfs) echo '{"items":[{"metadata":{"name":"seaweedfs-filer-0"}}]}' ;;
    postgres)
      echo '{"items":[{"metadata":{"name":"postgres-1","labels":{"cnpg.io/cluster":"postgres-cluster","cnpg.io/instanceRole":"primary"}}}]}'
      ;;
    *) echo '{"items":[]}' ;;
    esac
    ;;
  pod)
    if grep -qxF "Pod/$ns/$name" "$STUB_DELETED" 2>/dev/null; then
      echo "Error from server (NotFound): pods \"$name\" not found" >&2
      exit 1
    fi
    # An index read the plane refuses is a pod that fails, exactly as rclone exits
    # non-zero on a missing object.
    if [[ "$name" == backup-stack-tests-index-* && "${STUB_CSI_INDEX:-ok}" == unreadable ]]; then
      echo "Failed"
      exit 0
    fi
    # The reader pod of the restored claim is what mounts the volume provisioned from
    # the snapshot, so a phase here is a mount that never happened.
    if [[ -n "${STUB_RESTORE_POD_PHASE:-}" && "$name" == *reader-*restore ]]; then
      echo "$STUB_RESTORE_POD_PHASE"
      exit 0
    fi
    echo "${STUB_POD_PHASE:-Succeeded}"
    ;;
  cluster.postgresql.cnpg.io)
    echo '{"spec":{"backup":{"barmanObjectStore":{"destinationPath":"s3://cnpg-backups/cluster"}}}}'
    ;;
  backup.postgresql.cnpg.io)
    echo "completed"
    ;;
  esac
  ;;
logs)
  case "$resource" in
  backup-stack-tests-index-*)
    # The index-read canary's log: the document itself between the markers the
    # embedded canary prints. Each read is one reconciler tick's view of the object,
    # so a document a later tick rewrites is only visible across reads.
    reads=$(($(cat "$STUB_CSI_READS") + 1))
    printf '%s\n' "$reads" >"$STUB_CSI_READS"
    csi_index_document "$reads"
    ;;
  deploy/pingsource-mt-adapter)
    # The adapter that POSTs each tick: a rejected delivery only ever shows up
    # here, and the status code it names is the sink's answer.
    printf '%s\n' \
      '{"level":"info","logger":"pingsource-mt-adapter","msg":"received request for restore-scanner-pingsource-abc12345"}' \
      '{"level":"error","logger":"pingsource-mt-adapter","msg":"failed to send cloudevent","error":"sink answered status code 403"}'
    ;;
  -l)
    # A revision pod log read by selector. STUB_NOISY_SCANNER_LOG emits more lines
    # than a diagnostic is allowed to print.
    if [[ "${STUB_NOISY_SCANNER_LOG:-false}" == true ]]; then
      index=1
      while [[ "$index" -le 80 ]]; do
        printf 'noise line %02d\n' "$index"
        index=$((index + 1))
      done
    else
      printf '%s\n' \
        'restore-scanner listening on :8080' \
        'restore-scanner: scan failed after pvc=4 appeared=1 vanished=0 restored=0 pending=1 skipped=0 failed=1: reading configmap miura/restore-mappings: forbidden'
    fi
    ;;
  *)
    # The default fixture log: what the writer reported, and read back by the reader.
    # STUB_RESTORE_LOG_BLOB/_MARKER make the restored claim's own read differ from the
    # source's, which is a digest or marker mismatch the run has to fail.
    blob=deadbeef
    marker="backup-stack-tests stub marker"
    if [[ "$resource" == *reader-*restore ]]; then
      blob="${STUB_RESTORE_LOG_BLOB:-$blob}"
      marker="${STUB_RESTORE_LOG_MARKER:-$marker}"
    fi
    printf 'BLOB-SHA256=%s\nMARKER=%s\nWRITER-OK\nCANARY-OK\nPURGED\n' "$blob" "$marker"
    ;;
  esac
  ;;
esac

exit 0
STUB_BODY
chmod +x "$STUB"

# --- assertion helpers -----------------------------------------------------

fail() {
  failures=$((failures + 1))
  printf 'FAIL: %s\n' "$*" >&2
}

show() {
  local line
  printf '  --- %s ---\n' "${1##*/}" >&2
  while IFS= read -r line; do
    printf '  | %s\n' "$line" >&2
  done <"$1"
}

expect_in_file() {
  # expect_in_file FILE NEEDLE LABEL
  if grep -qF -- "$2" "$1"; then
    return 0
  fi
  fail "$3: expected '$2' in ${1##*/}"
  show "$1"
  return 0
}

reject_in_file() {
  # reject_in_file FILE NEEDLE LABEL
  if ! grep -qF -- "$2" "$1"; then
    return 0
  fi
  fail "$3: did not expect '$2' in ${1##*/}"
  show "$1"
  return 0
}

expect_in_output() { expect_in_file "$sc_plain" "$1" "$2"; }
reject_in_output() { reject_in_file "$sc_plain" "$1" "$2"; }
expect_in_log() { expect_in_file "$sc_log" "$1" "$2"; }
reject_in_log() { reject_in_file "$sc_log" "$1" "$2"; }

expect_log_matches() {
  # expect_log_matches ERE LABEL
  if grep -qE -- "$1" "$sc_log"; then
    return 0
  fi
  fail "$2: expected a call matching /$1/ in the stub log"
  show "$sc_log"
  return 0
}

applied_manifest() {
  # applied_manifest KIND NAME: the manifest file the stub was last applied for
  # that object, or nothing when the run never applied one.
  local line
  line="$(grep -F "applied $1 " "$sc_log" | grep -F " $2 " | tail -n 1 || true)"
  printf '%s\n' "${line##* }"
}

run_id_of() {
  # run_id_of FILE: the run id the script printed in its opening status line.
  grep -m1 -oE 'run [0-9]{14}-[0-9]+' "$1" | cut -d' ' -f2 || true
}

line_of() {
  # line_of FILE NEEDLE: the 1-based line of the first fixed-string match, or "".
  grep -nF -- "$2" "$1" | head -n 1 | cut -d: -f1 || true
}

# --- running the script against the stub -----------------------------------

# stub_reset TAG: clean per-scenario stub state. The scenario's files are what
# the assertion helpers above read.
stub_reset() {
  local tag="$1"
  sc_log="$WORK/$tag.calls"
  sc_out="$WORK/$tag.out"
  sc_plain="$WORK/$tag.plain"
  sc_objects="$WORK/$tag.objects"
  sc_state="$WORK/$tag.state"
  sc_counter="$WORK/$tag.counter"
  sc_applies="$WORK/$tag.applies"
  sc_labels="$WORK/$tag.labels"
  sc_deleted="$WORK/$tag.deleted"
  sc_csi_reads="$WORK/$tag.csi-reads"
  sc_reject_recurring_job=false
  sc_reject_label=false
  sc_drop_label=false
  sc_empty_configmap=false
  sc_noisy_scanner_log=false
  sc_scanner_wait=""
  sc_namespace_exists=false
  sc_pod_phase=Succeeded
  sc_pods_json=""
  sc_pvc_list_json=""
  sc_pvc_stuck=false
  sc_pvc_delete_wait=""
  sc_no_csi_config=false
  sc_csi_environment=staging-cluster
  sc_csi_snapshot_class=restore-csi-longhorn
  sc_csi_namespace=""
  sc_csi_index=ok
  sc_csi_pair=ready
  sc_csi_index_wait=""
  sc_csi_pair_wait=""
  sc_restore_ds_name=""
  sc_restore_ds_kind=""
  sc_restore_ds_group=""
  sc_restore_phase=""
  sc_restore_pod_phase=""
  sc_restore_log_blob=""
  sc_restore_log_marker=""
  sc_restore_volume_handle=""
  sc_restore_driver=""
  sc_restore_provision_error=""
  sc_poll_interval=""
  : >"$sc_log"
  : >"$sc_objects"
  : >"$sc_state"
  : >"$sc_plain"
  : >"$sc_labels"
  : >"$sc_deleted"
  printf '0\n' >"$sc_csi_reads"
  printf '0\n' >"$sc_counter"
  mkdir -p "$sc_applies"
}

# invoke SCRIPT_ARGS...: run the script in this scenario, capturing its output
# (raw in $sc_out, colors stripped in $sc_plain) and returning its exit status.
invoke() {
  local status=0
  STUB_LOG="$sc_log" \
    STUB_OBJECTS="$sc_objects" \
    STUB_STATE="$sc_state" \
    STUB_COUNTER="$sc_counter" \
    STUB_APPLIES="$sc_applies" \
    STUB_LABELS="$sc_labels" \
    STUB_DELETED="$sc_deleted" \
    STUB_CSI_READS="$sc_csi_reads" \
    STUB_REJECT_RECURRING_JOB="$sc_reject_recurring_job" \
    STUB_REJECT_LABEL="$sc_reject_label" \
    STUB_DROP_LABEL="$sc_drop_label" \
    STUB_EMPTY_CONFIGMAP="$sc_empty_configmap" \
    STUB_NOISY_SCANNER_LOG="$sc_noisy_scanner_log" \
    STUB_NAMESPACE_EXISTS="$sc_namespace_exists" \
    STUB_POD_PHASE="$sc_pod_phase" \
    STUB_PODS_JSON="$sc_pods_json" \
    STUB_PVC_LIST_JSON="$sc_pvc_list_json" \
    STUB_PVC_STUCK="$sc_pvc_stuck" \
    STUB_NO_CSI_CONFIG="$sc_no_csi_config" \
    STUB_CSI_ENVIRONMENT="$sc_csi_environment" \
    STUB_CSI_SNAPSHOT_CLASS="$sc_csi_snapshot_class" \
    STUB_CSI_NAMESPACE="$sc_csi_namespace" \
    STUB_CSI_INDEX="$sc_csi_index" \
    STUB_CSI_PAIR="$sc_csi_pair" \
    STUB_RESTORE_DS_NAME="$sc_restore_ds_name" \
    STUB_RESTORE_DS_KIND="$sc_restore_ds_kind" \
    STUB_RESTORE_DS_GROUP="$sc_restore_ds_group" \
    STUB_RESTORE_PHASE="$sc_restore_phase" \
    STUB_RESTORE_POD_PHASE="$sc_restore_pod_phase" \
    STUB_RESTORE_LOG_BLOB="$sc_restore_log_blob" \
    STUB_RESTORE_LOG_MARKER="$sc_restore_log_marker" \
    STUB_RESTORE_VOLUME_HANDLE="$sc_restore_volume_handle" \
    STUB_RESTORE_DRIVER="$sc_restore_driver" \
    STUB_RESTORE_PROVISION_ERROR="$sc_restore_provision_error" \
    BACKUP_STACK_TESTS_SCANNER_WAIT="$sc_scanner_wait" \
    BACKUP_STACK_TESTS_PVC_DELETE_WAIT="$sc_pvc_delete_wait" \
    BACKUP_STACK_TESTS_CSI_INDEX_WAIT="$sc_csi_index_wait" \
    BACKUP_STACK_TESTS_CSI_PAIR_WAIT="$sc_csi_pair_wait" \
    BACKUP_STACK_TESTS_POLL_INTERVAL="$sc_poll_interval" \
    BACKUP_STACK_TESTS_KUBECTL="$STUB" \
    "$SCRIPT" "$@" >"$sc_out" 2>&1 || status=$?
  sed -e "s/${ESC}\\[[0-9;]*m//g" "$sc_out" >"$sc_plain"
  return "$status"
}

# --- scenarios -------------------------------------------------------------

# A RecurringJob the script applies itself has to carry spec.name equal to its
# metadata.name, and a job accepted by the API has to let the dependent
# scratch-PVC backup drill run.
scenario_manifest_names() {
  stub_reset manifest-names
  local ns="backup-test-manifest-names"

  if ! invoke tier1 --namespace "$ns" --ephemeral-recurring-job; then
    fail "manifest names: tier1 should pass when the stub accepts every apply"
    show "$sc_plain"
  fi

  expect_in_output "PASS Longhorn has an enabled RecurringJob for backup group 'standard'" \
    "manifest names: the Longhorn gate passes"
  expect_in_output "PASS scratch PVC $ns/scratch is Longhorn-backed, filled with marker data and backed up" \
    "manifest names: the dependent backup drill runs on a passing gate"

  local manifest names
  manifest="$(applied_manifest RecurringJob backup-stack-tests-ephemeral)"
  if [[ -z "$manifest" ]]; then
    fail "manifest names: the ephemeral RecurringJob was never applied"
    return 0
  fi
  expect_in_file "$manifest" "  task: backup" "manifest names: the job is a backup job"
  expect_in_file "$manifest" "    - \"standard\"" "manifest names: the job groups the scratch PVC's group"
  # Both metadata.name and spec.name, with the same value: Longhorn 1.8's
  # datastore validation rejects a job whose spec.name is empty or differs.
  names="$(grep -c '^  name: backup-stack-tests-ephemeral$' "$manifest" || true)"
  if [[ "${names:-0}" -ne 2 ]]; then
    fail "manifest names: expected metadata.name and spec.name to both be backup-stack-tests-ephemeral, found ${names:-0} such line(s)"
    show "$manifest"
  fi
}

# Longhorn's RecurringJobs select volumes by label, so the scratch claim's group
# association has to land on the claim's own Longhorn Volume CR - the claim's
# label is not what selects a volume. Exactly one volume may be labelled: the run
# labels the volume of the recurring scratch PVC it created and nothing else, and
# it does so after the marker data is written, so the backup it triggers covers
# that data. The harness drives tier1 only (tier2's plain no-backup drill waits on
# a real restore-scanner), so the "no association for a plain volume" side is
# covered by scope rather than by a run: only the recurring scratch path labels,
# the volume name is derived from the claim's own uid, and the single-call
# assertion below fails any implementation that labels more than that one volume.
scenario_volume_label_association() {
  stub_reset volume-label
  local ns="backup-test-volume-label"

  if ! invoke tier1 --namespace "$ns" --ephemeral-recurring-job; then
    fail "volume label: tier1 should pass when the stub accepts the label patch"
    show "$sc_plain"
  fi

  expect_in_log "verb=label resource=volumes.longhorn.io name=pvc-uid-scratch " \
    "volume label: the scratch claim's Longhorn volume is labelled"
  expect_in_log "recurring-job-group.longhorn.io/standard=enabled" \
    "volume label: the patch names the selected recurring-job group"

  local labels
  labels="$(grep -c '^call .*verb=label ' "$sc_log" || true)"
  if [[ "${labels:-0}" -ne 1 ]]; then
    fail "volume label: expected exactly one label patch (the run's own recurring scratch volume), got ${labels:-0}"
    show "$sc_log"
  fi

  local marker_line label_line
  marker_line="$({
    grep -n "applied Pod $ns " "$sc_log" | grep -F -- "-writer-scratch " | head -n 1 | cut -d: -f1
  } || true)"
  label_line="$(grep -n -F "verb=label resource=volumes.longhorn.io " "$sc_log" | head -n 1 | cut -d: -f1 || true)"
  if [[ -z "$marker_line" || -z "$label_line" ]]; then
    fail "volume label: expected a marker-writing pod and a label patch in the stub log (marker line ${marker_line:-none}, label line ${label_line:-none})"
    show "$sc_log"
    return 0
  fi
  if [[ "$marker_line" -ge "$label_line" ]]; then
    fail "volume label: the volume was labelled before the marker was written (marker line ${marker_line}, label line ${label_line})"
    show "$sc_log"
  fi
}

# A rejected apply is a failure of the Longhorn gate alone: the dependent
# backup drill is skipped instead of waiting for a backup nothing will start,
# and the consumer checks that do not depend on Longhorn still run.
scenario_rejected_job() {
  stub_reset rejected-job
  local ns="backup-test-rejected-job"
  sc_reject_recurring_job=true

  if invoke tier1 --namespace "$ns" --ephemeral-recurring-job; then
    fail "rejected job: the run recorded a failure, so it must not exit 0"
  fi

  expect_in_output "invalid job Name empty" \
    "rejected job: the API's own rejection reason reaches the operator"
  expect_in_output "[ERROR] the API server rejected the ephemeral RecurringJob longhorn-system/backup-stack-tests-ephemeral" \
    "rejected job: the apply failure is reported explicitly"
  expect_in_output "FAIL Longhorn has an enabled RecurringJob for backup group 'standard'" \
    "rejected job: the gate records the failure"
  expect_in_output "SKIP scratch PVC $ns/scratch backup drill" \
    "rejected job: the dependent backup drill is skipped rather than waited on"

  reject_in_log "applied PersistentVolumeClaim $ns scratch" \
    "rejected job: the dependent scratch PVC is never created"

  expect_in_output "PASS SeaweedFS filer has its Drive remote mounted at /buckets/gdrive" \
    "rejected job: the SeaweedFS filer check still runs"
  expect_in_output "PASS SeaweedFS data plane accepts a write and reads it back" \
    "rejected job: the SeaweedFS data-plane check still runs"
  expect_in_output "PASS CNPG cluster postgres/postgres-cluster has a barman object store and a completed on-demand Backup" \
    "rejected job: the CNPG check still runs"
}

# A fixture pod a previous run left behind must neither be re-applied (the API
# would reject the immutable env update) nor deleted: the run names its own pod
# per run and cleanup stays scoped to this run's label.
scenario_stale_writer_pod() {
  stub_reset stale-writer
  local ns="backup-test-stale-writer"
  # The fixed name the script used before fixture names carried the run id.
  printf 'Pod/%s/backup-stack-tests-writer-scratch\n' "$ns" >"$sc_objects"

  if ! invoke tier1 --namespace "$ns" --ephemeral-recurring-job; then
    fail "stale writer: the leftover fixture pod must not fail the run"
    show "$sc_plain"
  fi

  local run_id
  run_id="$(run_id_of "$sc_plain")"
  if [[ -z "$run_id" ]]; then
    fail "stale writer: could not read the run id from the script's own status line"
    show "$sc_plain"
    return 0
  fi

  expect_in_log "applied Pod $ns backup-stack-tests-$run_id-writer-scratch" \
    "stale writer: the fixture pod is named per run"
  reject_in_log "applied Pod $ns backup-stack-tests-writer-scratch " \
    "stale writer: the leftover name is never re-applied"
  reject_in_log "verb=delete resource=pod name=backup-stack-tests-writer-scratch" \
    "stale writer: the leftover pod is never deleted"
  expect_log_matches "verb=delete resource=pods .*backup-stack-tests/run-id=${run_id}" \
    "stale writer: cleanup deletes fixtures by this run's own label"
}

# A label patch the API rejects has to fail the scratch-PVC drill on the spot:
# nothing would ever back that volume up, so burning BACKUP_WAIT would report a
# timeout instead of the real cause.
scenario_label_patch_rejected() {
  stub_reset label-rejected
  local ns="backup-test-label-rejected"
  sc_reject_label=true

  if invoke tier1 --namespace "$ns" --ephemeral-recurring-job; then
    fail "label patch rejected: the run recorded a failure, so it must not exit 0"
  fi

  expect_in_output "[ERROR] the API server rejected labelling Longhorn volume longhorn-system/pvc-uid-scratch with recurring-job-group.longhorn.io/standard=enabled" \
    "label patch rejected: the rejection names the volume and the label"
  expect_in_output "FAIL scratch PVC $ns/scratch is Longhorn-backed, filled with marker data and backed up" \
    "label patch rejected: the scratch-PVC drill records the failure"
  reject_in_output "waiting for a completed Longhorn backup" \
    "label patch rejected: the run fails instead of waiting for a backup nothing would start"
}

# An accepted patch the readback does not show is just as useless: the group
# association has to be verified, not assumed.
scenario_label_readback_missing() {
  stub_reset label-readback
  local ns="backup-test-label-readback"
  sc_drop_label=true

  if invoke tier1 --namespace "$ns" --ephemeral-recurring-job; then
    fail "label readback: the run recorded a failure, so it must not exit 0"
  fi

  expect_in_output "[ERROR] Longhorn volume longhorn-system/pvc-uid-scratch reads back recurring-job-group.longhorn.io/standard='' instead of 'enabled'" \
    "label readback: a label that did not stick is reported as such"
  expect_in_output "FAIL scratch PVC $ns/scratch is Longhorn-backed, filled with marker data and backed up" \
    "label readback: the scratch-PVC drill records the failure"
  reject_in_output "waiting for a completed Longhorn backup" \
    "label readback: the run fails instead of waiting for a backup nothing would start"
}

# A one-shot fixture pod is deleted as soon as its log has been captured, and the
# claim it mounted is deleted without an unbounded kubectl wait: a finished pod
# still references its claim, and kubernetes.io/pvc-protection then keeps the claim
# in Terminating, which is exactly what stalled a live tier2 run at its first
# delete and re-create drill.
scenario_fixture_pod_cleanup() {
  stub_reset fixture-pod-cleanup
  local ns="backup-test-fixture-pod-cleanup"

  invoke tier2 --longhorn-only --namespace "$ns" --ephemeral-recurring-job || true

  local run_id pod logs_line delete_line claim_line
  run_id="$(run_id_of "$sc_plain")"
  if [[ -z "$run_id" ]]; then
    fail "fixture pod cleanup: could not read the run id from the script's own status line"
    show "$sc_plain"
    return 0
  fi
  pod="backup-stack-tests-$run_id-writer-scratch-restore"

  expect_in_output "PASS re-created PVC $ns/scratch-restore:" \
    "fixture pod cleanup: the delete and re-create drill reached its verdict"

  logs_line="$(line_of "$sc_log" "verb=logs resource=$pod ")"
  delete_line="$(line_of "$sc_log" "ns=$ns verb=delete resource=pod name=$pod ")"
  if [[ -z "$logs_line" || -z "$delete_line" ]]; then
    fail "fixture pod cleanup: expected a log read and a bounded pod deletion for $pod (log line ${logs_line:-none}, delete line ${delete_line:-none})"
    show "$sc_log"
  elif [[ "$logs_line" -ge "$delete_line" ]]; then
    fail "fixture pod cleanup: the fixture pod was deleted before its log was read (log line $logs_line, delete line $delete_line)"
  fi

  claim_line="$(line_of "$sc_log" "ns=$ns verb=delete resource=pvc name=scratch-restore ")"
  if [[ -z "$claim_line" ]]; then
    fail "fixture pod cleanup: the claim was not deleted with a bounded, wait-free request"
    show "$sc_log"
  elif [[ -n "$delete_line" && "$delete_line" -ge "$claim_line" ]]; then
    fail "fixture pod cleanup: the claim was deleted before the pod holding it was gone (pod line $delete_line, claim line $claim_line)"
  fi

  reject_in_log "--wait=true" \
    "fixture pod cleanup: no deletion may use an unbounded kubectl wait"
}

# A fixture pod that fails keeps both its log and its failure, and it is still
# removed: a failed writer pod holds its claim exactly as a successful one does.
scenario_fixture_pod_failure_log() {
  stub_reset fixture-pod-failure
  local ns="backup-test-fixture-pod-failure"
  sc_pod_phase=Failed

  if invoke tier1 --longhorn-only --namespace "$ns" --ephemeral-recurring-job; then
    fail "fixture pod failure: the run recorded a failure, so it must not exit 0"
  fi

  local run_id pod
  run_id="$(run_id_of "$sc_plain")"
  if [[ -z "$run_id" ]]; then
    fail "fixture pod failure: could not read the run id from the script's own status line"
    show "$sc_plain"
    return 0
  fi
  pod="backup-stack-tests-$run_id-writer-scratch"

  expect_in_output "pod $ns/$pod failed while using PVC scratch" \
    "fixture pod failure: the pod's failure is reported"
  expect_in_output "fixture pod $ns/$pod failed; its log follows" \
    "fixture pod failure: the run says the log follows"
  expect_in_output "WRITER-OK" \
    "fixture pod failure: the captured log is still printed"
  expect_in_output "FAIL scratch PVC $ns/scratch is Longhorn-backed" \
    "fixture pod failure: the drill records the failure"
  expect_in_log "ns=$ns verb=delete resource=pod name=$pod " \
    "fixture pod failure: the failed pod is still removed, so it cannot hold the claim"
}

# A claim whose deletion the cluster accepts and never completes (pvc-protection,
# or a storage finalizer) must not stall the run: the wait is bounded, the pods
# that still reference the claim are named, and the drill fails instead of hanging.
# No finalizer is removed and nothing is force-deleted.
scenario_claim_deletion_blocked() {
  stub_reset claim-deletion-blocked
  local ns="backup-test-claim-deletion-blocked"
  sc_pvc_stuck=true
  sc_pvc_delete_wait=0
  sc_pods_json='{"items":[{"metadata":{"name":"leftover-writer"},"spec":{"volumes":[{"name":"data","persistentVolumeClaim":{"claimName":"scratch-restore"}}]}}]}'

  if invoke tier2 --longhorn-only --namespace "$ns" --ephemeral-recurring-job; then
    fail "claim deletion blocked: the run recorded a failure, so it must not exit 0"
  fi

  expect_in_output "timed out after 0s waiting for: PVC $ns/scratch-restore to be deleted" \
    "claim deletion blocked: the wait times out instead of hanging"
  expect_in_output "FAIL PVC auto-restore: could not delete $ns/scratch-restore" \
    "claim deletion blocked: the drill records the failure"
  expect_in_output "still present because pod(s) still reference it: leftover-writer" \
    "claim deletion blocked: the pod still referencing the claim is named"
  expect_in_output "kubernetes.io/pvc-protection" \
    "claim deletion blocked: the reason the claim is held is named"

  reject_in_log "finalizer" "claim deletion blocked: no finalizer is touched"
  reject_in_log "verb=patch resource=pvc" "claim deletion blocked: the claim is never patched"

  local creates
  creates="$(grep -cF "applied PersistentVolumeClaim $ns scratch-restore " "$sc_log" || true)"
  if [[ "${creates:-0}" -ne 1 ]]; then
    fail "claim deletion blocked: the drill re-created a claim it could not delete (applies: ${creates:-0})"
    show "$sc_log"
  fi
}

# A namespace that already holds another run's fixture claims is refused, not
# adopted: the fixture claim names are fixed, so an apply would otherwise relabel
# - and later cleanup delete - a --keep or interrupted run's claim.
scenario_foreign_run_fixtures() {
  stub_reset foreign-fixtures
  local ns="backup-test-foreign-fixtures"
  sc_namespace_exists=true
  sc_pvc_list_json='{"items":[{"metadata":{"name":"scratch","labels":{"backup-stack-tests/run-id":"20240101000000-1"}}}]}'

  if invoke tier1 --longhorn-only --namespace "$ns" --ephemeral-recurring-job; then
    fail "foreign fixtures: another run's claims must fail the run, not be adopted"
  fi

  expect_in_output "FAIL fixture namespace $ns holds no fixture PVC from another run" \
    "foreign fixtures: the guard records the failure"
  expect_in_output "already holds fixture PVC(s) from another run: scratch (run 20240101000000-1)" \
    "foreign fixtures: the foreign claim and its run id are named"
  expect_in_output "will not adopt, relabel or delete them" \
    "foreign fixtures: the refusal states what it never does"
  expect_in_output "different --namespace" \
    "foreign fixtures: the message names the way out"

  local run_id
  run_id="$(run_id_of "$sc_plain")"
  if [[ -z "$run_id" ]]; then
    fail "foreign fixtures: could not read the run id from the script's own status line"
    show "$sc_plain"
    return 0
  fi

  expect_in_log "ns=$ns verb=get resource=pvc name= " \
    "foreign fixtures: the namespace's claims are listed before anything is created"
  reject_in_log "applied PersistentVolumeClaim" \
    "foreign fixtures: no fixture claim is applied onto another run's"
  reject_in_log "applied RecurringJob" \
    "foreign fixtures: the run stops before creating its own fixtures"
  reject_in_log "verb=label" \
    "foreign fixtures: another run's claim is never relabelled"
  reject_in_log "delete pvc scratch" \
    "foreign fixtures: another run's claim is never deleted"
  expect_in_log "ns=$ns verb=delete resource=pvc name= " \
    "foreign fixtures: cleanup deletes claims by label in this run's namespace"
  expect_in_log "-l backup-stack-tests/run-id=$run_id" \
    "foreign fixtures: cleanup still removes only this run's own labelled claims"
  reject_in_log "verb=delete resource=namespace" \
    "foreign fixtures: the namespace that still holds another run's claim is left in place"
  expect_in_output "still holds fixture PVC(s) from another run" \
    "foreign fixtures: leaving the namespace in place is reported"
}

# Without --longhorn-only every consumer is still exercised, which is the
# behaviour the flag has to leave untouched: CNPG's and SeaweedFS' Secrets, their
# canaries, the data plane's Service and the cross-plane check all still run, and
# cleanup still reaches every consumer's namespace.
scenario_default_selection() {
  stub_reset default-selection
  local ns="backup-test-default-selection"

  if ! invoke tier0 --namespace "$ns"; then
    fail "default selection: tier0 should pass when the stub answers every check"
    show "$sc_plain"
  fi

  expect_in_output "PASS Secret postgres/postgres-backup-credentials carries the CNPG key pair and AWS_ENDPOINTS" \
    "default selection: the CNPG Secret is asserted"
  expect_in_output "PASS Secret seaweedfs/seaweedfs-remote-credentials carries the AWS key pair and AWS_ENDPOINTS" \
    "default selection: the SeaweedFS Secret is asserted"
  expect_in_output "PASS Service backup/rclone-bridge-data exists with ready endpoints" \
    "default selection: the data plane's Service is asserted"
  expect_in_output "PASS backup plane accepts the CNPG SigV4 pair" \
    "default selection: the CNPG canary runs"
  expect_in_output "PASS data plane accepts the SeaweedFS SigV4 pair" \
    "default selection: the SeaweedFS canary runs"
  expect_in_output "PASS an object written through the data plane is readable through the backup plane" \
    "default selection: the cross-plane check runs"
  expect_in_log "ns=postgres " "default selection: the CNPG namespace is used"
  expect_in_log "ns=seaweedfs " "default selection: the SeaweedFS namespace is used"
}

# --longhorn-only narrows tier0 to the Longhorn consumer: the bridge Secret and
# backup-plane Service it reaches through, Longhorn's own credentials, the
# restore-scanner, and the backup-plane round trip. Neither other consumer's
# Secret, canary or namespace may be touched, not even by cleanup.
scenario_longhorn_only_plumbing() {
  stub_reset longhorn-only-plumbing
  local ns="backup-test-longhorn-only"

  if ! invoke tier0 --longhorn-only --namespace "$ns"; then
    fail "longhorn-only plumbing: tier0 should pass when the stub answers every Longhorn check"
    show "$sc_plain"
  fi

  expect_in_output "longhorn-only mode: CNPG and SeaweedFS resources are never read, created or cleaned up" \
    "longhorn-only plumbing: the run announces its scope"
  expect_in_output "PASS Secret backup/rclone-bridge-config carries rclone.conf and both plane auth key lists" \
    "longhorn-only plumbing: the bridge Secret is still asserted"
  expect_in_output "PASS Secret longhorn-system/longhorn-backup-credentials carries the AWS key pair and AWS_ENDPOINTS" \
    "longhorn-only plumbing: Longhorn's own Secret is asserted"
  expect_in_output "PASS Service backup/rclone-bridge-backup exists with ready endpoints" \
    "longhorn-only plumbing: the backup-plane Service is still asserted"
  expect_in_output "PASS restore-scanner Function is Ready in miura" \
    "longhorn-only plumbing: the restore-scanner is still asserted"
  expect_in_output "PASS backup plane accepts the Longhorn SigV4 pair" \
    "longhorn-only plumbing: the Longhorn round trip still runs"

  reject_in_output "postgres-backup-credentials" \
    "longhorn-only plumbing: the CNPG Secret is never read"
  reject_in_output "seaweedfs-remote-credentials" \
    "longhorn-only plumbing: the SeaweedFS Secret is never read"
  reject_in_output "rclone-bridge-data" \
    "longhorn-only plumbing: the data plane's Service is never read"
  reject_in_output "CNPG SigV4 pair" \
    "longhorn-only plumbing: the CNPG canary never runs"
  reject_in_output "SeaweedFS SigV4 pair" \
    "longhorn-only plumbing: the SeaweedFS canary never runs"
  reject_in_output "cross-plane" \
    "longhorn-only plumbing: the cross-plane check never runs"

  reject_in_log "ns=postgres " "longhorn-only plumbing: nothing touches the postgres namespace"
  reject_in_log "ns=seaweedfs " "longhorn-only plumbing: nothing touches the seaweedfs namespace"
  expect_in_log "verb=delete resource=namespace" \
    "longhorn-only plumbing: cleanup still removes this run's own fixture namespace"
}

# The same narrowing in tier1: the Longhorn gate and scratch-PVC backup drill run
# and the SeaweedFS and CNPG checks do not, so a broken CNPG leaves Longhorn
# coverage intact. Cleanup has to stay inside this run's own Longhorn fixtures:
# no CNPG backup, recovery cluster or foreign canary is touched.
scenario_longhorn_only_backup() {
  stub_reset longhorn-only-backup
  local ns="backup-test-longhorn-only-backup"

  if ! invoke tier1 --longhorn-only --namespace "$ns" --ephemeral-recurring-job; then
    fail "longhorn-only backup: tier1 should pass when the stub answers every Longhorn check"
    show "$sc_plain"
  fi

  expect_in_output "PASS Longhorn has an enabled RecurringJob for backup group 'standard'" \
    "longhorn-only backup: the Longhorn gate runs"
  expect_in_output "PASS scratch PVC $ns/scratch is Longhorn-backed, filled with marker data and backed up" \
    "longhorn-only backup: the scratch-PVC backup drill runs"

  reject_in_output "SeaweedFS filer has its Drive remote mounted" \
    "longhorn-only backup: the filer mount check never runs"
  reject_in_output "SeaweedFS data plane accepts a write" \
    "longhorn-only backup: the data-plane round trip never runs"
  reject_in_output "CNPG cluster postgres/postgres-cluster" \
    "longhorn-only backup: the CNPG backup never runs"

  reject_in_log "ns=postgres " "longhorn-only backup: nothing touches the postgres namespace"
  reject_in_log "ns=seaweedfs " "longhorn-only backup: nothing touches the seaweedfs namespace"
  reject_in_log "resource=backup.postgresql.cnpg.io" \
    "longhorn-only backup: no CNPG Backup is created or deleted"
  reject_in_log "resource=cluster.postgresql.cnpg.io" \
    "longhorn-only backup: no CNPG recovery cluster is created or deleted"
  expect_in_log "verb=delete resource=namespace" \
    "longhorn-only backup: cleanup still removes this run's own fixture namespace"
  expect_log_matches "verb=delete resource=pods .*backup-stack-tests/run-id=" \
    "longhorn-only backup: cleanup still removes this run's own fixture pods"
}

# A standalone --longhorn-only tier2 run never went through tier1, so it applies
# the same recurring-job gate tier1 and tier3 do before its backup-dependent
# drills: with --ephemeral-recurring-job the fixture job is created here, and the
# auto-restore and opt-out drills then run instead of being skipped. The no-backup
# drill does not depend on the gate and runs either way.
scenario_longhorn_only_tier2_gate() {
  stub_reset longhorn-only-tier2
  local ns="backup-test-longhorn-only-tier2"

  invoke tier2 --longhorn-only --namespace "$ns" --ephemeral-recurring-job || true

  expect_in_output "PASS Longhorn has an enabled RecurringJob for backup group 'standard'" \
    "longhorn-only tier2 gate: the gate passes on the fixture job"
  reject_in_output "SKIP PVC auto-restore drill" \
    "longhorn-only tier2 gate: a passing gate never skips the auto-restore drill"
  reject_in_output "SKIP opt-out skip drill" \
    "longhorn-only tier2 gate: a passing gate never skips the opt-out drill"
  expect_in_output "PASS re-created PVC $ns/scratch-restore: the restore-scanner set spec.fromBackup on its Longhorn volume (pvc-<claim uid>)" \
    "longhorn-only tier2 gate: the auto-restore drill runs to its verdict"
  expect_in_output "watching $ns/scratch-optout for two scanner ticks" \
    "longhorn-only tier2 gate: the opt-out drill runs"
  reject_in_output "restore-scanner diagnostics" \
    "longhorn-only tier2 gate: a passing scanner wait dumps no diagnostics"

  local gate_line drill_line
  gate_line="$(grep -n "applied RecurringJob longhorn-system backup-stack-tests-ephemeral " "$sc_log" | head -n 1 | cut -d: -f1 || true)"
  drill_line="$(grep -n "applied PersistentVolumeClaim $ns scratch-restore " "$sc_log" | head -n 1 | cut -d: -f1 || true)"
  if [[ -z "$gate_line" || -z "$drill_line" ]]; then
    fail "longhorn-only tier2 gate: expected the fixture job apply and the drill's scratch PVC apply in the stub log (job line ${gate_line:-none}, drill line ${drill_line:-none})"
    show "$sc_log"
    return 0
  fi
  if [[ "$gate_line" -ge "$drill_line" ]]; then
    fail "longhorn-only tier2 gate: the drill's scratch PVC was applied before the gate ran (job line ${gate_line}, drill line ${drill_line})"
    show "$sc_log"
  fi
}

# The other half of the prerequisite: an unavailable job. With
# --ephemeral-recurring-job it is the gate's own apply that fails, and then the two
# backup-dependent drills are skipped rather than waiting on a backup nothing will
# start, while the independent no-backup drill still runs. No backup wait is
# reached at all, so the run fails fast instead of burning BACKUP_WAIT.
scenario_longhorn_only_tier2_gate_failure() {
  stub_reset longhorn-only-tier2-failure
  local ns="backup-test-longhorn-only-tier2-failure"
  sc_reject_recurring_job=true

  invoke tier2 --longhorn-only --namespace "$ns" --ephemeral-recurring-job || true

  expect_in_output "FAIL Longhorn has an enabled RecurringJob for backup group 'standard'" \
    "longhorn-only tier2 gate failure: the gate records the failure"
  expect_in_output "SKIP PVC auto-restore drill" \
    "longhorn-only tier2 gate failure: the backup-dependent auto-restore drill is skipped"
  expect_in_output "SKIP opt-out skip drill" \
    "longhorn-only tier2 gate failure: the backup-dependent opt-out drill is skipped"
  reject_in_log "applied PersistentVolumeClaim $ns scratch-restore " \
    "longhorn-only tier2 gate failure: the skipped auto-restore drill creates no fixture"
  reject_in_log "applied PersistentVolumeClaim $ns scratch-optout " \
    "longhorn-only tier2 gate failure: the skipped opt-out drill creates no fixture"
  reject_in_output "waiting for a completed Longhorn backup" \
    "longhorn-only tier2 gate failure: nothing waits on a backup that cannot start"
  expect_in_log "applied PersistentVolumeClaim $ns scratch-nobackup " \
    "longhorn-only tier2 gate failure: the independent no-backup drill still runs"
}

# A scanner wait that times out is usually a delivery problem, not a scanner
# problem: the PingSource adapter's POST is answered `403` by the revision's
# sidecar when the mesh's allow-list does not admit the adapter's source IP, and
# that appears nowhere in the ConfigMap the wait reads. The timeout therefore has
# to report the delivery path and the scanner's own log, keep its own original
# error, and still record the drill's failure. A zero BACKUP_STACK_TESTS_SCANNER_WAIT
# is what expires the scanner wait immediately; every other wait resolves on its
# first predicate, so the run reaches the scanner wait directly rather than
# sleeping through the real quarter-hour.
scenario_scanner_timeout_diagnostics() {
  stub_reset scanner-timeout
  local ns="backup-test-scanner-timeout"
  sc_empty_configmap=true
  sc_scanner_wait=0

  if invoke tier2 --longhorn-only --namespace "$ns" --ephemeral-recurring-job; then
    fail "scanner timeout: no recorded claim means no tick arrived, so the run must not exit 0"
  fi

  expect_in_output "timed out after 0s waiting for: the restore-scanner to record ${ns}/scratch-restore" \
    "scanner timeout: the wait's own error is still reported"
  expect_in_output "FAIL PVC auto-restore: the scanner never recorded volume vol-1 for ${ns}/scratch-restore" \
    "scanner timeout: the drill still records its own failure"

  expect_in_output "restore-scanner diagnostics for miura/restore-mappings" \
    "scanner timeout: the diagnostics header is printed"
  expect_in_output "PingSources generated for restore-scanner" \
    "scanner timeout: the generated PingSource is dumped"
  expect_in_output "restore-scanner-pingsource-abc12345 ready=True:SinkProvided" \
    "scanner timeout: the PingSource's own Ready state is shown"
  expect_in_output "PingSource adapter delivery errors (knative-eventing/deploy/pingsource-mt-adapter)" \
    "scanner timeout: the adapter's log is dumped"
  expect_in_output "sink answered status code 403" \
    "scanner timeout: the rejected delivery and its status code are shown"
  expect_in_output "restore-scanner log (last 40 lines)" \
    "scanner timeout: the scanner's own log is dumped"
  expect_in_output "restore-scanner: scan failed" \
    "scanner timeout: the scanner's own error is shown"
  expect_in_log "ns=knative-eventing verb=logs resource=deploy/pingsource-mt-adapter" \
    "scanner timeout: the adapter log is read from knative-eventing"
}

# Neither dump is allowed to flood the run it is diagnosing: a log longer than
# the diagnostic's own bound is trimmed to its newest lines instead of pasted
# whole.
scenario_scanner_timeout_bounded_logs() {
  stub_reset scanner-timeout-bounded
  local ns="backup-test-scanner-timeout-bounded"
  sc_empty_configmap=true
  sc_noisy_scanner_log=true
  sc_scanner_wait=0

  invoke tier2 --longhorn-only --namespace "$ns" --ephemeral-recurring-job || true

  expect_in_output "80 lines, showing the last 60" \
    "scanner timeout bounded: an oversized log is trimmed and says so"
  expect_in_output "noise line 80" \
    "scanner timeout bounded: the newest lines are kept"
  reject_in_output "noise line 01" \
    "scanner timeout bounded: the oldest lines are dropped"
}

# tier3 is destructive by design, and longhorn-only does not relax that: it has
# to be refused before a single API call, exactly as without the flag.
scenario_longhorn_only_destructive_gate() {
  stub_reset longhorn-only-destructive
  local ns="backup-test-longhorn-only-destructive"

  if invoke tier3 --longhorn-only --namespace "$ns"; then
    fail "longhorn-only destructive gate: tier3 must not run without --destructive"
  fi

  expect_in_output "tier3 deletes live bridge pods and scales the data plane to zero, so it needs --destructive" \
    "longhorn-only destructive gate: the refusal names the reason"
  reject_in_log "call " \
    "longhorn-only destructive gate: no API call is made before the refusal"
}

# --- tier-csi --------------------------------------------------------------

# A run whose index, wrapper pair and restored claim all read back consistent passes
# every check of the CSI tier. Nothing in it deletes or re-creates a claim, and no
# restore reference is read or written, which is the guard that it runs no legacy
# `spec.fromBackup` drill.
scenario_csi_preparation_passes() {
  stub_reset csi-preparation
  local ns="backup-test-csi-preparation"
  sc_csi_namespace="$ns"

  if ! invoke tier-csi --namespace "$ns" --ephemeral-recurring-job; then
    fail "csi preparation: tier-csi should pass when the index and the pair read back consistent"
    show "$sc_plain"
  fi

  expect_in_output "PASS ConfigMap miura/restore-csi-config carries this environment's CSI restore configuration" \
    "csi preparation: the chart's configuration is read"
  expect_in_output "PASS VolumeSnapshotClass restore-csi-longhorn is the Retain-policy driver.longhorn.io class every wrapper names" \
    "csi preparation: the class object is asserted"
  expect_in_output "PASS Secret miura/restore-csi-credentials carries the reconciler's backup-plane key pair" \
    "csi preparation: the credential Secret is asserted"
  expect_in_output "PASS restore-scanner Function is Ready in miura (deployment only: it says nothing about a prepared snapshot)" \
    "csi preparation: deployment readiness is reported separately from a prepared snapshot"
  expect_in_output "PASS Longhorn has an enabled RecurringJob for backup group 'standard'" \
    "csi preparation: the recurring-job gate runs"
  expect_in_output "PASS scratch PVC $ns/scratch-csi is Longhorn-backed, filled with marker data and backed up" \
    "csi preparation: the fixture claim is backed up"
  expect_in_output "PASS the restore index longhorn-backups/restore-index-staging-cluster.json records $ns/scratch-csi at volume vol-1 with completed backup backup-" \
    "csi preparation: the index is read through the backup plane and verified"
  expect_in_output "PASS a managed VolumeSnapshot and VolumeSnapshotContent exist once for backup backup-" \
    "csi preparation: the wrapper pair is found exactly once and ready"
  expect_in_output "PASS the content names bak://vol-1/backup-" \
    "csi preparation: the content's source identity is asserted"
  expect_in_output "PASS the snapshot is bound to exactly that content" \
    "csi preparation: the binding and managed identity are asserted"

  expect_in_log "ns=$ns verb=get resource=volumesnapshots name= " \
    "csi preparation: the pair is looked up by the reconciler's own labels"
  expect_in_log "restore-csi.miura.io/claim=scratch-csi" \
    "csi preparation: the lookup names the claim"
  expect_in_log "restore-csi.miura.io/backup=backup-" \
    "csi preparation: the lookup names the indexed backup"
  expect_in_log "verb=get resource=volumesnapshotcontents name= " \
    "csi preparation: the cluster-scoped content is looked up too"
  expect_in_log "applied Pod miura backup-stack-tests-index-" \
    "csi preparation: the index is read by a canary pod in miura, next to the credential Secret"

  # The credential reaches the canary only as a secretKeyRef, never as a value.
  if ! grep -rqF 'name: restore-csi-credentials' "$sc_applies"; then
    fail "csi preparation: the index canary does not mount the reconciler's credential Secret"
    show "$sc_log"
  fi
  if ! grep -rqF 'RESTORE_CSI_ACCESS_KEY_ID' "$sc_applies"; then
    fail "csi preparation: the index canary does not read the reconciler's own access key"
    show "$sc_log"
  fi

  reject_in_output "restore-scanner set spec.fromBackup" \
    "csi preparation: no legacy restore drill verdict is reported"
  reject_in_log "fromBackup" \
    "csi preparation: no restore reference is read or written"
  reject_in_log "verb=delete resource=pvc name=scratch-csi " \
    "csi preparation: the fixture claim is never deleted by name, so nothing is re-created"
  expect_in_log "ns=$ns verb=delete resource=pvc name= " \
    "csi preparation: cleanup still removes this run's own claims by label"
}

# An environment that never opted in has no configuration object, which is a
# failure of the tier rather than a skip: without it there is no index to verify.
scenario_csi_missing_config() {
  stub_reset csi-missing-config
  local ns="backup-test-csi-missing-config"
  sc_csi_namespace="$ns"
  sc_no_csi_config=true

  if invoke tier-csi --namespace "$ns" --ephemeral-recurring-job; then
    fail "csi missing config: a run without a restore-csi configuration must not exit 0"
  fi

  expect_in_output "FAIL ConfigMap miura/restore-csi-config carries this environment's CSI restore configuration" \
    "csi missing config: the configuration check records the failure"
  expect_in_output "has not opted into CSI restore reconciliation" \
    "csi missing config: the error names the opt-in it is missing"
  reject_in_output "PASS ConfigMap miura/restore-csi-config" \
    "csi missing config: nothing downstream is reported as passing"
  reject_in_log "applied Pod miura backup-stack-tests-index-" \
    "csi missing config: no index read is even attempted"
}

# A document that is present but not JSON cannot correct itself, so the tier fails
# on the spot instead of polling out its whole index wait.
scenario_csi_index_malformed() {
  stub_reset csi-index-malformed
  local ns="backup-test-csi-index-malformed"
  sc_csi_namespace="$ns"
  sc_csi_index=malformed

  if invoke tier-csi --namespace "$ns" --ephemeral-recurring-job; then
    fail "csi index malformed: a document that is not JSON must fail the tier"
  fi

  expect_in_output "the restore index is present but unusable: the restore index object restore-index-staging-cluster.json is not parseable JSON" \
    "csi index malformed: the malformed document is named"
  expect_in_output "FAIL the restore index longhorn-backups/restore-index-staging-cluster.json records $ns/scratch-csi" \
    "csi index malformed: the index check records the failure"
  reject_in_output "timed out after" \
    "csi index malformed: a malformed document is not polled for"
}

# An index for another environment is refused rather than read: two environments
# must never share one index.
scenario_csi_index_wrong_environment() {
  stub_reset csi-index-wrong-environment
  local ns="backup-test-csi-index-wrong-environment"
  sc_csi_namespace="$ns"
  sc_csi_index=wrong-environment

  if invoke tier-csi --namespace "$ns" --ephemeral-recurring-job; then
    fail "csi index wrong environment: another environment's index must fail the tier"
  fi

  expect_in_output "the environment is \"prod-cluster\", want \"staging-cluster\"" \
    "csi index wrong environment: the difference is named"
  reject_in_output "timed out after" \
    "csi index wrong environment: the refusal is not a timeout"
}

# A record that is absent is polled for (the reconciler ticks every minute) and
# then reported as a timeout naming what never appeared.
scenario_csi_index_missing_record() {
  stub_reset csi-index-missing-record
  local ns="backup-test-csi-index-missing-record"
  sc_csi_namespace="$ns"
  sc_csi_index=missing-record
  sc_csi_index_wait=0
  sc_csi_pair_wait=0

  if invoke tier-csi --namespace "$ns" --ephemeral-recurring-job; then
    fail "csi index missing record: an index without this run's claim must fail the tier"
  fi

  expect_in_output "timed out after 0s waiting for longhorn-backups/restore-index-staging-cluster.json to record $ns/scratch-csi: the index holds no record for $ns/scratch-csi yet" \
    "csi index missing record: the timeout names the claim and the reason"
  expect_in_output "FAIL the restore index longhorn-backups/restore-index-staging-cluster.json records $ns/scratch-csi" \
    "csi index missing record: the index check records the failure"
}

# The index's volume generation is what a restore source is addressed by. A record
# naming another volume is what an earlier claim of the same name leaves behind, so
# it is waited out rather than refused - and waiting never turns it into a pass: the
# bounded wait expires naming the generation the record stayed on.
scenario_csi_index_wrong_volume() {
  stub_reset csi-index-wrong-volume
  local ns="backup-test-csi-index-wrong-volume"
  sc_csi_namespace="$ns"
  sc_csi_index=wrong-volume
  sc_csi_index_wait=0

  if invoke tier-csi --namespace "$ns" --ephemeral-recurring-job; then
    fail "csi index wrong volume: a record naming another volume must fail the tier"
  fi

  expect_in_output "timed out after 0s waiting for longhorn-backups/restore-index-staging-cluster.json to record $ns/scratch-csi: the record source volume is \"vol-other\", want \"vol-1\"" \
    "csi index wrong volume: the bounded wait expires naming the generation difference"
  expect_in_output "FAIL the restore index longhorn-backups/restore-index-staging-cluster.json records $ns/scratch-csi" \
    "csi index wrong volume: the index check records the failure"
}

# A claim's uid and volume generation change when its fixture is re-created, and the
# retained index keeps the earlier ones until a tick has seen the new claim. That is
# a lag, not corruption, so the tier reads again instead of failing on the first
# document.
scenario_csi_index_converges_generation() {
  stub_reset csi-index-converges-generation
  local ns="backup-test-csi-index-converges-generation"
  sc_csi_namespace="$ns"
  sc_csi_index=stale-generation
  sc_poll_interval=0

  if ! invoke tier-csi --namespace "$ns" --ephemeral-recurring-job; then
    fail "csi index converges generation: an earlier uid and volume generation that a later read replaces must pass the tier"
    show "$sc_plain"
  fi

  expect_in_output "PASS the restore index longhorn-backups/restore-index-staging-cluster.json records $ns/scratch-csi at volume vol-1 with completed backup backup-" \
    "csi index converges generation: the tier passes on the record the later read reports"
  if [[ "$(cat "$sc_csi_reads")" -lt 2 ]]; then
    fail "csi index converges generation: the tier did not read the index a second time"
    show "$sc_log"
  fi
}

# A backup that completed before the reconciler's next tick is not in the index yet:
# the record holds the claim's earlier backups only. That too has to converge.
scenario_csi_index_converges_backup() {
  stub_reset csi-index-converges-backup
  local ns="backup-test-csi-index-converges-backup"
  sc_csi_namespace="$ns"
  sc_csi_index=stale-backup
  sc_poll_interval=0

  if ! invoke tier-csi --namespace "$ns" --ephemeral-recurring-job; then
    fail "csi index converges backup: a record without the just-completed backup must pass the tier once a later read holds it"
    show "$sc_plain"
  fi

  expect_in_output "PASS the restore index longhorn-backups/restore-index-staging-cluster.json records $ns/scratch-csi at volume vol-1 with completed backup backup-" \
    "csi index converges backup: the tier passes on the record the later read reports"
  if [[ "$(cat "$sc_csi_reads")" -lt 2 ]]; then
    fail "csi index converges backup: the tier did not read the index a second time"
    show "$sc_log"
  fi
}

# The other half of that lag: an index that never records the completed backup is a
# failure, reported at the end of the bounded wait with the state it stayed in.
scenario_csi_index_stale_backup() {
  stub_reset csi-index-stale-backup
  local ns="backup-test-csi-index-stale-backup"
  sc_csi_namespace="$ns"
  sc_csi_index=stale-backup-forever
  sc_csi_index_wait=0

  if invoke tier-csi --namespace "$ns" --ephemeral-recurring-job; then
    fail "csi index stale backup: an index that never records the completed backup must fail the tier"
  fi

  expect_in_output "timed out after 0s waiting for longhorn-backups/restore-index-staging-cluster.json to record $ns/scratch-csi: the record holds no backup backup-" \
    "csi index stale backup: the bounding wait names the backup the record never held"
  expect_in_output "FAIL the restore index longhorn-backups/restore-index-staging-cluster.json records $ns/scratch-csi" \
    "csi index stale backup: the index check records the failure"
}

# Two records for one claim are ambiguous: neither can be said to be the claim's
# history, so the index is refused rather than read.
scenario_csi_index_ambiguous() {
  stub_reset csi-index-ambiguous
  local ns="backup-test-csi-index-ambiguous"
  sc_csi_namespace="$ns"
  sc_csi_index=ambiguous-record

  if invoke tier-csi --namespace "$ns" --ephemeral-recurring-job; then
    fail "csi index ambiguous: two records for one claim must fail the tier"
  fi

  expect_in_output "the index holds 2 records for $ns/scratch-csi" \
    "csi index ambiguous: the duplicate records are named"
  reject_in_output "timed out after" \
    "csi index ambiguous: an ambiguous index is not polled for"
}

# An index read the backup plane refuses is a failure whatever the reason, and the
# message has to say which side could not answer.
scenario_csi_index_unreadable() {
  stub_reset csi-index-unreadable
  local ns="backup-test-csi-index-unreadable"
  sc_csi_namespace="$ns"
  sc_csi_index=unreadable
  sc_csi_index_wait=0
  sc_csi_pair_wait=0

  if invoke tier-csi --namespace "$ns" --ephemeral-recurring-job; then
    fail "csi index unreadable: an unreadable index must fail the tier"
  fi

  expect_in_output "canary pod miura/backup-stack-tests-index-" \
    "csi index unreadable: the failed read is reported as a failed pod"
  expect_in_output "the backup plane or the CSI credential Secret is unavailable" \
    "csi index unreadable: the object store and the credential are named as the sides that could not answer"
  expect_in_output "INDEX-READ-FAILED" \
    "csi index unreadable: the canary's own log is shown"
  expect_in_output "FAIL the restore index longhorn-backups/restore-index-staging-cluster.json records $ns/scratch-csi" \
    "csi index unreadable: the index check records the failure"
}

# A prepared pair that names another backup is refused immediately: nothing ever
# updates a wrapper, so waiting cannot change it.
scenario_csi_pair_mismatched() {
  stub_reset csi-pair-mismatched
  local ns="backup-test-csi-pair-mismatched"
  sc_csi_namespace="$ns"
  sc_csi_pair=mismatched

  if invoke tier-csi --namespace "$ns" --ephemeral-recurring-job; then
    fail "csi pair mismatched: a pair naming another backup must fail the tier"
  fi

  expect_in_output "the managed wrapper pair for backup backup-" \
    "csi pair mismatched: the pair is reported as not this claim's"
  expect_in_output "the content's snapshot handle is bak://vol-1/backup-other, want bak://vol-1/backup-" \
    "csi pair mismatched: the difference is named"
  expect_in_output "FAIL a managed VolumeSnapshot and VolumeSnapshotContent exist once for backup backup-" \
    "csi pair mismatched: the pair check records the failure"
  reject_in_output "timed out after" \
    "csi pair mismatched: a mismatched pair is not polled for"
}

# A pair the controller has not reported ready is polled for, then reported as a
# timeout that names what was still missing.
scenario_csi_pair_unready() {
  stub_reset csi-pair-unready
  local ns="backup-test-csi-pair-unready"
  sc_csi_namespace="$ns"
  sc_csi_pair=unready
  sc_csi_pair_wait=0

  if invoke tier-csi --namespace "$ns" --ephemeral-recurring-job; then
    fail "csi pair unready: an unready pair must fail the tier"
  fi

  expect_in_output "timed out after 0s waiting for a ready wrapper pair for backup backup-" \
    "csi pair unready: the timeout names the pair"
  expect_in_output "the snapshot content is not readyToUse" \
    "csi pair unready: the reason names the unready object"
  expect_in_output "FAIL a managed VolumeSnapshot and VolumeSnapshotContent exist once for backup backup-" \
    "csi pair unready: the pair check records the failure"
}

# Two objects carrying the same claim and backup labels are ambiguous, and nothing
# about that resolves by waiting either.
scenario_csi_pair_ambiguous() {
  stub_reset csi-pair-ambiguous
  local ns="backup-test-csi-pair-ambiguous"
  sc_csi_namespace="$ns"
  sc_csi_pair=ambiguous

  if invoke tier-csi --namespace "$ns" --ephemeral-recurring-job; then
    fail "csi pair ambiguous: two managed snapshots for one backup must fail the tier"
  fi

  expect_in_output "2 managed VolumeSnapshots carry the claim and backup labels, so the pair is ambiguous" \
    "csi pair ambiguous: the ambiguity is named"
  reject_in_output "timed out after" \
    "csi pair ambiguous: an ambiguous pair is not polled for"
}

# --- tier-csi: the restore --------------------------------------------------

# A verified wrapper pair is a source, not a restore. The tier has to create a
# second claim of its own with exactly that snapshot as its data source and read
# this run's own marker data back out of it, on a Longhorn volume of its own. This
# scenario also carries the guard that the tier performs neither of the two things
# a restore must not be: it sets no legacy `spec.fromBackup` reference, and it never
# deletes or re-creates the source claim in place.
scenario_csi_restore_passes() {
  stub_reset csi-restore
  local ns="backup-test-csi-restore"
  sc_csi_namespace="$ns"
  sc_poll_interval=0

  if ! invoke tier-csi --namespace "$ns" --ephemeral-recurring-job; then
    fail "csi restore: tier-csi should pass when the snapshot is restored into a claim that serves the source's data"
    show "$sc_plain"
  fi

  expect_in_output "PASS PVC $ns/scratch-csi-restore is created with VolumeSnapshot rs-scratch-csi-stub as its data source" \
    "csi restore: the restore claim is created from the verified snapshot"
  expect_in_output "PASS mounting $ns/scratch-csi-restore yields the marker bytes and blob digest this run wrote to $ns/scratch-csi before its backup" \
    "csi restore: the restored claim serves this run's own data"
  expect_in_output "PASS PVC $ns/scratch-csi-restore is bound to a newly provisioned driver.longhorn.io volume, not the source volume vol-1" \
    "csi restore: the restored claim owns its volume"
  expect_in_output "restored $ns/scratch-csi-restore from snapshot rs-scratch-csi-stub into the new volume vol-restored; the source volume vol-1 is untouched" \
    "csi restore: the restored volume and the untouched source volume are reported"

  local manifest
  manifest="$(applied_manifest PersistentVolumeClaim scratch-csi-restore)"
  if [[ -z "$manifest" ]]; then
    fail "csi restore: the restore claim was never applied"
    show "$sc_log"
  else
    expect_in_file "$manifest" "    apiGroup: snapshot.storage.k8s.io" \
      "csi restore: the data source carries the snapshot API group"
    expect_in_file "$manifest" "    kind: VolumeSnapshot" \
      "csi restore: the data source is a VolumeSnapshot"
    expect_in_file "$manifest" '    name: "rs-scratch-csi-stub"' \
      "csi restore: the data source names the verified snapshot exactly"
    expect_in_file "$manifest" '  storageClassName: "longhorn"' \
      "csi restore: the restore claim keeps the source claim's storage class"
    expect_in_file "$manifest" '      storage: "1Gi"' \
      "csi restore: the restore claim requests a size compatible with the source"
  fi

  local run_id
  run_id="$(run_id_of "$sc_plain")"
  if [[ -z "$run_id" ]]; then
    fail "csi restore: could not read the run id from the script's own status line"
    show "$sc_plain"
    return 0
  fi
  expect_in_log "applied Pod $ns backup-stack-tests-$run_id-reader-scratch-csi-restore " \
    "csi restore: the restored claim is read back by a pod of this run"

  reject_in_output "restore-scanner set spec.fromBackup" \
    "csi restore: no legacy restore drill verdict is reported"
  reject_in_log "fromBackup" \
    "csi restore: no restore reference is read or written"
  reject_in_log "verb=patch" \
    "csi restore: nothing is patched to make the restore happen"
  local applies
  applies="$(grep -cF "applied PersistentVolumeClaim $ns scratch-csi " "$sc_log" || true)"
  if [[ "${applies:-0}" -ne 1 ]]; then
    fail "csi restore: the source claim was applied ${applies:-0} time(s); it is created once and never re-created"
    show "$sc_log"
  fi
  reject_in_log "verb=delete resource=pvc name=scratch-csi " \
    "csi restore: the source claim is never deleted in place"
  reject_in_log "verb=delete resource=pvc name=scratch-csi-restore " \
    "csi restore: the restored claim is never deleted by name either"
  expect_in_log "ns=$ns verb=delete resource=pvc name= " \
    "csi restore: cleanup still removes this run's own claims by label"
}

# The data source has to be the snapshot that was verified, and the object the API
# stored is what provisioning reads. A claim naming another snapshot is refused
# rather than read, and nothing is mounted against it.
scenario_csi_restore_wrong_data_source() {
  stub_reset csi-restore-wrong-data-source
  local ns="backup-test-csi-restore-wrong-data-source"
  sc_csi_namespace="$ns"
  sc_restore_ds_name="rs-scratch-csi-other"
  sc_poll_interval=0

  if invoke tier-csi --namespace "$ns" --ephemeral-recurring-job; then
    fail "csi restore wrong data source: a restore claim naming another snapshot must fail the tier"
  fi

  expect_in_output "the restore PVC $ns/scratch-csi-restore reads back data source snapshot.storage.k8s.io/VolumeSnapshot rs-scratch-csi-other, not snapshot.storage.k8s.io/VolumeSnapshot rs-scratch-csi-stub" \
    "csi restore wrong data source: the stored data source is compared with the verified snapshot"
  expect_in_output "FAIL PVC $ns/scratch-csi-restore is created with VolumeSnapshot rs-scratch-csi-stub as its data source" \
    "csi restore wrong data source: the create check records the failure"
  reject_in_output "mounting $ns/scratch-csi-restore" \
    "csi restore wrong data source: nothing is mounted from a claim naming another snapshot"
}

# A claim bound onto the source's own volume is not a restore: the source volume
# handle is what tells the two apart, and the tier fails naming it.
scenario_csi_restore_source_volume() {
  stub_reset csi-restore-source-volume
  local ns="backup-test-csi-restore-source-volume"
  sc_csi_namespace="$ns"
  sc_restore_volume_handle="vol-1"
  sc_poll_interval=0

  if invoke tier-csi --namespace "$ns" --ephemeral-recurring-job; then
    fail "csi restore source volume: a restored claim on the source's volume must fail the tier"
  fi

  expect_in_output "the restored claim $ns/scratch-csi-restore is bound to PV pv-restore-uid and volume vol-1, which is the source claim's own volume: it was provisioned from vol-1 rather than from snapshot rs-scratch-csi-stub" \
    "csi restore source volume: the reused source volume is named as such"
  expect_in_output "FAIL PVC $ns/scratch-csi-restore is bound to a newly provisioned driver.longhorn.io volume, not the source volume vol-1" \
    "csi restore source volume: the volume check records the failure"
}

# The restored volume has to be a Longhorn one: the same data on another driver is
# not evidence that Longhorn's snapshot restore worked.
scenario_csi_restore_non_longhorn() {
  stub_reset csi-restore-non-longhorn
  local ns="backup-test-csi-restore-non-longhorn"
  sc_csi_namespace="$ns"
  sc_restore_driver="driver.example.com"
  sc_poll_interval=0

  if invoke tier-csi --namespace "$ns" --ephemeral-recurring-job; then
    fail "csi restore non longhorn: a restored claim on another driver must fail the tier"
  fi

  expect_in_output "PVC $ns/scratch-csi-restore is backed by 'driver.example.com', not driver.longhorn.io" \
    "csi restore non longhorn: the driver is named"
  expect_in_output "FAIL PVC $ns/scratch-csi-restore is bound to a newly provisioned driver.longhorn.io volume" \
    "csi restore non longhorn: the volume check records the failure"
}

# A claim that never binds is a provisioning failure, and the operator gets the
# claim's own event rather than only a failed pod: WaitForFirstConsumer means the
# mount is what provisions the volume, so the two failures arrive together.
scenario_csi_restore_mount_failure() {
  stub_reset csi-restore-mount-failure
  local ns="backup-test-csi-restore-mount-failure"
  sc_csi_namespace="$ns"
  sc_restore_pod_phase=Failed
  sc_restore_provision_error='failed to provision volume with StorageClass "longhorn": rpc error: code = NotFound desc = snapshot bak://vol-1/backup-1 not found'
  sc_poll_interval=0

  if invoke tier-csi --namespace "$ns" --ephemeral-recurring-job; then
    fail "csi restore mount failure: a restored claim that never mounts must fail the tier"
  fi

  expect_in_output "failed while using PVC scratch-csi-restore" \
    "csi restore mount failure: the reader pod's failure is reported"
  expect_in_output "diagnostics for $ns/pvc/scratch-csi-restore" \
    "csi restore mount failure: the claim's own diagnostics are dumped"
  expect_in_output "ProvisioningFailed failed to provision volume with StorageClass" \
    "csi restore mount failure: the actual provisioning error reaches the operator"
  expect_in_output "FAIL mounting $ns/scratch-csi-restore yields the marker bytes" \
    "csi restore mount failure: the data check records the failure"
  expect_in_output "CSI restore: the claim provisioned from snapshot rs-scratch-csi-stub did not serve this run's data" \
    "csi restore mount failure: the tier says the restore did not happen"
  reject_in_output "is bound to a newly provisioned" \
    "csi restore mount failure: no volume verdict is reported for a claim that never bound"
}

# The other half of that failure: a claim that never binds has no volume to judge,
# so the volume check fails instead of passing on an empty PV name.
scenario_csi_restore_never_bound() {
  stub_reset csi-restore-never-bound
  local ns="backup-test-csi-restore-never-bound"
  sc_csi_namespace="$ns"
  sc_restore_phase=Pending
  sc_poll_interval=0

  if invoke tier-csi --namespace "$ns" --ephemeral-recurring-job; then
    fail "csi restore never bound: a restore claim that is not bound must fail the tier"
  fi

  expect_in_output "PVC $ns/scratch-csi-restore is not bound, so nothing was provisioned from snapshot rs-scratch-csi-stub" \
    "csi restore never bound: the unbound claim is named"
  expect_in_output "FAIL PVC $ns/scratch-csi-restore is bound to a newly provisioned driver.longhorn.io volume" \
    "csi restore never bound: the volume check records the failure"
}

# Restored marker bytes that differ from what this run wrote before the backup are
# the whole point of comparing them: a claim that restores something is not a claim
# that restored this run's data.
scenario_csi_restore_marker_mismatch() {
  stub_reset csi-restore-marker-mismatch
  local ns="backup-test-csi-restore-marker-mismatch"
  sc_csi_namespace="$ns"
  sc_restore_log_marker="backup-stack-tests stub marker tampered"
  sc_poll_interval=0

  if invoke tier-csi --namespace "$ns" --ephemeral-recurring-job; then
    fail "csi restore marker mismatch: restored marker bytes that differ must fail the tier"
  fi

  expect_in_output "restored marker of scratch-csi-restore (restored from scratch-csi) differs: expected 'MARKER=backup-stack-tests stub marker', got 'MARKER=backup-stack-tests stub marker tampered'" \
    "csi restore marker mismatch: the difference is named with both claims"
  expect_in_output "FAIL mounting $ns/scratch-csi-restore yields the marker bytes" \
    "csi restore marker mismatch: the data check records the failure"
  reject_in_output "is bound to a newly provisioned" \
    "csi restore marker mismatch: no volume verdict is reported for data that did not match"
}

# The blob digest is compared as well as the marker: the marker file is 30 bytes and
# says nothing about the rest of the volume.
scenario_csi_restore_digest_mismatch() {
  stub_reset csi-restore-digest-mismatch
  local ns="backup-test-csi-restore-digest-mismatch"
  sc_csi_namespace="$ns"
  sc_restore_log_blob="deadbeee"
  sc_poll_interval=0

  if invoke tier-csi --namespace "$ns" --ephemeral-recurring-job; then
    fail "csi restore digest mismatch: a restored blob digest that differs must fail the tier"
  fi

  expect_in_output "restored data of scratch-csi-restore (restored from scratch-csi) is not byte-identical: expected BLOB-SHA256=deadbeef, got BLOB-SHA256=deadbeee" \
    "csi restore digest mismatch: the digest difference is named with both claims"
  expect_in_output "FAIL mounting $ns/scratch-csi-restore yields the marker bytes" \
    "csi restore digest mismatch: the data check records the failure"
}

scenario_manifest_names
scenario_volume_label_association
scenario_rejected_job
scenario_label_patch_rejected
scenario_label_readback_missing
scenario_stale_writer_pod
scenario_fixture_pod_cleanup
scenario_fixture_pod_failure_log
scenario_claim_deletion_blocked
scenario_foreign_run_fixtures
scenario_default_selection
scenario_longhorn_only_plumbing
scenario_longhorn_only_backup
scenario_longhorn_only_tier2_gate
scenario_longhorn_only_tier2_gate_failure
scenario_scanner_timeout_diagnostics
scenario_scanner_timeout_bounded_logs
scenario_longhorn_only_destructive_gate
scenario_csi_preparation_passes
scenario_csi_missing_config
scenario_csi_index_malformed
scenario_csi_index_wrong_environment
scenario_csi_index_missing_record
scenario_csi_index_wrong_volume
scenario_csi_index_converges_generation
scenario_csi_index_converges_backup
scenario_csi_index_stale_backup
scenario_csi_index_ambiguous
scenario_csi_index_unreadable
scenario_csi_pair_mismatched
scenario_csi_pair_unready
scenario_csi_pair_ambiguous
scenario_csi_restore_passes
scenario_csi_restore_wrong_data_source
scenario_csi_restore_source_volume
scenario_csi_restore_non_longhorn
scenario_csi_restore_mount_failure
scenario_csi_restore_never_bound
scenario_csi_restore_marker_mismatch
scenario_csi_restore_digest_mismatch

if [[ "$failures" -ne 0 ]]; then
  printf '%s assertion(s) failed\n' "$failures" >&2
  exit 1
fi

printf 'backup-stack-tests: all assertions passed\n'
