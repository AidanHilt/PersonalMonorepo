#!/bin/bash
# Harness for utm-macos-test: the fixture osascript below is the only UTM it
# talks to, and the only source of host facts.

set -uo pipefail

failures=0

fail() {
  failures=$((failures + 1))
  printf 'FAIL: %s\n' "$*" >&2
  return 0
}

assert_status() {
  local actual="$1" expected="$2" label="$3"
  if [[ "$actual" != "$expected" ]]; then
    fail "$label: expected exit $expected, got $actual"
  fi
  return 0
}

assert_output_contains() {
  local file="$1" needle="$2" label="$3"
  if ! grep -q -F -- "$needle" "$file"; then
    fail "$label: expected '$needle' in the output; it was:"
    cat -- "$file" >&2
  fi
  return 0
}

assert_actions() {
  local expected="$1" label="$2" actual
  actual="$(grep '^ACTION ' "$LOG" | cut -d' ' -f2- || true)"
  if [[ "$actual" != "$expected" ]]; then
    fail "$label: recorded actions differ
--- expected ---
$expected
--- actual ---
$actual"
  fi
  return 0
}

assert_no_action() {
  local action="$1" label="$2"
  if grep -q -x -F -- "ACTION $action" "$LOG"; then
    fail "$label: unexpected $action call"
  fi
  return 0
}

assert_arg() {
  local value="$1" label="$2"
  if ! grep -q -x -F -- "ARG $value" "$LOG"; then
    fail "$label: expected the literal argument '$value'; recorded:"
    cat -- "$LOG" >&2
  fi
  return 0
}

assert_state_has() {
  local line="$1" label="$2"
  if ! grep -q -x -F -- "$line" "$STATE_FILE" 2>/dev/null; then
    fail "$label: state lacks '$line'"
  fi
  return 0
}

assert_state_lacks() {
  local line="$1" label="$2"
  if grep -q -x -F -- "$line" "$STATE_FILE" 2>/dev/null; then
    fail "$label: state still holds '$line'"
  fi
  return 0
}

assert_vm_ids() {
  local expected="$1" label="$2" actual
  actual="$(cut -f1 "$VMS_FILE" | tr '\n' ' ' || true)"
  if [[ "${actual% }" != "$expected" ]]; then
    fail "$label: UTM fixture VM ids differ: expected '$expected', got '${actual% }'"
  fi
  return 0
}

VMS_BOTH_STOPPED=$'tmpl-1\tutm-macos-template\tstopped\ntest-1\tutm-macos-test\tstopped'
VMS_BOTH_STARTED=$'tmpl-1\tutm-macos-template\tstarted\ntest-1\tutm-macos-test\tstarted'
VMS_TEMPLATE_ONLY=$'tmpl-1\tutm-macos-template\tstopped'
VMS_TEST_RUNNING=$'tmpl-1\tutm-macos-template\tstopped\ntest-1\tutm-macos-test\tstarted'
VMS_TEMPLATE_RENAMED=$'tmpl-1\trenamed\tstopped'
STATE_NO_TEST=$'template_name=utm-macos-template\ntemplate_id=tmpl-1\ntemplate_prepared=true'
STATE_PREPARED=$'template_name=utm-macos-template\ntemplate_id=tmpl-1\ntemplate_prepared=true\ntest_name=utm-macos-test\ntest_id=test-1'
STATE_TEMPLATE_AS_TEST=$'template_name=utm-macos-template\ntemplate_id=test-1\ntemplate_prepared=true\ntest_name=utm-macos-test\ntest_id=test-1'
STATE_UNPREPARED=$'template_name=utm-macos-template\ntemplate_id=tmpl-1\ntemplate_prepared=false'

ROOT="$(mktemp -d)"
STUB="$ROOT/osascript"
LOG="$ROOT/calls.log"
VMS_FILE="$ROOT/vms"
COUNTER="$ROOT/counter"
SEQUENCE="$ROOT/sequence"
STATE_DIR="$ROOT/state"
STATE_FILE="$STATE_DIR/state"
IPSW="$ROOT/UniversalMac.ipsw"
SCRIPT="${SCRIPT_UNDER_TEST:-}/bin/utm-macos-test"

