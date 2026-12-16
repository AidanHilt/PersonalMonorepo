#!/bin/bash
# Harness for backup-stack-tests, run as the flake check
# "backup-stack-tests-test" (see mkTest in nix/scripts/flake.nix).
#
# It runs the REAL built script ($SCRIPT_PACKAGE/bin/backup-stack-tests), and
# the only thing faked is the cluster: BACKUP_STACK_TESTS_KUBECTL points the
# script at the kubectl stand-in assembled below, which logs every API call,
# keeps every manifest it is applied, and models the two API behaviours the
# script has to survive:
#
#   - a RecurringJob the Longhorn 1.8 datastore rejects ("invalid job Name
#     empty"), which must fail tier1's gate and skip the dependent scratch-PVC
#     backup drill instead of waiting for a backup nothing will start;
#   - a Pod applied onto an existing name, which the API rejects because a
#     pod's env is immutable - so a fixture pod has to be named per run, or a
#     leftover one from an earlier run fails the run instead of being reused.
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
# STUB_COUNTER and STUB_APPLIES are set by the harness; STUB_REJECT_RECURRING_JOB
# decides whether a RecurringJob apply comes back rejected.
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
  ;;
get)
  case "$resource" in
  namespace)
    printf '%s\n' "${name:-$ns}"
    ;;
  recurringjobs.longhorn.io)
    if [[ -n "$name" ]]; then
      printf '{"metadata":{"name":"%s"},"spec":{"enabled":true}}\n' "$name"
    else
      echo '{"items":[]}'
    fi
    ;;
  pvc)
    case "$*" in
    *volumeName*) echo "pvc-claim-uid" ;;
    *metadata.uid*) echo "claim-uid" ;;
    *) echo "Bound" ;;
    esac
    ;;
  pv)
    case "$*" in
    *volumeHandle*) echo "vol-1" ;;
    *) echo "driver.longhorn.io" ;;
    esac
    ;;
  backups.longhorn.io)
    # The run records the completed-backup count before it writes its marker and
    # then waits for one more: the first read sees an empty history, every later
    # read one completed backup of vol-1.
    seen=$(($(cat "$STUB_STATE") + 1))
    printf '%s\n' "$seen" >"$STUB_STATE"
    if [[ "$seen" -le 1 ]]; then
      echo '{"items":[]}'
    else
      echo '{"items":[{"status":{"volumeName":"vol-1","state":"Completed"}}]}'
    fi
    ;;
  pods)
    case "$ns" in
    seaweedfs) echo '{"items":[{"metadata":{"name":"seaweedfs-filer-0"}}]}' ;;
    postgres)
      echo '{"items":[{"metadata":{"name":"postgres-1","labels":{"cnpg.io/cluster":"postgres-cluster","cnpg.io/instanceRole":"primary"}}}]}'
      ;;
    *) echo '{"items":[]}' ;;
    esac
    ;;
  pod)
    echo "Succeeded"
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
  printf 'BLOB-SHA256=deadbeef\nMARKER=backup-stack-tests stub marker\nWRITER-OK\nCANARY-OK\nPURGED\n'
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
  sc_reject_recurring_job=false
  : >"$sc_log"
  : >"$sc_objects"
  : >"$sc_state"
  : >"$sc_plain"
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
    STUB_REJECT_RECURRING_JOB="$sc_reject_recurring_job" \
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

scenario_manifest_names
scenario_rejected_job
scenario_stale_writer_pod

if [[ "$failures" -ne 0 ]]; then
  printf '%s assertion(s) failed\n' "$failures" >&2
  exit 1
fi

printf 'backup-stack-tests: all assertions passed\n'
