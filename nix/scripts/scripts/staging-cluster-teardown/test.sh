#!/bin/bash
# Harness for staging-cluster-teardown, run as the flake check
# "staging-cluster-teardown-test" (see mkTest in nix/scripts/flake.nix).
#
# It runs the REAL built script ($SCRIPT_PACKAGE/bin/staging-cluster-teardown)
# against a kubectl stand-in and an ssh stand-in, so no cluster and no host is
# needed and nothing outside a throwaway directory is touched. The stand-ins
# model what the backup gate has to survive:
#
#   - the host's answer to the helper's read-only status query, which decides whether
#     the run has anything to do at all: a cluster that is gone, a stopped server with
#     either data directory still there, orphan processes beside a running server, a
#     helper that cannot answer, and a report this script cannot read;
#   - the host's own answer to the identity probe: the names it answers to and the
#     addresses it holds, one of which the context's API server has to be -- plus a
#     probe that fails outright and answers that carry no name or no address;
#   - a CronJob per RecurringJob, cloned with `kubectl create job --from=cronjob/`
#     the way Longhorn runs a job on demand: the stand-in answers the Job that clone
#     produces, which is the template's spec plus the API server's own defaulting, the
#     selector and pod-template labels it derives from the Job's name and uid, and the
#     controller owner reference to the CronJob kubectl stamps on it, and then the
#     backups that run would produce. A knob breaks the owner reference, the spec, or one
#     fact of the identity the server derives from the Job's own name and uid, so the
#     gate's refusal can be pinned on exactly that;
#   - a RecurringJob with no CronJob, and two CronJobs claiming one job;
#   - a Backup CR that completes, one that fails, one that reports another volume
#     or another job's RecurringJob label, and a second backup of the same volume
#     appearing while the run is in flight;
#   - a Job that fails, and a scheduled Job of the same CronJob running alongside;
#   - the Job this gate cloned carrying the same controller owner reference a
#     scheduled tick's Job carries, so the gate's own Job is only told apart by name;
#   - a restore index object that records the new backup, one that stays stale
#     for the whole wait, one that is torn on its first read and valid on the next,
#     one that stays unparseable until the deadline, one that parses but is not an
#     index, one whose read fails outright, and one for another environment;
#   - the prepared VolumeSnapshot/VolumeSnapshotContent pair: consistent and
#     ready, ambiguous, naming another backup, and never ready;
#   - the pvc-restore-audit ledger on the host: carrying the witnessed
#     association, absent, blocked by a finding, and recording another volume;
#   - the --skip-backup path, which keeps the status and identity checks, never
#     clones a Job and never reads an index, a pair or a ledger, and still refuses a
#     cluster it could not identify. Every valued spelling of that flag (=false,
#     =true, an empty value) is refused before the host is contacted at all.
#
# Every case asserts the same invariant: unless the gate proved every selected
# backup, the run was given --skip-backup and still identified the cluster, or the host
# reported the cluster already gone, the ssh stand-in never saw a `stop` or a
# `teardown`.
#
# Nothing here needs a cluster, network, Nix, Git, agent-validate or a project
# formatter or linter. Assertion helpers always return 0 and only count
# failures, so one broken expectation cannot hide the rest.

: "${EXE_jq:=}" # runtime-dependency placeholder, substituted at build time

failures=0
checks=0
FAILED_CHECKS=()
FAILED_CASES=()

pass() {
  checks=$((checks + 1))
  printf 'ok   %s\n' "$1"
}

fail_case() {
  checks=$((checks + 1))
  failures=$((failures + 1))
  FAILED_CHECKS+=("$1")
  if [[ -n "${CASE:-}" && " ${FAILED_CASES[*]-} " != *" ${CASE} "* ]]; then
    FAILED_CASES+=("$CASE")
  fi
  printf 'FAIL %s\n' "$1"
}

if [[ -z "${SCRIPT_PACKAGE:-}" ]]; then
  printf '%s\n' 'staging-cluster-teardown: SCRIPT_PACKAGE is empty; this harness needs the built script' >&2
  exit 1
fi

SCRIPT="${SCRIPT_PACKAGE}/bin/staging-cluster-teardown"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

BIN="$WORK/bin"
mkdir -p "$BIN"
export PATH="$BIN:$PATH"

# --- the kubectl stand-in --------------------------------------------------

cat >"$BIN/kubectl" <<'STUB_BODY'
#!/bin/bash
# A kubectl stand-in for the harness. STUB_CASE names the directory holding the
# fixture state: kubeconfig.json, nodes.json, pvcs.json, pvs.json, volumes.json,
# jobs.json, csi-config.json, deployment.json, and the knob files backup-outcome,
# index-mode, index-environment, index-version, pair-mode and audit-mode.
set -uo pipefail
# jq is a flake runtime dependency: the placeholder is rewritten at build time.
readonly JQ="${EXE_jq}"
CASE="${STUB_CASE:?}"
# The CronJob the foreign-job knob pretends a scheduled tick came from.
FOREIGN_CRONJOB_UID="uid-cronjob-frequent"

ns=""
selector=""
output=""
from_arg=""
positionals=()
while [[ $# -gt 0 ]]; do
  case "$1" in
  -n | --namespace) ns="${2:-}"; shift 2 ;;
  -l | --selector) selector="${2:-}"; shift 2 ;;
  -o | --output) output="${2:-}"; shift 2 ;;
  --from=*) from_arg="${1#--from=}"; shift ;;
  -f | --filename) shift 2 ;;
  --context | --request-timeout) shift 2 ;;
  -*) shift ;;
  *) positionals+=("$1"); shift ;;
  esac
done
printf 'call ns=%s from=%s args=%s\n' "$ns" "$from_arg" "${positionals[*]}" >>"$CASE/kubectl.log"

verb="${positionals[0]:-}"
resource="${positionals[1]:-}"
name="${positionals[2]:-}"

# knob FILE DEFAULT - one fixture knob, defaulted.
fixture_knob() {
  if [[ -f "$CASE/$1" ]]; then
    cat "$CASE/$1"
  else
    printf '%s' "$2"
  fi
}

pvc_field() {
  "$JQ" -r --arg n "$1" --arg f "$2" '(.items // [])[] | select(.metadata.name == $n) | getpath($f | split("."))' \
    "$CASE/pvcs.json" 2>/dev/null
}

pv_field() {
  "$JQ" -r --arg n "$1" --arg f "$2" '(.items // [])[] | select(.metadata.name == $n) | getpath($f | split("."))' \
    "$CASE/pvs.json" 2>/dev/null
}

volume_field() {
  "$JQ" -r --arg n "$1" --arg f "$2" '(.items // [])[] | select(.metadata.name == $n) | getpath($f | split("."))' \
    "$CASE/volumes.json" 2>/dev/null
}

