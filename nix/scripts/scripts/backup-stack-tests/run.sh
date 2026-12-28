#!/bin/bash
# backup-stack-tests - end-to-end verification of the Google Drive backup stack.
#
# The stack under test is the rclone-bridge chart (two `rclone serve s3` planes in
# front of one Google Drive remote), Longhorn's backup target, CNPG's
# barmanObjectStore and SeaweedFS' remote filer mount, plus the miura
# restore-scanner function that repopulates re-created PVCs.
#
# This script is CONSUME-ONLY with respect to the stack and to miura: it asserts
# that secrets, Services, CRs and the restore-scanner Function exist and are
# healthy, and it never deploys or repairs any of them. The only objects it
# creates are its own test fixtures - a test namespace holding scratch PVCs and
# marker data, short-lived canary pods next to the Secret each one mounts, and
# (only with --ephemeral-recurring-job) a short-lived RecurringJob standing in for
# a group no chart-provisioned job covers - and it removes them again unless
# --keep is given. The one stack-owned field it sets is the recurring-job group
# label on the Longhorn volume of its own scratch claim, which is what makes a
# backup of that claim happen at all (see label_recurring_job_group_on_volume).
#
# Tiers (see this script's own README.md for the checklist):
#   tier0  pipeline plumbing: Vault-synced Secrets, both bridge Services, the
#          restore-scanner Function, and S3 PUT/GET/HEAD/DELETE canaries against
#          each plane with each consumer's own SigV4 pair.
#   tier1  per-consumer backup happy paths: a Longhorn scratch-PVC backup through
#          the recurring-job group label on its volume, an on-demand CNPG Backup,
#          and the SeaweedFS filer's remote mount plus a data-plane write/read.
#   tier2  restore drills: PVC delete/re-create auto-restore, opt-out label skip,
#          no-backup-history skip, a CNPG scratch cluster bootstrapped from the
#          backup store, and (with --destructive) a filer metadata rebuild.
#   tier3  failure drills (requires --destructive): backup-plane pod killed mid
#          backup, data-plane pod killed mid write, data plane scaled to zero and
#          resumed, and a cross-replica read-your-write staleness measurement.
#   tier-csi
#          CSI restore on one claim of this run's own: the environment's restore
#          index object records that claim's Longhorn volume generation and
#          completed backup, the reconciler prepared the
#          VolumeSnapshot/VolumeSnapshotContent pair for that backup, and a second
#          claim created with that exact snapshot as its data source has to serve
#          the marker bytes and blob digest this run wrote before the backup, on a
#          Longhorn volume of its own. It touches the Longhorn consumer only, runs
#          no legacy `spec.fromBackup` restore drill, deletes no claim it did not
#          create and never deletes a wrapper. Admission, auto-restore and cluster
#          replacement stay untested, and it is never part of `all`: an
#          environment that has not opted into CSI reconciliation has nothing for
#          it to verify.
#   tier-auto
#          Automatic admission restore, on one claim of this run's own: the claim is
#          backed up, deleted and re-created WITHOUT a data source, and the
#          cluster's admission has to bind it to the snapshot prepared for that
#          backup. It asserts the admitted object's own `spec.dataSource`, that it
#          mounts a newly provisioned Longhorn volume, and that the data it serves
#          is byte-identical. Nothing here creates a data source by hand, and it is
#          never part of `all`: it needs an opted-in index, a prepared pair and an
#          enabled admission policy, and a cluster without those is not broken.
#
# --longhorn-only narrows every tier to the Longhorn consumer: the bridge backup
# plane, Longhorn's own credentials, backup and PVC restore drills, and (with
# --destructive) the backup-plane interruption drill. CNPG and SeaweedFS are then
# never read, created or cleaned up, which is what lets the Longhorn tiers run
# while either of them is broken.
#
# Full disaster recovery (an empty cluster rebuilt from Drive) is deliberately NOT
# implemented here: it is a documented runbook, not a script.
#
# A scanner wait that times out dumps the tick's delivery path (the PingSource
# miura generated, the PingSource adapter's rejected deliveries) and the
# scanner's own log alongside its own error: a `restore-mappings` ConfigMap that
# never changes is a delivery symptom, not a scanner one. See this script's
# README.md, "When a scanner wait times out".

#include printing-and-output
#include args-and-help

set -euo pipefail

# kubectl and jq are flake runtime-dependency placeholders (see
# nix/scripts/IMPLEMENTERS.md's "Runtime dependencies"): the declarations below
# keep SC2154 quiet and are rewritten at build time.
: "${EXE_kubectl:=}" # runtime-dependency placeholder, substituted at build time
: "${EXE_jq:=}"      # runtime-dependency placeholder, substituted at build time
# BACKUP_STACK_TESTS_KUBECTL redirects every API call at a stub, which is how the
# sibling test.sh harness drives the tiers without a cluster.
readonly KUBECTL="${BACKUP_STACK_TESTS_KUBECTL:-${EXE_kubectl}}"
readonly JQ="${EXE_jq}"

#--- Options ----------------------------------------------------------------
NAMESPACE="backup-test"
TIER=""
KEEP=false
DESTRUCTIVE=false
LONGHORN_ONLY=false
JOB_GROUP="standard"
EPHEMERAL_JOB=false
EPHEMERAL_JOB_CRON="*/5 * * * *"
LONGHORN_NS="longhorn-system"
TIMEOUT_MULTIPLIER="1"
OUTAGE_SECONDS="30"
FILER_METADATA_PVC=""

args_description "Verify the Google Drive backup stack (rclone-bridge planes, Longhorn, CNPG, SeaweedFS, restore-scanner) end to end, tier by tier. Consume-only: it asserts the stack's resources, never deploys them. tier-csi verifies the CSI restore index and prepared snapshot wrapper for one claim of its own, then restores that snapshot into a second claim and compares its data. tier-auto verifies the admission half: a claim re-created with no data source has to be bound to that snapshot by the cluster's own policy, and its data has to match."
args_example "$(basename "$0") tier0"
args_example "$(basename "$0") all --timeout-multiplier 3"
args_example "$(basename "$0") tier3 --destructive --outage-seconds 60"
args_example "$(basename "$0") all --longhorn-only --ephemeral-recurring-job"
args_positional "TIER" TIER "tier0 | tier1 | tier2 | tier3 | tier-csi | tier-auto | all" required
args_value "-n" "--namespace" NAMESPACE "NAMESPACE" "Namespace for this script's own test fixtures (default: backup-test). A second, concurrent run needs its own: a namespace that already holds another run's fixture claims is refused rather than adopted"
args_value "" "--job-group" JOB_GROUP "GROUP" "Longhorn recurring-job group the scratch PVC's Longhorn volume is labelled with. The rclone-bridge chart provisions 'standard' (daily, 14 kept) and 'frequent' (4-hourly, 7 kept); a PVC in a group with no enabled RecurringJob is never backed up, so with no chart-provisioned job for the group the recurring-job gate fails, unless --ephemeral-recurring-job is given, which applies a minutes-cadence fixture job for the group instead (default: standard)"
args_flag "" "--ephemeral-recurring-job" EPHEMERAL_JOB "Let the recurring-job gate apply its own short-lived backup RecurringJob when no chart-provisioned one groups --job-group, so a drill's first backup waits a few minutes instead of a cron interval; cleanup deletes it again"
args_value "" "--ephemeral-job-cron" EPHEMERAL_JOB_CRON "CRON" "Cron schedule of the --ephemeral-recurring-job fixture job (default: */5 * * * *)"
args_value "" "--longhorn-ns" LONGHORN_NS "NAMESPACE" "Namespace holding Longhorn's CRs (default: longhorn-system)"
args_value "" "--timeout-multiplier" TIMEOUT_MULTIPLIER "N" "Multiply every built-in wait. Raise it when the Longhorn RecurringJob's cron interval is long or the restore-scanner's 5-minute tick needs more room (default: 1)"
args_value "" "--outage-seconds" OUTAGE_SECONDS "N" "How long tier3 keeps the data plane scaled to zero (default: 30)"
args_value "" "--filer-metadata-pvc" FILER_METADATA_PVC "NAME" "PVC the tier2 filer-metadata drill deletes; discovered from the filer pod's own volumes when unset"
args_flag "" "--longhorn-only" LONGHORN_ONLY "Limit the run to the Longhorn consumer: the bridge backup plane, Longhorn's credentials, backup and PVC restore drills, and (with --destructive) the backup-plane interruption drill, which kills a pod on the plane CNPG's barman uploads also go through. CNPG and SeaweedFS resources are never read, created or cleaned up, so Longhorn can be exercised while either of them is broken"
args_flag "-k" "--keep" KEEP "Leave every test fixture and object behind for inspection instead of cleaning up. One-shot fixture pods are still deleted as their logs are captured: a pod that still references a claim keeps kubernetes.io/pvc-protection from letting that claim be deleted or re-created"
args_flag "-d" "--destructive" DESTRUCTIVE "Allow the drills that delete or scale live stack pods and volumes (required for tier3, and for tier2's filer-metadata drill)"

args_parse "$@" || {
  rc=$?
  exit "$(args_rc "$rc")"
}

#--- Fixed names of the stack under test ------------------------------------
# These are a hard contract with the rclone-bridge chart, its terraform/Vault
# wiring and the miura funcrepo; the script asserts them, never changes them.
readonly BRIDGE_NS="backup"
readonly POSTGRES_NS="postgres"
readonly SEAWEEDFS_NS="seaweedfs"
readonly MIURA_NS="miura"

readonly SECRET_BRIDGE="rclone-bridge-config"
readonly SECRET_LONGHORN="longhorn-backup-credentials"
readonly SECRET_CNPG="postgres-backup-credentials"
readonly SECRET_SEAWEEDFS="seaweedfs-remote-credentials"

readonly SERVICE_DATA="rclone-bridge-data"
readonly SERVICE_BACKUP="rclone-bridge-backup"
readonly ENDPOINT_DATA="http://${SERVICE_DATA}.${BRIDGE_NS}.svc.cluster.local:8080"
readonly ENDPOINT_BACKUP="http://${SERVICE_BACKUP}.${BRIDGE_NS}.svc.cluster.local:8080"

readonly BUCKET_LONGHORN="longhorn-backups"
readonly BUCKET_CNPG="cnpg-backups"
readonly BUCKET_SEAWEEDFS="seaweedfs-data"

readonly FILER_SERVICE="seaweedfs-filer-client.${SEAWEEDFS_NS}:8888"
readonly FILER_MOUNT_DIR="/buckets/gdrive"

readonly RESTORE_SCANNER="restore-scanner"
readonly RESTORE_SCANNER_SA="restore-scanner"
readonly SCANNER_CONFIGMAP="restore-mappings"
readonly AUTO_RESTORE_LABEL="backup.aidanhilt.com/auto-restore"
readonly JOB_GROUP_LABEL_PREFIX="recurring-job-group.longhorn.io"

# The CSI restore path (tier-csi), all of it a hard contract with the chart, the
# Vault entry and functions/restore-scanner's own configuration.
readonly CSI_CONFIGMAP="restore-csi-config"
readonly SECRET_RESTORE_CSI="restore-csi-credentials"
readonly CSI_ACCESS_KEY_ID="RESTORE_CSI_ACCESS_KEY_ID"
readonly CSI_SECRET_ACCESS_KEY="RESTORE_CSI_SECRET_ACCESS_KEY"
readonly CSI_MANAGED_LABEL="restore-csi.miura.io/managed"
readonly CSI_ENVIRONMENT_LABEL="restore-csi.miura.io/environment"
readonly CSI_CLAIM_LABEL="restore-csi.miura.io/claim"
readonly CSI_BACKUP_LABEL="restore-csi.miura.io/backup"
readonly CSI_SOURCE_VOLUME_ANNOTATION="restore-csi.miura.io/source-volume"
readonly CSI_MANAGED_BY="restore-scanner"
readonly CSI_DRIVER="driver.longhorn.io"
readonly CSI_RETAIN_POLICY="Retain"
# Longhorn's backup URL scheme, which is exactly what a pre-provisioned content's
# snapshotHandle carries.
readonly CSI_HANDLE_SCHEME="bak://"
# The index document's schema version (restoreindex.Version).
readonly CSI_INDEX_VERSION="1"
# The claim each CSI tier works on. tier-csi uses it as its source; tier-auto deletes
# and re-creates it, so it points at that tier's own fixture and every index and
# wrapper check below resolves against whichever tier is running.
CSI_FIXTURE_PVC="scratch-csi"
# The second claim tier-csi provisions: its data source is the prepared wrapper of
# the backup the index records, never the source claim or the source volume.
readonly CSI_RESTORE_PVC="scratch-csi-restore"
# The automatic admission restore path (tier-auto), all of it a hard contract with
# the chart, the miura funcrepo and the Kyverno policy.
readonly AUTO_FIXTURE_PVC="scratch-auto"
readonly AUTO_FUNCTION="restore-decision"
readonly AUTO_DECISION_SA="restore-decision"
readonly AUTO_POLICY="pvc-auto-restore"
# The one opt-out a claim can carry: the exact label and value the policy honors.
readonly AUTO_RESTORE_OPTOUT_LABEL="miura.io/auto-restore"
readonly AUTO_RESTORE_OPTOUT_VALUE="false"
# How the restore is actually initiated (see functions/restore-scanner): Longhorn
# 1.8 has no PVC-annotation restore mechanism, so the scanner sets spec.fromBackup
# on the Longhorn Volume CR named `pvc-<claim uid>` (CSI's external-provisioner
# naming) before that volume attaches. Nothing below looks at PVC annotations.
readonly VOLUME_NAME_PREFIX="pvc-"

readonly CNPG_CLUSTER="postgres-cluster"
readonly CNPG_RECOVERY_CLUSTER="backup-stack-tests-recover"
# The --ephemeral-recurring-job fixture. Deliberately NOT the chart's
# `longhorn-backup-<group>` shape, so it can never be mistaken for (or deleted
# as) a chart-provisioned job.
readonly EPHEMERAL_JOB_NAME="backup-stack-tests-ephemeral"

readonly RUN_ID_LABEL="backup-stack-tests/run-id"

# The restore-scanner's delivery path, read only by the diagnostics a scanner
# timeout dumps: the tick is a CloudEvent from the `<function>-pingsource-<hash8>`
# PingSource miura generates for a `triggers.schedules` entry (see
# kubernetes/operators/operators/miura docs/function.md), delivered by Knative
# Eventing's PingSource adapter. The Serving label is how a Function's revision
# pods are selected without deriving the revision's own name.
readonly EVENTING_NS="knative-eventing"
readonly PINGSOURCE_ADAPTER="pingsource-mt-adapter"
readonly KNATIVE_SERVICE_LABEL="serving.knative.dev/service"

#--- Tunables ---------------------------------------------------------------
readonly CANARY_IMAGE="${BACKUP_STACK_TESTS_CANARY_IMAGE:-rclone/rclone:1.75.1}"
readonly FIXTURE_IMAGE="${BACKUP_STACK_TESTS_FIXTURE_IMAGE:-busybox:1.36}"
readonly OBJECT_PREFIX="backup-stack-tests"
# The cadence every bounded wait shares. The sibling test.sh harness shortens it
# through BACKUP_STACK_TESTS_POLL_INTERVAL, so a state that only converges on a
# later tick costs no real poll interval.
readonly POLL_INTERVAL="${BACKUP_STACK_TESTS_POLL_INTERVAL:-5}"
# How much of a diagnostic source a failed wait shows: one log tail per source,
# and a cap on how many lines of any single collected result are printed.
readonly DIAG_TAIL_LINES=40
readonly DIAG_MAX_LINES=60

# Base waits in seconds; every one is multiplied by --timeout-multiplier.
readonly BASE_WAIT=180
readonly PVC_BIND_WAIT=300
readonly POD_WAIT=300
# The one claim-deletion wait the sibling test.sh harness has to be able to
# expire, for the same reason as SCANNER_WAIT: a deletion held open by
# kubernetes.io/pvc-protection is a diagnostic path of its own.
readonly PVC_DELETE_WAIT="${BACKUP_STACK_TESTS_PVC_DELETE_WAIT:-300}"
readonly BACKUP_WAIT=900
# The one wait the sibling test.sh harness has to be able to expire: a scanner
# timeout is a diagnostic path of its own, and the harness cannot spend the real
# quarter-hour on it. Everything else only scales with --timeout-multiplier.
readonly SCANNER_WAIT="${BACKUP_STACK_TESTS_SCANNER_WAIT:-900}"
readonly SCANNER_QUIET_WAIT=780
readonly CNPG_BACKUP_WAIT=1200
readonly CNPG_RECOVERY_WAIT=1500
readonly RESTORE_WAIT=900
readonly CROSS_PLANE_VISIBILITY_SECONDS=120
readonly DIR_CACHE_BOUND=60
# The CSI waits poll the reconciler's own one-minute tick: the index object appears
# only after a tick that saw the claim, so the harness has to be able to expire
# them the way it expires SCANNER_WAIT.
readonly CSI_INDEX_WAIT="${BACKUP_STACK_TESTS_CSI_INDEX_WAIT:-900}"
readonly CSI_PAIR_WAIT="${BACKUP_STACK_TESTS_CSI_PAIR_WAIT:-600}"

# The run id is embedded in every object name and label this script creates, so
# cleanup can find exactly its own fixtures.
RUN_ID="$(date +%Y%m%d%H%M%S)-${RANDOM}"
readonly RUN_ID
# The recorded marker digests are the only state this script keeps on disk;
# TMPDIR keeps the test harness's copies out of a shared /tmp.
readonly MARKER_DIR="${TMPDIR:-/tmp}"

PASSED=()
FAILED=()
WARNED=()
SKIPPED=()

# Shared between tiers of one invocation.
CNPG_BACKUP_NAME=""
PVC_POD_LOGS=""

#--- Embedded canary script -------------------------------------------------
# Runs inside an rclone image next to the Secret it mounts. Credentials only ever
# arrive as environment variables from secretKeyRef; nothing is written to disk
# except the test object itself.
CANARY_SCRIPT=$(
  cat <<'CANARY'
set -eu

: "${MODE:?}" "${BUCKET:?}" "${KEY:?}" "${PAYLOAD:?}"
: "${AWS_ACCESS_KEY_ID:?missing access key id}"
: "${AWS_SECRET_ACCESS_KEY:?missing secret access key}"
: "${AWS_ENDPOINTS:?missing AWS_ENDPOINTS}"
: "${VISIBILITY_SECONDS:=90}" "${STRESS_COUNT:=20}" "${STRESS_ATTEMPTS:=5}"
: "${EXPECTED_ENDPOINT:=}"

if [ -n "$EXPECTED_ENDPOINT" ] && [ "$AWS_ENDPOINTS" != "$EXPECTED_ENDPOINT" ]; then
  echo "ENDPOINT-MISMATCH expected=$EXPECTED_ENDPOINT actual=$AWS_ENDPOINTS"
  exit 1
fi

export RCLONE_CONFIG_BRIDGE_TYPE=s3
export RCLONE_CONFIG_BRIDGE_PROVIDER=Other
export RCLONE_CONFIG_BRIDGE_ENDPOINT="$AWS_ENDPOINTS"
export RCLONE_CONFIG_BRIDGE_ACCESS_KEY_ID="$AWS_ACCESS_KEY_ID"
export RCLONE_CONFIG_BRIDGE_SECRET_ACCESS_KEY="$AWS_SECRET_ACCESS_KEY"
export RCLONE_CONFIG_BRIDGE_FORCE_PATH_STYLE=true
export RCLONE_CONFIG_BRIDGE_NO_CHECK_BUCKET=true

TARGET="bridge:${BUCKET}/${KEY}"
PAYLOAD_FILE=/tmp/backup-stack-tests-payload

say() { echo "$*"; }
now() { date +%s; }

# Size field of an `rclone lsjson --stat` document. rclone prints it as
# `"Size": <n>`, with a space after the colon, and reports an object that does
# not exist as an empty inode/directory entry with `"Size": -1` (rc 0) rather
# than failing, so both checks below key off this number, never the exit code.
stat_size() {
  printf '%s' "$1" | grep -oE '"Size": *-?[0-9]+' | grep -oE '[-0-9]+'
}

write_payload() {
  printf '%s\n' "$PAYLOAD" > "$PAYLOAD_FILE"
}

put_object() {
  write_payload
  rclone copyto --retries 3 "$PAYLOAD_FILE" "$TARGET"
}

has_payload() {
  got="$(rclone cat --retries 2 "$TARGET" 2>/dev/null || true)"
  [ "$got" = "$PAYLOAD" ]
}

wait_visible() {
  started="$(now)"
  while :; do
    if has_payload; then
      say "VISIBLE after $(($(now) - started))s"
      return 0
    fi
    if [ "$(($(now) - started))" -ge "$VISIBILITY_SECONDS" ]; then
      say "NEVER-VISIBLE after $(($(now) - started))s"
      return 1
    fi
    sleep 3
  done
}

wait_gone() {
  started="$(now)"
  while :; do
    metadata="$(rclone lsjson --stat "$TARGET" 2>/dev/null || true)"
    size="$(stat_size "$metadata" || true)"
    if [ -z "$size" ] || [ "$size" = "-1" ]; then
      say "GONE after $(($(now) - started))s"
      return 0
    fi
    if [ "$(($(now) - started))" -ge "$VISIBILITY_SECONDS" ]; then
      say "STILL-PRESENT after $(($(now) - started))s"
      return 1
    fi
    sleep 3
  done
}

stress_write() {
  index=1
  while [ "$index" -le "$STRESS_COUNT" ]; do
    key="${KEY}/obj-${index}"
    attempt=1
    written=false
    while [ "$attempt" -le "$STRESS_ATTEMPTS" ]; do
      if rclone copyto --retries 1 "$PAYLOAD_FILE" "bridge:${BUCKET}/${key}"; then
        written=true
        break
      fi
      say "retry ${attempt} for ${key}"
      attempt=$((attempt + 1))
      sleep 3
    done
    if [ "$written" != true ]; then
      say "WRITE-FAILED ${key}"
      exit 1
    fi
    say "WROTE ${key}"
    index=$((index + 1))
    sleep 1
  done
}

stale_measure() {
  worst=0
  index=1
  while [ "$index" -le "$STRESS_COUNT" ]; do
    key="${KEY}/rw-${index}"
    target="bridge:${BUCKET}/${key}"
    expected="${PAYLOAD} ${index}"
    printf '%s\n' "$expected" > "$PAYLOAD_FILE"
    rclone copyto --retries 3 "$PAYLOAD_FILE" "$target"
    started="$(now)"
    elapsed=0
    while :; do
      got="$(rclone cat --retries 1 "$target" 2>/dev/null || true)"
      elapsed="$(($(now) - started))"
      [ "$got" = "$expected" ] && break
      if [ "$elapsed" -ge "$VISIBILITY_SECONDS" ]; then
        break
      fi
      sleep 1
    done
    if [ "$elapsed" -gt "$worst" ]; then
      worst="$elapsed"
    fi
    say "iteration ${index}: read-your-write after ${elapsed}s"
    index=$((index + 1))
  done
  say "STALEST=${worst}"
}

write_payload
say "MODE=${MODE} ENDPOINT=${AWS_ENDPOINTS} BUCKET=${BUCKET} KEY=${KEY}"

case "$MODE" in
cycle)
  say "STEP put"
  put_object
  say "STEP get"
  wait_visible || exit 1
  say "STEP head"
  metadata="$(rclone lsjson --stat "$TARGET")"
  expected_size="$(wc -c < "$PAYLOAD_FILE" | tr -d ' ')"
  actual_size="$(stat_size "$metadata" || true)"
  if [ "$actual_size" != "$expected_size" ]; then
    say "HEAD-SIZE-MISMATCH expected=${expected_size} actual=${actual_size:-none}"
    exit 1
  fi
  say "STEP delete"
  rclone deletefile --retries 3 "$TARGET"
  wait_gone || exit 1
  ;;