cleanup() {
  rm -rf -- "$ROOT"
}
trap cleanup EXIT

if [[ -z "${SCRIPT_UNDER_TEST:-}" || -z "${SCRIPT_SOURCE_DIR:-}" ]]; then
  printf '%s\n' 'utm-macos-test: the harness needs SCRIPT_UNDER_TEST and SCRIPT_SOURCE_DIR' >&2
  exit 1
fi

printf 'fixture ipsw\n' >"$IPSW"
mkdir -p "$STATE_DIR"
{
  printf '#!%s\n' "$BASH"
  cat -- "$SCRIPT_SOURCE_DIR/osascript-mock"
} >"$STUB"
chmod 0755 "$STUB"

export UTM_MACOS_TEST_OSASCRIPT="$STUB"
export UTM_MACOS_TEST_STATE_DIR="$STATE_DIR"
export UTM_MACOS_TEST_INSTALL_POLL_SECONDS=0
export UTM_MACOS_TEST_INSTALL_POLL_ATTEMPTS=3
export UTM_MACOS_TEST_STOP_POLL_SECONDS=0
export UTM_MACOS_TEST_STOP_POLL_ATTEMPTS=2
export FAKE_UTM_LOG="$LOG"
export FAKE_UTM_VMS_FILE="$VMS_FILE"
export FAKE_UTM_COUNTER_FILE="$COUNTER"
export FAKE_UTM_SEQUENCE_FILE="$SEQUENCE"
export FAKE_UTM_ARCH="arm64"
export FAKE_UTM_CPUS="8"
export FAKE_UTM_PRODUCT="macOS"
export FAKE_UTM_OS_VERSION="14.5"
export FAKE_UTM_UTM_VERSION="4.6.1"

fixture() {
  local vms="$1" sequence="$2" state="${3:-}" step
  : >"$LOG"
  : >"$COUNTER"
  : >"$VMS_FILE"
  : >"$SEQUENCE"
  rm -f "$STATE_FILE"
  mkdir -p "$STATE_DIR"
  if [[ -n "$vms" ]]; then printf '%s\n' "$vms" >"$VMS_FILE"; fi
  for step in $sequence; do printf '%s\n' "$step" >>"$SEQUENCE"; done
  if [[ -n "$state" ]]; then printf '%s\n' "$state" >"$STATE_FILE"; fi
}

run_script() {
  local out="$1" input="$2" status=0
  shift 2
  local -a overrides=()
  while [[ "$#" -gt 0 && "$1" != "--" ]]; do
    overrides+=("$1")
    shift
  done
  if [[ "$#" -gt 0 ]]; then
    shift
  fi
  : >"$LOG"
  if printf '%s' "$input" | env ${overrides[@]+"${overrides[@]}"} "$SCRIPT" "$@" >"$out" 2>&1; then
    status=0
  else
    status=$?
  fi
  printf '%s\n' "$status"
}

scenario_usage() {
  local out="$ROOT/usage.out" status
  fixture "" "1"
  status="$(run_script "$out" "" -- --help)"
  assert_status "$status" 0 "--help"
  assert_output_contains "$out" "COMMAND" "--help: the COMMAND positional"
  assert_actions "" "--help: no automation call"

  status="$(run_script "$out" "")"
  assert_status "$status" 2 "no command"
  assert_output_contains "$out" "Missing required argument: COMMAND" "no command: the parse error"

  status="$(run_script "$out" "" -- frobnicate)"
  assert_status "$status" 2 "unknown command"
  assert_output_contains "$out" "Unknown command: frobnicate" "unknown command: the error"
  assert_actions "" "unknown command: no automation call"
}