# job_volumes JOB - the Longhorn volumes RecurringJob JOB selects: those carrying
# one of the job's group labels, or the job's own per-job label, all `enabled`.
job_volumes() {
  "$JQ" -r --slurpfile jobs "$CASE/jobs.json" --arg job "$1" '
    (($jobs[0].items // [])[] | select(.metadata.name == $job) | .spec.groups // []) as $groups
    | ($groups | map("recurring-job-group.longhorn.io/" + .)) as $group_keys
    | ("recurring-job.longhorn.io/" + $job) as $job_key
    | (.items // [])[]
    | (.metadata.labels // {}) as $labels
    | select([ $group_keys[] | select(($labels[.] // "") == "enabled") ] | length > 0
             or ($labels[$job_key] // "") == "enabled")
    | .metadata.name' "$CASE/volumes.json"
}

# record_backup VOLUME JOB STORE - one Backup CR the run produced, with the status
# and labels the knobs ask for. Longhorn writes the RecurringJob label itself, so
# no case here has the script supply it.
record_backup() {
  local volume="$1" job="$2" name="$3" outcome state=Completed label_job=$job status_volume=$volume
  local error="" created claim_namespace claim_name
  outcome="$(fixture_knob backup-outcome complete)"
  created="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  case "$outcome" in
  error) state=Error; error="the backup plane rejected the upload" ;;
  stuck | overlap) state=InProgress ;;
  no-job) label_job="" ;;
  wrong-job) label_job="longhorn-backup-elsewhere" ;;
  wrong-volume) status_volume="some-other-volume" ;;
  esac

  claim_namespace="$("$JQ" -r --slurpfile pvs "$CASE/pvs.json" --arg volume "$volume" '
    (.items // [])[] | . as $claim
    | ([ ($pvs[0].items // [])[] | select(.metadata.name == $claim.spec.volumeName)
         | .spec.csi.volumeHandle ][0]) as $handle
    | select($handle == $volume) | $claim.metadata.namespace' "$CASE/pvcs.json" | head -n 1)"
  claim_name="$("$JQ" -r --slurpfile pvs "$CASE/pvs.json" --arg volume "$volume" '
    (.items // [])[] | . as $claim
    | ([ ($pvs[0].items // [])[] | select(.metadata.name == $claim.spec.volumeName)
         | .spec.csi.volumeHandle ][0]) as $handle
    | select($handle == $volume) | $claim.metadata.name' "$CASE/pvcs.json" | head -n 1)"

  "$JQ" -c \
    --arg name "$name" --arg volume "$volume" --arg status_volume "$status_volume" \
    --arg snapshot "snapshot-${name}" --arg job "$label_job" --arg state "$state" \
    --arg created "$created" --arg error "$error" '
    . + [ { metadata: { name: $name, creationTimestamp: $created,
                        labels: { "backup-volume": $volume, "backup-name": $name } },
            status: { state: $state, volumeName: $status_volume,
                      snapshotName: $snapshot,
                      backupCreatedAt: (if $state == "Completed" then $created else "" end),
                      error: $error,
                      labels: (if $job == "" then {} else { RecurringJob: $job } end) } } ]' \
    "$CASE/backups.json" >"$CASE/backups.json.next" &&
    mv "$CASE/backups.json.next" "$CASE/backups.json"

  if [[ "$state" == "Completed" ]]; then
    prepare_pair "$name" "$volume" "$name" "$claim_namespace" "$claim_name"
    prepare_ledger "$name" "snapshot-${name}" "$volume" "$label_job"
  fi
}

# make_owner_references CRONJOB MODE - the owner references the API hands back on the
# Job. `kubectl create job --from=cronjob/<name>` gives the clone one controller
# reference to that CronJob: batch/v1, its name and uid, blockOwnerDeletion. MODE breaks
# exactly one of those facts, so a refusal can be pinned on it.
make_owner_references() {
  local cronjob="$1" mode="$2" cronjob_uid
  cronjob_uid="$("$JQ" -r --arg n "$cronjob" \
    '(.items // [])[] | select(.metadata.name == $n) | .metadata.uid // ""' "$CASE/cronjobs.json")"
  "$JQ" -c -n --arg cronjob "$cronjob" --arg uid "$cronjob_uid" --arg mode "$mode" '
    def clone:
      { apiVersion: "batch/v1", kind: "CronJob", name: $cronjob, uid: $uid,
        controller: true, blockOwnerDeletion: true };
    if $mode == "absent" then []
    elif $mode == "foreign-name" then [ clone + { name: "recurring-job-somewhere-else" } ]
    elif $mode == "foreign-uid" then [ clone + { uid: "uid-cronjob-somewhere-else" } ]
    elif $mode == "old-api" then [ clone + { apiVersion: "batch/v1beta1" } ]
    elif $mode == "replica-set" then
      [ clone + { apiVersion: "apps/v1", kind: "ReplicaSet", name: "scheduled-tick-rs" } ]
    elif $mode == "not-controller" then [ clone + { controller: false } ]
    elif $mode == "ambiguous" then
      [ clone, { apiVersion: "longhorn.io/v1beta2", kind: "RecurringJob",
                 name: "longhorn-backup-frequent", uid: "uid-job-frequent" } ]
    else [ clone ] end'
}

# begin_job NAME CRONJOB - the Job that clone creates, as the API server hands it back:
# the template's own spec plus the server's defaults, the selector and pod-template
# labels it derives from the Job's own name and uid (which no job template carries), and
# the controller owner reference to the CronJob. Then the backups the run it starts
# produces for every volume that CronJob's RecurringJob selects. The job-template-drift
# and job-identity knobs break one fact each, so a refusal can be pinned on it.
begin_job() {
  local name="$1" cronjob="$2" job spec outcome volume created uid owners conditions
  job="$("$JQ" -r --arg n "$cronjob" '
    (.items // [])[] | select(.metadata.name == $n)
    | ([ (.metadata.ownerReferences // [])[] | select(.kind == "RecurringJob") ][0].name // "")' \
    "$CASE/cronjobs.json")"
  uid="uid-${name}"
  created="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  outcome="$(fixture_knob job-outcome complete)"
  owners="$(make_owner_references "$cronjob" "$(fixture_knob job-owner controller)")"
  spec="$("$JQ" -c --arg n "$cronjob" --arg drift "$(fixture_knob job-template-drift none)" \
    --arg identity "$(fixture_knob job-identity default)" \
    --arg name "$name" --arg uid "$uid" '
    def pull_policy($image):
      ($image | split("/") | last | tostring) as $tail
      | if ($tail | test(":")) and (($tail | split(":") | last) != "latest") then "IfNotPresent"
        else "Always" end;
    # The defaults the API server fills into a Job and its pod template, then the identity
    # it derives from that Job. The observed live shape is a selector naming only the
    # batch.kubernetes.io/controller-uid label, and pod-template labels carrying both the
    # batch.kubernetes.io/ and the legacy spellings of controller-uid and job-name.
    # IDENTITY breaks exactly one of those facts, or substitutes the older server spelling
    # of the same identity, which a Job of that vintage carries as validly as this one.
    def server_defaults($name; $uid; $identity):
      .completions //= 1
      | .parallelism //= 1
      | .backoffLimit //= 6
      | .suspend //= false
      | .completionMode //= "NonIndexed"
      | .podReplacementPolicy //= "TerminatingOrFailed"
      | .manualSelector //= false
      | .selector = (if $identity == "selector-other-uid" then
                       { matchLabels: { "batch.kubernetes.io/controller-uid": ($uid + "-elsewhere") } }
                     elif $identity == "selector-extra-label" then
                       { matchLabels: { "batch.kubernetes.io/controller-uid": $uid,
                                        "app.kubernetes.io/name": "longhorn-manager" } }
                     elif $identity == "selector-expressions" then
                       { matchLabels: { "batch.kubernetes.io/controller-uid": $uid },
                         matchExpressions: [ { key: "recurring-job.longhorn.io", operator: "In",
                                               values: [ "longhorn-backup-frequent" ] } ] }
                     elif $identity == "legacy" then
                       { matchLabels: { "controller-uid": $uid } }
                     else
                       { matchLabels: { "batch.kubernetes.io/controller-uid": $uid } }
                     end)
      | .template.metadata.labels = ((.template.metadata.labels // {})
          + (if $identity == "legacy" then
               { "controller-uid": $uid, "job-name": $name }
             elif $identity == "label-other-uid" then
               { "batch.kubernetes.io/controller-uid": ($uid + "-elsewhere"),
                 "controller-uid": ($uid + "-elsewhere"),
                 "batch.kubernetes.io/job-name": $name, "job-name": $name }
             elif $identity == "label-other-name" then
               { "batch.kubernetes.io/controller-uid": $uid, "controller-uid": $uid,
                 "batch.kubernetes.io/job-name": ($name + "-elsewhere"),
                 "job-name": ($name + "-elsewhere") }
             else
               { "batch.kubernetes.io/controller-uid": $uid, "controller-uid": $uid,
                 "batch.kubernetes.io/job-name": $name, "job-name": $name }
             end))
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
    (.items // [])[] | select(.metadata.name == $n) | .spec.jobTemplate.spec
    | if $drift == "pod" then
        .template.spec.containers |= map(.image = "longhornio/longhorn-manager:v9.9.9")
      else . end
    | server_defaults($name; $uid; $identity)
    | if $drift == "spec" then . + { backoffLimit: 9 }
      elif $drift == "suspend" then . + { suspend: true }
      elif $drift == "manual-selector" then . + { manualSelector: true }
      elif $drift == "unknown-field" then . + { activeDeadlineSeconds: 60 }
      else . end' "$CASE/cronjobs.json")"
  if [[ "$outcome" == "failed" ]]; then
    conditions='[ { "type": "Failed", "status": "True", "reason": "BackoffLimitExceeded",
                    "message": "Job has reached the specified backoff limit" } ]'
  else
    conditions='[ { "type": "Complete", "status": "True" } ]'
  fi
  "$JQ" -c -n --arg name "$name" --argjson spec "$spec" --argjson owners "$owners" \
    --arg created "$created" --argjson conditions "$conditions" '
    { metadata: { name: $name, namespace: "longhorn-system", uid: ("uid-" + $name),
                  creationTimestamp: $created, labels: {},
                  annotations: { "cronjob.kubernetes.io/instantiate": "manual" },
                  ownerReferences: $owners },
      spec: $spec,
      status: { conditions: $conditions } }' >"$CASE/created-job.json"
  if [[ "$outcome" == "failed" ]]; then
    return 0
  fi
  while IFS= read -r volume; do
    if [[ -z "$volume" ]]; then
      continue
    fi
    record_backup "$volume" "$job" "backup-${volume}-$(date -u +%s)-$RANDOM"
    if [[ "$(fixture_knob backup-outcome complete)" == "overlap" ]]; then
      # A cron tick backing up the same volume while this run is in flight: two new
      # backups of one volume cannot be told apart afterwards.
      record_backup "$volume" "$job" "scheduled-${volume}-$RANDOM"
    fi
  done < <(job_volumes "$job")
  return 0
}

# prepare_pair BACKUP VOLUME STORE NAMESPACE CLAIM - the wrapper pair the
# reconciler would prepare for this backup, shaped by the pair-mode knob.
prepare_pair() {
  local backup="$1" volume="$2" store="$3" claim_namespace="$4" claim_name="$5" mode base
  mode="$(fixture_knob pair-mode match)"
  if [[ "$mode" == "missing" ]]; then
    printf '{"items":[]}\n' >"$CASE/pairs.json"
    return 0
  fi
  local handle="bak://${volume}/${store}" ready=true copies=1
  case "$mode" in
  mismatch) handle="bak://${volume}/backup-somewhere-else" ;;
  not-ready) ready=false ;;
  ambiguous) copies=2 ;;
  esac
  base="prepared-${store}"

  local pair
  pair="$("$JQ" -c -n \
    --arg base "$base" --arg volume "$volume" --arg store "$store" --arg handle "$handle" \
    --arg namespace "$claim_namespace" --arg claim "$claim_name" \
    --argjson ready "$ready" --argjson copies "$copies" '
    [ range(0; $copies) as $n
      | ("prepared-" + $store + (if $n == 0 then "" else "-copy" end)) as $name
      | { kind: "VolumeSnapshot",
          metadata: { name: $name, namespace: $namespace, labels: {
            "restore-csi.miura.io/managed": "true",
            "restore-csi.miura.io/environment": "staging-cluster",
            "restore-csi.miura.io/claim": $claim,
            "restore-csi.miura.io/backup": $store,
            "app.kubernetes.io/managed-by": "restore-scanner" },
            annotations: { "restore-csi.miura.io/source-volume": $volume } },
          spec: { volumeSnapshotClassName: "longhorn-snapshot",
                  source: { volumeSnapshotContentName: ($name + "-content") } },
          status: { boundVolumeSnapshotContentName: ($name + "-content"), readyToUse: $ready } },
        { kind: "VolumeSnapshotContent",
          metadata: { name: ($name + "-content"), labels: {
            "restore-csi.miura.io/managed": "true",
            "restore-csi.miura.io/environment": "staging-cluster",
            "restore-csi.miura.io/claim": $claim,
            "restore-csi.miura.io/backup": $store,
            "app.kubernetes.io/managed-by": "restore-scanner" },
            annotations: { "restore-csi.miura.io/source-volume": $volume } },
          spec: { driver: "driver.longhorn.io", deletionPolicy: "Retain",
                  volumeSnapshotClassName: "longhorn-snapshot",
                  source: { snapshotHandle: $handle },
                  volumeSnapshotRef: { namespace: $namespace, name: $name } },
          status: { readyToUse: $ready } } ]')" || return 1
  "$JQ" -c --argjson pair "$pair" '{ items: ((.items // []) + $pair) }' \
    "$CASE/pairs.json" >"$CASE/pairs.next" && mv "$CASE/pairs.next" "$CASE/pairs.json"
}

# prepare_ledger BACKUP SNAPSHOT VOLUME JOB - the audit's ledger on the host,
# shaped by the audit-mode knob. The association names the Snapshot CR the gate
# took and the Backup CR that completed from it, which is what the audit records
# from its own watch.
prepare_ledger() {
  local backup="$1" snapshot="$2" volume="$3" job="$4" mode
  mode="$(fixture_knob audit-mode match)"
  case "$mode" in
  absent) rm -f "$CASE/ledger.json"; return 0 ;;
  blocked)
    printf '{"auditId":"audit-1","outcome":"FAIL"}\n' >"$CASE/block.json"
    return 0
    ;;
  wrong-volume)
    "$JQ" -c -n --arg job "$job" '
      { version: 1, epoch: 1,
        pvc: { namespace: "restore-audit", name: "pvc-restore-audit-data", uid: "uid-audit" },
        volume: "some-other-volume", longhornNamespace: "longhorn-system", recurringJob: $job,
        associations: [] }' >"$CASE/ledger.json"
    return 0
    ;;
  esac

  # The audit follows one claim, so the ledger's own identity is recorded once and
  # every association the watch proved is kept beside it.
  if [[ ! -f "$CASE/audited.json" ]]; then
    "$JQ" -c -n --arg volume "$volume" --arg job "$job" \
      '{ volume: $volume, recurringJob: $job }' >"$CASE/audited.json"
  fi
  if [[ "$mode" == "match" ]]; then
    "$JQ" -c --arg snapshot "$snapshot" --arg backup "$backup" --arg volume "$volume" '
      . + [ { snapshot: $snapshot, backup: $backup, volume: $volume,
              state: "Completed", epoch: 1, seq: 3 } ]' \
      "$CASE/associations.json" >"$CASE/associations.next" &&
      mv "$CASE/associations.next" "$CASE/associations.json"
  fi
  "$JQ" -c -n \
    --slurpfile audited "$CASE/audited.json" \
    --slurpfile associations "$CASE/associations.json" '
    { version: 1, epoch: 1,
      pvc: { namespace: "restore-audit", name: "pvc-restore-audit-data", uid: "uid-audit" },
      volume: $audited[0].volume, longhornNamespace: "longhorn-system",
      recurringJob: $audited[0].recurringJob,
      checkpoint: { volume: $audited[0].volume, resourceVersion: "1", seq: 1 },
      candidates: ($associations[0] | map({ snapshot: .snapshot, seq: 2, state: "Pending" })),
      associations: $associations[0] }' >"$CASE/ledger.json"
}

# index_document [MODE] - the restore index object, built from the claims and the
# completed backups recorded so far, shaped by MODE (default: the index-mode knob).
index_document() {
  local mode environment version
  mode="${1:-$(fixture_knob index-mode match)}"
  environment="$(fixture_knob index-environment staging-cluster)"
  version="$(fixture_knob index-version 1)"
  case "$mode" in
  absent) return 1 ;;
  garbage) printf 'this is not a JSON document' ;;
  not-an-index) printf '[1, 2, 3]' ;;
  torn) printf '{"version":1,"environment":"staging-cl' ;;
  *) "$JQ" -cn \
    --slurpfile pvcs "$CASE/pvcs.json" \
    --slurpfile pvs "$CASE/pvs.json" \
    --slurpfile backups "$CASE/backups.json" \
    --arg mode "$mode" --arg environment "$environment" --argjson version "$version" '
    def handle($name): [ ($pvs[0].items // [])[] | select(.metadata.name == $name)
                         | .spec.csi.volumeHandle ][0] // "";
    { version: $version,
      environment: $environment,
      claims: [ ($pvcs[0].items // [])[]
        | select(.status.phase == "Bound")
        | . as $claim
        | (handle($claim.spec.volumeName)) as $volume
        | ([ ($backups[0] // [])[]
             | select(.status.volumeName == $volume and .status.state == "Completed") ] | last) as $last
        | { namespace: $claim.metadata.namespace,
            claim: $claim.metadata.name,
            claimUID: $claim.metadata.uid,
            sourceVolume: $volume,
            sourceVolumes: [$volume],
            backups: (if $last == null then []
                      else [ { volumeName: $volume,
                               backupName: (if $mode == "stale" then "backup-stale" else $last.metadata.labels["backup-name"] end),
                               createdAt: $last.status.backupCreatedAt } ] end) } ] }'
    ;;
  esac
}

case "$verb" in
config)
  cat "$CASE/kubeconfig.json"
  ;;
get)
  case "$resource" in
  nodes) cat "$CASE/nodes.json" ;;
  pvc)
    if [[ "$output" == "json" ]]; then
      cat "$CASE/pvcs.json"
    elif [[ "$output" == *uid* ]]; then
      pvc_field "$name" metadata.uid
    elif [[ "$output" == *volumeName* ]]; then
      pvc_field "$name" spec.volumeName
    fi
    ;;
  pv)
    if [[ "$output" == "json" ]]; then
      cat "$CASE/pvs.json"
    elif [[ "$output" == *volumeHandle* ]]; then
      pv_field "$name" spec.csi.volumeHandle
    fi
    ;;
  volumes.longhorn.io)
    if [[ -n "$name" ]]; then
      volume_field "$name" status.state
    else
      cat "$CASE/volumes.json"
    fi
    ;;
  recurringjobs.longhorn.io) cat "$CASE/jobs.json" ;;
  backups.longhorn.io)
    if [[ -n "$name" ]]; then
      "$JQ" -c --arg n "$name" '[ .[] | select(.metadata.name == $n) ] | first // empty' "$CASE/backups.json"
    else
      "$JQ" -c '{ items: . }' "$CASE/backups.json"
    fi
    ;;
  cronjobs)
    cat "$CASE/cronjobs.json"
    ;;
  job)
    if [[ -f "$CASE/created-job.json" ]]; then
      "$JQ" -c --arg n "$name" 'if .metadata.name == $n then . else empty end' "$CASE/created-job.json"
    else
      exit 1
    fi
    ;;
  jobs)
    if [[ ! -f "$CASE/created-job.json" ]]; then
      printf '{"items":[]}\n'
      exit 0
    fi
    # The gate's own Job is in this list with the same owner reference a scheduled
    # tick's Job carries and a creationTimestamp at or after the run began, so only the
    # name tells the two apart. The foreign knob adds that second run: a cron tick, or
    # a `kubectl create job --from=cronjob/` a human ran by hand.
    "$JQ" -cn --slurpfile job "$CASE/created-job.json" \
      --arg foreign "$(fixture_knob foreign-job none)" --arg now "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --arg uid "$FOREIGN_CRONJOB_UID" '
      { items: ([ $job[0] ]
                + (if $foreign == "none" then []
                   else [ { metadata: { name: "scheduled-tick", namespace: "longhorn-system",
                                        creationTimestamp: $now,
                                        ownerReferences: [ { apiVersion: "batch/v1",
                                                             kind: "CronJob",
                                                             name: "recurring-job-longhorn-backup-frequent",
                                                             uid: $uid, controller: true,
                                                             blockOwnerDeletion: true } ] },
                            spec: {}, status: { active: 1 } } ] end)) }' \
      "$CASE/created-job.json"
    ;;
  pods) : ;;
  volumesnapshots | volumesnapshotcontents)
    pair_kind=VolumeSnapshot
    if [[ "$resource" == "volumesnapshotcontents" ]]; then
      pair_kind=VolumeSnapshotContent
    fi
    "$JQ" -c --arg selector "$selector" --arg kind "$pair_kind" '
      def pairs: [ $selector | split(",")[] | select(length > 0) | split("=")
                   | { key: .[0], value: (.[1:] | join("=")) } ];
      { items: [ (.items // [])[]
                 | select(.kind == $kind)
                 | . as $object
                 | select([ pairs[] | select((($object.metadata.labels[.key]) // "") != .value) ] | length == 0) ] }' \
      "$CASE/pairs.json" 2>/dev/null || printf '{"items":[]}'
    ;;
  configmap)
    if [[ -f "$CASE/csi-config.json" ]]; then
      if [[ "$output" == "json" ]]; then
        cat "$CASE/csi-config.json"
      fi
    else
      exit 1
    fi
    ;;
  secret)
    [[ -f "$CASE/secret" ]] || exit 1
    ;;
  namespace)
    [[ -f "$CASE/namespace" ]] || exit 1
    ;;
  deployment)
    if [[ -f "$CASE/deployment.json" ]]; then
      cat "$CASE/deployment.json"
    else
      exit 1
    fi
    ;;
  pod) printf 'Succeeded' ;;
  *)
    printf 'stub: unhandled get %s\n' "$resource" >&2
    exit 1
    ;;
  esac
  ;;
logs)
  # One pod reads the object per poll, so a mode that serves a bad read first and a
  # good one afterwards counts the reads here.
  index_reads=0
  if [[ -f "$CASE/index-reads" ]]; then
    index_reads="$(cat "$CASE/index-reads")"
  fi
  index_reads=$((index_reads + 1))
  printf '%s' "$index_reads" >"$CASE/index-reads"
  index_mode="$(fixture_knob index-mode match)"
  case "$index_mode" in
  torn-then-match | stale-then-match)
    if [[ "$index_reads" -le "$(fixture_knob index-lead-reads 1)" ]]; then
      index_mode="${index_mode%-then-match}"
    else
      index_mode=match
    fi
    ;;
  esac
  if document="$(index_document "$index_mode")"; then
    printf 'INDEX-DOCUMENT %s\n' "$document"
  else
    printf '%s\n' 'INDEX-READ-FAILED'
  fi
  ;;