put)
  say "STEP put"
  put_object
  ;;
get)
  say "STEP get"
  wait_visible || exit 1
  ;;
delete)
  say "STEP delete"
  rclone deletefile --retries 3 "$TARGET" || true
  wait_gone || exit 1
  ;;
purge)
  # Best-effort teardown of everything this run wrote under one prefix.
  # `rclone lsf` on an already-missing directory also returns rc 0 through the
  # bridge, with empty output (the same VFS dir-stat fallback behind the
  # `"Size": -1` quirk noted in stat_size), so the exit code says nothing about
  # what is left: only non-empty output proves the purge was incomplete.
  rclone purge "bridge:${BUCKET}/${KEY}" >/dev/null 2>&1 || true
  if [ -n "$(rclone lsf "bridge:${BUCKET}/${KEY}" 2>/dev/null)" ]; then
    say "PURGE-INCOMPLETE"
    exit 1
  fi
  say "PURGED"
  ;;
expect-failure)
  if put_object >/dev/null 2>&1; then
    say "UNEXPECTED-SUCCESS"
    exit 1
  fi
  say "FAILED-AS-EXPECTED"
  ;;
stress)
  stress_write
  ;;
stale)
  stale_measure
  ;;
index)
  # The restore index object, emitted between markers so the reader can extract the
  # document from this pod's log. The object is never written to disk, and a read
  # the plane refuses says so rather than printing an empty document.
  say "INDEX-BEGIN"
  if ! document="$(rclone cat --retries 2 "$TARGET")"; then
    say "INDEX-READ-FAILED"
    exit 1
  fi
  printf 'INDEX-DOCUMENT %s\n' "$document"
  say "INDEX-END"
  ;;
*)
  say "UNKNOWN-MODE ${MODE}"
  exit 1
  ;;
esac

say "CANARY-OK"
CANARY
)
readonly CANARY_SCRIPT

WRITER_SCRIPT=$(
  cat <<'WRITER'
set -eu
: "${MARKER:?}"
printf '%s\n' "$MARKER" > /data/marker.txt
dd if=/dev/urandom of=/data/blob.bin bs=1024 count=64 2>/dev/null
printf 'BLOB-SHA256=%s\n' "$(sha256sum /data/blob.bin | cut -d' ' -f1)"
printf 'MARKER=%s\n' "$(cat /data/marker.txt)"
echo WRITER-OK
WRITER
)
readonly WRITER_SCRIPT

READER_SCRIPT=$(
  cat <<'READER'
set -eu
: "${MARKER:?}"
if [ ! -f /data/marker.txt ]; then
  echo NO-MARKER
  exit 1
fi
printf 'BLOB-SHA256=%s\n' "$(sha256sum /data/blob.bin | cut -d' ' -f1)"
printf 'MARKER=%s\n' "$(cat /data/marker.txt)"
[ "$(cat /data/marker.txt)" = "$MARKER" ] || {
  echo MARKER-MISMATCH
  exit 1
}
echo READER-OK
READER
)
readonly READER_SCRIPT

#--- Output helpers ---------------------------------------------------------

# The color constants come from printing-and-output as literal `\033[..m` text,
# so they reach a terminal through %b rather than %s: %s would print the escape
# text itself, and the harness that strips color from this script's verdicts
# expects the escape character.
section() {
  printf '\n%b== %s ==%b\n' "$BLUE" "$1" "$NC"
}

check_pass() {
  printf '%bPASS%b %s\n' "$GREEN" "$NC" "$1"
  PASSED+=("$1")
}

check_fail() {
  printf '%bFAIL%b %s\n' "$RED" "$NC" "$1"
  FAILED+=("$1")
}

check_warn() {
  printf '%bWARN%b %s\n' "$YELLOW" "$NC" "$1"
  WARNED+=("$1")
}

check_skip() {
  printf '%bSKIP%b %s\n' "$YELLOW" "$NC" "$1"
  SKIPPED+=("$1")
}

# step DESCRIPTION COMMAND... - one PASS/FAIL line per check.
step() {
  local description="$1"
  shift
  if "$@"; then
    check_pass "$description"
    return 0
  fi
  check_fail "$description"
  return 1
}

summary() {
  local entry
  print_status "summary: ${#PASSED[@]} passed, ${#WARNED[@]} warned, ${#SKIPPED[@]} skipped, ${#FAILED[@]} failed"
  for entry in "${FAILED[@]}"; do
    print_error "  FAILED: $entry"
  done
  for entry in "${WARNED[@]}"; do
    print_warning "  WARNED: $entry"
  done
  for entry in "${SKIPPED[@]}"; do
    print_warning "  SKIPPED: $entry"
  done
  if [[ "${#FAILED[@]}" -gt 0 ]]; then
    return 1
  fi
  return 0
}

#--- Consumer selection -----------------------------------------------------

# longhorn_only - true when --longhorn-only narrowed this run to the Longhorn
# consumer. Every CNPG- and SeaweedFS-touching step, fixture and cleanup target
# is skipped, so neither consumer's Secret, canaries, backups, recovery cluster
# or pods are read, created or removed by such a run.
longhorn_only() {
  [[ "$LONGHORN_ONLY" == true ]]
}

#--- kubectl plumbing -------------------------------------------------------

# kc - kubectl with a request timeout, so no single API call can hang a whole
# tier on a wedged apiserver.
kc() {
  "$KUBECTL" --request-timeout=60s "$@"
}

# yaml_str VALUE - render VALUE as a JSON (hence YAML) string literal, which is
# how embedded shell scripts and payloads reach a manifest without quoting games.
yaml_str() {
  printf '%s' "$1" | "$JQ" -Rs .
}

scaled() {
  printf '%s' "$(($1 * TIMEOUT_MULTIPLIER))"
}

dump_diagnostics() {
  local ns="$1"
  local resource="${2:--}"
  print_warning "diagnostics for ${ns}/${resource}"
  if [[ "$resource" != "-" ]]; then
    kc -n "$ns" describe "$resource" || true
  fi
  kc -n "$ns" get events --sort-by=.lastTimestamp 2>/dev/null | tail -n 20 || true
}