scenario_argument_validation() {
  local out="$ROOT/args.out" status
  fixture "" "1"
  status="$(run_script "$out" "" -- create-template)"
  assert_status "$status" 2 "missing ipsw"
  assert_output_contains "$out" "--ipsw-path is required" "missing ipsw: the error"

  status="$(run_script "$out" "" -- create-template --ipsw-path "$ROOT/absent.ipsw")"
  assert_status "$status" 1 "absent ipsw"
  assert_output_contains "$out" "is not a regular file" "absent ipsw: the error"

  status="$(run_script "$out" "" -- create-template --ipsw-path "$IPSW" --memory-mib 0)"
  assert_status "$status" 2 "zero memory"
  assert_output_contains "$out" "--memory-mib must be a positive integer" "zero memory: the error"

  status="$(run_script "$out" "" -- create-template --ipsw-path "$IPSW" --disk-mib 4096x)"
  assert_status "$status" 2 "malformed disk"
  assert_output_contains "$out" "--disk-mib must be a positive integer" "malformed disk: the error"

  status="$(run_script "$out" "" -- create-template --ipsw-path "$IPSW" --cpu-cores -2)"
  assert_status "$status" 2 "negative cores"
  assert_output_contains "$out" "--cpu-cores must be a positive integer" "negative cores: the error"

  status="$(run_script "$out" "" -- mark-prepared extra)"
  assert_status "$status" 2 "unexpected argument"
  assert_output_contains "$out" "Unexpected argument: extra" "unexpected argument: the parse error"
  assert_no_action create-template-vm "argument validation: nothing created"
}

scenario_host_guards() {
  local out="$ROOT/host.out" status
  fixture "" "1"
  status="$(run_script "$out" "" FAKE_UTM_ARCH=x86_64 -- create-template --ipsw-path "$IPSW")"
  assert_status "$status" 1 "intel host"
  assert_output_contains "$out" "needs Apple Silicon" "intel host: the error"
  assert_no_action create-template-vm "intel host: nothing created"

  status="$(run_script "$out" "" FAKE_UTM_OS_VERSION=11.7 -- create-template --ipsw-path "$IPSW")"
  assert_status "$status" 1 "old macOS"
  assert_output_contains "$out" "needs macOS 12 or newer" "old macOS: the error"

  status="$(run_script "$out" "" FAKE_UTM_UTM_VERSION= -- create-template --ipsw-path "$IPSW")"
  assert_status "$status" 1 "UTM without automation"
  assert_output_contains "$out" "does not support AppleScript automation" "UTM without automation: the error"
  assert_no_action create-template-vm "UTM without automation: nothing created"
}

scenario_create_template() {
  local out="$ROOT/create.out" status
  fixture "" "0 0.5 1"
  status="$(run_script "$out" "" -- create-template --ipsw-path "$IPSW")"
  assert_status "$status" 0 "create-template"
  assert_actions $'host-info\nutm-version\nlist-vms\ncreate-template-vm\ninstall\ninstall-progress\ninstall-progress\ninstall-progress' "create-template"
  assert_arg "utm-macos-template" "create-template: default template name"
  assert_arg "$IPSW" "create-template: the ipsw path"
  assert_arg "8192" "create-template: default memory"
  assert_arg "4" "create-template: half of 8 physical cores"
  assert_arg "65536" "create-template: default disk"
  assert_state_has "template_name=utm-macos-template" "create-template: recorded name"
  assert_state_has "template_id=fixture-vm-1" "create-template: recorded id"
  assert_state_has "template_prepared=false" "create-template: not prepared yet"
  assert_output_contains "$out" "NOT prepared yet" "create-template: readiness is not claimed"

  fixture "" "1"
  status="$(run_script "$out" "" FAKE_UTM_CPUS=1 -- create-template --ipsw-path "$IPSW")"
  assert_status "$status" 0 "single core host"
  assert_arg "1" "single core host: cores clamp to 1"

  fixture "" "1"
  status="$(run_script "$out" "" FAKE_UTM_CPUS=3 -- create-template --ipsw-path "$IPSW")"
  assert_status "$status" 0 "three core host"
  assert_arg "1" "three core host: half rounds down, clamped to 1"
}

scenario_create_template_overrides_and_quoting() {
  local out="$ROOT/override.out" status
  local name="Weird Name \$(touch pwned) 'quoted' <tag>"
  local ipsw="$ROOT/with space.ipsw"
  printf 'fixture ipsw\n' >"$ipsw"
  fixture "" "1"
  status="$(run_script "$out" "" -- create-template --ipsw-path "$ipsw" --template-name "$name" \
    --memory-mib 4096 --cpu-cores 6 --disk-mib 20480)"
  assert_status "$status" 0 "overrides"
  assert_arg "$name" "overrides: the template name is one literal argument"
  assert_arg "$ipsw" "overrides: the ipsw path keeps its space"
  assert_arg "4096" "overrides: memory"
  assert_arg "6" "overrides: cores"
  assert_arg "20480" "overrides: disk"
  assert_state_has "template_name=$name" "overrides: recorded name"
  if [[ -e "$ROOT/pwned" || -e "pwned" ]]; then
    fail "quoting: the template name was evaluated by a shell"
  fi
}