apply)
  manifest="$(cat)"
  kind="$(grep -m1 '^kind:' <<<"$manifest" | awk '{print $2}')"
  object_name="$(grep -m1 '^  name:' <<<"$manifest" | awk '{print $2}')"
  printf '%s\n' "$manifest" >"$CASE/applied-${kind}-${object_name}.yaml"
  ;;
create)
  begin_job "${positionals[2]:-}" "${from_arg#cronjob/}"
  ;;
label)
  # Metadata only: Longhorn's template is untouched, so the run keeps the job's own
  # image, arguments, parameters and retention.
  if [[ -f "$CASE/created-job.json" ]]; then
    "$JQ" -c \
      --argjson labels "$(printf '%s\n' "${positionals[@]:3}" |
        "$JQ" -R -s 'split("\n") | map(select(length > 0) | split("=") | {(.[0]): (.[1:] | join("="))}) | add // {}')" \
      '.metadata.labels = ((.metadata.labels // {}) + $labels)' \
      "$CASE/created-job.json" >"$CASE/created-job.next" &&
      mv "$CASE/created-job.next" "$CASE/created-job.json"
  fi
  ;;
delete) : ;;
*)
  printf 'stub: unhandled %s %s\n' "$verb" "$resource" >&2
  exit 1
  ;;
esac

exit 0
STUB_BODY

# Three placeholders inside the stand-in are substituted at build time by
# substitutePackages, so the stand-in needs no PATH lookups of its own.
chmod 0755 "$BIN/kubectl"

# --- the ssh stand-in ------------------------------------------------------

cat >"$BIN/ssh" <<'SSH_BODY'
#!/bin/bash
# An ssh stand-in for the harness: it records every remote command and answers two
# reads from STUB_CASE -- the identity probe the gate asks the host for, and the two
# the audit half makes. Everything else succeeds and does nothing, which is what a
# `stop` or a `teardown` looks like here.
set -uo pipefail
CASE="${STUB_CASE:?}"
printf '%s\n' "$*" >>"$CASE/ssh.log"
case " $* " in
# The teardown asks the helper what is left of the cluster before it asks for a
# kubeconfig. `fail` stands in for a helper that cannot answer at all -- an older
# helper, an unsupported subcommand, a host that stops answering -- and
# host-status.txt answers verbatim anything these cases need to model.
*" /etc/staging-rke2-helper status "*)
  if [[ -f "$CASE/host-status" && "$(cat "$CASE/host-status")" == "fail" ]]; then
    printf 'error: unknown subcommand: status\n' >&2
    exit 2
  fi
  if [[ -f "$CASE/host-status.txt" ]]; then
    cat "$CASE/host-status.txt"
    exit 0
  fi
  # The default: a cluster that is up, with its data directories, which is what keeps
  # every other case on the backup gate.
  printf 'service=active\nprocesses=2\ndata-dir-rke2=present\ndata-dir-longhorn=present\nstate=present\n'
  ;;
# The gate asks the host what it calls itself. identity-probe=fail stands in for a
# host that cannot be asked at all; remote-identity.txt is the answer otherwise.
*" addr show scope global "*)
  if [[ -f "$CASE/identity-probe" && "$(cat "$CASE/identity-probe")" == "fail" ]]; then
    printf 'ssh: connect to host: Connection refused\n' >&2
    exit 255
  fi
  cat "$CASE/remote-identity.txt"
  ;;
*" cat /var/lib/staging-restore-audit/ledger.json "*)
  [[ -f "$CASE/ledger.json" ]] || exit 1
  cat "$CASE/ledger.json"
  ;;
*" test -e /var/lib/staging-restore-audit/block.json "*)
  [[ -f "$CASE/block.json" ]] || exit 1
  ;;
*) : ;;
esac
exit 0
SSH_BODY
chmod 0755 "$BIN/ssh"

# --- fixtures --------------------------------------------------------------

write_fixtures() {
  cat >"$CASE/kubeconfig.json" <<'JSON'
{"kind":"Config",
 "contexts":[{"name":"staging-cluster","context":{"cluster":"staging-cluster","user":"staging-cluster-admin"}}],
 "clusters":[{"name":"staging-cluster","cluster":{"server":"https://big-boi-desktop.lan:6443"}}],
 "users":[{"name":"staging-cluster-admin","user":{}}]}
JSON
  cat >"$CASE/nodes.json" <<'JSON'
{"items":[{"metadata":{"name":"big-boi-desktop"},
           "status":{"addresses":[{"type":"Hostname","address":"big-boi-desktop"},
                                  {"type":"InternalIP","address":"192.168.86.40"}]}}]}
JSON
  # What the host at --target says about itself when the gate asks: the names its
  # kubelet and its resolver would use, and the one global address it holds.
  cat >"$CASE/remote-identity.txt" <<'EOF'
name big-boi-desktop
name big-boi-desktop.lan
addr 192.168.86.40
EOF
  cat >"$CASE/pvs.json" <<'JSON'
{"items":[{"metadata":{"name":"pv-audit"},
           "spec":{"csi":{"driver":"driver.longhorn.io","volumeHandle":"vol-audit"}}}]}
JSON
  cat >"$CASE/pvcs.json" <<'JSON'
{"items":[{"metadata":{"name":"pvc-restore-audit-data","namespace":"restore-audit","uid":"uid-audit"},
           "spec":{"volumeName":"pv-audit"},
           "status":{"phase":"Bound"}}]}
JSON
  cat >"$CASE/volumes.json" <<'JSON'
{"items":[{"metadata":{"name":"vol-audit","labels":{
             "recurring-job-group.longhorn.io/frequent":"enabled",
             "recurring-job.longhorn.io/source":"enabled"}},
           "status":{"state":"attached"}}]}
JSON
  cat >"$CASE/jobs.json" <<'JSON'
{"items":[{"metadata":{"name":"longhorn-backup-frequent","uid":"uid-job-frequent"},
           "spec":{"name":"longhorn-backup-frequent","task":"backup","cron":"0 */8 * * *",
                   "retain":2,"concurrency":1,"groups":["frequent"],"labels":{},"parameters":{}}}]}
JSON
  cat >"$CASE/cronjobs.json" <<'JSON'
{"items":[{"metadata":{"name":"recurring-job-longhorn-backup-frequent","uid":"uid-cronjob-frequent",
             "namespace":"longhorn-system","creationTimestamp":"2026-01-01T00:00:00Z",
             "ownerReferences":[{"apiVersion":"longhorn.io/v1beta2","kind":"RecurringJob",
                                 "name":"longhorn-backup-frequent","uid":"uid-job-frequent",
                                 "controller":true,"blockOwnerDeletion":true}]},
           "spec":{"schedule":"0 */8 * * *","concurrencyPolicy":"Forbid",
             "successfulJobsHistoryLimit":3,"failedJobsHistoryLimit":1,
             "jobTemplate":{"metadata":{"creationTimestamp":null},
               "spec":{"backoffLimit":3,"ttlSecondsAfterFinished":300,
                 "template":{"metadata":{"creationTimestamp":null,
                     "labels":{"longhorn.io/managed-by":"longhorn-manager",
                               "recurring-job.longhorn.io":"longhorn-backup-frequent"}},
                   "spec":{"restartPolicy":"Never","dnsPolicy":"ClusterFirst",
                     "schedulerName":"default-scheduler","securityContext":{},
                     "terminationGracePeriodSeconds":30,
                     "containers":[{"name":"longhorn-recurring-job",
                       "image":"longhornio/longhorn-manager:v1.7.0",
                       "command":["/usr/local/bin/longhorn-manager"],
                       "args":["backup"],
                       "env":[{"name":"RECURRING_JOB_NAME",
                               "value":"longhorn-backup-frequent"}],
                       "resources":{},
                       "terminationMessagePath":"/dev/termination-log",
                       "terminationMessagePolicy":"File",
                       "imagePullPolicy":"IfNotPresent"}]}}}}}}]}
JSON
  cat >"$CASE/csi-config.json" <<'JSON'
{"data":{"RESTORE_CSI_ENABLED":"true","RESTORE_CSI_ENVIRONMENT":"staging-cluster",
         "RESTORE_CSI_SNAPSHOT_CLASS":"longhorn-snapshot",
         "RESTORE_CSI_BACKUP_ENDPOINT":"http://rclone-bridge-backup.backup.svc.cluster.local:8080",
         "RESTORE_CSI_BACKUP_BUCKET":"longhorn-backups","RESTORE_CSI_BACKUP_PREFIX":""}}
JSON
  cat >"$CASE/deployment.json" <<'JSON'
{"metadata":{"name":"pvc-restore-audit","namespace":"restore-audit"},
 "spec":{"replicas":1,
   "template":{"spec":{
     "containers":[{"name":"audit",
       "env":[{"name":"PVC_NAME","value":"pvc-restore-audit-data"},
              {"name":"RECURRING_JOB","value":"longhorn-backup-frequent"},
              {"name":"AUDIT_DIR","value":"/audit"},
              {"name":"DATA_DIR","value":"/data"}],
       "volumeMounts":[{"name":"data","mountPath":"/data"},{"name":"audit","mountPath":"/audit"}]}],
     "volumes":[{"name":"data","persistentVolumeClaim":{"claimName":"pvc-restore-audit-data"}},
                {"name":"audit","hostPath":{"path":"/var/lib/staging-restore-audit","type":"Directory"}}]}}},
 "status":{"readyReplicas":1}}
JSON
  printf '[]\n' >"$CASE/backups.json"
  printf '[]\n' >"$CASE/associations.json"
  printf '{"items":[]}\n' >"$CASE/pairs.json"
  : >"$CASE/secret"
  : >"$CASE/namespace"
  rm -f "$CASE/ledger.json" "$CASE/block.json" "$CASE/audited.json" "$CASE/associations.next"
}