# diag_bounded LABEL COMMAND... - run one diagnostic source and print at most
# DIAG_MAX_LINES lines of its combined output under LABEL.
#
# Best effort by construction: this only ever runs because a wait already failed
# and reported itself, so a source that errors or floods must not turn the real
# failure into a different one. It therefore never fails the caller.
diag_bounded() {
  local label="$1"
  shift
  local out
  out="$("$@" 2>&1 || true)" || true
  if [[ -z "$out" ]]; then
    print_debug "${label}: no output"
    return 0
  fi

  local -a lines=()
  local line
  while IFS= read -r line; do
    lines+=("$line")
  done <<<"$out"

  local start=0
  if [[ "${#lines[@]}" -gt "$DIAG_MAX_LINES" ]]; then
    start=$((${#lines[@]} - DIAG_MAX_LINES))
    print_warning "${label}: ${#lines[@]} lines, showing the last ${DIAG_MAX_LINES}"
  else
    print_warning "${label}"
  fi
  local index
  for ((index = start; index < ${#lines[@]}; index++)); do
    printf '  | %s\n' "${lines[index]}"
  done
  return 0
}

# wait_for DESCRIPTION TIMEOUT DIAG_NAMESPACE DIAG_RESOURCE PREDICATE [ARGS...]
# Polls PREDICATE until it succeeds or TIMEOUT seconds elapse; on timeout it
# prints a diagnostic dump (kubectl describe plus recent events) and fails.
wait_for() {
  local description="$1"
  local timeout="$2"
  local diag_ns="$3"
  local diag_resource="$4"
  shift 4

  local deadline=$((SECONDS + timeout))
  while :; do
    if "$@"; then
      return 0
    fi
    if [[ "$SECONDS" -ge "$deadline" ]]; then
      print_error "timed out after ${timeout}s waiting for: ${description}"
      if [[ "$diag_ns" != "-" ]]; then
        dump_diagnostics "$diag_ns" "$diag_resource"
      fi
      return 1
    fi
    sleep "$POLL_INTERVAL"
  done
}

# wait_pod_terminal NAMESPACE POD TIMEOUT DESCRIPTION - waits for a one-shot pod
# to reach a terminal phase, failing fast on Failed instead of burning the whole
# timeout.
wait_pod_terminal() {
  local ns="$1"
  local pod="$2"
  local timeout="$3"
  local description="$4"
  local deadline=$((SECONDS + timeout))
  local phase

  while :; do
    phase="$(kc -n "$ns" get pod "$pod" -o jsonpath='{.status.phase}' 2>/dev/null || true)"
    case "$phase" in
    Succeeded) return 0 ;;
    Failed)
      print_error "pod ${ns}/${pod} failed while ${description}"
      return 1
      ;;
    esac
    if [[ "$SECONDS" -ge "$deadline" ]]; then
      print_error "timed out after ${timeout}s waiting for pod ${ns}/${pod} (${description}); phase is '${phase:-unknown}'"
      dump_diagnostics "$ns" "$pod"
      return 1
    fi
    sleep "$POLL_INTERVAL"
  done
}

#--- Secrets, Services, miura ----------------------------------------------

assert_secret_keys() {
  local ns="$1"
  local name="$2"
  shift 2

  local keys
  if ! kc -n "$ns" get secret "$name" >/dev/null 2>&1; then
    print_error "Secret ${ns}/${name} does not exist (VaultStaticSecret not synced, or the rclone-bridge group is not enabled for this cluster)"
    return 1
  fi
  if ! keys="$(kc -n "$ns" get secret "$name" -o json 2>/dev/null | "$JQ" -r '.data // {} | keys[]')"; then
    print_error "Secret ${ns}/${name} is not readable"
    return 1
  fi
  if [[ -z "$keys" ]]; then
    print_error "Secret ${ns}/${name} has no data (VaultStaticSecret not synced?)"
    return 1
  fi

  local -a missing=()
  local key
  for key in "$@"; do
    if ! grep -qxF -e "$key" <<<"$keys"; then
      missing+=("$key")
    fi
  done
  if [[ "${#missing[@]}" -gt 0 ]]; then
    print_error "Secret ${ns}/${name} is missing key(s): ${missing[*]} (present: $(tr '\n' ' ' <<<"$keys"))"
    return 1
  fi
  return 0
}

assert_service() {
  local ns="$1"
  local name="$2"
  if ! kc -n "$ns" get service "$name" >/dev/null 2>&1; then
    print_error "Service ${ns}/${name} not found (is the rclone-bridge chart synced?)"
    return 1
  fi
  local endpoints
  endpoints="$(kc -n "$ns" get endpoints "$name" -o json 2>/dev/null |
    "$JQ" -r '[.subsets[]?.addresses[]?.ip] | length')" || return 1
  if [[ "${endpoints:-0}" -eq 0 ]]; then
    print_error "Service ${ns}/${name} has no ready endpoints"
    return 1
  fi
  return 0
}

function_ready() {
  local status
  status="$(kc -n "$MIURA_NS" get functions.miura.io "$1" \
    -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || true)"
  [[ "$status" == "True" ]]
}

assert_restore_scanner() {
  if ! kc -n "$MIURA_NS" get functions.miura.io "$RESTORE_SCANNER" >/dev/null 2>&1; then
    print_error "Function ${MIURA_NS}/${RESTORE_SCANNER} does not exist. It is owned by the miura-funcrepo (functions/restore-scanner/miura.yaml); this script never deploys it - check the FunctionRepository's Synced condition."
    return 1
  fi
  if ! wait_for "Function ${MIURA_NS}/${RESTORE_SCANNER} Ready" "$(scaled "$BASE_WAIT")" \
    "$MIURA_NS" "function.miura.io/${RESTORE_SCANNER}" function_ready "$RESTORE_SCANNER"; then
    return 1
  fi
  if ! kc -n "$MIURA_NS" get serviceaccount "$RESTORE_SCANNER_SA" >/dev/null 2>&1; then
    print_error "ServiceAccount ${MIURA_NS}/${RESTORE_SCANNER_SA} is missing: the rclone-bridge chart provisions it (restoreScanner.enabled), and the scanner patches PVCs and Longhorn volumes with it."
    return 1
  fi
  if ! kc -n "$MIURA_NS" get configmap "$SCANNER_CONFIGMAP" >/dev/null 2>&1; then
    print_error "ConfigMap ${MIURA_NS}/${SCANNER_CONFIGMAP} is missing: the restore-scanner consumes it as its state, and the rclone-bridge chart provisions it."
    return 1
  fi
  return 0
}

#--- Canary pods ------------------------------------------------------------
# Every S3 canary mounts ONE consumer Secret, in that consumer's own namespace
# (a Secret cannot be mounted across namespaces), and never writes the
# credentials anywhere: they reach the pod only as env from secretKeyRef.
#
# canary_start NAMESPACE SECRET ACCESS_KEY_ID_KEY SECRET_ACCESS_KEY_KEY BUCKET \
#              KEY PAYLOAD MODE EXPECTED_ENDPOINT [NAME=VALUE...]
# Prints the created pod's name on stdout.
canary_start() {
  local ns="$1"
  local secret="$2"
  local access_key_id_key="$3"
  local secret_access_key_key="$4"
  local bucket="$5"
  local key="$6"
  local payload="$7"
  local mode="$8"
  local expected_endpoint="$9"
  shift 9

  local pod
  pod="backup-stack-tests-canary-$(tr '[:upper:]' '[:lower:]' <<<"$mode")-${RANDOM}"

  local extra_env=""
  local entry name value
  for entry in "$@"; do
    name="${entry%%=*}"
    value="${entry#*=}"
    extra_env="${extra_env}        - name: ${name}
          value: $(yaml_str "$value")
"
  done

  kc apply -f - >/dev/null <<EOF
apiVersion: v1
kind: Pod
metadata:
  name: ${pod}
  namespace: ${ns}
  labels:
    app.kubernetes.io/managed-by: backup-stack-tests
    ${RUN_ID_LABEL}: ${RUN_ID}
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
      image: ${CANARY_IMAGE}
      command:
        - /bin/sh
        - -c
        - $(yaml_str "$CANARY_SCRIPT")
      env:
        - name: MODE
          value: $(yaml_str "$mode")
        - name: BUCKET
          value: $(yaml_str "$bucket")
        - name: KEY
          value: $(yaml_str "$key")
        - name: PAYLOAD
          value: $(yaml_str "$payload")
        - name: EXPECTED_ENDPOINT
          value: $(yaml_str "$expected_endpoint")
        - name: TMPDIR
          value: /tmp
        - name: HOME
          value: /tmp
        - name: AWS_ACCESS_KEY_ID
          valueFrom:
            secretKeyRef:
              name: ${secret}
              key: ${access_key_id_key}
        - name: AWS_SECRET_ACCESS_KEY
          valueFrom:
            secretKeyRef:
              name: ${secret}
              key: ${secret_access_key_key}
        - name: AWS_ENDPOINTS
          valueFrom:
            secretKeyRef:
              name: ${secret}
              key: AWS_ENDPOINTS
${extra_env}      resources:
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

  if ! kc -n "$ns" get pod "$pod" >/dev/null 2>&1; then
    print_error "could not create the ${mode} canary pod in ${ns}"
    return 1
  fi
  printf '%s' "$pod"
}

# canary_wait NAMESPACE POD DESCRIPTION [TIMEOUT] - 0 only if the pod succeeded.
# Leaves the pod's log in PVC_POD_LOGS.
canary_wait() {
  local ns="$1"
  local pod="$2"
  local description="$3"
  local timeout="${4:-$(scaled "$POD_WAIT")}"

  if ! wait_pod_terminal "$ns" "$pod" "$timeout" "running the ${description}"; then
    PVC_POD_LOGS="$(kc -n "$ns" logs "$pod" 2>&1 || true)"
    print_error "canary pod ${ns}/${pod} did not succeed; its log follows"
    printf '%s\n' "$PVC_POD_LOGS"
    return 1
  fi
  PVC_POD_LOGS="$(kc -n "$ns" logs "$pod" 2>&1 || true)"
  print_debug "canary ${ns}/${pod} log: $(tr '\n' ' ' <<<"$PVC_POD_LOGS")"
  return 0
}

# canary_run - start plus wait, for the common fire-and-check case.
canary_run() {
  local ns="$1"
  local mode="$8"
  local bucket="$5"
  local pod
  if ! pod="$(canary_start "$@")"; then
    print_error "could not create the ${mode} canary pod in ${ns}"
    return 1
  fi
  canary_wait "$ns" "$pod" "${mode} canary on ${bucket} (${pod})"
}

#--- Fixture pods (scratch PVC writers/readers) -----------------------------

# run_pvc_pod NAMESPACE PVC NAME_SUFFIX SCRIPT [MARKER] - runs a one-shot pod
# mounting the PVC, leaving its log in PVC_POD_LOGS. Returns 0 only if it
# succeeded.
run_pvc_pod() {
  local ns="$1"
  local pvc="$2"
  local suffix="$3"
  local script="$4"
  local marker="${5:--}"

  # The run id in the name is what keeps a leftover fixture from an earlier run
  # (--keep, or an interrupted one) harmless: it can never share a name with
  # this run's pod, and a Pod's env is immutable, so an apply onto an existing
  # pod is rejected rather than turned into an update.
  local pod="backup-stack-tests-${RUN_ID}-${suffix}"
  PVC_POD_LOGS=""

  if ! kc apply -f - >/dev/null <<EOF; then
apiVersion: v1
kind: Pod
metadata:
  name: ${pod}
  namespace: ${ns}
  labels:
    app.kubernetes.io/managed-by: backup-stack-tests
    ${RUN_ID_LABEL}: ${RUN_ID}
spec:
  restartPolicy: Never
  automountServiceAccountToken: false
  securityContext:
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: fixture
      image: ${FIXTURE_IMAGE}
      command:
        - /bin/sh
        - -ec
        - $(yaml_str "$script")
      env:
        - name: MARKER
          value: $(yaml_str "$marker")
      resources:
        requests:
          cpu: 10m
          memory: 16Mi
        limits:
          memory: 128Mi
      securityContext:
        allowPrivilegeEscalation: false
        capabilities:
          drop:
            - ALL
      volumeMounts:
        - name: data
          mountPath: /data
  volumes:
    - name: data
      persistentVolumeClaim:
        claimName: ${pvc}
EOF
    print_error "could not apply the fixture pod ${ns}/${pod} for PVC ${pvc}"
    return 1
  fi
  local status=0
  if ! wait_pod_terminal "$ns" "$pod" "$(scaled "$POD_WAIT")" "using PVC ${pvc}"; then
    # Read before the pod goes away: its log only exists while it does.
    PVC_POD_LOGS="$(kc -n "$ns" logs "$pod" 2>&1 || true)"
    print_error "fixture pod ${ns}/${pod} failed; its log follows"
    printf '%s\n' "$PVC_POD_LOGS"
    status=1
  else
    PVC_POD_LOGS="$(kc -n "$ns" logs "$pod" 2>&1 || true)"
  fi

  # A finished pod still references its claim, and kubernetes.io/pvc-protection
  # holds a claim in Terminating for as long as it does -- so a restore drill that
  # deletes and re-creates the claim would wait forever on a leftover writer pod.
  # This pod's name carries this run id, so it is this run's own fixture, and it is
  # removed here rather than left to cleanup. --keep does not keep it for the same
  # reason: a kept pod would block every later claim deletion in the namespace.
  if ! delete_fixture_pod "$ns" "$pod" "the fixture pod for PVC ${pvc}"; then
    print_error "PVC ${pvc} stays in use while ${ns}/${pod} exists, so no drill can delete or re-create it"
    return 1
  fi
  return "$status"
}

# pod_absent NAMESPACE POD - true once a pod is gone from the API.
pod_absent() {
  ! kc -n "$1" get pod "$2" >/dev/null 2>&1
}

# pvc_absent NAMESPACE PVC - true once a claim is gone from the API.
pvc_absent() {
  ! kc -n "$1" get pvc "$2" >/dev/null 2>&1
}

# delete_fixture_pod NAMESPACE POD DESCRIPTION - remove one of this run's own
# one-shot fixture pods and wait, bounded, until it is gone. Never given another
# run's pod: every fixture pod name carries this run id.
delete_fixture_pod() {
  local ns="$1"
  local pod="$2"
  local description="$3"
  if ! kc -n "$ns" delete pod "$pod" --ignore-not-found --wait=false >/dev/null; then
    print_error "could not request deletion of ${description} ${ns}/${pod}"
    return 1
  fi
  wait_for "${description} ${ns}/${pod} to be gone" "$(scaled "$POD_WAIT")" \
    "$ns" "pod/${pod}" pod_absent "$ns" "$pod"
}

#--- Longhorn ---------------------------------------------------------------

pvc_bound() {
  [[ "$(kc -n "$1" get pvc "$2" -o jsonpath='{.status.phase}' 2>/dev/null || true)" == "Bound" ]]
}

pvc_volume_handle() {
  local pv
  pv="$(kc -n "$1" get pvc "$2" -o jsonpath='{.spec.volumeName}' 2>/dev/null || true)"
  if [[ -z "$pv" ]]; then
    return 1
  fi
  kc get pv "$pv" -o jsonpath='{.spec.csi.volumeHandle}' 2>/dev/null
}

pvc_is_longhorn_backed() {
  local pv
  pv="$(kc -n "$1" get pvc "$2" -o jsonpath='{.spec.volumeName}' 2>/dev/null || true)"
  if [[ -z "$pv" ]]; then
    print_error "PVC ${1}/${2} is not bound, so its storage driver cannot be checked"
    return 1
  fi
  local driver
  driver="$(kc get pv "$pv" -o jsonpath='{.spec.csi.driver}' 2>/dev/null || true)"
  if [[ "$driver" != "driver.longhorn.io" ]]; then
    print_error "PVC ${1}/${2} is backed by '${driver:-no CSI driver}', not driver.longhorn.io - the restore drills only mean something on Longhorn"
    return 1
  fi
  return 0
}

recurring_job_for_group() {
  local matches
  # shellcheck disable=SC2016 # single-quoted on purpose: this is jq syntax, not shell
  local query='
      [ .items[]
        | select(.spec.task == "backup")
        | select((.spec.enabled // true) != false)
        | select(((.spec.groups // []) | index($group)) != null)
        | .metadata.name ] | length'
  matches="$(kc -n "$LONGHORN_NS" get recurringjobs.longhorn.io -o json 2>/dev/null |
    "$JQ" -r --arg group "$JOB_GROUP" "$query")" || return 1
  if [[ "${matches:-0}" -lt 1 ]]; then
    print_error "no enabled RecurringJob with task=backup lists '${JOB_GROUP}' in spec.groups, so labelling a PVC with ${JOB_GROUP_LABEL_PREFIX}/${JOB_GROUP} triggers nothing. The rclone-bridge chart provisions these (longhornRecurringJobs: groups standard and frequent); this script never creates them."
    return 1
  fi
  return 0
}

# ephemeral_recurring_job_enabled - read the --ephemeral-recurring-job fixture
# back: it must exist and carry an enabled spec. A job longhorn-manager has
# picked up but not yet reported on still counts (enabled defaults to true), the
# same reading a chart-provisioned job gets in recurring_job_for_group.
ephemeral_recurring_job_enabled() {
  local name
  # shellcheck disable=SC2016 # single-quoted on purpose: this is jq syntax, not shell
  local query='select((.spec.enabled // true) != false) | .metadata.name'
  name="$(kc -n "$LONGHORN_NS" get recurringjobs.longhorn.io "$EPHEMERAL_JOB_NAME" -o json 2>/dev/null |
    "$JQ" -r "$query")" || return 1
  [[ "$name" == "$EPHEMERAL_JOB_NAME" ]]
}

# ensure_recurring_job_for_group - the Longhorn gate. An enabled backup job
# already grouping $JOB_GROUP (normally a chart-provisioned one) is asserted and
# nothing is created, which stays the consume-only behaviour. With
# --ephemeral-recurring-job a missing job is not a failure: this script applies
# its own minutes-cadence fixture instead, so the scratch PVC's first backup is
# cron-bound for minutes rather than for the chart's daily or 4-hourly interval.
# Cleanup deletes that fixture again; without the flag the failure is unchanged.
# tier1 runs the gate before its backup drill, and a standalone --longhorn-only
# tier2 or tier3 run runs it itself, because neither goes through tier1.
ensure_recurring_job_for_group() {
  if recurring_job_for_group >/dev/null 2>&1; then
    return 0
  fi
  if [[ "$EPHEMERAL_JOB" != true ]]; then
    # Re-run unsilenced, so the message is the one a consume-only run has always
    # printed.
    recurring_job_for_group
    return 1
  fi

  print_warning "no enabled RecurringJob groups '${JOB_GROUP}'; --ephemeral-recurring-job: applying the fixture job ${LONGHORN_NS}/${EPHEMERAL_JOB_NAME} on cron '${EPHEMERAL_JOB_CRON}' instead"
  if ! kc apply -f - >/dev/null <<EOF; then
apiVersion: longhorn.io/v1beta2
kind: RecurringJob
metadata:
  name: ${EPHEMERAL_JOB_NAME}
  namespace: ${LONGHORN_NS}
  labels:
    app.kubernetes.io/managed-by: backup-stack-tests
    ${RUN_ID_LABEL}: ${RUN_ID}
spec:
  # A RecurringJob is namespaced, but Longhorn only ever reads them from its own
  # namespace, exactly like the chart's own longhornRecurringJobs.
  # Longhorn 1.8's datastore validation rejects a job whose spec.name is empty or
  # differs from metadata.name ("invalid job Name empty"), so both carry it.
  name: ${EPHEMERAL_JOB_NAME}
  cron: $(yaml_str "$EPHEMERAL_JOB_CRON")
  task: backup
  # The label side of the contract: the scratch PVC carries
  # ${JOB_GROUP_LABEL_PREFIX}/${JOB_GROUP}: enabled, so this job's group picks it up.
  groups:
    - $(yaml_str "$JOB_GROUP")
  retain: 2
  concurrency: 1
  parameters: {}
EOF
    print_error "the API server rejected the ephemeral RecurringJob ${LONGHORN_NS}/${EPHEMERAL_JOB_NAME} (its error is above), and nothing else groups '${JOB_GROUP}', so no backup can start"
    return 1
  fi

  if ! ephemeral_recurring_job_enabled; then
    print_error "the ephemeral RecurringJob ${LONGHORN_NS}/${EPHEMERAL_JOB_NAME} is unreadable or came back disabled"
    return 1
  fi
  return 0
}

# longhorn_backup_count VOLUME STATE - how many Backup CRs of VOLUME are in STATE
# ("any" counts every state).
longhorn_backup_count() {
  local volume="$1"
  local state="$2"
  # shellcheck disable=SC2016 # single-quoted on purpose: this is jq syntax, not shell
  local query='
      [ .items[]
        | select(.status.volumeName == $volume)
        | select($state == "any" or .status.state == $state) ] | length'
  kc -n "$LONGHORN_NS" get backups.longhorn.io -o json 2>/dev/null |
    "$JQ" -r --arg volume "$volume" --arg state "$state" "$query"
}

backup_count_at_least() {
  local count
  count="$(longhorn_backup_count "$1" "$3")" || return 1
  [[ "${count:-0}" -ge "$2" ]]
}

completed_backups_at_least() {
  local count
  count="$(longhorn_backup_count "$1" "Completed")" || return 1
  [[ "${count:-0}" -ge "$2" ]]
}

# volume_cr_name_for_pvc NAMESPACE PVC - the name of the Longhorn Volume CR a
# claim's volume is created under: `pvc-<claim uid>`. That is CSI's
# external-provisioner naming (the CLAIM's uid, not the volume handle this script
# otherwise tracks), it is what functions/restore-scanner derives when deciding
# where to patch spec.fromBackup, and unlike a handle it is known before the
# volume exists or the claim binds.
volume_cr_name_for_pvc() {
  local uid
  uid="$(kc -n "$1" get pvc "$2" -o jsonpath='{.metadata.uid}' 2>/dev/null)" || return 1
  if [[ -z "$uid" ]]; then
    return 1
  fi
  printf '%s%s' "$VOLUME_NAME_PREFIX" "$uid"
}

# volume_from_backup VOLUME - spec.fromBackup of one Longhorn Volume CR, or ""
# when the volume does not exist (yet) or carries no restore reference.
volume_from_backup() {
  kc -n "$LONGHORN_NS" get volumes.longhorn.io "$1" -o json 2>/dev/null |
    "$JQ" -r '.spec.fromBackup // ""'
}

# recurring_job_group_label_value VOLUME - the value of the --job-group label on
# one Longhorn Volume CR, or "" when the volume carries none.
recurring_job_group_label_value() {
  local key="${JOB_GROUP_LABEL_PREFIX}/${JOB_GROUP}"
  # shellcheck disable=SC2016 # single-quoted on purpose: this is jq syntax, not shell
  local query='.metadata.labels[$key] // ""'
  kc -n "$LONGHORN_NS" get volumes.longhorn.io "$1" -o json 2>/dev/null |
    "$JQ" -r --arg key "$key" "$query"
}

# label_recurring_job_group_on_volume NAMESPACE PVC - attach --job-group to the
# claim's Longhorn Volume CR, then read it back. Longhorn's RecurringJobs select
# volumes, not claims: the group has to be on the volume, and a claim labelled
# on its own leaves its volume ungrouped, so no backup ever starts. Both the
# patch and the readback failing are reported here and now, before anything
# waits on a backup that would never come.
label_recurring_job_group_on_volume() {
  local ns="$1"
  local name="$2"
  local key="${JOB_GROUP_LABEL_PREFIX}/${JOB_GROUP}"
  local volume value

  # The CR is named after the claim's own uid (CSI's external-provisioner
  # naming, see volume_cr_name_for_pvc), so this can only ever address the
  # volume of the claim it was given - never a plain or unrelated one.
  if ! volume="$(volume_cr_name_for_pvc "$ns" "$name")" || [[ -z "$volume" ]]; then
    print_error "could not resolve the Longhorn volume of ${ns}/${name} (${VOLUME_NAME_PREFIX}<claim uid>), so ${key}=enabled cannot be attached and no RecurringJob in group '${JOB_GROUP}' will back the claim up"
    return 1
  fi
  if ! kc -n "$LONGHORN_NS" label volumes.longhorn.io "$volume" --overwrite "${key}=enabled" >/dev/null; then
    print_error "the API server rejected labelling Longhorn volume ${LONGHORN_NS}/${volume} with ${key}=enabled, so no RecurringJob in group '${JOB_GROUP}' will back it up"
    return 1
  fi
  value="$(recurring_job_group_label_value "$volume" || true)"
  if [[ "$value" != "enabled" ]]; then
    print_error "Longhorn volume ${LONGHORN_NS}/${volume} reads back ${key}='${value}' instead of 'enabled' after being labelled, so no RecurringJob in group '${JOB_GROUP}' will back up its claim"
    return 1
  fi
  return 0
}

# volume_of_pvc_has_from_backup NAMESPACE PVC - the assertion every restore drill
# is built on: the volume a re-created claim will be bound to carries a non-empty
# spec.fromBackup. It is resolved by the CSI name `pvc-<claim uid>` rather than
# through the claim's current PV, because the scanner patches the volume while it
# is still pre-attach - before any PV exists for the claim to point at.
volume_of_pvc_has_from_backup() {
  local name
  name="$(volume_cr_name_for_pvc "$1" "$2")" || return 1
  [[ -n "$(volume_from_backup "$name")" ]]
}

#--- CNPG -------------------------------------------------------------------

cnpg_barman_destination() {
  kc -n "$POSTGRES_NS" get cluster.postgresql.cnpg.io "$CNPG_CLUSTER" -o json 2>/dev/null |
    "$JQ" -r '.spec.backup.barmanObjectStore.destinationPath // ""'
}

cnpg_primary_pod() {
  local pod
  # shellcheck disable=SC2016 # single-quoted on purpose: this is jq syntax, not shell
  local primary_query='
      [ .items[]
        | select(.metadata.labels["cnpg.io/cluster"] == $cluster)
        | select(.metadata.labels["cnpg.io/instanceRole"] == "primary")
        | .metadata.name ] | first // ""'
  # shellcheck disable=SC2016 # single-quoted on purpose: this is jq syntax, not shell
  local any_query='
        [ .items[]
          | select(.metadata.labels["cnpg.io/cluster"] == $cluster)
          | .metadata.name ] | first // ""'
  pod="$(kc -n "$POSTGRES_NS" get pods -o json 2>/dev/null |
    "$JQ" -r --arg cluster "$CNPG_CLUSTER" "$primary_query")" || return 1
  if [[ -z "$pod" ]]; then
    pod="$(kc -n "$POSTGRES_NS" get pods -o json 2>/dev/null |
      "$JQ" -r --arg cluster "$CNPG_CLUSTER" "$any_query")" || return 1
  fi
  printf '%s' "$pod"
}

cnpg_marker_insert() {
  local marker="$1"
  local pod
  if ! pod="$(cnpg_primary_pod)"; then
    return 1
  fi
  if [[ -z "$pod" ]]; then
    print_error "no pod found for CNPG cluster ${POSTGRES_NS}/${CNPG_CLUSTER}"
    return 1
  fi
  kc -n "$POSTGRES_NS" exec "$pod" -c postgres -- \
    psql -U postgres -d postgres -v ON_ERROR_STOP=1 \
    -c "CREATE TABLE IF NOT EXISTS backup_stack_tests (marker text primary key, created_at timestamptz not null default now());" \
    -c "INSERT INTO backup_stack_tests (marker) VALUES ('${marker}') ON CONFLICT DO NOTHING;" >/dev/null
}

cnpg_backup_completed() {
  local phase
  phase="$(kc -n "$POSTGRES_NS" get backup.postgresql.cnpg.io "$1" -o jsonpath='{.status.phase}' 2>/dev/null || true)"
  [[ "$phase" == "completed" ]]
}

# ensure_cnpg_backup - guarantee a completed Backup CR containing this run's
# marker row exists, creating one when tier1 has not already done so.
ensure_cnpg_backup() {
  if [[ -n "$CNPG_BACKUP_NAME" ]] && cnpg_backup_completed "$CNPG_BACKUP_NAME"; then
    return 0
  fi

  local destination
  if ! destination="$(cnpg_barman_destination)"; then
    return 1
  fi
  if [[ -z "$destination" ]]; then
    print_error "CNPG cluster ${POSTGRES_NS}/${CNPG_CLUSTER} has no spec.backup.barmanObjectStore.destinationPath: backups are not enabled for it, so there is nothing to restore from"
    return 1
  fi

  if ! cnpg_marker_insert "backup-stack-tests-${RUN_ID}-marker"; then
    print_error "could not write the marker row into ${POSTGRES_NS}/${CNPG_CLUSTER}"
    return 1
  fi

  CNPG_BACKUP_NAME="backup-stack-tests-${RUN_ID}"
  kc apply -f - >/dev/null <<EOF
apiVersion: postgresql.cnpg.io/v1
kind: Backup
metadata:
  name: ${CNPG_BACKUP_NAME}
  namespace: ${POSTGRES_NS}
  labels:
    app.kubernetes.io/managed-by: backup-stack-tests
    ${RUN_ID_LABEL}: ${RUN_ID}
spec:
  cluster:
    name: ${CNPG_CLUSTER}
  method: barmanObjectStore
EOF

  if ! kc -n "$POSTGRES_NS" get backup.postgresql.cnpg.io "$CNPG_BACKUP_NAME" >/dev/null 2>&1; then
    print_error "could not create the CNPG Backup ${POSTGRES_NS}/${CNPG_BACKUP_NAME}"
    return 1
  fi

  wait_for "CNPG Backup ${CNPG_BACKUP_NAME} to complete" "$(scaled "$CNPG_BACKUP_WAIT")" \
    "$POSTGRES_NS" "backup.postgresql.cnpg.io/${CNPG_BACKUP_NAME}" cnpg_backup_completed "$CNPG_BACKUP_NAME"
}

#--- Restore-scanner state and diagnostics ----------------------------------
#
# The scanner's contract with this script has two halves: the ConfigMap it keeps
# (pvc.<ns>_<claim> for a live claim, deleted.<ns>_<claim> for the volume a vanished
# one was bound to) and the restore itself, which it performs by setting
# spec.fromBackup on the Longhorn Volume CR named `pvc-<claim uid>` while that
# volume is still pre-attach. There is no PVC annotation or PV annotation
# involved, so the drills assert the Volume CR's own field.
#
# A scanner wait that times out is usually not the scanner's own code, so a
# timeout also dumps how the tick is delivered:

# scanner_pingsources - one line per PingSource miura generated for the scanner:
# its name, Ready status and the sink it delivers to.
scanner_pingsources() {
  # shellcheck disable=SC2016 # single-quoted on purpose: this is jq syntax, not shell
  local query='
      [ .items[]
        | { name: .metadata.name,
            ready: ([.status.conditions[]? | select(.type == "Ready") | (.status + ":" + (.reason // "no-reason"))] | first // "no Ready condition"),
            sink: (.status.sinkUri // "-") } ]
      | if length == 0 then "no PingSource in " + $ns + " is labelled miura.io/function=" + $function
        else .[] | .name + " ready=" + .ready + " sink=" + .sink
        end'
  kc -n "$MIURA_NS" get pingsources.sources.knative.dev \
    -l "miura.io/function=${RESTORE_SCANNER}" -o json 2>/dev/null |
    "$JQ" -r --arg ns "$MIURA_NS" --arg function "$RESTORE_SCANNER" "$query"
}

# pingsource_adapter_errors - the adapter's own record of delivery, narrowed to
# this function's sources and to failures. The status code a sink answered is
# only ever logged here.
pingsource_adapter_errors() {
  kc -n "$EVENTING_NS" logs "deploy/${PINGSOURCE_ADAPTER}" --tail="$DIAG_TAIL_LINES" 2>/dev/null |
    grep -E "${RESTORE_SCANNER}|[Ff]ail|status code|denied" || true
}

# scanner_logs - the revision pods' own log, selected by their Knative Service
# label. --all-containers is required: a revision pod carries the queue-proxy
# next to the user container.
scanner_logs() {
  kc -n "$MIURA_NS" logs -l "${KNATIVE_SERVICE_LABEL}=${RESTORE_SCANNER}" \
    --all-containers --tail="$DIAG_TAIL_LINES" 2>/dev/null || true
}

# dump_scanner_diagnostics - the half of a scanner timeout that the ConfigMap
# wait cannot see: whether a tick was delivered at all, and what the scanner did
# with it.
dump_scanner_diagnostics() {
  print_warning "restore-scanner diagnostics for ${MIURA_NS}/${SCANNER_CONFIGMAP}"
  diag_bounded "PingSources generated for ${RESTORE_SCANNER}" scanner_pingsources
  diag_bounded "PingSource adapter delivery errors (${EVENTING_NS}/deploy/${PINGSOURCE_ADAPTER})" \
    pingsource_adapter_errors
  diag_bounded "restore-scanner log (last ${DIAG_TAIL_LINES} lines)" scanner_logs
}

# wait_for_scanner TIMEOUT DESCRIPTION DIAG_NAMESPACE DIAG_RESOURCE PREDICATE
# [ARGS...] - wait_for with the scanner diagnostics attached to a timeout. The
# wait's own error and describe/events dump are unchanged; this only adds what
# the wait cannot look at.
wait_for_scanner() {
  local timeout="$1"
  local description="$2"
  local diag_ns="$3"
  local diag_resource="$4"
  shift 4
  if wait_for "$description" "$timeout" "$diag_ns" "$diag_resource" "$@"; then
    return 0
  fi
  dump_scanner_diagnostics
  return 1
}

scanner_state() {
  # shellcheck disable=SC2016 # single-quoted on purpose: this is jq syntax, not shell
  local query='.data // {} | .[$key] // ""'
  kc -n "$MIURA_NS" get configmap "$SCANNER_CONFIGMAP" -o json 2>/dev/null |
    "$JQ" -r --arg key "$1" "$query"
}

scanner_current_is() {
  [[ "$(scanner_state "pvc.$1_$2")" == "$3" ]]
}

scanner_deleted_is() {
  [[ "$(scanner_state "deleted.$1_$2")" == "$3" ]]
}

# observe_no_restore_reference NAMESPACE PVC TIMEOUT - fails the moment the
# claim's Longhorn Volume CR carries a non-empty spec.fromBackup, and succeeds
# once the whole window has passed without one. A volume that has not been created
# yet counts as "no reference": Longhorn creates it with spec.fromBackup empty,
# and the restore-scanner is the only writer that would ever set one.
observe_no_restore_reference() {
  local deadline=$((SECONDS + $3))
  local name
  while [[ "$SECONDS" -lt "$deadline" ]]; do
    if name="$(volume_cr_name_for_pvc "$1" "$2")" &&
      [[ -n "$(volume_from_backup "$name")" ]]; then
      print_error "Longhorn volume ${name}, behind PVC ${1}/${2}, was given spec.fromBackup when the claim should have been skipped"
      return 1
    fi
    sleep "$((POLL_INTERVAL * 6))"
  done
  return 0
}

#--- Fixture setup ----------------------------------------------------------

create_namespace() {
  if kc get namespace "$NAMESPACE" >/dev/null 2>&1; then
    return 0
  fi
  kc create namespace "$NAMESPACE" >/dev/null
}

# foreign_fixture_claims NAMESPACE - the claim(s) in NAMESPACE that this run did
# not create, as `"<name> (run <run id|unknown>)"`. The fixture claim names are
# fixed, so a --keep or interrupted run leaves claims that a later run's
# `kubectl apply` would otherwise adopt, relabel, and later delete as its own.
foreign_fixture_claims() {
  # shellcheck disable=SC2016 # single-quoted on purpose: this is jq syntax, not shell
  local query='
      [ .items[]
        | select((.metadata.labels[$label] // "") != $run)
        | .metadata.name + " (run " + (.metadata.labels[$label] // "unknown") + ")" ]
      | join(", ")'
  kc -n "$1" get pvc -o json 2>/dev/null |
    "$JQ" -r --arg label "$RUN_ID_LABEL" --arg run "$RUN_ID" "$query"
}

# assert_no_foreign_fixtures NAMESPACE - refuse to run in a namespace that
# already holds another run's claims. Nothing about them is modified: a
# concurrent run gets its own --namespace instead, and a --keep or interrupted
# run's fixtures are left for a human to remove.
assert_no_foreign_fixtures() {
  local ns="$1"
  local foreign
  if ! foreign="$(foreign_fixture_claims "$ns")"; then
    print_error "could not list the PVCs of ${ns}, so another run's fixtures cannot be ruled out"
    return 1
  fi
  if [[ -z "$foreign" ]]; then
    return 0
  fi
  print_error "namespace ${ns} already holds fixture PVC(s) from another run: ${foreign}. A --keep run or an interrupted one leaves its claims behind, and this run will not adopt, relabel or delete them. Rerun with a different --namespace, or delete them yourself first: kubectl -n ${ns} delete pvc <name>"
  return 1
}

# create_scratch_pvc NAME [recurring|plain] [auto-restore-value]
# The group label here records intent on the claim and keeps a fixture
# self-describing; it is not the association Longhorn acts on. The volume the
# claim binds to is labelled separately, by
# label_recurring_job_group_on_volume, once it exists.
create_scratch_pvc() {
  local name="$1"
  local kind="${2:-recurring}"
  local auto_restore="${3:-}"

  local labels=""
  if [[ "$kind" == "recurring" ]]; then
    labels="    ${JOB_GROUP_LABEL_PREFIX}/${JOB_GROUP}: enabled
"
  fi
  if [[ -n "$auto_restore" ]]; then
    labels="${labels}    ${AUTO_RESTORE_LABEL}: $(yaml_str "$auto_restore")
"
  fi

  kc apply -f - >/dev/null <<EOF
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: ${name}
  namespace: ${NAMESPACE}
  labels:
    app.kubernetes.io/managed-by: backup-stack-tests
    ${RUN_ID_LABEL}: ${RUN_ID}
${labels}spec:
  accessModes:
    - ReadWriteOnce
  resources:
    requests:
      storage: 1Gi
EOF
}

# write_marker NAME - fill the PVC with the marker file plus a random blob and
# remember the blob's digest for the post-restore comparison.
write_marker() {
  local name="$1"
  local marker="backup-stack-tests ${RUN_ID} ${name}"
  if ! run_pvc_pod "$NAMESPACE" "$name" "writer-${name}" "$WRITER_SCRIPT" "$marker"; then
    return 1
  fi
  local blob marker_line
  blob="$(grep -o 'BLOB-SHA256=[0-9a-f]*' <<<"$PVC_POD_LOGS" | head -n 1)"
  marker_line="$(grep -o '^MARKER=.*' <<<"$PVC_POD_LOGS" | head -n 1)"
  if [[ -z "$blob" || -z "$marker_line" ]]; then
    print_error "the writer pod for ${name} did not report the marker data"
    return 1
  fi
  printf '%s\n%s\n' "$blob" "$marker_line" >"${MARKER_DIR}/${RUN_ID}-${name}.marker"
  return 0
}

# verify_marker SOURCE [DEST] - read claim DEST back and compare its marker file and
# blob digest with the data this run wrote to claim SOURCE, which is what it recorded
# when it wrote that data. SOURCE only ever supplies the expectation, so a restored
# claim is compared without writing anything to the source's record; DEST defaults
# to SOURCE, which is the in-place check of a re-created claim.
verify_marker() {
  local source="$1"
  local dest="${2:-$1}"
  local label="$dest"
  if [[ "$source" != "$dest" ]]; then
    label="${dest} (restored from ${source})"
  fi
  local expect_blob expect_marker want_marker
  if [[ ! -f "${MARKER_DIR}/${RUN_ID}-${source}.marker" ]]; then
    print_error "no recorded marker for ${source}; it was never written in this run"
    return 1
  fi
  expect_blob="$(grep -o '^BLOB-SHA256=[0-9a-f]*' "${MARKER_DIR}/${RUN_ID}-${source}.marker")"
  expect_marker="$(grep -o '^MARKER=.*' "${MARKER_DIR}/${RUN_ID}-${source}.marker")"
  want_marker="${expect_marker#MARKER=}"

  if ! run_pvc_pod "$NAMESPACE" "$dest" "reader-${dest}" "$READER_SCRIPT" "$want_marker"; then
    return 1
  fi
  local got_blob got_marker
  got_blob="$(grep -o '^BLOB-SHA256=[0-9a-f]*' <<<"$PVC_POD_LOGS" | head -n 1)"
  got_marker="$(grep -o '^MARKER=.*' <<<"$PVC_POD_LOGS" | head -n 1)"
  if [[ "$got_blob" != "$expect_blob" ]]; then
    print_error "restored data of ${label} is not byte-identical: expected ${expect_blob}, got ${got_blob:-nothing}"
    return 1
  fi
  if [[ "$got_marker" != "$expect_marker" ]]; then
    print_error "restored marker of ${label} differs: expected '${expect_marker}', got '${got_marker:-nothing}'"
    return 1
  fi
  return 0
}

# ensure_scratch_pvc NAME [recurring|plain] - create the scratch PVC and wait
# until it is bound, Longhorn-backed, and its handle is known. Echoes nothing;
# the caller re-reads the handle.
ensure_scratch_pvc() {
  local name="$1"
  local kind="${2:-recurring}"
  if ! create_scratch_pvc "$name" "$kind"; then
    print_error "could not apply the scratch PVC ${NAMESPACE}/${name}"
    return 1
  fi
  if ! wait_for "PVC ${NAMESPACE}/${name} to bind" "$(scaled "$PVC_BIND_WAIT")" \
    "$NAMESPACE" "pvc/${name}" pvc_bound "$NAMESPACE" "$name"; then
    return 1
  fi
  pvc_is_longhorn_backed "$NAMESPACE" "$name"
}

# ensure_backed_up_pvc NAME - scratch PVC plus marker data plus one completed
# Longhorn backup taken AFTER that marker was written, so a later restore has
# known content to compare against.
ensure_backed_up_pvc() {
  local name="$1"
  if ! ensure_scratch_pvc "$name" recurring; then
    return 1
  fi

  local handle before
  if ! handle="$(pvc_volume_handle "$NAMESPACE" "$name")"; then
    return 1
  fi
  if [[ -z "$handle" ]]; then
    print_error "PVC ${NAMESPACE}/${name} has no Longhorn volume handle"
    return 1
  fi
  if ! before="$(longhorn_backup_count "$handle" "Completed")"; then
    return 1
  fi

  if ! write_marker "$name"; then
    return 1
  fi
  # Marker first, then the group label, then the wait: the backup the label
  # triggers is therefore guaranteed to cover the marker the drills compare
  # against, and a label that cannot be applied fails the drill immediately
  # rather than after BACKUP_WAIT.
  if ! label_recurring_job_group_on_volume "$NAMESPACE" "$name"; then
    return 1
  fi
  print_status "waiting for a completed Longhorn backup of volume ${handle} (cron-driven: raise --timeout-multiplier when the RecurringJob's interval is longer than the wait)"
  if ! wait_for "a new completed Longhorn backup of ${handle}" "$(scaled "$BACKUP_WAIT")" \
    "$LONGHORN_NS" "backups.longhorn.io" completed_backups_at_least "$handle" "$((before + 1))"; then
    return 1
  fi
  return 0
}

#--- Tiers ------------------------------------------------------------------

tier0() {
  section "Tier 0: pipeline plumbing"

  step "Secret ${BRIDGE_NS}/${SECRET_BRIDGE} carries rclone.conf and both plane auth key lists" \
    assert_secret_keys "$BRIDGE_NS" "$SECRET_BRIDGE" rclone.conf authKeyDataPlane authKeyBackupPlane
  step "Secret ${LONGHORN_NS}/${SECRET_LONGHORN} carries the AWS key pair and AWS_ENDPOINTS" \
    assert_secret_keys "$LONGHORN_NS" "$SECRET_LONGHORN" AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_ENDPOINTS
  if ! longhorn_only; then
    step "Secret ${POSTGRES_NS}/${SECRET_CNPG} carries the CNPG key pair and AWS_ENDPOINTS" \
      assert_secret_keys "$POSTGRES_NS" "$SECRET_CNPG" ACCESS_KEY_ID ACCESS_SECRET_KEY AWS_ENDPOINTS
    step "Secret ${SEAWEEDFS_NS}/${SECRET_SEAWEEDFS} carries the AWS key pair and AWS_ENDPOINTS" \
      assert_secret_keys "$SEAWEEDFS_NS" "$SECRET_SEAWEEDFS" AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_ENDPOINTS
  fi

  # Longhorn reaches the stack through the backup plane alone, so a
  # --longhorn-only run does not assert the data plane's Service either.
  if longhorn_only; then
    step "Service ${BRIDGE_NS}/${SERVICE_BACKUP} exists with ready endpoints" \
      assert_service "$BRIDGE_NS" "$SERVICE_BACKUP"
  else
    step "Service ${BRIDGE_NS}/${SERVICE_DATA} exists with ready endpoints" \
      assert_service "$BRIDGE_NS" "$SERVICE_DATA"
    step "Service ${BRIDGE_NS}/${SERVICE_BACKUP} exists with ready endpoints" \
      assert_service "$BRIDGE_NS" "$SERVICE_BACKUP"
  fi

  step "restore-scanner Function is Ready in ${MIURA_NS} with its ServiceAccount and state ConfigMap" \
    assert_restore_scanner

  step "backup plane accepts the Longhorn SigV4 pair (PUT/GET/HEAD/DELETE in ${BUCKET_LONGHORN})" \
    canary_run "$LONGHORN_NS" "$SECRET_LONGHORN" AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY \
    "$BUCKET_LONGHORN" "${OBJECT_PREFIX}/${RUN_ID}/longhorn-canary.txt" \
    "backup-stack-tests ${RUN_ID} longhorn canary" cycle "$ENDPOINT_BACKUP"

  if longhorn_only; then
    return 0
  fi

  step "backup plane accepts the CNPG SigV4 pair (PUT/GET/HEAD/DELETE in ${BUCKET_CNPG})" \
    canary_run "$POSTGRES_NS" "$SECRET_CNPG" ACCESS_KEY_ID ACCESS_SECRET_KEY \
    "$BUCKET_CNPG" "${OBJECT_PREFIX}/${RUN_ID}/cnpg-canary.txt" \
    "backup-stack-tests ${RUN_ID} cnpg canary" cycle "$ENDPOINT_BACKUP"
  step "data plane accepts the SeaweedFS SigV4 pair (PUT/GET/HEAD/DELETE in ${BUCKET_SEAWEEDFS})" \
    canary_run "$SEAWEEDFS_NS" "$SECRET_SEAWEEDFS" AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY \
    "$BUCKET_SEAWEEDFS" "${OBJECT_PREFIX}/${RUN_ID}/seaweedfs-canary.txt" \
    "backup-stack-tests ${RUN_ID} seaweedfs canary" cycle "$ENDPOINT_DATA"

  tier0_cross_plane
}

# tier0_cross_plane - an object written through the data plane must become
# readable through the other plane, which is the only way (given the data
# plane's VFS cache) to see that it reached the Drive remote rather than a pod's
# local cache directory. That is a WARN rather than a FAIL: rclone acknowledges
# the write before uploading, and both planes serve listings from a per-process
# dir cache, so the window is bounded but not zero.
tier0_cross_plane() {
  local key="${OBJECT_PREFIX}/${RUN_ID}/cross-plane.txt"
  local payload="backup-stack-tests ${RUN_ID} cross-plane"
  local pod

  if ! pod="$(canary_start "$SEAWEEDFS_NS" "$SECRET_SEAWEEDFS" AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY \
    "$BUCKET_SEAWEEDFS" "$key" "$payload" put "$ENDPOINT_DATA")"; then
    check_fail "data-plane PUT for the cross-plane check"
    return 1
  fi
  if ! canary_wait "$SEAWEEDFS_NS" "$pod" "data-plane PUT (${pod})"; then
    check_fail "data-plane PUT for the cross-plane check"
    return 1
  fi
  check_pass "data-plane PUT for the cross-plane check"

  if pod="$(canary_start "$LONGHORN_NS" "$SECRET_LONGHORN" AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY \
    "$BUCKET_SEAWEEDFS" "$key" "$payload" get "$ENDPOINT_BACKUP" \
    "VISIBILITY_SECONDS=${CROSS_PLANE_VISIBILITY_SECONDS}")"; then
    if canary_wait "$LONGHORN_NS" "$pod" "cross-plane GET (${pod})"; then
      check_pass "an object written through the data plane is readable through the backup plane, so it landed in the Drive remote"
    else
      check_warn "an object written through the data plane was not readable through the backup plane within ${CROSS_PLANE_VISIBILITY_SECONDS}s (VFS write-back plus per-process dir caches)"
    fi
  else
    check_warn "could not create the cross-plane GET canary pod"
  fi

  if pod="$(canary_start "$SEAWEEDFS_NS" "$SECRET_SEAWEEDFS" AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY \
    "$BUCKET_SEAWEEDFS" "$key" "$payload" delete "$ENDPOINT_DATA")"; then
    if ! canary_wait "$SEAWEEDFS_NS" "$pod" "cross-plane cleanup DELETE (${pod})"; then
      check_warn "the cross-plane probe object could not be deleted again; the final cleanup retries"
    fi
  fi
  return 0
}

tier1() {
  if longhorn_only; then
    section "Tier 1: Longhorn backup happy path"
  else
    section "Tier 1: per-consumer backup happy paths"
  fi

  if ! create_namespace; then
    check_fail "could not create the test namespace ${NAMESPACE}"
    return 1
  fi
  if ! step "fixture namespace ${NAMESPACE} holds no fixture PVC from another run" \
    assert_no_foreign_fixtures "$NAMESPACE"; then
    return 1
  fi

  # The scratch-PVC backup drill depends on a job that actually groups
  # $JOB_GROUP: without one no backup ever starts, so a failed gate skips that
  # drill instead of burning BACKUP_WAIT on a wait that cannot succeed. The
  # consumer checks below are independent of Longhorn and always run.
  if step "Longhorn has an enabled RecurringJob for backup group '${JOB_GROUP}'" ensure_recurring_job_for_group; then
    step "scratch PVC ${NAMESPACE}/scratch is Longhorn-backed, filled with marker data and backed up" \
      ensure_backed_up_pvc scratch
  else
    check_skip "scratch PVC ${NAMESPACE}/scratch backup drill (it depends on the Longhorn gate above: no enabled RecurringJob groups '${JOB_GROUP}', so no backup can start)"
  fi

  if longhorn_only; then
    return 0
  fi

  step "SeaweedFS filer has its Drive remote mounted at ${FILER_MOUNT_DIR}" check_filer_mount
  step "SeaweedFS data plane accepts a write and reads it back (bucket ${BUCKET_SEAWEEDFS})" \
    canary_run "$SEAWEEDFS_NS" "$SECRET_SEAWEEDFS" AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY \
    "$BUCKET_SEAWEEDFS" "${OBJECT_PREFIX}/${RUN_ID}/seaweedfs-rw.txt" \
    "backup-stack-tests ${RUN_ID} seaweedfs round trip" cycle "$ENDPOINT_DATA"
  step "CNPG cluster ${POSTGRES_NS}/${CNPG_CLUSTER} has a barman object store and a completed on-demand Backup" \
    ensure_cnpg_backup
  return 0
}

filer_pod() {
  kc -n "$SEAWEEDFS_NS" get pods -o json 2>/dev/null |
    "$JQ" -r '[ .items[]
      | select(.metadata.name | test("filer"))
      | select(.metadata.name | test("client") | not)
      | .metadata.name ] | first // ""'
}

filer_mount_live() {
  local pod
  pod="$(filer_pod)" || return 1
  if [[ -z "$pod" ]]; then
    return 1
  fi
  kc -n "$SEAWEEDFS_NS" exec "$pod" -c remote-storage-config -- \
    wget -q --spider "http://${FILER_SERVICE}${FILER_MOUNT_DIR}" >/dev/null 2>&1
}

check_filer_mount() {
  local pod
  if ! pod="$(filer_pod)"; then
    return 1
  fi
  if [[ -z "$pod" ]]; then
    print_error "no SeaweedFS filer pod found in namespace ${SEAWEEDFS_NS}"
    return 1
  fi
  if ! wait_for "the filer's ${FILER_MOUNT_DIR} mount to answer a live probe" "$(scaled "$BASE_WAIT")" \
    "$SEAWEEDFS_NS" "$pod" filer_mount_live; then
    print_error "the filer's ${FILER_MOUNT_DIR} mount is not live; the remote-storage-config sidecar log follows"
    kc -n "$SEAWEEDFS_NS" logs "$pod" -c remote-storage-config 2>&1 | tail -n 20 || true
    return 1
  fi
  return 0
}

# pvc_pods_referencing NAMESPACE PVC - the pods still mounting the claim, which
# is what kubernetes.io/pvc-protection holds a terminating claim open for.
pvc_pods_referencing() {
  # shellcheck disable=SC2016 # single-quoted on purpose: this is jq syntax, not shell
  local query='
      [ .items[]
        | select([ (.spec.volumes // [])[]
            | select(.persistentVolumeClaim.claimName == $claim) ] | length > 0)
        | .metadata.name ] | join(", ")'
  kc -n "$1" get pods -o json 2>/dev/null |
    "$JQ" -r --arg claim "$2" "$query"
}

# delete_claim_bounded NAMESPACE PVC - delete a claim without an unbounded
# kubectl wait: the request is asynchronous and the wait is bounded, and a wait
# that expires reports what still holds the claim. No finalizer is removed and
# nothing is force-deleted, so a claim the cluster refuses to drop stays for a
# human.
delete_claim_bounded() {
  local ns="$1"
  local name="$2"
  if ! kc -n "$ns" delete pvc "$name" --ignore-not-found --wait=false >/dev/null; then
    print_error "could not request deletion of PVC ${ns}/${name}"
    return 1
  fi
  if wait_for "PVC ${ns}/${name} to be deleted" "$(scaled "$PVC_DELETE_WAIT")" \
    "$ns" "pvc/${name}" pvc_absent "$ns" "$name"; then
    return 0
  fi

  local referencing
  referencing="$(pvc_pods_referencing "$ns" "$name" || true)"
  if [[ -n "$referencing" ]]; then
    print_error "PVC ${ns}/${name} is still present because pod(s) still reference it: ${referencing}. kubernetes.io/pvc-protection holds a claim until they are gone; nothing here removes a finalizer or force-deletes storage"
  else
    print_error "PVC ${ns}/${name} is still present with no pod referencing it, so a storage-side finalizer or the volume itself is holding it; nothing here removes a finalizer or force-deletes storage"
  fi
  return 1
}

# delete_pvc NAME - delete one of this run's fixture claims in the test namespace.
delete_pvc() {
  delete_claim_bounded "$NAMESPACE" "$1"
}

# wait_for_archived_mapping NAME HANDLE - after a PVC is deleted, wait for the
# restore-scanner to record THIS volume under the `deleted.` key. Without that
# record the scanner has nothing to restore from, so it gates every drill.
wait_for_archived_mapping() {
  wait_for_scanner "$(scaled "$SCANNER_WAIT")" \
    "the restore-scanner to archive volume $2 for ${NAMESPACE}/$1" \
    "$MIURA_NS" "configmap/${SCANNER_CONFIGMAP}" \
    scanner_deleted_is "$NAMESPACE" "$1" "$2"
}

tier2() {
  if longhorn_only; then
    section "Tier 2: Longhorn PVC restore drills"
  else
    section "Tier 2: restore drills"
  fi

  if ! create_namespace; then
    check_fail "could not create the test namespace ${NAMESPACE}"
    return 1
  fi
  if ! step "fixture namespace ${NAMESPACE} holds no fixture PVC from another run" \
    assert_no_foreign_fixtures "$NAMESPACE"; then
    return 1
  fi
  step "restore-scanner Function is Ready in ${MIURA_NS} with its ServiceAccount and state ConfigMap" \
    assert_restore_scanner

  # Standalone: a --longhorn-only tier2 run never went through tier1's gate, and
  # the auto-restore and opt-out drills both need a completed backup, so the gate
  # runs here. A failed gate skips exactly those two instead of burning
  # SCANNER_WAIT and BACKUP_WAIT on waits that cannot succeed. The no-backup drill
  # is independent of the gate by construction - its fixture volume is
  # deliberately never backed up - so it runs either way.
  if longhorn_only; then
    if step "Longhorn has an enabled RecurringJob for backup group '${JOB_GROUP}'" ensure_recurring_job_for_group; then
      tier2_pvc_auto_restore
      tier2_opt_out_skip
    else
      check_skip "PVC auto-restore drill (it depends on the Longhorn gate above: no enabled RecurringJob groups '${JOB_GROUP}', so no backup can start)"
      check_skip "opt-out skip drill (it depends on the Longhorn gate above: no enabled RecurringJob groups '${JOB_GROUP}', so no backup can start)"
    fi
    tier2_no_history_skip
    return 0
  fi

  tier2_pvc_auto_restore
  tier2_opt_out_skip
  tier2_no_history_skip

  tier2_cnpg_recovery
  if [[ "$DESTRUCTIVE" == true ]]; then
    tier2_filer_metadata_recovery
  else
    check_skip "filer metadata recovery drill (it deletes the shared filer metadata PVC; rerun with --destructive)"
  fi
  return 0
}

tier2_pvc_auto_restore() {
  local name="scratch-restore"
  local handle

  if ! ensure_backed_up_pvc "$name"; then
    check_fail "PVC auto-restore: ${NAMESPACE}/${name} could not be prepared and backed up"
    return 1
  fi
  if ! handle="$(pvc_volume_handle "$NAMESPACE" "$name")" || [[ -z "$handle" ]]; then
    check_fail "PVC auto-restore: ${NAMESPACE}/${name} has no volume handle"
    return 1
  fi
  if ! wait_for_scanner "$(scaled "$SCANNER_WAIT")" \
    "the restore-scanner to record ${NAMESPACE}/${name}" \
    "$MIURA_NS" "configmap/${SCANNER_CONFIGMAP}" scanner_current_is "$NAMESPACE" "$name" "$handle"; then
    check_fail "PVC auto-restore: the scanner never recorded volume ${handle} for ${NAMESPACE}/${name}"
    return 1
  fi

  if ! delete_pvc "$name"; then
    check_fail "PVC auto-restore: could not delete ${NAMESPACE}/${name}"
    return 1
  fi
  if ! wait_for_archived_mapping "$name" "$handle"; then
    check_fail "PVC auto-restore: the scanner never archived the mapping of ${NAMESPACE}/${name}"
    return 1
  fi
  create_scratch_pvc "$name" recurring >/dev/null

  step "re-created PVC ${NAMESPACE}/${name}: the restore-scanner set spec.fromBackup on its Longhorn volume (${VOLUME_NAME_PREFIX}<claim uid>)" \
    wait_for_scanner "$(scaled "$RESTORE_WAIT")" \
    "the restore-scanner to set spec.fromBackup on the re-created volume of ${NAMESPACE}/${name}" \
    "$LONGHORN_NS" "volumes.longhorn.io" volume_of_pvc_has_from_backup "$NAMESPACE" "$name"
  step "re-created PVC ${NAMESPACE}/${name} is bound and byte-identical to the pre-delete data" \
    verify_restored_pvc "$name"
}

verify_restored_pvc() {
  if ! wait_for "restored PVC ${NAMESPACE}/$1 to bind" "$(scaled "$RESTORE_WAIT")" \
    "$NAMESPACE" "pvc/$1" pvc_bound "$NAMESPACE" "$1"; then
    return 1
  fi
  verify_marker "$1"
}

tier2_opt_out_skip() {
  local name="scratch-optout"
  local handle

  if ! ensure_backed_up_pvc "$name"; then
    check_fail "opt-out drill: ${NAMESPACE}/${name} could not be prepared and backed up"
    return 1
  fi
  if ! handle="$(pvc_volume_handle "$NAMESPACE" "$name")" || [[ -z "$handle" ]]; then
    check_fail "opt-out drill: ${NAMESPACE}/${name} has no volume handle"
    return 1
  fi
  if ! wait_for_scanner "$(scaled "$SCANNER_WAIT")" \
    "the restore-scanner to record ${NAMESPACE}/${name}" \
    "$MIURA_NS" "configmap/${SCANNER_CONFIGMAP}" scanner_current_is "$NAMESPACE" "$name" "$handle"; then
    check_fail "opt-out drill: the scanner never recorded volume ${handle} for ${NAMESPACE}/${name}"
    return 1
  fi

  if ! delete_pvc "$name"; then
    check_fail "opt-out drill: could not delete ${NAMESPACE}/${name}"
    return 1
  fi
  if ! wait_for_archived_mapping "$name" "$handle"; then
    check_fail "opt-out drill: the scanner never archived the mapping of ${NAMESPACE}/${name}"
    return 1
  fi
  if ! create_scratch_pvc "$name" recurring "false" >/dev/null; then
    check_fail "opt-out drill: could not re-create ${NAMESPACE}/${name} with ${AUTO_RESTORE_LABEL}=false"
    return 1
  fi

  print_status "watching ${NAMESPACE}/${name} for two scanner ticks: ${AUTO_RESTORE_LABEL}=false must prevent any restore"
  step "a PVC labelled ${AUTO_RESTORE_LABEL}=false never gets a restore reference (spec.fromBackup) on its Longhorn volume" \
    observe_no_restore_reference "$NAMESPACE" "$name" "$(scaled "$SCANNER_QUIET_WAIT")"
}

tier2_no_history_skip() {
  local name="scratch-nobackup"
  local handle existing

  # Deliberately not labelled with the recurring-job group, so its volume never
  # gets a backup.
  if ! ensure_scratch_pvc "$name" plain; then
    check_fail "no-backup drill: PVC ${NAMESPACE}/${name} could not be prepared"
    return 1
  fi
  if ! handle="$(pvc_volume_handle "$NAMESPACE" "$name")" || [[ -z "$handle" ]]; then
    check_fail "no-backup drill: ${NAMESPACE}/${name} has no volume handle"
    return 1
  fi
  if ! existing="$(longhorn_backup_count "$handle" "Completed")"; then
    check_fail "no-backup drill: could not read the backup history of ${handle}"
    return 1
  fi
  if [[ "${existing:-0}" -gt 0 ]]; then
    check_fail "no-backup drill: volume ${handle} unexpectedly already has a completed backup"
    return 1
  fi

  if ! wait_for_scanner "$(scaled "$SCANNER_WAIT")" \
    "the restore-scanner to record ${NAMESPACE}/${name}" \
    "$MIURA_NS" "configmap/${SCANNER_CONFIGMAP}" scanner_current_is "$NAMESPACE" "$name" "$handle"; then
    check_fail "no-backup drill: the scanner never recorded volume ${handle} for ${NAMESPACE}/${name}"
    return 1
  fi

  if ! delete_pvc "$name"; then
    check_fail "no-backup drill: could not delete ${NAMESPACE}/${name}"
    return 1
  fi
  if ! wait_for_archived_mapping "$name" "$handle"; then
    check_fail "no-backup drill: the scanner never archived the mapping of ${NAMESPACE}/${name}"
    return 1
  fi
  create_scratch_pvc "$name" plain >/dev/null

  print_status "watching ${NAMESPACE}/${name} for two scanner ticks: a volume with no completed backup must be skipped"
  step "a PVC whose previous volume has no completed backup is skipped instead of restored (spec.fromBackup stays empty)" \
    observe_no_restore_reference "$NAMESPACE" "$name" "$(scaled "$SCANNER_QUIET_WAIT")"
}

cnpg_recovery_ready() {
  local ready
  ready="$(kc -n "$POSTGRES_NS" get cluster.postgresql.cnpg.io "$CNPG_RECOVERY_CLUSTER" \
    -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || true)"
  [[ "$ready" == "True" ]]
}

# remove_cnpg_recovery_cluster - drop the scratch recovery cluster AND the PVCs
# CNPG leaves behind, so a re-run bootstraps from the backup store again instead
# of finding stale instance data.
remove_cnpg_recovery_cluster() {
  kc -n "$POSTGRES_NS" delete cluster.postgresql.cnpg.io "$CNPG_RECOVERY_CLUSTER" \
    --ignore-not-found --wait=true >/dev/null 2>&1 || true
  kc -n "$POSTGRES_NS" delete pvc -l "cnpg.io/cluster=${CNPG_RECOVERY_CLUSTER}" \
    --ignore-not-found --wait=false >/dev/null 2>&1 || true
}

tier2_cnpg_recovery() {
  local destination endpoint image_name
  if ! ensure_cnpg_backup; then
    check_fail "CNPG recovery drill: no completed backup to recover from"
    return 1
  fi
  if ! destination="$(cnpg_barman_destination)" || [[ -z "$destination" ]]; then
    check_fail "CNPG recovery drill: could not read the barman object store of ${CNPG_CLUSTER}"
    return 1
  fi
  endpoint="$(kc -n "$POSTGRES_NS" get cluster.postgresql.cnpg.io "$CNPG_CLUSTER" \
    -o jsonpath='{.spec.backup.barmanObjectStore.endpointURL}' 2>/dev/null || true)"
  image_name="$(kc -n "$POSTGRES_NS" get cluster.postgresql.cnpg.io "$CNPG_CLUSTER" \
    -o jsonpath='{.spec.imageName}' 2>/dev/null || true)"

  local image_line=""
  if [[ -n "$image_name" ]]; then
    image_line="  imageName: ${image_name}"
  fi

  # The external cluster entry is named after the ORIGIN cluster and lives in the
  # origin's namespace on purpose: CNPG derives the object-store path from the
  # destination path plus that name, so naming it identically is what makes this
  # read exactly the origin's backups without this script re-deriving CNPG's
  # path layout.
  remove_cnpg_recovery_cluster
  kc apply -f - >/dev/null <<EOF
apiVersion: postgresql.cnpg.io/v1
kind: Cluster
metadata:
  name: ${CNPG_RECOVERY_CLUSTER}
  namespace: ${POSTGRES_NS}
  labels:
    app.kubernetes.io/managed-by: backup-stack-tests
    ${RUN_ID_LABEL}: ${RUN_ID}
spec:
  instances: 1
${image_line}
  storage:
    size: 1Gi
  resources:
    requests:
      cpu: 50m
      memory: 128Mi
    limits:
      memory: 512Mi
  externalClusters:
    - name: ${CNPG_CLUSTER}
      barmanObjectStore:
        destinationPath: $(yaml_str "$destination")
        endpointURL: $(yaml_str "$endpoint")
        s3Credentials:
          accessKeyId:
            name: ${SECRET_CNPG}
            key: ACCESS_KEY_ID
          secretAccessKey:
            name: ${SECRET_CNPG}
            key: ACCESS_SECRET_KEY
        wal:
          encryption: ""
  bootstrap:
    recovery:
      source: ${CNPG_CLUSTER}
      recoveryTarget:
        targetImmediate: true
EOF

  if ! kc -n "$POSTGRES_NS" get cluster.postgresql.cnpg.io "$CNPG_RECOVERY_CLUSTER" >/dev/null 2>&1; then
    check_fail "CNPG recovery drill: could not create the scratch cluster ${POSTGRES_NS}/${CNPG_RECOVERY_CLUSTER}"
    return 1
  fi

  if ! step "CNPG scratch cluster ${POSTGRES_NS}/${CNPG_RECOVERY_CLUSTER} bootstraps from the backup store and becomes Ready" \
    wait_for "CNPG recovery cluster ${CNPG_RECOVERY_CLUSTER} Ready" "$(scaled "$CNPG_RECOVERY_WAIT")" \
    "$POSTGRES_NS" "cluster.postgresql.cnpg.io/${CNPG_RECOVERY_CLUSTER}" cnpg_recovery_ready; then
    return 1
  fi

  step "the recovered CNPG cluster contains this run's marker row" \
    cnpg_recovered_marker "backup-stack-tests-${RUN_ID}-marker"
}

cnpg_recovered_marker() {
  local count
  count="$(kc -n "$POSTGRES_NS" exec "${CNPG_RECOVERY_CLUSTER}-1" -c postgres -- \
    psql -U postgres -d postgres -tAc \
    "select count(*) from backup_stack_tests where marker = '$1';" 2>/dev/null | tr -d '[:space:]')" || return 1
  if [[ "${count:-0}" -lt 1 ]]; then
    print_error "the recovered cluster does not contain marker '$1' (row count: ${count:-unknown})"
    return 1
  fi
  return 0
}

#--- Filer metadata recovery (destructive) ----------------------------------

filer_workload() {
  local kind target
  for kind in statefulset deployment; do
    target="$(kc -n "$SEAWEEDFS_NS" get "$kind" -o name 2>/dev/null |
      grep -F "${kind}.apps/" | grep -F filer | head -n 1 || true)"
    if [[ -n "$target" ]]; then
      printf '%s' "$target"
      return 0
    fi
  done
  return 1
}

discover_filer_metadata_pvc() {
  local pod
  pod="$(filer_pod)" || return 1
  if [[ -z "$pod" ]]; then
    print_error "no filer pod in ${SEAWEEDFS_NS} to discover the metadata PVC from; pass --filer-metadata-pvc"
    return 1
  fi
  # shellcheck disable=SC2016 # single-quoted on purpose: this is jq syntax, not shell
  local mount_query='
      . as $pod
      | [ ($pod.spec.volumes // [])[]
          | select(.persistentVolumeClaim != null)
          | { volume: .name, claim: .persistentVolumeClaim.claimName } ] as $claims
      | [ ($pod.spec.containers // [])[]
          | (.volumeMounts // [])[]
          | select((.mountPath | test("cache"; "i")) | not)
          | .name ] as $mounted
      | $claims[] | select(.volume as $v | $mounted | index($v)) | .claim'
  kc -n "$SEAWEEDFS_NS" get pod "$pod" -o json 2>/dev/null |
    "$JQ" -r "$mount_query"
}

workload_scaled_to() {
  local got
  got="$(kc -n "$SEAWEEDFS_NS" get "$1" -o jsonpath='{.status.readyReplicas}' 2>/dev/null || true)"
  [[ "${got:-0}" -eq "$2" ]]
}

filer_reads_object() {
  local pod body
  pod="$(filer_pod)" || return 1
  if [[ -z "$pod" ]]; then
    return 1
  fi
  body="$(kc -n "$SEAWEEDFS_NS" exec "$pod" -c remote-storage-config -- \
    wget -q -O - "http://${FILER_SERVICE}${FILER_MOUNT_DIR}/$1" 2>/dev/null || true)"
  # Deliberately quiet on mismatch: this runs inside wait_for, and the timeout
  # path is what reports the failure.
  print_debug "filer returned '${body}' for ${FILER_MOUNT_DIR}/$1"
  [[ "$body" == "$2" ]]
}

tier2_filer_metadata_recovery() {
  section "Tier 2 (destructive): SeaweedFS filer metadata recovery"

  local workload pvc probe_key payload candidates candidate_count

  if ! workload="$(filer_workload)"; then
    check_fail "filer metadata drill: could not find the SeaweedFS filer workload in ${SEAWEEDFS_NS}"
    return 1
  fi
  if [[ -n "$FILER_METADATA_PVC" ]]; then
    pvc="$FILER_METADATA_PVC"
  else
    candidates="$(discover_filer_metadata_pvc || true)"
    candidate_count="$(grep -c . <<<"$candidates" || true)"
    if [[ "${candidate_count:-0}" -ne 1 ]]; then
      print_error "filer metadata drill: could not identify exactly one filer metadata PVC (candidates: $(tr '\n' ' ' <<<"$candidates")); pass --filer-metadata-pvc"
      check_fail "filer metadata drill: the metadata PVC is ambiguous"
      return 1
    fi
    pvc="$candidates"
  fi
  print_warning "this drill deletes PVC ${SEAWEEDFS_NS}/${pvc} and rebuilds the filer's metadata from the Drive remote"

  probe_key="${OBJECT_PREFIX}/${RUN_ID}/filer-drill.txt"
  payload="backup-stack-tests ${RUN_ID} filer metadata drill"
  if ! step "a Drive object is written through the data plane before the metadata is destroyed" \
    canary_run "$SEAWEEDFS_NS" "$SECRET_SEAWEEDFS" AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY \
    "$BUCKET_SEAWEEDFS" "$probe_key" "$payload" put "$ENDPOINT_DATA"; then
    return 1
  fi
  # The rebuild is only meaningful if the object is already durably in the Drive
  # remote, so prove it reads back through the *other* plane first.
  if ! step "the probe object is already durably in the Drive remote (readable through the backup plane)" \
    canary_run "$LONGHORN_NS" "$SECRET_LONGHORN" AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY \
    "$BUCKET_SEAWEEDFS" "$probe_key" "$payload" get "$ENDPOINT_BACKUP" \
    "VISIBILITY_SECONDS=${CROSS_PLANE_VISIBILITY_SECONDS}"; then
    return 1
  fi

  kc -n "$SEAWEEDFS_NS" scale "$workload" --replicas=0 >/dev/null
  if ! step "the filer workload ${workload} scaled to zero" \
    wait_for "the filer workload to scale down" "$(scaled "$BASE_WAIT")" "$SEAWEEDFS_NS" "$workload" \
    workload_scaled_to "$workload" 0; then
    kc -n "$SEAWEEDFS_NS" scale "$workload" --replicas=1 >/dev/null || true
    return 1
  fi

  if ! delete_claim_bounded "$SEAWEEDFS_NS" "$pvc"; then
    check_fail "filer metadata PVC ${SEAWEEDFS_NS}/${pvc} could not be deleted"
    kc -n "$SEAWEEDFS_NS" scale "$workload" --replicas=1 >/dev/null || true
    return 1
  fi
  step "filer metadata PVC ${SEAWEEDFS_NS}/${pvc} deleted" pvc_absent "$SEAWEEDFS_NS" "$pvc"

  kc -n "$SEAWEEDFS_NS" scale "$workload" --replicas=1 >/dev/null
  if ! step "the filer came back up and its sidecars re-established the mount" \
    wait_for "the filer to become ready again" "$(scaled "$CNPG_RECOVERY_WAIT")" "$SEAWEEDFS_NS" "$workload" \
    workload_scaled_to "$workload" 1; then
    return 1
  fi
  if ! step "the filer's ${FILER_MOUNT_DIR} mount is live again" check_filer_mount; then
    return 1
  fi
  step "an object that only exists in the Drive remote is readable through the rebuilt filer" \
    wait_for "the rebuilt filer to serve ${probe_key}" "$(scaled "$CNPG_RECOVERY_WAIT")" \
    "$SEAWEEDFS_NS" - filer_reads_object "$probe_key" "$payload"
}

#--- Tier 3 (destructive failure drills) ------------------------------------

data_plane_pod() {
  local selector
  selector="$(kc -n "$BRIDGE_NS" get deployment "$SERVICE_DATA" -o json 2>/dev/null |
    "$JQ" -r '.spec.selector.matchLabels | to_entries | map("\(.key)=\(.value)") | join(",")')" || return 1
  if [[ -z "$selector" ]]; then
    return 1
  fi
  kc -n "$BRIDGE_NS" get pods -l "$selector" -o json 2>/dev/null |
    "$JQ" -r '[ .items[] | select(.status.phase == "Running") | .metadata.name ] | first // ""'
}

backup_plane_pod() {
  local selector
  selector="$(kc -n "$BRIDGE_NS" get deployment "$SERVICE_BACKUP" -o json 2>/dev/null |
    "$JQ" -r '.spec.selector.matchLabels | to_entries | map("\(.key)=\(.value)") | join(",")')" || return 1
  if [[ -z "$selector" ]]; then
    return 1
  fi
  kc -n "$BRIDGE_NS" get pods -l "$selector" -o json 2>/dev/null |
    "$JQ" -r '[ .items[] | select(.status.phase == "Running") | .metadata.name ] | first // ""'
}

deployment_ready_replicas() {
  local got
  got="$(kc -n "$BRIDGE_NS" get deployment "$1" -o jsonpath='{.status.readyReplicas}' 2>/dev/null || true)"
  [[ "${got:-0}" -eq "$2" ]]
}

canary_logged() {
  kc -n "$1" logs "$2" 2>/dev/null | grep -qF "$3"
}

tier3() {
  if longhorn_only; then
    section "Tier 3: Longhorn backup-plane interruption drill"
  else
    section "Tier 3: failure drills"
  fi

  if [[ "$DESTRUCTIVE" != true ]]; then
    check_fail "tier3 needs --destructive: it deletes live bridge pods and scales the data plane to zero"
    return 1
  fi
  if ! create_namespace; then
    check_fail "could not create the test namespace ${NAMESPACE}"
    return 1
  fi
  if ! step "fixture namespace ${NAMESPACE} holds no fixture PVC from another run" \
    assert_no_foreign_fixtures "$NAMESPACE"; then
    return 1
  fi

  # Standalone: a --longhorn-only tier3 run never went through tier1's gate, and
  # the drill needs a job that groups the scratch volume or no backup would ever
  # start, so the gate is its own setup here.
  if longhorn_only; then
    if step "Longhorn has an enabled RecurringJob for backup group '${JOB_GROUP}'" ensure_recurring_job_for_group; then
      tier3_backup_plane_kill
    else
      check_skip "tier3 backup-plane interruption drill (it depends on the Longhorn gate above: no enabled RecurringJob groups '${JOB_GROUP}', so no backup can start)"
    fi
    return 0
  fi

  tier3_backup_plane_kill
  tier3_data_plane_kill
  tier3_data_plane_outage
  tier3_read_your_write
  return 0
}

tier3_backup_plane_kill() {
  local name="scratch-tier3"
  local handle before any_before pod

  if ! ensure_backed_up_pvc "$name"; then
    check_fail "tier3: ${NAMESPACE}/${name} could not be prepared and backed up"
    return 1
  fi
  if ! handle="$(pvc_volume_handle "$NAMESPACE" "$name")" || [[ -z "$handle" ]]; then
    check_fail "tier3: ${NAMESPACE}/${name} has no volume handle"
    return 1
  fi

  # A larger blob gives the upload enough duration for killing the plane
  # mid-backup to mean something; the marker files themselves are tiny.
  if ! run_pvc_pod "$NAMESPACE" "$name" "bigwriter-${name}" \
    "dd if=/dev/urandom of=/data/big.bin bs=1048576 count=16 2>/dev/null; echo BIG-WRITER-OK"; then
    check_fail "tier3: could not write the large blob that makes the backup take a while"
    return 1
  fi

  if ! before="$(longhorn_backup_count "$handle" "Completed")"; then
    check_fail "tier3: could not read the backup history of ${handle}"
    return 1
  fi
  if ! any_before="$(longhorn_backup_count "$handle" "any")"; then
    check_fail "tier3: could not read the backup history of ${handle}"
    return 1
  fi

  print_status "waiting for the RecurringJob to start backing up ${handle}, so the backup-plane pod can be killed mid-flight"
  if ! wait_for "a new backup of ${handle} to start" "$(scaled "$BACKUP_WAIT")" \
    "$LONGHORN_NS" "backups.longhorn.io" backup_count_at_least "$handle" "$((any_before + 1))" any; then
    check_fail "tier3: no new backup of ${handle} started, so the mid-backup kill could not be exercised"
    return 1
  fi

  pod="$(backup_plane_pod || true)"
  if [[ -z "$pod" ]]; then
    check_fail "tier3: could not find the backup-plane pod to kill"
    return 1
  fi
  print_warning "deleting backup-plane pod ${BRIDGE_NS}/${pod} while a backup of ${handle} is in flight"
  kc -n "$BRIDGE_NS" delete pod "$pod" --wait=false >/dev/null

  step "the Longhorn backup still completes after the backup plane lost its pod mid-upload" \
    wait_for "a new completed backup of ${handle}" "$(scaled "$BACKUP_WAIT")" \
    "$LONGHORN_NS" "backups.longhorn.io" completed_backups_at_least "$handle" "$((before + 1))"
  print_warning "an interrupted upload can leave a hidden .rclone_temp_* object in the bucket (see the rclone-bridge README's runbook notes)"
}

tier3_data_plane_kill() {
  local key="${OBJECT_PREFIX}/${RUN_ID}/stress"
  local payload="backup-stack-tests ${RUN_ID} stress"
  local pod victim

  if ! pod="$(canary_start "$SEAWEEDFS_NS" "$SECRET_SEAWEEDFS" AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY \
    "$BUCKET_SEAWEEDFS" "$key" "$payload" stress "$ENDPOINT_DATA" "STRESS_COUNT=25")"; then
    check_fail "tier3: could not start the stress canary"
    return 1
  fi

  if ! wait_for "the stress canary to write its first object" "$(scaled "$BASE_WAIT")" \
    "$SEAWEEDFS_NS" "$pod" canary_logged "$SEAWEEDFS_NS" "$pod" "WROTE"; then
    check_fail "tier3: the stress canary never wrote an object"
    kc -n "$SEAWEEDFS_NS" delete pod "$pod" --ignore-not-found --wait=false >/dev/null
    return 1
  fi

  victim="$(data_plane_pod || true)"
  if [[ -z "$victim" ]]; then
    check_fail "tier3: could not find a data-plane pod to kill"
    kc -n "$SEAWEEDFS_NS" delete pod "$pod" --ignore-not-found --wait=false >/dev/null
    return 1
  fi
  print_warning "deleting data-plane pod ${BRIDGE_NS}/${victim} while the stress canary is mid-write"
  kc -n "$BRIDGE_NS" delete pod "$victim" --wait=false >/dev/null

  step "the stress canary retried through the data-plane pod loss and wrote every object" \
    canary_wait "$SEAWEEDFS_NS" "$pod" "stress canary (${pod})" "$(scaled "$BACKUP_WAIT")"
}

tier3_data_plane_outage() {
  local key="${OBJECT_PREFIX}/${RUN_ID}/outage.txt"
  local payload="backup-stack-tests ${RUN_ID} outage"
  local replicas pod

  if ! replicas="$(kc -n "$BRIDGE_NS" get deployment "$SERVICE_DATA" -o jsonpath='{.spec.replicas}' 2>/dev/null)"; then
    check_fail "tier3: could not read the data plane's replica count"
    return 1
  fi
  if [[ -z "$replicas" ]]; then
    check_fail "tier3: the data plane deployment has no replica count"
    return 1
  fi

  print_warning "scaling the data plane to zero for up to ${OUTAGE_SECONDS}s"
  kc -n "$BRIDGE_NS" scale deployment "$SERVICE_DATA" --replicas=0 >/dev/null
  if ! step "the data plane scaled to zero" \
    wait_for "the data plane to scale down" "$(scaled "$BASE_WAIT")" "$BRIDGE_NS" "deployment/${SERVICE_DATA}" \
    deployment_ready_replicas "$SERVICE_DATA" 0; then
    kc -n "$BRIDGE_NS" scale deployment "$SERVICE_DATA" --replicas="$replicas" >/dev/null || true
    return 1
  fi

  if pod="$(canary_start "$SEAWEEDFS_NS" "$SECRET_SEAWEEDFS" AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY \
    "$BUCKET_SEAWEEDFS" "$key" "$payload" expect-failure "$ENDPOINT_DATA")"; then
    step "clients fail while the data plane is down" \
      canary_wait "$SEAWEEDFS_NS" "$pod" "outage canary (${pod})"
  else
    check_fail "tier3: could not start the outage canary"
  fi

  sleep "$OUTAGE_SECONDS"
  print_status "restoring the data plane to ${replicas} replica(s)"
  kc -n "$BRIDGE_NS" scale deployment "$SERVICE_DATA" --replicas="$replicas" >/dev/null
  if ! step "the data plane came back to ${replicas} ready replica(s)" \
    wait_for "the data plane to scale back up" "$(scaled "$BACKUP_WAIT")" "$BRIDGE_NS" "deployment/${SERVICE_DATA}" \
    deployment_ready_replicas "$SERVICE_DATA" "$replicas"; then
    return 1
  fi

  step "clients recover once the data plane is back" \
    canary_run "$SEAWEEDFS_NS" "$SECRET_SEAWEEDFS" AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY \
    "$BUCKET_SEAWEEDFS" "${key}.recovered" "$payload" cycle "$ENDPOINT_DATA"
}

tier3_read_your_write() {
  local key="${OBJECT_PREFIX}/${RUN_ID}/read-your-write"
  local payload="backup-stack-tests ${RUN_ID} read your write"
  local stalest pod

  if ! pod="$(canary_start "$SEAWEEDFS_NS" "$SECRET_SEAWEEDFS" AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY \
    "$BUCKET_SEAWEEDFS" "$key" "$payload" stale "$ENDPOINT_DATA" "STRESS_COUNT=15")"; then
    check_fail "tier3: could not start the read-your-write canary"
    return 1
  fi
  if ! step "the cross-replica read-your-write loop through the data-plane Service ran" \
    canary_wait "$SEAWEEDFS_NS" "$pod" "read-your-write canary (${pod})" "$(scaled "$BACKUP_WAIT")"; then
    return 1
  fi

  stalest="$(grep -o 'STALEST=[0-9]*' <<<"$PVC_POD_LOGS" | head -n 1)"
  stalest="${stalest#STALEST=}"
  if [[ -z "$stalest" ]]; then
    check_warn "the read-your-write loop produced no staleness figure"
    return 0
  fi
  if [[ "$stalest" -gt "$DIR_CACHE_BOUND" ]]; then
    check_warn "read-your-write staleness reached ${stalest}s, beyond the data plane's ${DIR_CACHE_BOUND}s dir-cache bound (informational only: the Service round-robins across replicas, each with its own cache)"
  else
    check_pass "read-your-write staleness stayed within the ${DIR_CACHE_BOUND}s dir-cache bound (worst observed ${stalest}s)"
  fi
  return 0
}

#--- CSI restore (tier-csi) --------------------------------------------------
#
# tier-csi verifies the CSI half of the restore path on one claim of its own: the
# environment's restore index object records that claim's Longhorn volume
# generation and its completed backup, and the reconciler prepared the
# pre-provisioned VolumeSnapshot/VolumeSnapshotContent pair that backup is restored
# from. The tier then restores: a second claim of this run's own is created with
# that exact snapshot as its data source, and it has to serve the marker bytes and
# blob digest this run wrote to the source claim before its backup, on a Longhorn
# volume of its own. It is the Longhorn consumer only, and it runs no legacy
# `spec.fromBackup` drill: no claim is deleted or re-created, and nothing here reads
# or writes a restore reference. A pass means an explicit-source restore of this
# run's data worked; it says nothing about admission, auto-restore or replacing a
# cluster, none of which read these objects yet.
#
# Nothing here deletes a wrapper. Objects the reconciler prepared stay for good (the
# pair is named after the claim and the backup, so it is reused rather than
# duplicated), and the cluster-scoped VolumeSnapshotContent of this run's own claim
# outlives the fixture namespace cleanup removes its VolumeSnapshot with.

# csi_tier - true when this invocation is the CSI restore tier, which is
# Longhorn-scoped by construction.
csi_tier() {
  [[ "$TIER" == "tier-csi" ]]
}

# auto_tier - true when this invocation is the automatic admission restore tier,
# which is Longhorn-scoped by construction too.
auto_tier() {
  [[ "$TIER" == "tier-auto" ]]
}

# longhorn_scope - true when this run must not touch another consumer: an explicit
# --longhorn-only, or a tier that only ever looks at Longhorn's own objects.
longhorn_scope() {
  longhorn_only || csi_tier || auto_tier
}

# pair_field DOCUMENT JQ-FILTER - one value out of a JSON document this script
# already read, empty when it holds none.
pair_field() {
  "$JQ" -r "$2" <<<"$1" 2>/dev/null || true
}

# claim_uid NAMESPACE PVC - the claim object's uid, which is the identity the index
# records for it.
claim_uid() {
  kc -n "$1" get pvc "$2" -o jsonpath='{.metadata.uid}' 2>/dev/null
}

# csi_config_key KEY - one key of the reconciler's configuration ConfigMap, or "".
csi_config_key() {
  # shellcheck disable=SC2016 # single-quoted on purpose: this is jq syntax, not shell
  kc -n "$MIURA_NS" get configmap "$CSI_CONFIGMAP" -o json 2>/dev/null |
    "$JQ" -r --arg key "$1" '.data[$key] // ""'
}

# load_csi_config - read this environment's CSI configuration into the CSI_
# variables. The ConfigMap is rendered by the rclone-bridge chart only when that
# chart's `restoreCSI.enabled` is true, so a missing object means this environment
# never opted in; the credential pair is not part of it.
load_csi_config() {
  local key
  local -a missing=()
  if ! kc -n "$MIURA_NS" get configmap "$CSI_CONFIGMAP" >/dev/null 2>&1; then
    print_error "ConfigMap ${MIURA_NS}/${CSI_CONFIGMAP} does not exist: this environment has not opted into CSI restore reconciliation (applications/rclone-bridge values restoreCSI.enabled), so it has no restore index and no prepared wrapper"
    return 1
  fi
  if [[ "$(csi_config_key RESTORE_CSI_ENABLED)" != "true" ]]; then
    print_error "ConfigMap ${MIURA_NS}/${CSI_CONFIGMAP} does not set RESTORE_CSI_ENABLED=true, so the function runs its legacy scanner alone and prepares nothing"
    return 1
  fi
  CSI_ENVIRONMENT="$(csi_config_key RESTORE_CSI_ENVIRONMENT)"
  CSI_SNAPSHOT_CLASS="$(csi_config_key RESTORE_CSI_SNAPSHOT_CLASS)"
  CSI_ENDPOINT="$(csi_config_key RESTORE_CSI_BACKUP_ENDPOINT)"
  CSI_BUCKET="$(csi_config_key RESTORE_CSI_BACKUP_BUCKET)"
  CSI_PREFIX="$(csi_config_key RESTORE_CSI_BACKUP_PREFIX)"
  for key in CSI_ENVIRONMENT CSI_SNAPSHOT_CLASS CSI_ENDPOINT CSI_BUCKET; do
    if [[ -z "${!key}" ]]; then
      missing+=("$key")
    fi
  done
  if [[ "${#missing[@]}" -gt 0 ]]; then
    print_error "ConfigMap ${MIURA_NS}/${CSI_CONFIGMAP} leaves ${missing[*]} unset, so the reconciler cannot address a restore index"
    return 1
  fi
  CSI_INDEX_KEY="restore-index-${CSI_ENVIRONMENT}.json"
  if [[ -n "$CSI_PREFIX" ]]; then
    CSI_INDEX_KEY="${CSI_PREFIX%/}/${CSI_INDEX_KEY}"
  fi
  return 0
}

# assert_csi_snapshot_class - the class the chart renders exists and is the
# Retain Longhorn class every prepared wrapper names.
assert_csi_snapshot_class() {
  local class driver policy
  if ! class="$(kc get volumesnapshotclass "$CSI_SNAPSHOT_CLASS" -o json 2>/dev/null)"; then
    print_error "VolumeSnapshotClass ${CSI_SNAPSHOT_CLASS} does not exist: the rclone-bridge chart renders it when restoreCSI.enabled is true, and every prepared wrapper names it"
    return 1
  fi
  driver="$(pair_field "$class" '.driver // ""')"
  policy="$(pair_field "$class" '.deletionPolicy // ""')"
  if [[ "$driver" != "$CSI_DRIVER" ]]; then
    print_error "VolumeSnapshotClass ${CSI_SNAPSHOT_CLASS} has driver '${driver}', not ${CSI_DRIVER}"
    return 1
  fi
  if [[ "$policy" != "$CSI_RETAIN_POLICY" ]]; then
    print_error "VolumeSnapshotClass ${CSI_SNAPSHOT_CLASS} has deletionPolicy '${policy}', not ${CSI_RETAIN_POLICY}: a wrapper under another policy is not a backup-retaining one"
    return 1
  fi
  return 0
}

# csi_index_canary - start the pod that reads the restore index object with the
# reconciler's own credential Secret, which lives in miura. Prints the pod name.
# The credentials reach the pod only as secretKeyRef variables; the endpoint is the
# ConfigMap's own non-secret value. The pod opts out of the mesh sidecar, because a
# canary has to run to completion.
csi_index_canary() {
  local pod="backup-stack-tests-index-${RANDOM}${RANDOM}"

  if ! kc apply -f - >/dev/null <<EOF; then
apiVersion: v1
kind: Pod
metadata:
  name: ${pod}
  namespace: ${MIURA_NS}
  labels:
    app.kubernetes.io/managed-by: backup-stack-tests
    ${RUN_ID_LABEL}: ${RUN_ID}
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
      image: ${CANARY_IMAGE}
      command:
        - /bin/sh
        - -c
        - $(yaml_str "$CANARY_SCRIPT")
      env:
        - name: MODE
          value: index
        - name: BUCKET
          value: $(yaml_str "$CSI_BUCKET")
        - name: KEY
          value: $(yaml_str "$CSI_INDEX_KEY")
        - name: PAYLOAD
          value: backup-stack-tests-index
        - name: AWS_ENDPOINTS
          value: $(yaml_str "$CSI_ENDPOINT")
        - name: TMPDIR
          value: /tmp
        - name: HOME
          value: /tmp
        - name: AWS_ACCESS_KEY_ID
          valueFrom:
            secretKeyRef:
              name: ${SECRET_RESTORE_CSI}
              key: ${CSI_ACCESS_KEY_ID}
        - name: AWS_SECRET_ACCESS_KEY
          valueFrom:
            secretKeyRef:
              name: ${SECRET_RESTORE_CSI}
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

# csi_delete_index_canary POD - remove one finished index-read pod, bounded and
# best effort: the read has already happened, and miura is not in this run's own
# pod cleanup scope.
csi_delete_index_canary() {
  kc -n "$MIURA_NS" delete pod "$1" --ignore-not-found --wait=false >/dev/null 2>&1 || true
}

# csi_index_document - read the environment's restore index object through the
# backup plane and print the document. Never writes the object, and sets
# CSI_INDEX_READ_ERROR to what went wrong so a poll can report the last attempt.
csi_index_document() {
  CSI_INDEX_READ_ERROR=""
  local pod document
  if ! pod="$(csi_index_canary)"; then
    CSI_INDEX_READ_ERROR="the canary pod that reads ${CSI_BUCKET}/${CSI_INDEX_KEY} could not be created"
    return 1
  fi
  if ! canary_wait "$MIURA_NS" "$pod" "reading ${CSI_BUCKET}/${CSI_INDEX_KEY} with the CSI credential Secret"; then
    CSI_INDEX_READ_ERROR="the canary pod ${MIURA_NS}/${pod} did not read ${CSI_BUCKET}/${CSI_INDEX_KEY}: the backup plane or the CSI credential Secret is unavailable"
    csi_delete_index_canary "$pod"
    return 1
  fi
  document="$(grep -m 1 '^INDEX-DOCUMENT ' <<<"$PVC_POD_LOGS" || true)"
  if [[ -z "$document" ]]; then
    if grep -qx 'INDEX-READ-FAILED' <<<"$PVC_POD_LOGS"; then
      CSI_INDEX_READ_ERROR="the backup plane refused to serve ${CSI_BUCKET}/${CSI_INDEX_KEY}: the object is absent or the object store is unavailable"
    else
      CSI_INDEX_READ_ERROR="the read of ${CSI_BUCKET}/${CSI_INDEX_KEY} produced no document"
    fi
    csi_delete_index_canary "$pod"
    return 1
  fi
  csi_delete_index_canary "$pod"
  printf '%s' "${document#INDEX-DOCUMENT }"
}

# csi_index_ready - one poll of the index: read it, and check it is this
# environment's document carrying this run's claim record at the observed volume
# generation with the observed completed backup. The reconciler rewrites the index
# on every tick, so a state a later tick can still correct is only ever a reason to
# keep polling: an absent record, a document the backup plane does not serve yet,
# and a structurally valid record of an earlier observation of the same claim (an
# older claim uid or volume generation, or the claim's earlier backups without the
# one this run completed). Nothing about a malformed, foreign, ambiguous or
# self-contradicting document corrects itself by waiting, so those are fatal and
# reported at once. A record that stays stale for the whole wait fails it, naming
# the difference; staleness is never a pass, because every check has to hold at once.
csi_index_ready() {
  CSI_REJECT_REASON=""
  CSI_REJECT_FATAL=false

  local document problem
  if ! document="$(csi_index_document)"; then
    CSI_REJECT_REASON="$CSI_INDEX_READ_ERROR"
    return 1
  fi
  if [[ -z "$document" ]]; then
    CSI_REJECT_REASON="the restore index object ${CSI_INDEX_KEY} is empty"
    CSI_REJECT_FATAL=true
    return 1
  fi

  # shellcheck disable=SC2016 # single-quoted on purpose: this is jq syntax, not shell
  local header_query='
      def want(what; got; expected):
        if got == expected then empty else "\(what) is \(got | tojson), want \(expected | tojson)" end;
      if type != "object" then "the document is not a JSON object"
      else
        [ want("the schema version"; (.version // null); ($version | tonumber)),
          want("the environment"; (.environment // null); $environment),
          (if (.claims | type) != "array" then "the document has no claims array" else empty end) ]
        | first // ""
      end'
  if ! problem="$("$JQ" -r --arg version "$CSI_INDEX_VERSION" --arg environment "$CSI_ENVIRONMENT" \
    "$header_query" <<<"$document" 2>/dev/null)"; then
    CSI_REJECT_REASON="the restore index object ${CSI_INDEX_KEY} is not parseable JSON"
    CSI_REJECT_FATAL=true
    return 1
  fi
  if [[ -n "$problem" ]]; then
    CSI_REJECT_REASON="the restore index object ${CSI_INDEX_KEY} is unusable: ${problem}"
    CSI_REJECT_FATAL=true
    return 1
  fi

  # shellcheck disable=SC2016 # single-quoted on purpose: this is jq syntax, not shell
  local record_query='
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
                 "fatal\tthe record names fields this test does not know: \(($record | keys) - known | join(", "))"
               else empty end),
              (if ($record.claimUID // null) == null then
                 "fatal\tthe record carries no claim uid"
               elif $record.claimUID != $uid then
                 "wait\tthe record claim uid is \($record.claimUID | tojson), want \($uid | tojson)"
               else empty end),
              (if ($record.sourceVolume // null) == null then
                 "fatal\tthe record carries no source volume"
               elif $record.sourceVolume != $volume then
                 "wait\tthe record source volume is \($record.sourceVolume | tojson), want \($volume | tojson)"
               else empty end),
              (if ($record.sourceVolumes | type) != "array" then
                 "fatal\tthe record has no source volumes list"
               elif ($record.sourceVolumes | index($record.sourceVolume)) == null then
                 "fatal\tthe record does not list its own source volume \($record.sourceVolume) among its generations"
               else empty end),
              (if ($record.backups | type) != "array" then
                 "fatal\tthe record has no backups list"
               elif ($matches | length) > 1 then
                 "fatal\tthe record holds backup \($backup) of volume \($volume) \($matches | length) times"
               elif ($matches | length) == 0 then
                 "wait\tthe record holds no backup \($backup) of volume \($volume)"
               elif seconds($matches[0].createdAt) != seconds($createdAt) then
                 "fatal\tthe record dates backup \($backup) at \($matches[0].createdAt), the Backup CR at \($createdAt)"
               else empty end)
            ] | first // ""
        end'
  if ! problem="$("$JQ" -r \
    --arg namespace "$NAMESPACE" --arg claim "$CSI_FIXTURE_PVC" --arg uid "$CSI_CLAIM_UID" \
    --arg volume "$CSI_VOLUME" --arg backup "$CSI_EXPECTED_BACKUP" \
    --arg createdAt "$CSI_EXPECTED_CREATED_AT" \
    "$record_query" <<<"$document" 2>/dev/null)"; then
    CSI_REJECT_REASON="the record of ${NAMESPACE}/${CSI_FIXTURE_PVC} in ${CSI_INDEX_KEY} could not be read"
    CSI_REJECT_FATAL=true
    return 1
  fi
  if [[ -z "$problem" ]]; then
    return 0
  fi
  # The first field classifies the problem: "wait" is a state the reconciler's next
  # tick can rewrite, anything else never corrects itself. Neither is a pass, since
  # an index that never reaches the expected record fails the wait below.
  local category
  IFS=$'\t' read -r category CSI_REJECT_REASON <<<"$problem"
  if [[ "$category" != "wait" ]]; then
    CSI_REJECT_FATAL=true
  fi
  return 1
}

# expected_csi_backup VOLUME - the completed Longhorn backup of VOLUME this run
# requires the index to record, as `<backupstore name>\t<createdAt>`: the newest by
# backupstore creation time. The name is the `backup-name` label, falling back to
# the CR's own name, which is the same resolution the reconciler does. Empty when
# no readable completed backup of the volume exists.
expected_csi_backup() {
  # shellcheck disable=SC2016 # single-quoted on purpose: this is jq syntax, not shell
  local query='
      [ .items[]
        | select(.status.state == "Completed")
        | select(.status.volumeName == $volume)
        | select(((.metadata.labels["backup-volume"] // "") == "") or .metadata.labels["backup-volume"] == $volume)
        | select((.status.backupCreatedAt // "") != "") ]
      | sort_by(.status.backupCreatedAt)
      | last
      | if . == null then ""
        else [ (if ((.metadata.labels["backup-name"] // "") == "") then .metadata.name
                else .metadata.labels["backup-name"] end),
               .status.backupCreatedAt ] | @tsv
        end'
  kc -n "$LONGHORN_NS" get backups.longhorn.io -o json 2>/dev/null |
    "$JQ" -r --arg volume "$1" "$query"
}

# wait_for_csi_index - poll the restore index until csi_index_ready holds, failing at
# once on a fatal state, and at the bounded timeout with the last attempt's own
# reason. A retryable state is only ever waited out for CSI_INDEX_WAIT: the tick that
# rewrites the record is the reconciler's, so an index that never converges fails here
# naming the state it stayed in.
wait_for_csi_index() {
  local timeout reason
  timeout="$(scaled "$CSI_INDEX_WAIT")"
  local deadline=$((SECONDS + timeout))
  while :; do
    if csi_index_ready; then
      return 0
    fi
    reason="$CSI_REJECT_REASON"
    if [[ "$CSI_REJECT_FATAL" == true ]]; then
      print_error "the restore index is present but unusable: ${reason}"
      return 1
    fi
    if [[ "$SECONDS" -ge "$deadline" ]]; then
      print_error "timed out after ${timeout}s waiting for ${CSI_BUCKET}/${CSI_INDEX_KEY} to record ${NAMESPACE}/${CSI_FIXTURE_PVC}: ${reason:-no reason recorded}"
      return 1
    fi
    sleep "$POLL_INTERVAL"
  done
}

# csi_managed_selector - the label selector naming one claim's one prepared backup.
csi_managed_selector() {
  printf '%s=true,%s=%s,%s=%s,%s=%s' \
    "$CSI_MANAGED_LABEL" "$CSI_ENVIRONMENT_LABEL" "$CSI_ENVIRONMENT" \
    "$CSI_CLAIM_LABEL" "$CSI_FIXTURE_PVC" "$CSI_BACKUP_LABEL" "$CSI_EXPECTED_BACKUP"
}

# csi_pair_read - read the managed wrapper of this run's claim and backup into
# CSI_SNAPSHOT_JSON and CSI_CONTENT_JSON. Sets CSI_PAIR_REASON and CSI_PAIR_FATAL
# (an ambiguous answer is never resolved by waiting) and returns non-zero unless
# exactly one VolumeSnapshot and one VolumeSnapshotContent carry the labels.
csi_pair_read() {
  CSI_PAIR_REASON=""
  CSI_PAIR_FATAL=false

  local selector snapshots contents count
  selector="$(csi_managed_selector)"
  if ! snapshots="$(kc -n "$NAMESPACE" get volumesnapshots -l "$selector" -o json 2>/dev/null)"; then
    CSI_PAIR_REASON="the managed VolumeSnapshot list in ${NAMESPACE} is unreadable"
    return 1
  fi
  if ! contents="$(kc get volumesnapshotcontents -l "$selector" -o json 2>/dev/null)"; then
    CSI_PAIR_REASON="the managed VolumeSnapshotContent list is unreadable"
    return 1
  fi
  count="$(pair_field "$snapshots" '(.items // []) | length')"
  if [[ -z "$count" ]]; then
    CSI_PAIR_REASON="the managed VolumeSnapshot list is not a readable object list"
    return 1
  fi
  if [[ "$count" -eq 0 ]]; then
    CSI_PAIR_REASON="no managed VolumeSnapshot carries the claim and backup labels yet"
    return 1
  fi
  if [[ "$count" -gt 1 ]]; then
    CSI_PAIR_FATAL=true
    CSI_PAIR_REASON="${count} managed VolumeSnapshots carry the claim and backup labels, so the pair is ambiguous"
    return 1
  fi
  count="$(pair_field "$contents" '(.items // []) | length')"
  if [[ -z "$count" ]]; then
    CSI_PAIR_REASON="the managed VolumeSnapshotContent list is not a readable object list"
    return 1
  fi
  if [[ "$count" -eq 0 ]]; then
    CSI_PAIR_REASON="no managed VolumeSnapshotContent carries the claim and backup labels yet"
    return 1
  fi
  if [[ "$count" -gt 1 ]]; then
    CSI_PAIR_FATAL=true
    CSI_PAIR_REASON="${count} managed VolumeSnapshotContents carry the claim and backup labels, so the pair is ambiguous"
    return 1
  fi
  CSI_SNAPSHOT_JSON="$(pair_field "$snapshots" '.items[0] | tojson')"
  CSI_CONTENT_JSON="$(pair_field "$contents" '.items[0] | tojson')"
  return 0
}

# csi_pair_facts - the identity, source and class the pair has to carry, as
# `what<TAB>got<TAB>expected` lines. Everything here is a fact the reconciler writes
# when it prepares a pair, so a difference means the wrapper is not this claim's.
csi_pair_facts() {
  local snapshot="$CSI_SNAPSHOT_JSON"
  local content="$CSI_CONTENT_JSON"
  local snapshot_name content_name
  snapshot_name="$(pair_field "$snapshot" '.metadata.name // ""')"
  content_name="$(pair_field "$content" '.metadata.name // ""')"

  printf '%s\t%s\t%s\n' \
    "the snapshot's namespace" "$(pair_field "$snapshot" '.metadata.namespace // ""')" "$NAMESPACE" \
    "the snapshot's managed label" "$(pair_field "$snapshot" ".metadata.labels[\"$CSI_MANAGED_LABEL\"] // \"\"")" "true" \
    "the snapshot's managed-by label" "$(pair_field "$snapshot" ".metadata.labels[\"app.kubernetes.io/managed-by\"] // \"\"")" "$CSI_MANAGED_BY" \
    "the snapshot's environment label" "$(pair_field "$snapshot" ".metadata.labels[\"$CSI_ENVIRONMENT_LABEL\"] // \"\"")" "$CSI_ENVIRONMENT" \
    "the snapshot's claim label" "$(pair_field "$snapshot" ".metadata.labels[\"$CSI_CLAIM_LABEL\"] // \"\"")" "$CSI_FIXTURE_PVC" \
    "the snapshot's backup label" "$(pair_field "$snapshot" ".metadata.labels[\"$CSI_BACKUP_LABEL\"] // \"\"")" "$CSI_EXPECTED_BACKUP" \
    "the snapshot's source-volume annotation" "$(pair_field "$snapshot" ".metadata.annotations[\"$CSI_SOURCE_VOLUME_ANNOTATION\"] // \"\"")" "$CSI_VOLUME" \
    "the snapshot's class" "$(pair_field "$snapshot" '.spec.volumeSnapshotClassName // ""')" "$CSI_SNAPSHOT_CLASS" \
    "the snapshot's source content" "$(pair_field "$snapshot" '.spec.source.volumeSnapshotContentName // ""')" "$content_name" \
    "the content's name" "$content_name" "${snapshot_name}-content" \
    "the content's managed label" "$(pair_field "$content" ".metadata.labels[\"$CSI_MANAGED_LABEL\"] // \"\"")" "true" \
    "the content's managed-by label" "$(pair_field "$content" ".metadata.labels[\"app.kubernetes.io/managed-by\"] // \"\"")" "$CSI_MANAGED_BY" \
    "the content's environment label" "$(pair_field "$content" ".metadata.labels[\"$CSI_ENVIRONMENT_LABEL\"] // \"\"")" "$CSI_ENVIRONMENT" \
    "the content's claim label" "$(pair_field "$content" ".metadata.labels[\"$CSI_CLAIM_LABEL\"] // \"\"")" "$CSI_FIXTURE_PVC" \
    "the content's backup label" "$(pair_field "$content" ".metadata.labels[\"$CSI_BACKUP_LABEL\"] // \"\"")" "$CSI_EXPECTED_BACKUP" \
    "the content's source-volume annotation" "$(pair_field "$content" ".metadata.annotations[\"$CSI_SOURCE_VOLUME_ANNOTATION\"] // \"\"")" "$CSI_VOLUME" \
    "the content's backup creation time" "$(pair_field "$content" ".metadata.annotations[\"restore-csi.miura.io/backup-created-at\"] // \"\"" | cut -c 1-19)" "$(cut -c 1-19 <<<"$CSI_EXPECTED_CREATED_AT")" \
    "the content's driver" "$(pair_field "$content" '.spec.driver // ""')" "$CSI_DRIVER" \
    "the content's deletion policy" "$(pair_field "$content" '.spec.deletionPolicy // ""')" "$CSI_RETAIN_POLICY" \
    "the content's class" "$(pair_field "$content" '.spec.volumeSnapshotClassName // ""')" "$CSI_SNAPSHOT_CLASS" \
    "the content's snapshot handle" "$(pair_field "$content" '.spec.source.snapshotHandle // ""')" "${CSI_HANDLE_SCHEME}${CSI_VOLUME}/${CSI_EXPECTED_BACKUP}" \
    "the content's snapshot reference namespace" "$(pair_field "$content" '.spec.volumeSnapshotRef.namespace // ""')" "$NAMESPACE" \
    "the content's snapshot reference name" "$(pair_field "$content" '.spec.volumeSnapshotRef.name // ""')" "$snapshot_name"
}

# csi_pair_mismatch - the first fact the pair contradicts, or "" when it carries
# every one of them.
csi_pair_mismatch() {
  local what got expected
  while IFS=$'\t' read -r what got expected; do
    if [[ "$got" != "$expected" ]]; then
      printf '%s is %q, want %q' "$what" "$got" "$expected"
      return 0
    fi
  done <<<"$(csi_pair_facts)"
  return 0
}

# csi_pair_unready - why the pair is not usable yet, or "" when the snapshot
# controller reports both objects ready and the snapshot bound to its content.
# Only these are allowed to resolve themselves by waiting: an empty or absent
# binding is "not decided yet", a binding to another content is a mismatch.
csi_pair_unready() {
  local bound content_ready snapshot_ready
  bound="$(pair_field "$CSI_SNAPSHOT_JSON" '.status.boundVolumeSnapshotContentName // ""')"
  content_ready="$(pair_field "$CSI_CONTENT_JSON" '(.status.readyToUse // false) | tostring')"
  snapshot_ready="$(pair_field "$CSI_SNAPSHOT_JSON" '(.status.readyToUse // false) | tostring')"
  if [[ "$content_ready" != "true" ]]; then
    printf 'the snapshot content is not readyToUse'
    return 0
  fi
  if [[ -z "$bound" ]]; then
    printf 'the snapshot is bound to no content yet'
    return 0
  fi
  if [[ "$snapshot_ready" != "true" ]]; then
    printf 'the snapshot is not readyToUse'
    return 0
  fi
  return 0
}

# wait_for_csi_pair - poll for the wrapper pair of the indexed backup until it is
# consistent and ready. A pair that contradicts its own identity is reported at
# once (nothing updates a wrapper, so waiting cannot fix it), and so is an
# ambiguous one.
wait_for_csi_pair() {
  local timeout reason
  timeout="$(scaled "$CSI_PAIR_WAIT")"
  local deadline=$((SECONDS + timeout))
  while :; do
    reason=""
    if csi_pair_read; then
      reason="$(csi_pair_mismatch)"
      if [[ -z "$reason" ]]; then
        reason="$(csi_pair_unready)"
        if [[ -z "$reason" ]]; then
          return 0
        fi
      else
        print_error "the managed wrapper pair for backup ${CSI_EXPECTED_BACKUP} is not this claim's: ${reason}"
        return 1
      fi
    elif [[ "$CSI_PAIR_FATAL" == true ]]; then
      print_error "$CSI_PAIR_REASON"
      return 1
    else
      reason="$CSI_PAIR_REASON"
    fi
    if [[ "$SECONDS" -ge "$deadline" ]]; then
      print_error "timed out after ${timeout}s waiting for a ready wrapper pair for backup ${CSI_EXPECTED_BACKUP}: ${reason:-no reason recorded}"
      return 1
    fi
    sleep "$POLL_INTERVAL"
  done
}

# csi_pair_refresh - re-read the pair after the wait, reporting what makes it
# unreadable instead of asserting against a stale copy.
csi_pair_refresh() {
  if csi_pair_read; then
    return 0
  fi
  print_error "${CSI_PAIR_REASON:-the managed wrapper pair could not be read}"
  return 1
}

# assert_csi_content_source - the content describes exactly the backup the index
# names, under Longhorn's driver and a Retain policy.
assert_csi_content_source() {
  local driver policy handle
  if ! csi_pair_refresh; then
    return 1
  fi
  driver="$(pair_field "$CSI_CONTENT_JSON" '.spec.driver // ""')"
  policy="$(pair_field "$CSI_CONTENT_JSON" '.spec.deletionPolicy // ""')"
  handle="$(pair_field "$CSI_CONTENT_JSON" '.spec.source.snapshotHandle // ""')"
  if [[ "$driver" != "$CSI_DRIVER" ]]; then
    print_error "the content's driver is '${driver}', not ${CSI_DRIVER}"
    return 1
  fi
  if [[ "$policy" != "$CSI_RETAIN_POLICY" ]]; then
    print_error "the content's deletionPolicy is '${policy}', not ${CSI_RETAIN_POLICY}: deleting the wrapper must never delete the backup"
    return 1
  fi
  if [[ "$handle" != "${CSI_HANDLE_SCHEME}${CSI_VOLUME}/${CSI_EXPECTED_BACKUP}" ]]; then
    print_error "the content's snapshot handle is '${handle}', not ${CSI_HANDLE_SCHEME}${CSI_VOLUME}/${CSI_EXPECTED_BACKUP}"
    return 1
  fi
  return 0
}

# assert_csi_pair_identity - both objects carry this environment's managed labels
# for this claim and backup, and the snapshot is bound to exactly that content.
assert_csi_pair_identity() {
  local bound content_name snapshot_name
  if ! csi_pair_refresh; then
    return 1
  fi
  snapshot_name="$(pair_field "$CSI_SNAPSHOT_JSON" '.metadata.name // ""')"
  content_name="$(pair_field "$CSI_CONTENT_JSON" '.metadata.name // ""')"
  bound="$(pair_field "$CSI_SNAPSHOT_JSON" '.status.boundVolumeSnapshotContentName // ""')"
  if [[ "$content_name" != "${snapshot_name}-content" ]]; then
    print_error "the content is named '${content_name}', not '${snapshot_name}-content'"
    return 1
  fi
  if [[ "$bound" != "$content_name" ]]; then
    print_error "the snapshot is bound to '${bound}', not to '${content_name}'"
    return 1
  fi
  local what got expected
  while IFS=$'\t' read -r what got expected; do
    case "$what" in
    *label* | *annotation* | *class* | *"source content"*)
      if [[ "$got" != "$expected" ]]; then
        print_error "${what} is '${got}', not '${expected}'"
        return 1
      fi
      ;;
    *) ;;
    esac
  done <<<"$(csi_pair_facts)"
  return 0
}

# csi_snapshot_name - the name of the managed VolumeSnapshot the verified pair is
# bound from, read out of the pair this tier just refreshed.
csi_snapshot_name() {
  pair_field "$CSI_SNAPSHOT_JSON" '.metadata.name // ""'
}

# csi_source_storage_class - the storage class the source claim was provisioned
# with: its own spec.storageClassName, or its PV's when the class was defaulted.
csi_source_storage_class() {
  local class pv
  class="$(kc -n "$NAMESPACE" get pvc "$CSI_FIXTURE_PVC" -o jsonpath='{.spec.storageClassName}' 2>/dev/null || true)"
  if [[ -n "$class" ]]; then
    printf '%s' "$class"
    return 0
  fi
  pv="$(kc -n "$NAMESPACE" get pvc "$CSI_FIXTURE_PVC" -o jsonpath='{.spec.volumeName}' 2>/dev/null || true)"
  if [[ -z "$pv" ]]; then
    return 1
  fi
  kc get pv "$pv" -o jsonpath='{.spec.storageClassName}' 2>/dev/null
}

# csi_restore_pvc_apply SNAPSHOT - create this run's restore claim in the source
# claim's own namespace and storage class, with SNAPSHOT as its data source. The
# claim is read back after the apply: what the API stored is what provisioning reads,
# so the data source is asserted on the object rather than on the manifest handed
# over. Nothing is deleted or re-created, and the source claim is only ever read.
csi_restore_pvc_apply() {
  local snapshot="$1"
  local class size kind group name

  # A claim this run did not create is never restored into, relabelled or deleted:
  # the fixture names are fixed, so an apply would otherwise adopt a --keep or
  # interrupted run's claim.
  if kc -n "$NAMESPACE" get pvc "$CSI_RESTORE_PVC" >/dev/null 2>&1; then
    print_error "PVC ${NAMESPACE}/${CSI_RESTORE_PVC} already exists: a claim this run did not create is never used as a restore target"
    return 1
  fi
  if ! class="$(csi_source_storage_class)" || [[ -z "$class" ]]; then
    print_error "PVC ${NAMESPACE}/${CSI_FIXTURE_PVC} carries no storage class, so a claim restored from its snapshot cannot be held to the driver that provisioned it"
    return 1
  fi
  size="$(kc -n "$NAMESPACE" get pvc "$CSI_FIXTURE_PVC" -o jsonpath='{.spec.resources.requests.storage}' 2>/dev/null || true)"
  if [[ -z "$size" ]]; then
    print_error "PVC ${NAMESPACE}/${CSI_FIXTURE_PVC} requests no storage size, so the restored claim has no compatible size to request"
    return 1
  fi

  if ! kc apply -f - >/dev/null <<EOF; then
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: ${CSI_RESTORE_PVC}
  namespace: ${NAMESPACE}
  labels:
    app.kubernetes.io/managed-by: backup-stack-tests
    ${RUN_ID_LABEL}: ${RUN_ID}
spec:
  accessModes:
    - ReadWriteOnce
  storageClassName: $(yaml_str "$class")
  dataSource:
    apiGroup: snapshot.storage.k8s.io
    kind: VolumeSnapshot
    name: $(yaml_str "$snapshot")
  resources:
    requests:
      storage: $(yaml_str "$size")
EOF
    print_error "the API server rejected the restore PVC ${NAMESPACE}/${CSI_RESTORE_PVC} for snapshot ${snapshot} (its error is above)"
    return 1
  fi

  kind="$(kc -n "$NAMESPACE" get pvc "$CSI_RESTORE_PVC" -o jsonpath='{.spec.dataSource.kind}' 2>/dev/null || true)"
  group="$(kc -n "$NAMESPACE" get pvc "$CSI_RESTORE_PVC" -o jsonpath='{.spec.dataSource.apiGroup}' 2>/dev/null || true)"
  name="$(kc -n "$NAMESPACE" get pvc "$CSI_RESTORE_PVC" -o jsonpath='{.spec.dataSource.name}' 2>/dev/null || true)"
  if [[ "$kind" != "VolumeSnapshot" || "$group" != "snapshot.storage.k8s.io" || "$name" != "$snapshot" ]]; then
    print_error "the restore PVC ${NAMESPACE}/${CSI_RESTORE_PVC} reads back data source ${group:-no group}/${kind:-no kind} ${name:-no name}, not snapshot.storage.k8s.io/VolumeSnapshot ${snapshot}"
    return 1
  fi
  return 0
}

# csi_restore_data_matches - read the restored claim and compare it with the marker
# bytes and blob digest this run wrote to the source claim before its backup. The
# read is also what provisions the volume: a WaitForFirstConsumer class binds the
# claim when a consumer attaches, so a provisioning failure surfaces as a failed pod
# plus the claim's own events, which are dumped here rather than waited out.
csi_restore_data_matches() {
  if verify_marker "$CSI_FIXTURE_PVC" "$CSI_RESTORE_PVC"; then
    return 0
  fi
  dump_diagnostics "$NAMESPACE" "pvc/${CSI_RESTORE_PVC}"
  return 1
}

# csi_assert_restored_volume - the restored claim carries a Longhorn volume of its
# own. A claim bound to the source's PV instead of provisioned from the snapshot
# reads back the source's volume handle, which is what this refuses.
csi_assert_restored_volume() {
  local pv handle source_pv
  if ! pvc_bound "$NAMESPACE" "$CSI_RESTORE_PVC"; then
    print_error "PVC ${NAMESPACE}/${CSI_RESTORE_PVC} is not bound, so nothing was provisioned from snapshot ${CSI_SNAPSHOT_NAME}"
    return 1
  fi
  if ! pvc_is_longhorn_backed "$NAMESPACE" "$CSI_RESTORE_PVC"; then
    return 1
  fi
  pv="$(kc -n "$NAMESPACE" get pvc "$CSI_RESTORE_PVC" -o jsonpath='{.spec.volumeName}' 2>/dev/null || true)"
  if [[ -z "$pv" ]]; then
    print_error "PVC ${NAMESPACE}/${CSI_RESTORE_PVC} is bound but names no PV, so its volume cannot be shown to be its own"
    return 1
  fi
  if ! handle="$(pvc_volume_handle "$NAMESPACE" "$CSI_RESTORE_PVC")" || [[ -z "$handle" ]]; then
    print_error "PV ${pv} of ${NAMESPACE}/${CSI_RESTORE_PVC} carries no CSI volume handle"
    return 1
  fi
  source_pv="$(kc -n "$NAMESPACE" get pvc "$CSI_FIXTURE_PVC" -o jsonpath='{.spec.volumeName}' 2>/dev/null || true)"
  if [[ "$handle" == "$CSI_VOLUME" || "$pv" == "$source_pv" ]]; then
    print_error "the restored claim ${NAMESPACE}/${CSI_RESTORE_PVC} is bound to PV ${pv} and volume ${handle}, which is the source claim's own volume: it was provisioned from ${CSI_VOLUME} rather than from snapshot ${CSI_SNAPSHOT_NAME}"
    return 1
  fi
  print_status "restored ${NAMESPACE}/${CSI_RESTORE_PVC} from snapshot ${CSI_SNAPSHOT_NAME} into the new volume ${handle}; the source volume ${CSI_VOLUME} is untouched"
  return 0
}

tier_csi() {
  section "Tier CSI: restore index, snapshot wrapper and explicit-source restore"

  if ! create_namespace; then
    check_fail "could not create the test namespace ${NAMESPACE}"
    return 1
  fi
  if ! step "fixture namespace ${NAMESPACE} holds no fixture PVC from another run" \
    assert_no_foreign_fixtures "$NAMESPACE"; then
    return 1
  fi

  if ! step "ConfigMap ${MIURA_NS}/${CSI_CONFIGMAP} carries this environment's CSI restore configuration" \
    load_csi_config; then
    check_fail "CSI preparation: without a usable restore-csi configuration there is neither an index nor a wrapper to verify"
    return 1
  fi
  step "VolumeSnapshotClass ${CSI_SNAPSHOT_CLASS} is the ${CSI_RETAIN_POLICY}-policy ${CSI_DRIVER} class every wrapper names" \
    assert_csi_snapshot_class
  step "Secret ${MIURA_NS}/${SECRET_RESTORE_CSI} carries the reconciler's backup-plane key pair" \
    assert_secret_keys "$MIURA_NS" "$SECRET_RESTORE_CSI" "$CSI_ACCESS_KEY_ID" "$CSI_SECRET_ACCESS_KEY"

  # Readiness of the process is not readiness of a snapshot: this only says the
  # function is deployed, which is why the index and the pair are verified below.
  step "restore-scanner Function is Ready in ${MIURA_NS} (deployment only: it says nothing about a prepared snapshot)" \
    assert_restore_scanner

  if ! step "Longhorn has an enabled RecurringJob for backup group '${JOB_GROUP}'" ensure_recurring_job_for_group; then
    check_fail "CSI preparation: no RecurringJob groups '${JOB_GROUP}', so this run's claim is never backed up and nothing can be verified from the index"
    return 1
  fi
  if ! step "scratch PVC ${NAMESPACE}/${CSI_FIXTURE_PVC} is Longhorn-backed, filled with marker data and backed up" \
    ensure_backed_up_pvc "$CSI_FIXTURE_PVC"; then
    return 1
  fi

  if ! CSI_VOLUME="$(pvc_volume_handle "$NAMESPACE" "$CSI_FIXTURE_PVC")" || [[ -z "$CSI_VOLUME" ]]; then
    check_fail "CSI preparation: ${NAMESPACE}/${CSI_FIXTURE_PVC} has no Longhorn volume handle"
    return 1
  fi
  if ! CSI_CLAIM_UID="$(claim_uid "$NAMESPACE" "$CSI_FIXTURE_PVC")" || [[ -z "$CSI_CLAIM_UID" ]]; then
    check_fail "CSI preparation: ${NAMESPACE}/${CSI_FIXTURE_PVC} carries no uid, so the index cannot be matched to it"
    return 1
  fi
  local expected
  if ! expected="$(expected_csi_backup "$CSI_VOLUME")" || [[ -z "$expected" ]]; then
    check_fail "CSI preparation: no completed Longhorn backup of ${CSI_VOLUME} records a readable creation time, so the index has nothing to be verified against"
    return 1
  fi
  IFS=$'\t' read -r CSI_EXPECTED_BACKUP CSI_EXPECTED_CREATED_AT <<<"$expected"

  # The index is what ties a wrapper to a backup, so a run that cannot verify it
  # stops here rather than polling for a pair no expectation can be held against.
  if ! step "the restore index ${CSI_BUCKET}/${CSI_INDEX_KEY} records ${NAMESPACE}/${CSI_FIXTURE_PVC} at volume ${CSI_VOLUME} with completed backup ${CSI_EXPECTED_BACKUP}" \
    wait_for_csi_index; then
    return 1
  fi
  if ! step "a managed VolumeSnapshot and VolumeSnapshotContent exist once for backup ${CSI_EXPECTED_BACKUP} and both report readyToUse" \
    wait_for_csi_pair; then
    check_fail "CSI restore: without a verified ready wrapper pair there is no snapshot to restore from"
    return 1
  fi
  if ! step "the content names ${CSI_HANDLE_SCHEME}${CSI_VOLUME}/${CSI_EXPECTED_BACKUP} under ${CSI_DRIVER} with deletionPolicy ${CSI_RETAIN_POLICY}" \
    assert_csi_content_source; then
    check_fail "CSI restore: a wrapper that does not name the indexed backup is no source to restore from"
    return 1
  fi
  if ! step "the snapshot is bound to exactly that content and the pair carries this environment's managed labels and class" \
    assert_csi_pair_identity; then
    check_fail "CSI restore: a wrapper that is not this claim's own prepared pair is no source to restore from"
    return 1
  fi

  # The restore runs only after the pair has positively been verified as this claim's
  # ready wrapper: an unverified snapshot is not a source to restore data from.
  if ! CSI_SNAPSHOT_NAME="$(csi_snapshot_name)" || [[ -z "$CSI_SNAPSHOT_NAME" ]]; then
    check_fail "CSI restore: the verified wrapper pair carries no VolumeSnapshot name, so there is no source to restore from"
    return 1
  fi
  if ! step "PVC ${NAMESPACE}/${CSI_RESTORE_PVC} is created with VolumeSnapshot ${CSI_SNAPSHOT_NAME} as its data source" \
    csi_restore_pvc_apply "$CSI_SNAPSHOT_NAME"; then
    check_fail "CSI restore: without a claim provisioned from the prepared snapshot there is no restored data to compare"
    return 1
  fi
  if ! step "mounting ${NAMESPACE}/${CSI_RESTORE_PVC} yields the marker bytes and blob digest this run wrote to ${CSI_FIXTURE_PVC} before its backup" \
    csi_restore_data_matches; then
    check_fail "CSI restore: the claim provisioned from snapshot ${CSI_SNAPSHOT_NAME} did not serve this run's data"
    return 1
  fi
  step "PVC ${NAMESPACE}/${CSI_RESTORE_PVC} is bound to a newly provisioned ${CSI_DRIVER} volume, not the source volume ${CSI_VOLUME}" \
    csi_assert_restored_volume

  print_status "the index entry, the wrapper pair and the backup behind it stay: nothing here deletes a wrapper, and ${NAMESPACE}/${CSI_RESTORE_PVC} is this run's own restored copy. Admission, auto-restore and cluster replacement stay untested"
  return 0
}

#--- Automatic admission restore (tier-auto) --------------------------------
#
# tier-auto verifies the admission half of the restore path on one claim of this run's
# own, and creates no data source by hand: the claim is backed up, deleted and
# re-created without a `spec.dataSource`, and the cluster's own `MutatingPolicy` is
# what has to bind it to the snapshot prepared for that backup. A pass therefore
# means an admitted object carries the expected CSI source, mounts a newly
# provisioned Longhorn volume and serves this run's marker bytes and blob digest.
#
# It is Longhorn-scoped by construction and runs no legacy `spec.fromBackup` drill:
# the only claim it deletes is its own fixture, it reads and writes no restore
# reference, and it never deletes a wrapper, a backup or the index object.

# auto_policy_installed - the policy that asks the decision Function exists on this
# cluster. Without it no claim create reaches the Function, so there is nothing to
# verify and a pass would be a lie.
auto_policy_installed() {
  if kc get mutatingpolicy "$AUTO_POLICY" >/dev/null 2>&1; then
    return 0
  fi
  print_error "MutatingPolicy ${AUTO_POLICY} does not exist: this cluster's admission never asks the restore decision Function (k8s-resources/kyverno-policies values pvc-auto-restore.enabled), so a claim re-created without a data source is provisioned empty and this tier has nothing to verify"
  return 1
}

# auto_decision_installed - the cluster-local decision Function is Ready and has the
# ServiceAccount the chart provisions for it.
auto_decision_installed() {
  if ! kc -n "$MIURA_NS" get functions.miura.io "$AUTO_FUNCTION" >/dev/null 2>&1; then
    print_error "Function ${MIURA_NS}/${AUTO_FUNCTION} does not exist (functions/restore-decision/miura.yaml, owned by the miura-funcrepo): nothing answers the policy's question, so every claim create it sees is refused"
    return 1
  fi
  if ! wait_for "Function ${MIURA_NS}/${AUTO_FUNCTION} Ready" "$(scaled "$BASE_WAIT")" \
    "$MIURA_NS" "function.miura.io/${AUTO_FUNCTION}" function_ready "$AUTO_FUNCTION"; then
    return 1
  fi
  if ! kc -n "$MIURA_NS" get serviceaccount "$AUTO_DECISION_SA" >/dev/null 2>&1; then
    print_error "ServiceAccount ${MIURA_NS}/${AUTO_DECISION_SA} is missing: the rclone-bridge chart provisions it (restoreCSI.enabled) with read-only access to storage classes and snapshot objects"
    return 1
  fi
  return 0
}

# auto_assert_no_optout - the fixture claim carries no opt-out, so the policy has to
# decide about it rather than skipping it.
auto_assert_no_optout() {
  local value
  # shellcheck disable=SC2016 # single-quoted on purpose: this is jq syntax, not shell
  value="$(kc -n "$NAMESPACE" get pvc "$AUTO_FIXTURE_PVC" -o json 2>/dev/null |
    "$JQ" -r --arg label "$AUTO_RESTORE_OPTOUT_LABEL" '.metadata.labels[$label] // ""')" || return 1
  if [[ -n "$value" ]]; then
    print_error "PVC ${NAMESPACE}/${AUTO_FIXTURE_PVC} carries ${AUTO_RESTORE_OPTOUT_LABEL}=${value}; the only value the policy reads as an opt-out is ${AUTO_RESTORE_OPTOUT_VALUE}, and the fixture that has to be restored carries no such label at all"
    return 1
  fi
  return 0
}

# auto_source_storage_class - the class the source claim was provisioned through:
# its own spec.storageClassName, or its PV's when the class was defaulted.
auto_source_storage_class() {
  local class pv
  class="$(kc -n "$NAMESPACE" get pvc "$AUTO_FIXTURE_PVC" -o jsonpath='{.spec.storageClassName}' 2>/dev/null || true)"
  if [[ -n "$class" ]]; then
    printf '%s' "$class"
    return 0
  fi
  pv="$(kc -n "$NAMESPACE" get pvc "$AUTO_FIXTURE_PVC" -o jsonpath='{.spec.volumeName}' 2>/dev/null || true)"
  if [[ -z "$pv" ]]; then
    return 1
  fi
  kc get pv "$pv" -o jsonpath='{.spec.storageClassName}' 2>/dev/null
}

# auto_recreate_pvc CLASS SIZE - re-create the fixture claim in the source claim's
# own class and size with NO data source. The source the admitted object ends up
# with is the policy's doing, which is the point: nothing here names a snapshot.
auto_recreate_pvc() {
  local class="$1"
  local size="$2"
  if kc -n "$NAMESPACE" get pvc "$AUTO_FIXTURE_PVC" >/dev/null 2>&1; then
    print_error "PVC ${NAMESPACE}/${AUTO_FIXTURE_PVC} still exists, so it cannot be re-created without a data source"
    return 1
  fi
  if ! kc apply -f - >/dev/null <<EOF; then
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: ${AUTO_FIXTURE_PVC}
  namespace: ${NAMESPACE}
  labels:
    app.kubernetes.io/managed-by: backup-stack-tests
    ${RUN_ID_LABEL}: ${RUN_ID}
spec:
  accessModes:
    - ReadWriteOnce
  storageClassName: $(yaml_str "$class")
  resources:
    requests:
      storage: $(yaml_str "$size")
EOF
    print_error "the API server rejected the re-created PVC ${NAMESPACE}/${AUTO_FIXTURE_PVC} (its refusal is above): with the policy enabled that refusal is the restore decision, and the decision Function's own log names why"
    return 1
  fi
  return 0
}

# auto_assert_admitted_source SNAPSHOT - the stored object carries exactly the CSI
# snapshot source the policy was expected to inject, plus at most the reference the
# API server mirrors from it: what the API stored is what provisioning reads, not the
# manifest this script handed over.
auto_assert_admitted_source() {
  local snapshot="$1"
  local document kind group name ref_state ref_kind ref_group ref_name ref_namespace
  if ! document="$(kc -n "$NAMESPACE" get pvc "$AUTO_FIXTURE_PVC" -o json 2>/dev/null)"; then
    print_error "PVC ${NAMESPACE}/${AUTO_FIXTURE_PVC} could not be read back, so the source admission stored on it is unknown and the snapshot it has to be bound to cannot be verified"
    return 1
  fi
  if ! "$JQ" -e '.spec | type == "object"' >/dev/null 2>&1 <<<"$document"; then
    print_error "the object read back for PVC ${NAMESPACE}/${AUTO_FIXTURE_PVC} is not a readable claim, so the source admission stored on it is unknown"
    return 1
  fi
  kind="$(pair_field "$document" '.spec.dataSource.kind // ""')"
  group="$(pair_field "$document" '.spec.dataSource.apiGroup // ""')"
  name="$(pair_field "$document" '.spec.dataSource.name // ""')"
  if [[ "$kind" != "VolumeSnapshot" || "$group" != "snapshot.storage.k8s.io" || "$name" != "$snapshot" ]]; then
    print_error "the admitted PVC ${NAMESPACE}/${AUTO_FIXTURE_PVC} reads back data source ${group:-no group}/${kind:-no kind} ${name:-no name}, not snapshot.storage.k8s.io/VolumeSnapshot ${snapshot}: admission did not bind it to the prepared snapshot"
    return 1
  fi
  # A non-empty dataSource is mirrored into dataSourceRef by the API server itself,
  # without a namespace, so an identical reference there is the expected read back.
  ref_state="$(pair_field "$document" 'if .spec.dataSourceRef == null then "absent" else "present" end')"
  if [[ "$ref_state" == "absent" ]]; then
    return 0
  fi
  ref_kind="$(pair_field "$document" '.spec.dataSourceRef.kind // ""')"
  ref_group="$(pair_field "$document" '.spec.dataSourceRef.apiGroup // ""')"
  ref_name="$(pair_field "$document" '.spec.dataSourceRef.name // ""')"
  ref_namespace="$(pair_field "$document" '.spec.dataSourceRef.namespace // ""')"
  if [[ -n "$ref_namespace" ]]; then
    print_error "the admitted PVC ${NAMESPACE}/${AUTO_FIXTURE_PVC} carries dataSourceRef ${ref_group:-no group}/${ref_kind:-no kind} ${ref_name:-no name} in namespace ${ref_namespace}: the API server only mirrors a reference without a namespace, so this one names a source outside this claim's own restore decision"
    return 1
  fi
  if [[ "$ref_group" != "$group" || "$ref_kind" != "$kind" || "$ref_name" != "$name" ]]; then
    print_error "the admitted PVC ${NAMESPACE}/${AUTO_FIXTURE_PVC} carries dataSourceRef ${ref_group:-no group}/${ref_kind:-no kind} ${ref_name:-no name}, which is not the ${group}/${kind} ${name} its dataSource names: the API server only mirrors an identical reference, so something else set it"
    return 1
  fi
  return 0
}

# auto_assert_restored_volume SOURCE-VOLUME SNAPSHOT - the re-created claim is bound
# to a Longhorn volume of its own, not to the volume its backup came from.
auto_assert_restored_volume() {
  local source_volume="$1"
  local snapshot="$2"
  local pv handle
  if ! pvc_bound "$NAMESPACE" "$AUTO_FIXTURE_PVC"; then
    print_error "PVC ${NAMESPACE}/${AUTO_FIXTURE_PVC} is not bound, so nothing was provisioned from snapshot ${snapshot}"
    return 1
  fi
  if ! pvc_is_longhorn_backed "$NAMESPACE" "$AUTO_FIXTURE_PVC"; then
    return 1
  fi
  pv="$(kc -n "$NAMESPACE" get pvc "$AUTO_FIXTURE_PVC" -o jsonpath='{.spec.volumeName}' 2>/dev/null || true)"
  if [[ -z "$pv" ]]; then
    print_error "PVC ${NAMESPACE}/${AUTO_FIXTURE_PVC} is bound but names no PV, so its volume cannot be shown to be its own"
    return 1
  fi
  if ! handle="$(pvc_volume_handle "$NAMESPACE" "$AUTO_FIXTURE_PVC")" || [[ -z "$handle" ]]; then
    print_error "PV ${pv} of ${NAMESPACE}/${AUTO_FIXTURE_PVC} carries no CSI volume handle"
    return 1
  fi
  if [[ "$handle" == "$source_volume" ]]; then
    print_error "the re-created claim ${NAMESPACE}/${AUTO_FIXTURE_PVC} is bound to the source volume ${source_volume}: it was not provisioned from snapshot ${snapshot}"
    return 1
  fi
  print_status "the re-created ${NAMESPACE}/${AUTO_FIXTURE_PVC} was admitted with snapshot ${snapshot} and provisioned into the new volume ${handle}"
  return 0
}

tier_auto() {
  section "Tier AUTO: automatic admission restore"

  # Every index and wrapper check below resolves against the claim this tier
  # re-creates, so the shared helpers work on it.
  CSI_FIXTURE_PVC="$AUTO_FIXTURE_PVC"

  if ! create_namespace; then
    check_fail "could not create the test namespace ${NAMESPACE}"
    return 1
  fi
  if ! step "fixture namespace ${NAMESPACE} holds no fixture PVC from another run" \
    assert_no_foreign_fixtures "$NAMESPACE"; then
    return 1
  fi

  if ! step "ConfigMap ${MIURA_NS}/${CSI_CONFIGMAP} carries this environment's CSI restore configuration" \
    load_csi_config; then
    check_fail "automatic restore: without an opted-in index there is no history for admission to restore from"
    return 1
  fi
  step "VolumeSnapshotClass ${CSI_SNAPSHOT_CLASS} is the ${CSI_RETAIN_POLICY}-policy ${CSI_DRIVER} class every wrapper names" \
    assert_csi_snapshot_class
  step "Secret ${MIURA_NS}/${SECRET_RESTORE_CSI} carries the reconciler's backup-plane key pair" \
    assert_secret_keys "$MIURA_NS" "$SECRET_RESTORE_CSI" "$CSI_ACCESS_KEY_ID" "$CSI_SECRET_ACCESS_KEY"
  step "restore-scanner Function is Ready in ${MIURA_NS} (it records the history the decision reads)" \
    assert_restore_scanner

  if ! step "MutatingPolicy ${AUTO_POLICY} exists, so a claim create reaches the decision Function before it is provisioned" \
    auto_policy_installed; then
    return 1
  fi
  if ! step "Function ${MIURA_NS}/${AUTO_FUNCTION} is Ready with the ServiceAccount the chart provisions for it" \
    auto_decision_installed; then
    check_fail "automatic restore: without the decision Function nothing answers the policy, so every claim create it sees is refused"
    return 1
  fi

  if ! step "Longhorn has an enabled RecurringJob for backup group '${JOB_GROUP}'" ensure_recurring_job_for_group; then
    check_fail "automatic restore: no RecurringJob groups '${JOB_GROUP}', so this run's claim is never backed up and there is no history to restore from"
    return 1
  fi
  if ! step "scratch PVC ${NAMESPACE}/${AUTO_FIXTURE_PVC} is Longhorn-backed, filled with marker data and backed up" \
    ensure_backed_up_pvc "$AUTO_FIXTURE_PVC"; then
    return 1
  fi

  if ! CSI_VOLUME="$(pvc_volume_handle "$NAMESPACE" "$AUTO_FIXTURE_PVC")" || [[ -z "$CSI_VOLUME" ]]; then
    check_fail "automatic restore: ${NAMESPACE}/${AUTO_FIXTURE_PVC} has no Longhorn volume handle"
    return 1
  fi
  if ! CSI_CLAIM_UID="$(claim_uid "$NAMESPACE" "$AUTO_FIXTURE_PVC")" || [[ -z "$CSI_CLAIM_UID" ]]; then
    check_fail "automatic restore: ${NAMESPACE}/${AUTO_FIXTURE_PVC} carries no uid, so the index cannot be matched to it"
    return 1
  fi
  local expected source_class source_size
  if ! expected="$(expected_csi_backup "$CSI_VOLUME")" || [[ -z "$expected" ]]; then
    check_fail "automatic restore: no completed Longhorn backup of ${CSI_VOLUME} records a readable creation time, so the index has nothing to be verified against"
    return 1
  fi
  IFS=$'\t' read -r CSI_EXPECTED_BACKUP CSI_EXPECTED_CREATED_AT <<<"$expected"
  if ! source_class="$(auto_source_storage_class)" || [[ -z "$source_class" ]]; then
    check_fail "automatic restore: ${NAMESPACE}/${AUTO_FIXTURE_PVC} carries no storage class, so the re-created claim cannot be held to the class that produced its backup"
    return 1
  fi
  source_size="$(kc -n "$NAMESPACE" get pvc "$AUTO_FIXTURE_PVC" -o jsonpath='{.spec.resources.requests.storage}' 2>/dev/null || true)"
  if [[ -z "$source_size" ]]; then
    check_fail "automatic restore: ${NAMESPACE}/${AUTO_FIXTURE_PVC} requests no storage size, so the re-created claim has no compatible size to request"
    return 1
  fi

  if ! step "the restore index ${CSI_BUCKET}/${CSI_INDEX_KEY} records ${NAMESPACE}/${CSI_FIXTURE_PVC} at volume ${CSI_VOLUME} with completed backup ${CSI_EXPECTED_BACKUP}" \
    wait_for_csi_index; then
    return 1
  fi
  if ! step "a managed VolumeSnapshot and VolumeSnapshotContent exist once for backup ${CSI_EXPECTED_BACKUP} and both report readyToUse" \
    wait_for_csi_pair; then
    check_fail "automatic restore: without a verified ready wrapper pair there is no snapshot admission could bind the claim to"
    return 1
  fi
  if ! CSI_SNAPSHOT_NAME="$(csi_snapshot_name)" || [[ -z "$CSI_SNAPSHOT_NAME" ]]; then
    check_fail "automatic restore: the verified wrapper pair carries no VolumeSnapshot name, so there is no source admission could name"
    return 1
  fi
  if ! step "the fixture claim carries no ${AUTO_RESTORE_OPTOUT_LABEL} opt-out" auto_assert_no_optout; then
    return 1
  fi

  # The drill proper: the same claim name comes back with no data source, and what
  # binds it to the snapshot is the cluster's admission, never this script.
  if ! step "PVC ${NAMESPACE}/${AUTO_FIXTURE_PVC} is deleted" delete_pvc "$AUTO_FIXTURE_PVC"; then
    check_fail "automatic restore: could not delete ${NAMESPACE}/${AUTO_FIXTURE_PVC}"
    return 1
  fi
  if ! step "PVC ${NAMESPACE}/${AUTO_FIXTURE_PVC} is re-created with no data source" \
    auto_recreate_pvc "$source_class" "$source_size"; then
    check_fail "automatic restore: the re-create did not complete, so admission did not bind it to snapshot ${CSI_SNAPSHOT_NAME}"
    return 1
  fi
  if ! step "the admitted object carries snapshot.storage.k8s.io/VolumeSnapshot ${CSI_SNAPSHOT_NAME} as its data source, and no reference other than the one Kubernetes mirrors from it" \
    auto_assert_admitted_source "$CSI_SNAPSHOT_NAME"; then
    check_fail "automatic restore: the claim was provisioned without the source the policy decides about, which is an empty volume where data exists"
    return 1
  fi
  if ! step "mounting ${NAMESPACE}/${AUTO_FIXTURE_PVC} yields the marker bytes and blob digest this run wrote before its backup" \
    verify_marker "$AUTO_FIXTURE_PVC"; then
    dump_diagnostics "$NAMESPACE" "pvc/${AUTO_FIXTURE_PVC}"
    check_fail "automatic restore: the claim admission provisioned from snapshot ${CSI_SNAPSHOT_NAME} did not serve this run's data"
    return 1
  fi
  step "the re-created PVC ${NAMESPACE}/${AUTO_FIXTURE_PVC} is bound to a newly provisioned ${CSI_DRIVER} volume, not the source volume ${CSI_VOLUME}" \
    auto_assert_restored_volume "$CSI_VOLUME" "$CSI_SNAPSHOT_NAME"

  print_status "automatic restore is verified on this cluster: the re-created claim was admitted with snapshot ${CSI_SNAPSHOT_NAME} and serves this run's data on a new volume. The index entry, the wrapper pair and the backup behind it stay; nothing here deletes a wrapper or a backup, and cluster replacement stays untested"
  return 0
}

#--- Cleanup ----------------------------------------------------------------

# purge_canary_objects - best-effort removal of everything this run wrote into
# the buckets it used, one prefix per bucket. Runs a canary per bucket because the
# credentials are per-consumer. A --longhorn-only run only ever wrote into
# Longhorn's bucket, so the CNPG and SeaweedFS buckets are then never touched.
purge_canary_objects() {
  local bucket secret ns access_key secret_key pod target
  local -a targets=(
    "${BUCKET_LONGHORN}:${SECRET_LONGHORN}:${LONGHORN_NS}:AWS_ACCESS_KEY_ID:AWS_SECRET_ACCESS_KEY"
  )
  if ! longhorn_scope; then
    targets+=(
      "${BUCKET_CNPG}:${SECRET_CNPG}:${POSTGRES_NS}:ACCESS_KEY_ID:ACCESS_SECRET_KEY"
      "${BUCKET_SEAWEEDFS}:${SECRET_SEAWEEDFS}:${SEAWEEDFS_NS}:AWS_ACCESS_KEY_ID:AWS_SECRET_ACCESS_KEY"
    )
  fi

  for target in "${targets[@]}"; do
    IFS=: read -r bucket secret ns access_key secret_key <<<"$target"
    if [[ -z "$bucket" ]]; then
      continue
    fi
    if ! kc -n "$ns" get secret "$secret" >/dev/null 2>&1; then
      continue
    fi
    # A short, fixed timeout: cleanup must not hang on a plane that this run
    # intentionally or accidentally left down. Anything still there is reported
    # for a human to remove.
    if pod="$(canary_start "$ns" "$secret" "$access_key" "$secret_key" \
      "$bucket" "$RUN_ID" "cleanup" purge "" 2>/dev/null)" &&
      canary_wait "$ns" "$pod" "purge canary (${pod})" "$(scaled 60)" >/dev/null 2>&1; then
      print_debug "purged test objects under ${bucket}/${RUN_ID}"
    else
      print_warning "could not purge test objects under ${bucket}/${OBJECT_PREFIX}/${RUN_ID}; remove them by hand if the plane was down"
    fi
  done
}

cleanup() {
  local rc=$?
  local ns foreign
  local -a pod_namespaces=("$LONGHORN_NS" "$NAMESPACE")
  trap - EXIT
  set +e

  if [[ "$KEEP" == true ]]; then
    print_warning "--keep: leaving test fixtures and objects in place"
    print_warning "  namespace ${NAMESPACE}, run id ${RUN_ID}"
    if ! longhorn_scope; then
      if [[ -n "$CNPG_BACKUP_NAME" ]]; then
        print_warning "  CNPG Backup ${POSTGRES_NS}/${CNPG_BACKUP_NAME} (deleting it later also removes the backup from the object store)"
        print_warning "  marker table backup_stack_tests in the ${CNPG_CLUSTER} 'postgres' database, plus its ${RUN_ID} row"
      fi
      print_warning "  CNPG recovery cluster ${POSTGRES_NS}/${CNPG_RECOVERY_CLUSTER} (if this run created it)"
    fi
    if [[ "$EPHEMERAL_JOB" == true ]]; then
      print_warning "  Longhorn RecurringJob ${LONGHORN_NS}/${EPHEMERAL_JOB_NAME} (the --ephemeral-recurring-job fixture, if this run created it)"
    fi
    if csi_tier; then
      print_warning "  the claims ${NAMESPACE}/${CSI_FIXTURE_PVC} and ${NAMESPACE}/${CSI_RESTORE_PVC} with the Longhorn volumes behind them"
      print_warning "  the wrapper pair prepared for ${NAMESPACE}/${CSI_FIXTURE_PVC} and the Longhorn backup it names: nothing here deletes a wrapper or a backup, and the index entry the reconciler wrote stays"
    fi
    if auto_tier; then
      print_warning "  the re-created claim ${NAMESPACE}/${AUTO_FIXTURE_PVC} with the Longhorn volume admission provisioned for it"
      print_warning "  the wrapper pair prepared for ${NAMESPACE}/${AUTO_FIXTURE_PVC} and the Longhorn backup it names: nothing here deletes a wrapper or a backup, and the index entry the reconciler wrote stays"
    fi
    if longhorn_scope; then
      print_warning "  test objects under ${OBJECT_PREFIX}/${RUN_ID}/ in ${BUCKET_LONGHORN}"
    else
      print_warning "  test objects under ${OBJECT_PREFIX}/${RUN_ID}/ in ${BUCKET_LONGHORN}, ${BUCKET_CNPG} and ${BUCKET_SEAWEEDFS}"
    fi
    print_warning "  the one-shot fixture pods are not kept: each is deleted as soon as its log is captured, because a pod that still references a claim keeps kubernetes.io/pvc-protection from letting that claim go"
    exit "$rc"
  fi

  print_status "cleaning up test fixtures"
  purge_canary_objects

  # A --longhorn-only run created none of the CNPG objects, so none of them is
  # read or removed here either. Neither did a tier-csi run.
  if ! longhorn_scope; then
    remove_cnpg_recovery_cluster
  fi
  # The --ephemeral-recurring-job fixture, if this run (or an earlier --keep one)
  # created it. Its name is never the chart's `longhorn-backup-<group>` shape, so
  # this can only ever delete this script's own job.
  kc -n "$LONGHORN_NS" delete recurringjobs.longhorn.io "$EPHEMERAL_JOB_NAME" \
    --ignore-not-found --wait=false >/dev/null 2>&1
  if ! longhorn_scope && [[ -n "$CNPG_BACKUP_NAME" ]]; then
    print_warning "deleting CNPG Backup ${POSTGRES_NS}/${CNPG_BACKUP_NAME} also removes that backup from the object store"
    print_warning "the marker table backup_stack_tests stays in the ${CNPG_CLUSTER} 'postgres' database (it holds the row the recovery drill verifies)"
    kc -n "$POSTGRES_NS" delete backup.postgresql.cnpg.io "$CNPG_BACKUP_NAME" \
      --ignore-not-found --wait=false >/dev/null 2>&1
  fi
  # Scoped by this run's own label, so a namespace that predates this run never
  # loses a claim this run did not create (a concurrent or --keep run's fixture).
  kc -n "$NAMESPACE" delete pvc -l "${RUN_ID_LABEL}=${RUN_ID}" \
    --ignore-not-found --wait=false >/dev/null 2>&1
  # The namespace goes only when nothing else lives in it. A claim another run
  # left behind keeps it, because deleting the namespace would delete that
  # fixture too - the one thing this script never does.
  foreign="$(foreign_fixture_claims "$NAMESPACE" 2>/dev/null || true)"
  if [[ -n "$foreign" ]]; then
    print_warning "namespace ${NAMESPACE} still holds fixture PVC(s) from another run (${foreign}), so it is left in place; this run's own fixture claims were removed"
  else
    kc delete namespace "$NAMESPACE" --ignore-not-found --wait=false >/dev/null 2>&1
  fi

  if ! longhorn_scope; then
    pod_namespaces=("$BRIDGE_NS" "$LONGHORN_NS" "$POSTGRES_NS" "$SEAWEEDFS_NS" "$NAMESPACE")
  fi
  for ns in "${pod_namespaces[@]}"; do
    kc -n "$ns" delete pods -l "${RUN_ID_LABEL}=${RUN_ID}" --ignore-not-found --wait=false >/dev/null 2>&1
  done

  print_status "cleanup requested (namespace and pod deletions finish asynchronously)"
  exit "$rc"
}

#--- Entry point ------------------------------------------------------------

require_tools() {
  local -a missing=()
  local tool context
  for tool in "$KUBECTL" "$JQ"; do
    if [[ ! -x "$tool" ]]; then
      missing+=("$tool")
    fi
  done
  if [[ "${#missing[@]}" -gt 0 ]]; then
    print_error "missing required tool(s): ${missing[*]} (kubectl and jq are flake runtime dependencies; run this through nix)"
    return 1
  fi
  if ! kc version --client >/dev/null 2>&1; then
    print_error "kubectl is not runnable: ${KUBECTL}"
    return 1
  fi
  if ! context="$(kc config current-context 2>/dev/null)"; then
    print_error "no usable kubeconfig: this script runs from a workstation with an admin context pointing at the cluster under test"
    return 1
  fi
  print_status "target cluster context: ${context}"
  return 0
}

validate_options() {
  if [[ ! "$TIMEOUT_MULTIPLIER" =~ ^[0-9]+$ ]] || [[ "$TIMEOUT_MULTIPLIER" -lt 1 ]]; then
    print_error "--timeout-multiplier must be a positive integer, got '${TIMEOUT_MULTIPLIER}'"
    return 1
  fi
  if [[ -z "$EPHEMERAL_JOB_CRON" ]]; then
    print_error "--ephemeral-job-cron must not be empty: it is the schedule of the --ephemeral-recurring-job fixture"
    return 1
  fi
  if [[ ! "$OUTAGE_SECONDS" =~ ^[0-9]+$ ]]; then
    print_error "--outage-seconds must be a whole number of seconds, got '${OUTAGE_SECONDS}'"
    return 1
  fi
  case "$TIER" in
  tier0 | tier1 | tier2 | tier3 | tier-csi | tier-auto | all) ;;
  *)
    print_error "unknown tier '${TIER}': expected tier0, tier1, tier2, tier3, tier-csi, tier-auto or all"
    return 1
    ;;
  esac
  if [[ "$TIER" == "tier3" && "$DESTRUCTIVE" != true ]]; then
    print_error "tier3 deletes live bridge pods and scales the data plane to zero, so it needs --destructive"
    return 1
  fi
  return 0
}

run_tier() {
  local before="${#FAILED[@]}"
  case "$1" in
  tier0) tier0 ;;
  tier1) tier1 ;;
  tier2) tier2 ;;
  tier3) tier3 ;;
  tier-csi) tier_csi ;;
  tier-auto) tier_auto ;;
  esac
  if [[ "${#FAILED[@]}" -gt "$before" ]]; then
    print_warning "$1 recorded failures; the later tiers build on it, so the run stops here"
    return 1
  fi
  return 0
}

main() {
  local tier
  local -a tiers=()

  if ! validate_options; then
    return 1
  fi
  if ! require_tools; then
    return 1
  fi

  trap cleanup EXIT

  print_status "backup stack tests: tier ${TIER}, run ${RUN_ID}, fixtures in ${NAMESPACE}"
  if longhorn_only; then
    print_status "longhorn-only mode: CNPG and SeaweedFS resources are never read, created or cleaned up"
  fi
  if csi_tier; then
    print_status "CSI restore mode: the restore index and the wrapper pair of this run's own claim are verified, then that snapshot is provisioned into a second claim whose data is compared with this run's source claim - no legacy restore drill, no other consumer, no deletion of a wrapper, and admission and cluster replacement stay untested"
  fi
  if auto_tier; then
    print_status "automatic admission restore mode: this run's own claim is backed up, deleted and re-created with no data source, and the cluster's MutatingPolicy has to bind it to the prepared snapshot - no data source is created by hand, no legacy restore drill runs, no other consumer is touched, no wrapper or backup is deleted, and cluster replacement is not tested"
  fi
  if [[ "$DESTRUCTIVE" != true ]]; then
    print_status "non-destructive mode: no live stack object is deleted or scaled"
  fi

  case "$TIER" in
  all)
    # Deliberately not including tier-csi or tier-auto: an environment that has not
    # opted into CSI reconciliation has no index and no wrapper, and one without the
    # admission policy admits nothing, so folding either into `all` would fail every
    # cluster that has not opted in.
    tiers=(tier0 tier1 tier2)
    if [[ "$DESTRUCTIVE" == true ]]; then
      tiers+=(tier3)
    else
      check_skip "tier3 (needs --destructive)"
    fi
    ;;
  *)
    tiers=("$TIER")
    ;;
  esac

  for tier in "${tiers[@]}"; do
    if ! run_tier "$tier"; then
      break
    fi
  done

  if ! summary; then
    return 1
  fi
  return 0
}

if ! main; then
  exit 1
fi