scenario_create_template_protection() {
  local out="$ROOT/protect.out" status
  fixture $'other-1\tutm-macos-template\tstopped' "1"
  status="$(run_script "$out" "" -- create-template --ipsw-path "$IPSW")"
  assert_status "$status" 1 "unmanaged name collision"
  assert_output_contains "$out" "already exists (other-1)" "unmanaged name collision: the error"
  assert_no_action create-template-vm "unmanaged name collision: nothing created"

  fixture $'other-1\tutm-macos-template\tstopped\nother-2\tutm-macos-template\tstopped' "1"
  status="$(run_script "$out" "" -- create-template --ipsw-path "$IPSW")"
  assert_status "$status" 1 "ambiguous name"
  assert_output_contains "$out" "More than one UTM virtual machine" "ambiguous name: the error"

  fixture "$VMS_TEMPLATE_ONLY" "1" "$STATE_NO_TEST"
  status="$(run_script "$out" "" -- create-template --ipsw-path "$IPSW")"
  assert_status "$status" 1 "template already recorded"
  assert_output_contains "$out" "is never overwritten" "template already recorded: the error"
  assert_no_action create-template-vm "template already recorded: nothing created"
  assert_no_action delete "template already recorded: nothing deleted"
}

scenario_install_failures() {
  local out="$ROOT/install.out" status
  fixture "" "0.4 fail"
  status="$(run_script "$out" "" -- create-template --ipsw-path "$IPSW")"
  assert_status "$status" 1 "install failure"
  assert_output_contains "$out" "the install reported a failure" "install failure: the error"
  assert_state_has "template_id=fixture-vm-1" "install failure: the created template is still recorded"
  assert_no_action delete "install failure: the template is not deleted"

  fixture "" "0.1 0.2 0.3"
  status="$(run_script "$out" "" -- create-template --ipsw-path "$IPSW")"
  assert_status "$status" 1 "install timeout"
  assert_output_contains "$out" "had not finished after 3" "install timeout: the error"
  assert_no_action delete "install timeout: the template is not deleted"
}

scenario_mark_prepared() {
  local out="$ROOT/prepared.out" status
  fixture "$VMS_TEMPLATE_ONLY" "1"
  status="$(run_script "$out" "" -- mark-prepared)"
  assert_status "$status" 1 "mark-prepared without state"
  assert_output_contains "$out" "No template is recorded" "mark-prepared without state: the error"

  fixture "$VMS_BOTH_STARTED" "1" "$STATE_UNPREPARED"
  status="$(run_script "$out" "" -- mark-prepared)"
  assert_status "$status" 1 "mark-prepared while running"
  assert_output_contains "$out" "is not stopped" "mark-prepared while running: the error"
  assert_state_lacks "template_prepared=true" "mark-prepared while running: not marked"

  fixture "$VMS_TEMPLATE_RENAMED" "1" "$STATE_UNPREPARED"
  status="$(run_script "$out" "" -- mark-prepared)"
  assert_status "$status" 1 "mark-prepared after a rename"
  assert_output_contains "$out" "is now named 'renamed'" "mark-prepared after a rename: the error"

  fixture "test-1	utm-macos-test	stopped" "1" "$STATE_UNPREPARED"
  status="$(run_script "$out" "" -- mark-prepared)"
  assert_status "$status" 1 "mark-prepared with the template gone"
  assert_output_contains "$out" "is gone from UTM" "mark-prepared with the template gone: the error"

  fixture "$VMS_TEMPLATE_ONLY" "1" "$STATE_UNPREPARED"
  status="$(run_script "$out" "" -- mark-prepared)"
  assert_status "$status" 0 "mark-prepared"
  assert_state_has "template_prepared=true" "mark-prepared: recorded"
  assert_output_contains "$out" "marked prepared" "mark-prepared: the report"
}