# new_case NAME - a fresh fixture directory, with every stand-in log truncated.
new_case() {
  CASE="$WORK/$1"
  rm -rf "$CASE"
  mkdir -p "$CASE"
  export STUB_CASE="$CASE"
  write_fixtures
}

# knob NAME VALUE - set one fixture knob for the current case.
knob() {
  printf '%s' "$2" >"$CASE/$1"
}

# context_server_url URL - address the context's cluster by URL, leaving the rest of
# the kubeconfig as staging-cluster-setup writes it. The server URL is the only thing
# a teardown may legitimately disagree with --target about.
context_server_url() {
  # shellcheck disable=SC2016 # single-quoted on purpose: this is jq syntax, not shell
  "${EXE_jq}" -c --arg server "$1" '.clusters[0].cluster.server = $server' "$CASE/kubeconfig.json" \
    >"$CASE/kubeconfig.next" && mv "$CASE/kubeconfig.next" "$CASE/kubeconfig.json"
}

# run_teardown [ARGS...] - run the built script against the current case, with
# DEADLINE seconds of gate budget (default 5).
DEADLINE=5

run_teardown() {
  : >"$CASE/ssh.log"
  : >"$CASE/kubectl.log"
  RC=0
  PERSONAL_MONOREPO_LOCATION="$WORK" \
    STAGING_CLUSTER_TEARDOWN_KUBECTL="$BIN/kubectl" \
    STAGING_CLUSTER_TEARDOWN_GATE_DEADLINE="$DEADLINE" \
    STAGING_CLUSTER_TEARDOWN_POLL_INTERVAL="1" \
    "$SCRIPT" "$@" >"$CASE/out.log" 2>&1 || RC=$?
  tr -d '\033' <"$CASE/out.log" >"$CASE/clean.log"
  DEADLINE=5
}

# expect_contains NEEDLE DESCRIPTION - the run's output carries NEEDLE.
expect_contains() {
  if grep -qF -- "$1" "$CASE/clean.log"; then
    pass "$2"
  else
    fail_case "$2 (output lacks: $1)"
    sed_show_output
  fi
}

# expect_not_contains NEEDLE DESCRIPTION - the run's output does not carry NEEDLE.
expect_not_contains() {
  if grep -qF -- "$1" "$CASE/clean.log"; then
    fail_case "$2 (output carries: $1)"
    sed_show_output
  else
    pass "$2"
  fi
}

sed_show_output() {
  printf '  --- output ---\n'
  tail -n 25 "$CASE/clean.log" | while IFS= read -r line; do printf '  | %s\n' "$line"; done
  printf '  --------------\n'
}

expect_rc() {
  if [[ "$RC" -eq "$1" ]]; then
    pass "$2"
  else
    fail_case "$2 (exit $RC, wanted $1)"
    sed_show_output
  fi
}

# expect_helper_never_ran DESCRIPTION - the ssh stand-in saw neither a stop nor a
# teardown, which is the invariant every failed gate has to hold.
expect_helper_never_ran() {
  if grep -qE 'helper (stop|teardown)$' "$CASE/ssh.log"; then
    fail_case "$1 (the helper was asked to stop or tear down)"
    sed_show_output
  else
    pass "$1"
  fi
}

expect_helper_ran() {
  local order
  order="$(grep -oE 'helper (stop|teardown)$' "$CASE/ssh.log" | tr '\n' ' ' || true)"
  if [[ "$order" == "helper stop helper teardown " ]]; then
    pass "$1"
  else
    fail_case "$1 (helper order was '${order:-nothing}')"
    sed_show_output
  fi
}

# expect_identity_checked DESCRIPTION - the run established which cluster it was
# talking to: the context's own server was read, and the node behind it compared with
# the host. This is the check --skip-backup keeps.
expect_identity_checked() {
  if grep -q 'args=config view' "$CASE/kubectl.log" && grep -q 'args=get nodes' "$CASE/kubectl.log"; then
    pass "$1"
  else
    fail_case "$1 (the context's server or the cluster's node was never read)"
    sed_show_output
  fi
}

# expect_identity_before_stop DESCRIPTION - the host was asked what it calls itself
# before the helper was asked to stop, so the machine was settled before anything on
# it was destroyed.
expect_identity_before_stop() {
  local probe_line stop_line
  probe_line="$(grep -n 'addr show scope global' "$CASE/ssh.log" | head -n 1 | cut -d: -f1)"
  stop_line="$(grep -n 'helper stop$' "$CASE/ssh.log" | head -n 1 | cut -d: -f1)"
  if [[ -n "$probe_line" && -n "$stop_line" && "$probe_line" -lt "$stop_line" ]]; then
    pass "$1"
  else
    fail_case "$1 (identity probe line '${probe_line:-none}', stop line '${stop_line:-none}')"
    sed_show_output
  fi
}

# expect_no_backup_api_calls DESCRIPTION - nothing of the backup path was touched:
# no discovery, no Job cloned, no index pod, no wrapper pair, no ledger. These are the
# calls --skip-backup is allowed to remove, and the ones the gate cannot pass without.
expect_no_backup_api_calls() {
  local pattern found=""
  for pattern in 'args=get pvc' 'args=get pv' 'args=get volumes.longhorn.io' \
    'args=get recurringjobs.longhorn.io' 'args=create job ' 'args=get cronjobs' \
    'args=get backups.longhorn.io' 'args=get jobs' 'args=get volumesnapshots' \
    'args=get volumesnapshotcontents' 'args=logs' 'args=apply' 'args=label'; do
    if grep -qF -- "$pattern" "$CASE/kubectl.log"; then
      found="${found} ${pattern}"
    fi
  done
  if [[ -z "$found" ]]; then
    pass "$1"
  else
    fail_case "$1 (the run called:${found})"
    sed_show_output
  fi
}

# expect_status_queried DESCRIPTION - the host was asked, read-only, what is left of
# the cluster.
expect_status_queried() {
  if grep -qF -- '/etc/staging-rke2-helper status' "$CASE/ssh.log"; then
    pass "$1"
  else
    fail_case "$1 (the host was never asked for its status report)"
    sed_show_output
  fi
}

# expect_no_cluster_call DESCRIPTION - no API call was made, so the run needed neither
# a kubeconfig nor the cluster.
expect_no_cluster_call() {
  if [[ -s "$CASE/kubectl.log" ]]; then
    fail_case "$1 (kubectl was called: $(head -n 1 "$CASE/kubectl.log"))"
    sed_show_output
  else
    pass "$1"
  fi
}

# expect_host_never_contacted DESCRIPTION - no ssh session was opened at all, so the
# refusal happened before the host was asked anything.
expect_host_never_contacted() {
  if [[ -s "$CASE/ssh.log" ]]; then
    fail_case "$1 (ssh was called: $(head -n 1 "$CASE/ssh.log"))"
    sed_show_output
  else
    pass "$1"
  fi
}

# expect_no_backup_crs DESCRIPTION - the gate never writes a Snapshot or Backup CR:
# every backup it proves is one the job's own run produced.
expect_no_backup_crs() {
  local snapshots backups
  snapshots="$(compgen -G "$CASE/applied-Snapshot-*.yaml" 2>/dev/null | wc -l | tr -d ' ' || true)"
  backups="$(compgen -G "$CASE/applied-Backup-*.yaml" 2>/dev/null | wc -l | tr -d ' ' || true)"
  if [[ "$snapshots" -eq 0 && "$backups" -eq 0 ]]; then
    pass "$1"
  else
    fail_case "$1 (${snapshots} Snapshot and ${backups} Backup CRs were applied)"
    sed_show_output
  fi
}

# expect_jobs_created N DESCRIPTION - the gate ran that many Jobs cloned from a
# CronJob.
expect_jobs_created() {
  local count
  count="$(grep -c 'args=create job ' "$CASE/kubectl.log" 2>/dev/null || true)"
  if [[ "$count" -eq "$1" ]]; then
    pass "$2"
  else
    fail_case "$2 (${count} Jobs created, wanted $1)"
    sed_show_output
  fi
}

# expect_job_cloned DESCRIPTION - at least one Job was cloned from the CronJob the
# volume's RecurringJob runs as.
expect_job_cloned() {
  if grep -qF -- 'from=cronjob/recurring-job-longhorn-backup-frequent' "$CASE/kubectl.log"; then
    pass "$1"
  else
    fail_case "$1 (no Job was cloned from the job's CronJob)"
    sed_show_output
  fi
}

# expect_cronjob_jobs_listed DESCRIPTION - the gate listed the CronJob's Jobs, which
# includes its own, and still treated it as its own run: the fixture gives that Job the
# same owner reference and a creationTimestamp at or after the run began, so only the
# name-based exclusion keeps it out of the overlap check.
expect_cronjob_jobs_listed() {
  if grep -q 'args=get jobs' "$CASE/kubectl.log"; then
    pass "$1"
  else
    fail_case "$1 (the gate never listed the CronJob's Jobs)"
    sed_show_output
  fi
}

# --- cases -----------------------------------------------------------------

# 1. The happy path: one enrolled claim, a completed backup, an index recording
#    it, a ready prepared pair and a ledger that witnessed the association.
new_case happy
run_teardown
expect_rc 0 "happy path: the gate passes and the teardown runs"
expect_contains "is backed up by RecurringJob longhorn-backup-frequent" \
  "happy path: the selection names the job its volume is enrolled in"
expect_contains "attributed to RecurringJob longhorn-backup-frequent" \
  "happy path: the backup carries the job attribution"
expect_contains "cloned from CronJob recurring-job-longhorn-backup-frequent" \
  "happy path: the run is one Job cloned from the job's own CronJob"
expect_job_cloned "happy path: the Job was created with --from=cronjob/recurring-job-longhorn-backup-frequent"
expect_jobs_created 1 "happy path: one run backs up the single enrolled volume"
expect_contains "carries CronJob recurring-job-longhorn-backup-frequent's controller owner reference" \
  "happy path: the Job read back carries the CronJob's own controller owner reference"
expect_contains "and its job template spec" \
  "happy path: the server's defaulting is not read as template drift"
expect_cronjob_jobs_listed "happy path: the gate's own Job, which carries that same owner reference, is not a concurrent run"
expect_no_backup_crs "happy path: the gate writes no Snapshot or Backup CR"
expect_contains "ledger to witness" "happy path: the audit ledger is waited for"
expect_helper_ran "happy path: stop, then teardown"
expect_identity_checked "happy path: the cluster was identified before the gate"
expect_identity_before_stop "happy path: the identity was settled before anything was stopped"
expect_contains "Backed up and verified before the stop" \
  "happy path: the summary names the backup the gate verified"
expect_not_contains "--skip-backup: no backup was taken" \
  "happy path: the run never says the gate was skipped"

# 2. One volume per claim, backed up one at a time and each proved on its own.
new_case multi
cat >"$CASE/pvs.json" <<'JSON'
{"items":[{"metadata":{"name":"pv-audit"},
           "spec":{"csi":{"driver":"driver.longhorn.io","volumeHandle":"vol-audit"}}},
          {"metadata":{"name":"pv-other"},
           "spec":{"csi":{"driver":"driver.longhorn.io","volumeHandle":"vol-other"}}}]}
JSON
cat >"$CASE/pvcs.json" <<'JSON'
{"items":[{"metadata":{"name":"pvc-restore-audit-data","namespace":"restore-audit","uid":"uid-audit"},
           "spec":{"volumeName":"pv-audit"},"status":{"phase":"Bound"}},
          {"metadata":{"name":"data","namespace":"postgres","uid":"uid-postgres"},
           "spec":{"volumeName":"pv-other"},"status":{"phase":"Bound"}}]}
JSON
cat >"$CASE/volumes.json" <<'JSON'
{"items":[{"metadata":{"name":"vol-audit","labels":{
             "recurring-job-group.longhorn.io/frequent":"enabled",
             "recurring-job.longhorn.io/source":"enabled"}},"status":{"state":"attached"}},
          {"metadata":{"name":"vol-other","labels":{
             "recurring-job-group.longhorn.io/frequent":"enabled",
             "recurring-job.longhorn.io/source":"enabled"}},"status":{"state":"attached"}}]}
JSON
run_teardown
expect_rc 0 "multiple volumes: both claims are backed up and the teardown runs"
expect_jobs_created 1 "multiple volumes: the job's one run covers both claims"
expect_contains "covers 2 claim(s)" "multiple volumes: the report says one run covers both"
expect_no_backup_crs "multiple volumes: the gate writes no Snapshot or Backup CR"

# 3. Not enrolled at all, and explicitly opted out: reported, never skipped
#    silently, and never a reason to refuse a teardown that protects nothing.
new_case unenrolled
cat >"$CASE/pvcs.json" <<'JSON'
{"items":[{"metadata":{"name":"scratch","namespace":"default","uid":"uid-plain"},
           "spec":{"volumeName":"pv-plain"},"status":{"phase":"Bound"}},
          {"metadata":{"name":"cache","namespace":"seaweedfs","uid":"uid-cache"},
           "spec":{"volumeName":"pv-cache"},"status":{"phase":"Bound"}}]}
JSON
cat >"$CASE/pvs.json" <<'JSON'
{"items":[{"metadata":{"name":"pv-plain"},
           "spec":{"csi":{"driver":"driver.longhorn.io","volumeHandle":"vol-plain"}}},
          {"metadata":{"name":"pv-cache"},
           "spec":{"csi":{"driver":"driver.longhorn.io","volumeHandle":"vol-cache"}}}]}
JSON
cat >"$CASE/volumes.json" <<'JSON'
{"items":[{"metadata":{"name":"vol-plain","labels":{}},"status":{"state":"attached"}},
          {"metadata":{"name":"vol-cache","labels":{
             "recurring-job-group.longhorn.io/standard":"disabled"}},"status":{"state":"attached"}}]}
JSON
run_teardown
expect_rc 0 "unenrolled and opted-out volumes: the gate protects nothing and the teardown runs"
expect_contains "carries no recurring-job label" "unenrolled volume: the report says why nothing selects it"
expect_contains "every recurring-job label on its volume is disabled" \
  "opted-out volume: the report says the labels are disabled"
expect_jobs_created 0 "unenrolled and opted-out volumes: no Job is created"
expect_no_backup_crs "unenrolled and opted-out volumes: nothing is written"

# 4. A group label pointing at a group no enabled backup job holds: the volume
#    looks protected and is not, so the gate refuses.
new_case dangling-group
cat >"$CASE/volumes.json" <<'JSON'
{"items":[{"metadata":{"name":"vol-audit","labels":{
             "recurring-job-group.longhorn.io/standard":"enabled",
             "recurring-job.longhorn.io/source":"enabled"}},"status":{"state":"attached"}}]}
JSON
run_teardown
expect_rc 1 "dangling group: the gate refuses"
expect_contains "which holds no enabled task=backup RecurringJob" \
  "dangling group: the report names the group with no job behind it"
expect_helper_never_ran "dangling group: nothing is stopped"

# 5. A claim pinning one specific job that does not exist.
new_case pinned-missing
cat >"$CASE/volumes.json" <<'JSON'
{"items":[{"metadata":{"name":"vol-audit","labels":{
             "recurring-job.longhorn.io/longhorn-backup-nightly":"enabled"}},
           "status":{"state":"attached"}}]}
JSON
run_teardown
expect_rc 1 "pinned job: a missing RecurringJob is refused"
expect_contains "pins RecurringJob longhorn-backup-nightly, which is not in longhorn-system" \
  "pinned job: the report names the job that is not there"

# 6. Longhorn's automatic default group is not enrollment: a volume carrying only
#    it is reported as not enrolled, exactly like a volume carrying no label.
new_case default-group
cat >"$CASE/volumes.json" <<'JSON'
{"items":[{"metadata":{"name":"vol-audit","labels":{
             "recurring-job-group.longhorn.io/default":"enabled"}},
           "status":{"state":"attached"}}]}
JSON
run_teardown
expect_rc 0 "default group: a volume carrying only it is not enrolled and the teardown runs"
expect_contains "carries only the default recurring-job group" \
  "default group: the report names the automatic assignment"
expect_contains "which is never enrollment" \
  "default group: the report says it is not enrollment"
expect_jobs_created 0 "default group: no Job is created for it"
expect_helper_ran "default group: nothing is protected, so stop, then teardown"

# 6a. The automatic group alongside an explicit enrollment: the explicit one
#     decides, and the report still names the automatic one rather than hiding it.
new_case default-group-explicit
cat >"$CASE/volumes.json" <<'JSON'
{"items":[{"metadata":{"name":"vol-audit","labels":{
             "recurring-job-group.longhorn.io/default":"enabled",
             "recurring-job-group.longhorn.io/frequent":"enabled",
             "recurring-job.longhorn.io/source":"enabled"}},
           "status":{"state":"attached"}}]}
JSON
run_teardown
expect_rc 0 "default group plus an explicit group: the claim is enrolled and the teardown runs"
expect_contains "is backed up by RecurringJob longhorn-backup-frequent" \
  "default group plus an explicit group: the explicit enrollment is the one that counts"
expect_contains "also carries the default recurring-job group" \
  "default group plus an explicit group: the automatic group is still reported"
expect_jobs_created 1 "default group plus an explicit group: the job's run backs it up"
expect_helper_ran "default group plus an explicit group: stop, then teardown"

# 6b. The automatic group never turns an opt-out back into enrollment: a volume
#     whose only explicit label is disabled stays opted out.
new_case default-group-opt-out
cat >"$CASE/volumes.json" <<'JSON'
{"items":[{"metadata":{"name":"vol-audit","labels":{
             "recurring-job-group.longhorn.io/default":"enabled",
             "recurring-job-group.longhorn.io/frequent":"disabled"}},
           "status":{"state":"attached"}}]}
JSON
run_teardown
expect_rc 0 "default group plus a disabled label: the opt-out still stands"
expect_contains "every recurring-job label on its volume is disabled (frequent=disabled)" \
  "default group plus a disabled label: the report names the disabled label"
expect_jobs_created 0 "default group plus a disabled label: no Job is created"
expect_helper_ran "default group plus a disabled label: nothing is protected"

# 7. A backup job in the default group would select every unlabelled volume, so
#    "not enrolled" could not be established for anything.
new_case default-job
cat >"$CASE/jobs.json" <<'JSON'
{"items":[{"metadata":{"name":"longhorn-backup-default"},
           "spec":{"name":"longhorn-backup-default","task":"backup","cron":"0 2 * * *",
                   "retain":3,"groups":["default"]}}]}
JSON
run_teardown
expect_rc 1 "default job: an enabled backup job in the default group is refused"
expect_contains "which Longhorn applies to every volume with no recurring-job label" \
  "default job: the report explains the consequence"
expect_helper_never_ran "default job: nothing is stopped"

# 7a. The live-like set: every volume Longhorn provisioned without a label carries
#     only the automatic default group, one claim is explicitly enrolled in
#     `frequent`, and only that claim is backed up before the teardown.
new_case live-mixed
cat >"$CASE/pvs.json" <<'JSON'
{"items":[{"metadata":{"name":"pv-audit"},
           "spec":{"csi":{"driver":"driver.longhorn.io","volumeHandle":"vol-audit"}}},
          {"metadata":{"name":"pv-postgres"},
           "spec":{"csi":{"driver":"driver.longhorn.io","volumeHandle":"vol-postgres"}}},
          {"metadata":{"name":"pv-cache"},
           "spec":{"csi":{"driver":"driver.longhorn.io","volumeHandle":"vol-cache"}}},
          {"metadata":{"name":"pv-strand-default"},
           "spec":{"csi":{"driver":"driver.longhorn.io","volumeHandle":"vol-strand-default"}}},
          {"metadata":{"name":"pv-strand-labelled"},
           "spec":{"csi":{"driver":"driver.longhorn.io","volumeHandle":"vol-strand-labelled"}}}]}
JSON
cat >"$CASE/pvcs.json" <<'JSON'
{"items":[{"metadata":{"name":"pvc-restore-audit-data","namespace":"restore-audit","uid":"uid-audit"},
           "spec":{"volumeName":"pv-audit"},"status":{"phase":"Bound"}},
          {"metadata":{"name":"data","namespace":"postgres","uid":"uid-postgres"},
           "spec":{"volumeName":"pv-postgres"},"status":{"phase":"Bound"}},
          {"metadata":{"name":"cache","namespace":"seaweedfs","uid":"uid-cache"},
           "spec":{"volumeName":"pv-cache"},"status":{"phase":"Bound"}}]}
JSON
cat >"$CASE/volumes.json" <<'JSON'
{"items":[{"metadata":{"name":"vol-audit","labels":{
             "recurring-job-group.longhorn.io/frequent":"enabled",
             "recurring-job.longhorn.io/source":"enabled"}},"status":{"state":"attached"}},
          {"metadata":{"name":"vol-postgres","labels":{
             "recurring-job-group.longhorn.io/default":"enabled"}},"status":{"state":"attached"}},
          {"metadata":{"name":"vol-cache","labels":{
             "recurring-job-group.longhorn.io/default":"enabled"}},"status":{"state":"attached"}},
          {"metadata":{"name":"vol-strand-default","labels":{
             "recurring-job-group.longhorn.io/default":"enabled"}},"status":{"state":"detached"}},
          {"metadata":{"name":"vol-strand-labelled","labels":{
             "recurring-job-group.longhorn.io/standard":"enabled"}},"status":{"state":"detached"}}]}
JSON
run_teardown
expect_rc 0 "live-like set: automatically grouped volumes do not stop the teardown"
expect_contains "restore-audit/pvc-restore-audit-data (volume vol-audit) is backed up by RecurringJob longhorn-backup-frequent" \
  "live-like set: the audited claim is the one backed up"
expect_contains "covers 1 claim(s)" "live-like set: the job's one run covers only that claim"
expect_contains "postgres/data (volume vol-postgres) is not backed up by any Longhorn job" \
  "live-like set: an automatic-default volume is reported as not backed up"
expect_contains "seaweedfs/cache (volume vol-cache) is not backed up by any Longhorn job" \
  "live-like set: the second automatic-default volume is reported too"
expect_contains "Longhorn volume vol-strand-labelled is labelled for backup" \
  "live-like set: an explicitly labelled volume behind no claim is still reported"
expect_not_contains "Longhorn volume vol-strand-default is labelled for backup" \
  "live-like set: an automatic-default volume behind no claim is not reported as labelled"
expect_jobs_created 1 "live-like set: one Job is created"
expect_helper_ran "live-like set: stop, then teardown"

# 8. Two enabled jobs back the same volume: an on-demand backup can no longer be
#    attributed to one of them.
new_case two-jobs
cat >"$CASE/jobs.json" <<'JSON'
{"items":[{"metadata":{"name":"longhorn-backup-frequent"},
           "spec":{"name":"longhorn-backup-frequent","task":"backup","cron":"0 */8 * * *",
                   "retain":2,"groups":["frequent"]}},
          {"metadata":{"name":"longhorn-backup-standard"},
           "spec":{"name":"longhorn-backup-standard","task":"backup","cron":"0 2 * * *",
                   "retain":3,"groups":["standard"]}}]}
JSON
cat >"$CASE/volumes.json" <<'JSON'
{"items":[{"metadata":{"name":"vol-audit","labels":{
             "recurring-job-group.longhorn.io/frequent":"enabled",
             "recurring-job-group.longhorn.io/standard":"enabled"}},
           "status":{"state":"attached"}}]}
JSON
run_teardown
expect_rc 1 "two jobs: an unattributable enrollment is refused"
expect_contains "cannot be attributed to exactly one of them" \
  "two jobs: the report says why it will not pick one"
expect_helper_never_ran "two jobs: nothing is stopped"

# 9. A backup that fails: the CR's own reason is reported and nothing is stopped.
new_case backup-error
knob backup-outcome error
run_teardown
expect_rc 1 "failed backup: the gate refuses"
expect_contains "ended 'Error': the backup plane rejected the upload" \
  "failed backup: the report carries the Backup CR's own reason"
expect_helper_never_ran "failed backup: nothing is stopped"

# 10. A backup of the same volume appearing while the gate's own is in flight.
new_case overlap
knob backup-outcome overlap
run_teardown
expect_rc 1 "overlap: a concurrent backup of the same volume is refused"
expect_contains "cannot be attributed" "overlap: the report says the result cannot be attributed"
expect_helper_never_ran "overlap: nothing is stopped"

# 11. A completed backup that is not the one the run produced: no RecurringJob
#     label at all, another volume, another job's label.
for outcome in no-job wrong-volume wrong-job; do
  new_case "correlation-${outcome}"
  knob backup-outcome "$outcome"
  run_teardown
  expect_rc 1 "correlation (${outcome}): a completed backup that is not this run's is refused"
  expect_contains "completed but is not the backup this gate's run took" \
    "correlation (${outcome}): the report says it is not this run's backup"
  expect_helper_never_ran "correlation (${outcome}): nothing is stopped"
done

# 11a. The RecurringJob Longhorn never rendered into a CronJob: the job has no
#      runnable form, so it backs nothing up and the gate cannot run it.
new_case cronjob-missing
printf '{"items":[]}\n' >"$CASE/cronjobs.json"
run_teardown
expect_rc 1 "no CronJob: a job with no runnable form is refused"
expect_contains "has no runnable form" "no CronJob: the report says why"
expect_jobs_created 0 "no CronJob: no Job is created"
expect_helper_never_ran "no CronJob: nothing is stopped"