scenario_create_vm() {
  local out="$ROOT/create-vm.out" status
  fixture "$VMS_TEMPLATE_ONLY" "1" "$STATE_UNPREPARED"
  status="$(run_script "$out" "" -- create-vm)"
  assert_status "$status" 1 "create-vm before preparation"
  assert_output_contains "$out" "is not marked prepared" "create-vm before preparation: the error"
  assert_no_action duplicate "create-vm before preparation: nothing cloned"

  fixture $'tmpl-1\tutm-macos-template\tstopped\nstranger\tutm-macos-test\tstopped' "1" "$STATE_NO_TEST"
  status="$(run_script "$out" "" -- create-vm)"
  assert_status "$status" 1 "create-vm with an unmanaged name collision"
  assert_output_contains "$out" "already exists (stranger)" "create-vm collision: the error"
  assert_no_action duplicate "create-vm collision: nothing cloned"

  fixture "$VMS_BOTH_STOPPED" "1" "$STATE_PREPARED"
  status="$(run_script "$out" "" -- create-vm)"
  assert_status "$status" 1 "create-vm with a managed test VM"
  assert_output_contains "$out" "is already recorded" "create-vm already managed: the error"
  assert_no_action duplicate "create-vm already managed: nothing cloned"

  fixture "$VMS_TEMPLATE_ONLY" "1" "$STATE_NO_TEST"
  status="$(run_script "$out" "" -- create-vm --vm-name "utm-macos-test copy")"
  assert_status "$status" 0 "create-vm"
  assert_arg "tmpl-1" "create-vm: the template id"
  assert_arg "utm-macos-test copy" "create-vm: the overridden name"
  assert_state_has "test_id=fixture-vm-1" "create-vm: recorded id"
  assert_state_has "test_name=utm-macos-test copy" "create-vm: recorded name"
}

scenario_destroy_refusals() {
  local out="$ROOT/destroy.out" status
  fixture "$VMS_BOTH_STOPPED" "1" "$STATE_PREPARED"
  status="$(run_script "$out" $'n\n' -- destroy)"
  assert_status "$status" 1 "destroy refused"
  assert_output_contains "$out" "Refused; nothing was changed" "destroy refused: the refusal"
  assert_output_contains "$out" "Target: test VM utm-macos-test (test-1)" "destroy refused: the target is printed"
  assert_no_action stop "destroy refused: no stop"
  assert_no_action delete "destroy refused: no delete"
  assert_state_has "test_id=test-1" "destroy refused: state intact"

  status="$(run_script "$out" "" -- destroy)"
  assert_status "$status" 1 "destroy at end of input"
  assert_output_contains "$out" "No confirmation could be read" "destroy at end of input: the error"
  assert_no_action delete "destroy at end of input: no delete"

  fixture "$VMS_BOTH_STOPPED" "1" "$STATE_NO_TEST"
  status="$(run_script "$out" $'y\n' -- destroy)"
  assert_status "$status" 1 "destroy without a recorded test VM"
  assert_output_contains "$out" "nothing to destroy" "destroy without a recorded test VM: the error"
  assert_no_action delete "destroy without a recorded test VM: no delete"

  fixture $'tmpl-1\tutm-macos-template\tstopped\nstranger\tutm-macos-test\tstopped' "1" "$STATE_PREPARED"
  status="$(run_script "$out" $'y\n' -- destroy)"
  assert_status "$status" 1 "destroy with an unknown recorded id"
  assert_output_contains "$out" "is gone from UTM" "destroy with an unknown recorded id: the error"
  assert_no_action delete "destroy with an unknown recorded id: no delete"

  fixture "$VMS_BOTH_STOPPED" "1" "$STATE_TEMPLATE_AS_TEST"
  status="$(run_script "$out" $'y\n' -- destroy)"
  assert_status "$status" 1 "destroy with the template id as the target"
  assert_output_contains "$out" "refusing to delete the template" "destroy with the template id as the target: the error"
  assert_no_action delete "destroy with the template id as the target: no delete"
}