# 11b. Two CronJobs claiming one RecurringJob: which template a backup would come
#      from is no longer one object.
new_case cronjob-ambiguous
cat >"$CASE/cronjobs.json" <<'JSON'
{"items":[{"metadata":{"name":"recurring-job-longhorn-backup-frequent","uid":"uid-cronjob-frequent",
             "ownerReferences":[{"kind":"RecurringJob","name":"longhorn-backup-frequent","uid":"uid-job-frequent"}]},
           "spec":{"jobTemplate":{"spec":{"template":{"spec":{"restartPolicy":"Never",
             "containers":[{"name":"longhorn-recurring-job","image":"longhornio/longhorn-manager:v1.7.0"}]}}}}}},
          {"metadata":{"name":"recurring-job-longhorn-backup-frequent-copy","uid":"uid-cronjob-copy",
             "ownerReferences":[{"kind":"RecurringJob","name":"longhorn-backup-frequent","uid":"uid-job-frequent"}]},
           "spec":{"jobTemplate":{"spec":{"template":{"spec":{"restartPolicy":"Never",
             "containers":[{"name":"longhorn-recurring-job","image":"longhornio/longhorn-manager:v1.7.0"}]}}}}}}]}
JSON
run_teardown
expect_rc 1 "ambiguous CronJob: two candidates are refused"
expect_contains "CronJobs in longhorn-system claim RecurringJob longhorn-backup-frequent" \
  "ambiguous CronJob: the report says the template cannot be named"
expect_jobs_created 0 "ambiguous CronJob: no Job is created"
expect_helper_never_ran "ambiguous CronJob: nothing is stopped"

# 11c. The Job the API hands back is not that CronJob's template, so it is not the
#      job Longhorn defined and its backups prove nothing about the job. One case drifts
#      a job-level field, one drifts the pod template the run actually executes.
new_case job-template-drift
knob job-template-drift spec
run_teardown
expect_rc 1 "drifted job template: refused"
expect_contains "is not CronJob recurring-job-longhorn-backup-frequent's own job template" \
  "drifted job template: the report says the spec differs"
expect_contains "spec.backoffLimit is 9 in the Job, 3 in the CronJob's job template" \
  "drifted job template: the report names the field that drifted"
expect_helper_never_ran "drifted job template: nothing is stopped"

new_case job-template-drift-pod
knob job-template-drift pod
run_teardown
expect_rc 1 "drifted pod template: refused"
expect_contains "spec.template.spec.containers[0].image is" \
  "drifted pod template: the report names the image the Job would run instead"
expect_helper_never_ran "drifted pod template: nothing is stopped"

# 11c-quater. Fields the API server defaults, as opposed to fields the template declares:
#      a value only the Job carries that is not one of those defaults is refused by name,
#      and the identity the server stamps is checked against the Job's own name and uid
#      instead of being read past.
new_case job-field-suspend
knob job-template-drift suspend
run_teardown
expect_rc 1 "non-default suspend: refused"
expect_contains "spec.suspend is true in the Job, false in the CronJob's job template" \
  "non-default suspend: the report names the field and both values"
expect_helper_never_ran "non-default suspend: nothing is stopped"

new_case job-field-manual-selector
knob job-template-drift manual-selector
run_teardown
expect_rc 1 "manualSelector=true: refused"
expect_contains "its spec.manualSelector is true" \
  "manualSelector=true: the report names the declared selector"
expect_helper_never_ran "manualSelector=true: nothing is stopped"

new_case job-field-unknown
knob job-template-drift unknown-field
run_teardown
expect_rc 1 "unknown job field: refused"
expect_contains "spec.activeDeadlineSeconds = 60" \
  "unknown job field: the report names the field only the Job carries"
expect_contains "which the job template does not declare and this gate does not know as a server default" \
  "unknown job field: the report says it is a semantic difference, not a known default"
expect_helper_never_ran "unknown job field: nothing is stopped"

# 11c-sexies. The selector and pod-template labels the API server generates for a Job:
#      both are checked against that Job's own name and uid, so a selector naming another
#      Job's uid, another label or matchExpressions, and a label naming anything else, are
#      refused. The older server's legacy spelling of the same identity is accepted.
new_case job-identity-legacy
knob job-identity legacy
run_teardown
expect_rc 0 "legacy identity spelling: the older server's selector and labels are accepted"
expect_contains "and its job template spec" \
  "legacy identity spelling: the gate still proves the Job is the template's run"
expect_helper_ran "legacy identity spelling: stop, then teardown"

new_case job-identity-selector-uid
knob job-identity selector-other-uid
run_teardown
expect_rc 1 "selector naming another uid: refused"
expect_contains "spec.selector.matchLabels names batch.kubernetes.io/controller-uid=" \
  "selector naming another uid: the report names the selector label"
expect_helper_never_ran "selector naming another uid: nothing is stopped"

new_case job-identity-selector-label
knob job-identity selector-extra-label
run_teardown
expect_rc 1 "selector naming another label: refused"
expect_contains "which the API server never generates for a Job" \
  "selector naming another label: the report says the label is not a generated one"
expect_helper_never_ran "selector naming another label: nothing is stopped"

new_case job-identity-selector-expressions
knob job-identity selector-expressions
run_teardown
expect_rc 1 "selector with matchExpressions: refused"
expect_contains "spec.selector carries matchExpressions" \
  "selector with matchExpressions: the report names the expressions"
expect_helper_never_ran "selector with matchExpressions: nothing is stopped"

new_case job-identity-label-uid
knob job-identity label-other-uid
run_teardown
expect_rc 1 "generated label naming another uid: refused"
expect_contains "its pod template labels batch.kubernetes.io/controller-uid=" \
  "generated label naming another uid: the report names the label"
expect_contains "for the Job's own identity" \
  "generated label naming another uid: the report says what the label should be"
expect_helper_never_ran "generated label naming another uid: nothing is stopped"

new_case job-identity-label-name
knob job-identity label-other-name
run_teardown
expect_rc 1 "generated label naming another job: refused"
expect_contains "its pod template labels batch.kubernetes.io/job-name=" \
  "generated label naming another job: the report names the label"
expect_helper_never_ran "generated label naming another job: nothing is stopped"

# 11c-septies. A job template that declares the identity the API server generates cannot
#      be compared: the Job's own copy of those fields is the server's, not the template's.
new_case job-template-declares-identity
cat >"$CASE/cronjobs.json" <<'JSON'
{"items":[{"metadata":{"name":"recurring-job-longhorn-backup-frequent","uid":"uid-cronjob-frequent",
             "namespace":"longhorn-system","creationTimestamp":"2026-01-01T00:00:00Z",
             "ownerReferences":[{"apiVersion":"longhorn.io/v1beta2","kind":"RecurringJob",
                                 "name":"longhorn-backup-frequent","uid":"uid-job-frequent",
                                 "controller":true,"blockOwnerDeletion":true}]},
           "spec":{"schedule":"0 */8 * * *","concurrencyPolicy":"Forbid",
             "jobTemplate":{"spec":{"backoffLimit":3,
               "template":{"metadata":{"labels":{"recurring-job.longhorn.io":"longhorn-backup-frequent",
                   "batch.kubernetes.io/job-name":"somewhere-else"}},
                 "spec":{"restartPolicy":"Never",
                   "containers":[{"name":"longhorn-recurring-job",
                     "image":"longhornio/longhorn-manager:v1.7.0",
                     "args":["backup"]}]}}}}}}]}
JSON
run_teardown
expect_rc 1 "template declaring generated labels: refused"
expect_contains "the CronJob's job template declares the pod-template label(s) batch.kubernetes.io/job-name" \
  "template declaring generated labels: the report names the template's own label"
expect_helper_never_ran "template declaring generated labels: nothing is stopped"

# 11c-bis. The owner reference kubectl stamps on a --from clone: the Job has to carry
#      exactly the controller reference to this run's CronJob, with its uid. A clone
#      with no owner, a foreign owner, another apiVersion or kind, a non-controller
#      reference or a second owner is not this run's Job.
new_case owner-absent
knob job-owner absent
run_teardown
expect_rc 1 "absent owner: refused"
expect_contains "it carries no owner reference" "absent owner: the report says the Job has no owner"
expect_helper_never_ran "absent owner: nothing is stopped"

new_case owner-ambiguous
knob job-owner ambiguous
run_teardown
expect_rc 1 "ambiguous owner: refused"
expect_contains "owner references, so which CronJob it was cloned from is ambiguous" \
  "ambiguous owner: the report says more than one owner claims the Job"
expect_helper_never_ran "ambiguous owner: nothing is stopped"

for owner in foreign-name foreign-uid old-api replica-set not-controller; do
  new_case "owner-${owner}"
  knob job-owner "$owner"
  run_teardown
  expect_rc 1 "owner (${owner}): a Job owned by something else is refused"
  expect_contains "is not CronJob recurring-job-longhorn-backup-frequent's own clone" \
    "owner (${owner}): the report says the Job is not this CronJob's clone"
  expect_helper_never_ran "owner (${owner}): nothing is stopped"
done

# 11d. The Job fails: nothing reached the backup target, and its own condition is
#      the reason.
new_case job-failed
knob job-outcome failed
run_teardown
expect_rc 1 "failed job: refused"
expect_contains "failed: BackoffLimitExceeded" \
  "failed job: the report carries the Job's own reason"
expect_helper_never_ran "failed job: nothing is stopped"

# 11e. A scheduled Job of the same CronJob running alongside: concurrencyPolicy
#      governs only the Jobs a CronJob creates itself, so this gate's run and that
#      one cannot be told apart afterwards. A Job a human cloned from the CronJob by
#      hand looks the same, and is refused the same way.
new_case foreign-job
knob foreign-job scheduled
run_teardown
expect_rc 1 "foreign job: a concurrent scheduled run is refused"
expect_contains "also has Job(s) scheduled-tick" "foreign job: the report names the other run"
expect_helper_never_ran "foreign job: nothing is stopped"

# 12. The restore index never records the new backup: the gate waits, then the
#     deadline ends it.
new_case index-stale
knob index-mode stale
DEADLINE=3
run_teardown
expect_rc 1 "stale index: an index that never records the backup ends the gate"
expect_contains "deadline expired waiting for longhorn-backups/restore-index-staging-cluster.json" \
  "stale index: the report names the deadline and the object"
expect_contains "holds no backup" "stale index: the report names what the index still holds"
expect_helper_never_ran "stale index: nothing is stopped"

# 13. An index for another environment parses, so it is refused at once rather than
#     polled for: no later reconciler tick turns it into a record of this backup.
new_case index-foreign
knob index-environment other-cluster
run_teardown
expect_rc 1 "foreign index: an index for another environment is refused"
expect_contains "is present but does not record this backup correctly" \
  "foreign index: the report says the document is unusable"
expect_not_contains "was not parseable JSON" "foreign index: a parseable document is not retried"
expect_helper_never_ran "foreign index: nothing is stopped"

# 13b. A document that parses but is not an index at all is the same kind of answer:
#      usable JSON, unusable index, refused once.
new_case index-not-an-index
knob index-mode not-an-index
run_teardown
expect_rc 1 "not-an-index document: a document that is not a JSON object is refused"
expect_contains "the document is not a JSON object" \
  "not-an-index document: the report says what the document is"
expect_helper_never_ran "not-an-index document: nothing is stopped"

# 13c. A read that comes back torn because the reconciler was rewriting the index
#      object: the same object reads back valid a moment later, so the gate reads it
#      again instead of treating the read as an answer.
new_case index-torn-first
knob index-mode torn-then-match
DEADLINE=15
run_teardown
expect_rc 0 "torn first read: the gate reads again and passes on the next read"
expect_contains "was not parseable JSON; reading it again" \
  "torn first read: the report says the read is retried rather than used"
expect_helper_ran "torn first read: the teardown runs"

# 13d. A stale index that then records the backup: waiting is not a refusal, whether
#      the record arrives late or the read that missed it was torn.
new_case index-stale-then-match
knob index-mode stale-then-match
DEADLINE=15
run_teardown
expect_rc 0 "stale then matching index: the gate waits and passes"
expect_helper_ran "stale then matching index: the teardown runs"

# 13e. Unparseable on every read: retried to the gate's own deadline, and then read as
#      no proof at all, with nothing stopped.
new_case index-garbage
knob index-mode garbage
DEADLINE=3
run_teardown
expect_rc 1 "persistently unparseable index: the gate refuses at the deadline"
expect_contains "deadline expired waiting for longhorn-backups/restore-index-staging-cluster.json" \
  "persistently unparseable index: the report names the deadline and the object"
expect_contains "is not parseable JSON" \
  "persistently unparseable index: the report says what it read"
expect_helper_never_ran "persistently unparseable index: nothing is stopped"

# 13f. A read that fails outright, the way an unavailable backup plane or a pod that
#      never reads fails: retried the same way, bounded the same way, and never a
#      reason to stop anything.
new_case index-read-failed
knob index-mode absent
DEADLINE=3
run_teardown
expect_rc 1 "failed index read: the gate refuses at the deadline"
expect_contains "produced no document" \
  "failed index read: the report says the read produced nothing"
expect_helper_never_ran "failed index read: nothing is stopped"

# 14. The prepared pair: ambiguous, naming another backup, never ready.
new_case pair-ambiguous
knob pair-mode ambiguous
run_teardown
expect_rc 1 "ambiguous pair: two pairs for one backup are refused"
expect_contains "so the pair is ambiguous" "ambiguous pair: the report says why"
expect_helper_never_ran "ambiguous pair: nothing is stopped"

new_case pair-mismatch
knob pair-mode mismatch
run_teardown
expect_rc 1 "mismatched pair: a pair naming another backup is refused"
expect_contains "is not this claim's prepared pair" "mismatched pair: the report says so"

new_case pair-missing
knob pair-mode missing
DEADLINE=3
run_teardown
expect_rc 1 "missing pair: a pair that never appears ends the gate"
expect_contains "no managed VolumeSnapshot/VolumeSnapshotContent carries" \
  "missing pair: the report says what never appeared"

# 15. The audit ledger: absent, blocked, recording another volume, and without
#     the association this gate's backup is.
new_case audit-absent
knob audit-mode absent
DEADLINE=3
run_teardown
expect_rc 1 "absent ledger: the gate refuses"
expect_contains "could not be read over ssh" "absent ledger: the report says it could not be read"
expect_helper_never_ran "absent ledger: nothing is stopped"

new_case audit-blocked
knob audit-mode blocked
run_teardown
expect_rc 1 "blocked audit: a finding of its own is refused"
expect_contains "is present: the audit is blocked by a finding of its own" \
  "blocked audit: the report names the block marker"

new_case audit-wrong-volume
knob audit-mode wrong-volume
run_teardown
expect_rc 1 "wrong-volume ledger: a ledger for another volume is refused"
expect_contains "the ledger records volume" "wrong-volume ledger: the report says so"

new_case audit-no-association
knob audit-mode no-association
DEADLINE=3
run_teardown
expect_rc 1 "unwitnessed backup: a ledger without the association ends the gate"
expect_contains "holds no witnessed association of snapshot" \
  "unwitnessed backup: the report names the missing association"

# 16. The cluster behind the context is not the one --target names.
new_case wrong-server
cat >"$CASE/kubeconfig.json" <<'JSON'
{"kind":"Config",
 "contexts":[{"name":"staging-cluster","context":{"cluster":"staging-cluster","user":"staging-cluster-admin"}}],
 "clusters":[{"name":"staging-cluster","cluster":{"server":"https://prod.example:6443"}}],
 "users":[{"name":"staging-cluster-admin","user":{}}]}
JSON
run_teardown
expect_rc 1 "wrong server: a context pointing at another host is refused"
expect_contains "those are different machines" "wrong server: the report says the pair mismatched"
expect_helper_never_ran "wrong server: nothing is stopped"

# 17. A context name that is not in the kubeconfig at all: never the ambient one.
new_case absent-context
run_teardown --kube-context some-other-cluster
expect_rc 1 "absent context: an unknown context is refused"
expect_contains "contexts named 'some-other-cluster'" "absent context: the report says the name is not there"

# 18. A cluster whose node is not the target's node.
new_case wrong-node
cat >"$CASE/nodes.json" <<'JSON'
{"items":[{"metadata":{"name":"some-other-node"}}]}
JSON
run_teardown
expect_rc 1 "wrong node: a cluster with another node is refused"
expect_contains "is not the one running on" "wrong node: the report says the cluster is not the target's"

# 19. No restore index to verify against: a backup nothing records is not one the
#     next cluster can restore from.
new_case no-csi-config
rm -f "$CASE/csi-config.json"
run_teardown
expect_rc 1 "no CSI configuration: an environment with no index is refused"
expect_contains "keeps no restore index" "no CSI configuration: the report says why"

# 20. The audit exists but its claim is not one the gate selected: the audit
#     would be reporting on data that is about to be destroyed unproven.
new_case audit-claim-unenrolled
cat >"$CASE/deployment.json" <<'JSON'
{"metadata":{"name":"pvc-restore-audit","namespace":"restore-audit"},
 "spec":{"replicas":1,"template":{"spec":{
   "containers":[{"name":"audit","env":[
     {"name":"PVC_NAME","value":"pvc-somewhere-else"},
     {"name":"RECURRING_JOB","value":"longhorn-backup-frequent"},
     {"name":"AUDIT_DIR","value":"/audit"}],
     "volumeMounts":[{"name":"audit","mountPath":"/audit"}]}],
   "volumes":[{"name":"audit","hostPath":{"path":"/var/lib/staging-restore-audit"}}]}}},
 "status":{"readyReplicas":1}}
JSON
run_teardown
expect_rc 1 "audit claim not selected: the gate refuses"
expect_contains "but that claim is not enrolled in an enabled backup job" \
  "audit claim not selected: the report says why"
expect_helper_never_ran "audit claim not selected: nothing is stopped"

# 21. A volume that is not attached cannot be snapshotted without attaching it,
#     and the gate never touches a workload.
new_case detached
cat >"$CASE/volumes.json" <<'JSON'
{"items":[{"metadata":{"name":"vol-audit","labels":{
             "recurring-job-group.longhorn.io/frequent":"enabled"}},"status":{"state":"detached"}}]}
JSON
run_teardown
expect_rc 1 "detached volume: refused"
expect_contains "not attached, so the job skips it" "detached volume: the report says why"
expect_helper_never_ran "detached volume: nothing is stopped"

# 22. An interrupt in the middle of the gate: the cluster is left running.
new_case interrupt
knob index-mode stale
DEADLINE=120
: >"$CASE/ssh.log"
: >"$CASE/kubectl.log"
PERSONAL_MONOREPO_LOCATION="$WORK" \
  STAGING_CLUSTER_TEARDOWN_KUBECTL="$BIN/kubectl" \
  STAGING_CLUSTER_TEARDOWN_GATE_DEADLINE="$DEADLINE" \
  STAGING_CLUSTER_TEARDOWN_POLL_INTERVAL="1" \
  "$SCRIPT" >"$CASE/out.log" 2>&1 &
interrupted_pid=$!
DEADLINE=5
RC=0
# Let the gate get as far as reading the restore index, then interrupt it.
attempts=0
while [[ "$attempts" -lt 80 ]] && ! grep -q 'args=logs' "$CASE/kubectl.log"; do
  sleep 0.25
  attempts=$((attempts + 1))
done
kill -TERM "$interrupted_pid" 2>/dev/null || true
wait "$interrupted_pid" 2>/dev/null || RC=$?
tr -d '\033' <"$CASE/out.log" >"$CASE/clean.log"
if [[ "$RC" -ne 0 ]]; then
  pass "interrupt: the run ends non-zero"
else
  fail_case "interrupt: the run ended 0"
fi
expect_helper_never_ran "interrupt: nothing is stopped"

# 23. The context's API server is addressed by another spelling of the same machine.
#     staging-cluster-setup writes whatever --target carried, so a kubeconfig can
#     legitimately say `big-boi-desktop` where the teardown default says
#     `big-boi-desktop.lan`. Each of these is accepted only because the host itself
#     reports that spelling, never because the two strings resemble each other.
new_case alias-short-name
context_server_url "https://big-boi-desktop:6443"
run_teardown
expect_rc 0 "short name: the API server's name is one the host answers to"
expect_contains "reports 'big-boi-desktop' as a name of its own" \
  "short name: the report says the host claimed it"
expect_helper_ran "short name: the teardown runs"

new_case alias-fqdn
run_teardown --target aidan@big-boi-desktop
expect_rc 0 "FQDN: the API server's name is the host's domain form"
expect_helper_ran "FQDN: the teardown runs"

# 24. The kubeconfig addresses the machine by an address it holds, which the module
#     puts on the API server certificate for exactly that.
new_case alias-address
context_server_url "https://192.168.86.40:6443"
run_teardown
expect_rc 0 "address: the API server's address is one the host holds"
expect_contains "holds address 192.168.86.40" "address: the report says the host holds it"
expect_helper_ran "address: the teardown runs"

# 25. --target is an ssh config alias: the string it carries is never compared with
#     anything, only what the machine behind it says about itself.
new_case alias-ssh-alias
run_teardown --target aidan@staging-alias
expect_rc 0 "ssh alias: the machine behind the alias is the one that answers"
expect_helper_ran "ssh alias: the teardown runs"

# 26. A name only a resolver could turn into the API server's: the host does not answer
#     to it, so a short-name prefix is never treated as identity.
new_case alias-name-suffix
context_server_url "https://big-boi-desktop.example:6443"
run_teardown
expect_rc 1 "resolvable-only name: a name the host does not answer to is refused"
expect_contains "those are different machines" "resolvable-only name: the report says the pair mismatched"
expect_helper_never_ran "resolvable-only name: nothing is stopped"

# 27. An address the host does not hold.
new_case alias-address-mismatch
context_server_url "https://192.168.86.41:6443"
run_teardown
expect_rc 1 "foreign address: an address the host does not hold is refused"
expect_contains "those are different machines" "foreign address: the report says the pair mismatched"
expect_helper_never_ran "foreign address: nothing is stopped"

# 28. An ssh alias that reaches another machine: what answers is what is judged.
new_case alias-ssh-elsewhere
printf 'name prod-a\nname prod-a.example\naddr 10.1.2.3\n' >"$CASE/remote-identity.txt"
run_teardown --target aidan@staging-alias
expect_rc 1 "ssh alias elsewhere: the machine behind the alias is checked, not the name"
expect_contains "those are different machines" "ssh alias elsewhere: the report says the pair mismatched"
expect_helper_never_ran "ssh alias elsewhere: nothing is stopped"

# 29. Answers the check cannot use: a host that cannot be asked at all, one that
#     reports no hostname, and one whose addresses are all missing.
new_case alias-probe-failed
knob identity-probe fail
run_teardown
expect_rc 1 "unaskable host: a probe that fails is refused"
expect_contains "could not ask aidan@big-boi-desktop.lan what it calls itself" \
  "unaskable host: the report says the host could not be asked"
expect_helper_never_ran "unaskable host: nothing is stopped"

new_case alias-probe-no-name
printf 'addr 192.168.86.40\n' >"$CASE/remote-identity.txt"
run_teardown
expect_rc 1 "nameless answer: a host that reports no hostname is refused"
expect_contains "answered the identity check with no hostname" \
  "nameless answer: the report says what was missing"
expect_helper_never_ran "nameless answer: nothing is stopped"

new_case alias-probe-no-address
printf 'name big-boi-desktop\nname big-boi-desktop.lan\n' >"$CASE/remote-identity.txt"
run_teardown
expect_rc 1 "address-less answer: a host that reports no address is refused"
expect_contains "reported no address of its own" "address-less answer: the report says what was missing"
expect_helper_never_ran "address-less answer: nothing is stopped"

# 30. The cluster's own end disagreeing: a node holding none of the host's addresses,
#     and a node that reports no address at all.
new_case node-address-mismatch
cat >"$CASE/nodes.json" <<'JSON'
{"items":[{"metadata":{"name":"big-boi-desktop"},
           "status":{"addresses":[{"type":"Hostname","address":"big-boi-desktop"},
                                  {"type":"InternalIP","address":"10.9.9.9"}]}}]}
JSON
run_teardown
expect_rc 1 "foreign node address: a node holding none of the host's addresses is refused"
expect_contains "none of those is one" "foreign node address: the report names what it saw"
expect_helper_never_ran "foreign node address: nothing is stopped"

new_case node-no-address
cat >"$CASE/nodes.json" <<'JSON'
{"items":[{"metadata":{"name":"big-boi-desktop"},"status":{}}]}
JSON
run_teardown
expect_rc 1 "address-less node: a node reporting no address is unproven, not a match"
expect_contains "reports the address(es) 'none'" "address-less node: the report says it reported none"
expect_helper_never_ran "address-less node: nothing is stopped"

# 31. The host reports the cluster already gone: a successful no-op. Nothing is
#     stopped, torn down or backed up, and the run needs no kubeconfig at all -- it is
#     given one that does not exist.
new_case already-torn-down
cat >"$CASE/host-status.txt" <<'EOF'
service=inactive
processes=0
data-dir-rke2=absent
data-dir-longhorn=absent
state=absent
EOF
: >"$CASE/ssh.log"
RC=0
PERSONAL_MONOREPO_LOCATION="$WORK" \
  STAGING_CLUSTER_TEARDOWN_KUBECTL="$CASE/no-such-kubectl" \
  "$SCRIPT" >"$CASE/out.log" 2>&1 || RC=$?
tr -d '\033' <"$CASE/out.log" >"$CASE/clean.log"
expect_rc 0 "already torn down: the run succeeds"
expect_contains "is already torn down" "already torn down: the report says so"
expect_contains "nothing was stopped, nothing was backed up and nothing was deleted" \
  "already torn down: the report says nothing was touched"
expect_status_queried "already torn down: the host was asked first"
expect_no_cluster_call "already torn down: the run needed no kubeconfig at all"
expect_helper_never_ran "already torn down: nothing is stopped or torn down"

# 32. A stopped server with the RKE2 data directory still there: a half-finished
#     teardown, refused with nothing deleted and the gate never reached.
new_case stopped-with-rke2-data
cat >"$CASE/host-status.txt" <<'EOF'
service=inactive
processes=0
data-dir-rke2=present
data-dir-longhorn=absent
state=incomplete
EOF
run_teardown
expect_rc 1 "stopped with data left: the run refuses"
expect_contains "neither running nor confirmed gone" "stopped with data left: the report says why"
expect_contains "data-dir-rke2=present" "stopped with data left: the report names the directory"
expect_no_cluster_call "stopped with data left: no kubeconfig and no cluster call"
expect_helper_never_ran "stopped with data left: nothing is stopped or deleted"