scenario_destroy_running_vm() {
  local out="$ROOT/destroy-run.out" status
  fixture "$VMS_BOTH_STARTED" "1" "$STATE_PREPARED"
  status="$(run_script "$out" $'y\n' -- destroy)"
  assert_status "$status" 0 "destroy a running test VM"
  assert_actions $'list-vms\nvm-status\nstop\nvm-status\ndelete\nlist-vms' "destroy a running test VM"
  assert_vm_ids "tmpl-1" "destroy a running test VM: the template survives"
  assert_state_lacks "test_id=test-1" "destroy a running test VM: state cleared"
  assert_state_has "template_id=tmpl-1" "destroy a running test VM: template still recorded"
  assert_output_contains "$out" "Deleted test VM utm-macos-test (test-1)" "destroy a running test VM: the report"
}

scenario_destroy_failures() {
  local out="$ROOT/stop.out" status
  fixture "$VMS_BOTH_STARTED" "1" "$STATE_PREPARED"
  status="$(run_script "$out" $'y\n' FAKE_UTM_STOP_IGNORED=1 -- destroy)"
  assert_status "$status" 1 "stop ignored"
  assert_output_contains "$out" "did not stop" "stop ignored: the error"
  assert_no_action delete "stop ignored: no delete"
  assert_state_has "test_id=test-1" "stop ignored: state intact"

  fixture "$VMS_BOTH_STOPPED" "1" "$STATE_PREPARED"
  status="$(run_script "$out" $'y\n' FAKE_UTM_DELETE_IGNORED=1 -- destroy)"
  assert_status "$status" 1 "delete ignored"
  assert_output_contains "$out" "still lists it" "delete ignored: the error"
  assert_state_has "test_id=test-1" "delete ignored: state intact"
}

scenario_recreate() {
  local out="$ROOT/recreate.out" status
  fixture "$VMS_BOTH_STOPPED" "1" "$STATE_UNPREPARED"
  status="$(run_script "$out" $'y\n' -- recreate)"
  assert_status "$status" 1 "recreate without a prepared template"
  assert_output_contains "$out" "nothing was deleted" "recreate without a prepared template: the error"
  assert_no_action delete "recreate without a prepared template: no delete"

  fixture "test-1	utm-macos-test	stopped" "1" "$STATE_PREPARED"
  status="$(run_script "$out" $'y\n' -- recreate)"
  assert_status "$status" 1 "recreate with the template gone"
  assert_output_contains "$out" "is gone from UTM" "recreate with the template gone: the error"
  assert_no_action delete "recreate with the template gone: no delete"
  assert_no_action duplicate "recreate with the template gone: nothing cloned"

  fixture "$VMS_BOTH_STOPPED" "1" "$STATE_PREPARED"
  status="$(run_script "$out" $'n\n' -- recreate)"
  assert_status "$status" 1 "recreate refused"
  assert_no_action delete "recreate refused: no delete"
  assert_no_action duplicate "recreate refused: nothing cloned"

  fixture "$VMS_TEST_RUNNING" "1" "$STATE_PREPARED"
  status="$(run_script "$out" $'y\n' -- recreate)"
  assert_status "$status" 0 "recreate"
  assert_actions $'list-vms\nvm-status\nvm-status\nstop\nvm-status\ndelete\nlist-vms\nduplicate' "recreate"
  assert_arg "test-1" "recreate: the deleted test VM"
  assert_arg "tmpl-1" "recreate: the cloned template"
  assert_vm_ids "tmpl-1 fixture-vm-1" "recreate: one fresh test VM"
  assert_state_has "test_id=fixture-vm-1" "recreate: the new id is recorded"
  assert_state_has "template_id=tmpl-1" "recreate: the template is still recorded"
  assert_output_contains "$out" "Created test VM utm-macos-test (fixture-vm-1)" "recreate: the report"
}

scenario_usage
scenario_argument_validation
scenario_host_guards
scenario_create_template
scenario_create_template_overrides_and_quoting
scenario_create_template_protection
scenario_install_failures
scenario_mark_prepared
scenario_create_vm
scenario_destroy_refusals
scenario_destroy_running_vm
scenario_destroy_failures
scenario_recreate

if [[ "$failures" -ne 0 ]]; then
  printf '%s assertion(s) failed\n' "$failures" >&2
  exit 1
fi

printf '%s\n' 'utm-macos-test: all assertions passed'