# 33. The same with the Longhorn directory, which holds every replica and volume.
new_case stopped-with-longhorn-data
cat >"$CASE/host-status.txt" <<'EOF'
service=failed
processes=0
data-dir-rke2=absent
data-dir-longhorn=present
state=incomplete
EOF
run_teardown
expect_rc 1 "stopped with Longhorn data left: the run refuses"
expect_contains "data-dir-longhorn=present" "stopped with Longhorn data left: the report names the directory"
expect_no_cluster_call "stopped with Longhorn data left: no kubeconfig and no cluster call"
expect_helper_never_ran "stopped with Longhorn data left: nothing is stopped or deleted"

# 34. A report that calls the cluster gone while its own facts say otherwise is not
#     believed: the facts decide, not the state word.
new_case contradictory-absent
cat >"$CASE/host-status.txt" <<'EOF'
service=inactive
processes=0
data-dir-rke2=absent
data-dir-longhorn=present
state=absent
EOF
run_teardown
expect_rc 1 "contradictory report: a state=absent that its facts contradict is refused"
expect_contains "data-dir-longhorn=present" "contradictory report: the report names what is left"
expect_helper_never_ran "contradictory report: nothing is stopped or deleted"

# 35. A running cluster with orphan processes left over from an earlier stop still
#     goes through the backup gate: the status report only decides whether there is
#     anything to do, never whether the gate may be skipped.
new_case running-with-orphans
cat >"$CASE/host-status.txt" <<'EOF'
service=active
processes=3
data-dir-rke2=present
data-dir-longhorn=present
state=present
EOF
run_teardown
expect_rc 0 "running with orphan processes: the gate runs and the teardown completes"
expect_status_queried "running with orphan processes: the host was asked first"
expect_contains "is still there" "running with orphan processes: the report says the cluster is there"
expect_contains "is backed up by RecurringJob longhorn-backup-frequent" \
  "running with orphan processes: the backup gate ran"
expect_helper_ran "running with orphan processes: stop, then teardown"

# 36. A helper that cannot answer the status query at all -- one installed before the
#     subcommand existed, or a host that stopped answering.
new_case status-helper-failed
knob host-status fail
run_teardown
expect_rc 1 "helper failure: the run refuses rather than guessing"
expect_contains "status failed on" "helper failure: the report says the query failed"
expect_contains "unknown subcommand: status" "helper failure: the helper's own error is shown"
expect_no_cluster_call "helper failure: no kubeconfig and no cluster call"
expect_helper_never_ran "helper failure: nothing is stopped or deleted"

# 37. Answers this script cannot read: too few lines, and the right shape carrying a
#     state word it does not know. Neither is ever read as torn down.
new_case status-short-report
printf 'state=absent\n' >"$CASE/host-status.txt"
run_teardown
expect_rc 1 "short report: an unreadable report is refused"
expect_contains "did not answer the five key=value lines" "short report: the report says why"
expect_helper_never_ran "short report: nothing is stopped or deleted"

new_case status-unknown-state-word
cat >"$CASE/host-status.txt" <<'EOF'
service=inactive
processes=0
data-dir-rke2=absent
data-dir-longhorn=absent
state=unclear
EOF
run_teardown
expect_rc 1 "unknown state word: refused"
expect_contains "reported state='unclear'" "unknown state word: the report quotes it"
expect_helper_never_ran "unknown state word: nothing is stopped or deleted"

# 38. --skip-backup on a cluster that would otherwise pass the gate: the status and
#     identity checks still run, the backup path does not run at all, and the summary
#     says plainly that nothing was backed up or verified.
new_case skip-backup-explicit
run_teardown --skip-backup
expect_rc 0 "skip backup: the flag tears the cluster down without the gate"
expect_status_queried "skip backup: the host was still asked what it carries"
expect_identity_checked "skip backup: the context and its node were still identified"
expect_identity_before_stop "skip backup: the identity was settled before anything was stopped"
expect_contains "--skip-backup: no backup was taken and no restore readiness was verified" \
  "skip backup: the warning says what was not done"
expect_contains "including every claim an enabled Longhorn backup job protects" \
  "skip backup: the warning names the claims the backup jobs covered"
expect_contains "No backup was taken and no restore readiness was verified: --skip-backup" \
  "skip backup: the summary says no backup was taken"
expect_not_contains "Backed up and verified before the stop" \
  "skip backup: the summary never claims a verified backup"
expect_not_contains "Those backups are in the backup target" \
  "skip backup: the summary implies nothing is restorable"
expect_not_contains "their prepared snapshots are" \
  "skip backup: the summary never mentions prepared snapshots"
expect_not_contains "--skip-backup takes no value" \
  "skip backup: the bare token is accepted, not refused as a valued spelling"
expect_no_backup_api_calls "skip backup: no discovery, Job, index, pair or ledger call was made"
expect_no_backup_crs "skip backup: no Snapshot or Backup CR is written"
expect_helper_ran "skip backup: stop, then teardown"

# 38a. The same cluster without the flag: the gate still runs, so the flag is the only
#      thing that removes it.
new_case skip-backup-absent
run_teardown
expect_rc 0 "no flag: the same fixtures pass the gate"
expect_job_cloned "no flag: the gate still clones the job's CronJob"
expect_contains "Backed up and verified before the stop" \
  "no flag: the summary still names the verified backup"
expect_helper_ran "no flag: stop, then teardown"

# 38b. The flag next to the other options, in either order, is still one plain boolean.
new_case skip-backup-with-target
run_teardown --target aidan@big-boi-desktop --skip-backup
expect_rc 0 "skip backup after --target: the flag parses beside a value option"
expect_no_backup_api_calls "skip backup after --target: the gate still does not run"
expect_helper_ran "skip backup after --target: stop, then teardown"

new_case skip-backup-help
run_teardown --help
expect_rc 0 "help: --help exits 0"
expect_contains "--skip-backup" "help: the flag is documented"
expect_contains "without taking or verifying a backup" \
  "help: the flag's description says what it removes"
expect_no_cluster_call "help: help asks no cluster anything"
expect_helper_never_ran "help: nothing is stopped"

# 39. The checks --skip-backup does not remove: a context pointing at another machine
#     is refused with nothing stopped, and the backup path is never reached either.
new_case skip-backup-wrong-server
context_server_url "https://prod.example:6443"
run_teardown --skip-backup
expect_rc 1 "skip backup with a foreign context: still refused"
expect_contains "those are different machines" \
  "skip backup with a foreign context: the report says the pair mismatched"
expect_no_backup_api_calls "skip backup with a foreign context: no backup call is made"
expect_helper_never_ran "skip backup with a foreign context: nothing is stopped"

new_case skip-backup-wrong-node
cat >"$CASE/nodes.json" <<'JSON'
{"items":[{"metadata":{"name":"some-other-node"}}]}
JSON
run_teardown --skip-backup
expect_rc 1 "skip backup with a foreign node: still refused"
expect_contains "is not the one running on" \
  "skip backup with a foreign node: the report says the cluster is not the target's"
expect_no_backup_api_calls "skip backup with a foreign node: no backup call is made"
expect_helper_never_ran "skip backup with a foreign node: nothing is stopped"

# 40. The host status check is never skipped either: a stopped server with data left is
#     a half-finished teardown whether or not a backup was asked for.
new_case skip-backup-partial-host
cat >"$CASE/host-status.txt" <<'EOF'
service=inactive
processes=0
data-dir-rke2=present
data-dir-longhorn=absent
state=incomplete
EOF
run_teardown --skip-backup
expect_rc 1 "skip backup on a partial host: still refused"
expect_contains "neither running nor confirmed gone" \
  "skip backup on a partial host: the report says why"
expect_contains "data-dir-rke2=present" \
  "skip backup on a partial host: the report names the directory"
expect_no_cluster_call "skip backup on a partial host: no kubeconfig and no cluster call"
expect_helper_never_ran "skip backup on a partial host: nothing is stopped or deleted"

# 41. A cluster the host reports already gone stays a successful no-op with the flag
#     set: there is nothing to back up and nothing to delete either way.
new_case skip-backup-already-torn-down
cat >"$CASE/host-status.txt" <<'EOF'
service=inactive
processes=0
data-dir-rke2=absent
data-dir-longhorn=absent
state=absent
EOF
: >"$CASE/ssh.log"
RC=0
PERSONAL_MONOREPO_LOCATION="$WORK" \
  STAGING_CLUSTER_TEARDOWN_KUBECTL="$CASE/no-such-kubectl" \
  "$SCRIPT" --skip-backup >"$CASE/out.log" 2>&1 || RC=$?
tr -d '\033' <"$CASE/out.log" >"$CASE/clean.log"
expect_rc 0 "skip backup on a gone cluster: the run still succeeds"
expect_contains "is already torn down" "skip backup on a gone cluster: the report says so"
expect_status_queried "skip backup on a gone cluster: the host was asked first"
expect_no_cluster_call "skip backup on a gone cluster: still no kubeconfig needed"
expect_helper_never_ran "skip backup on a gone cluster: nothing is stopped or torn down"

# 42. --skip-backup is a bare token. The shared parser reads a --long=value spelling as
#     the flag being set and drops the value, so `--skip-backup=false` would arm the
#     bypass; every valued spelling is refused before the host is asked anything.
new_case skip-backup-valued-false
run_teardown --skip-backup=false
expect_rc 2 "skip backup=false: refused"
expect_contains "--skip-backup takes no value" \
  "skip backup=false: the report says the flag takes no value"
expect_contains "'--skip-backup=false' is refused" \
  "skip backup=false: the report quotes the spelling it refused"
expect_contains "pass --skip-backup on its own to skip the gate" \
  "skip backup=false: the report says what to do instead"
expect_host_never_contacted "skip backup=false: the host was never contacted"
expect_no_cluster_call "skip backup=false: no kubeconfig and no cluster call"
expect_no_backup_api_calls "skip backup=false: no backup or teardown API call was made"
expect_helper_never_ran "skip backup=false: nothing is stopped or torn down"

new_case skip-backup-valued-true
run_teardown --skip-backup=true
expect_rc 2 "skip backup=true: refused"
expect_contains "'--skip-backup=true' is refused" \
  "skip backup=true: the report quotes the spelling it refused"
expect_host_never_contacted "skip backup=true: the host was never contacted"
expect_no_cluster_call "skip backup=true: no kubeconfig and no cluster call"
expect_helper_never_ran "skip backup=true: nothing is stopped or torn down"

new_case skip-backup-valued-empty
run_teardown --skip-backup=
expect_rc 2 "skip backup with an empty value: refused"
expect_contains "'--skip-backup=' is refused" \
  "skip backup with an empty value: the report quotes the spelling it refused"
expect_host_never_contacted "skip backup with an empty value: the host was never contacted"
expect_no_cluster_call "skip backup with an empty value: no kubeconfig and no cluster call"
expect_helper_never_ran "skip backup with an empty value: nothing is stopped or torn down"

# 42a. A valued spelling is refused beside the other options too, in either order: the
#      refusal does not depend on the flag being the first argument.
new_case skip-backup-valued-with-target
run_teardown --target aidan@big-boi-desktop --skip-backup=false
expect_rc 2 "skip backup=false after --target: refused"
expect_contains "'--skip-backup=false' is refused" \
  "skip backup=false after --target: the report quotes the spelling it refused"
expect_host_never_contacted "skip backup=false after --target: the host was never contacted"
expect_no_cluster_call "skip backup=false after --target: no cluster call is made"
expect_helper_never_ran "skip backup=false after --target: nothing is stopped or torn down"

# 42b. The bare token is still one plain boolean ahead of a value option.
new_case skip-backup-before-target
run_teardown --skip-backup --target aidan@big-boi-desktop
expect_rc 0 "skip backup before --target: the flag parses ahead of a value option"
expect_no_backup_api_calls "skip backup before --target: the gate still does not run"
expect_helper_ran "skip backup before --target: stop, then teardown"

printf '\nstaging-cluster-teardown harness: %d checks, %d failed\n' "$checks" "$failures"
if [[ "$failures" -ne 0 ]]; then
  # The check runner keeps only the tail of this harness's output, so the summary
  # is one line of names plus, per failing case, the last lines that case printed:
  # a full per-check dump would push the reason off the end of the log.
  printf 'failed: %s\n' "${FAILED_CHECKS[*]}"
  first=1
  for case_dir in "${FAILED_CASES[@]}"; do
    if [[ "$first" -eq 1 ]]; then
      first=0
      printf 'case %s (last lines):\n' "${case_dir##*/}"
      grep -v '^$' "$case_dir/clean.log" 2>/dev/null | tail -n 18 || true
      continue
    fi
    hint="$(grep -v '^$' "$case_dir/clean.log" 2>/dev/null | tail -n 2 | tr '\n' '|' || true)"
    printf 'case %s: %s\n' "${case_dir##*/}" "${hint:0:240}"
  done
  exit 1
fi
exit 0
