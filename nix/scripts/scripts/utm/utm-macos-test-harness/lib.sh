#!/bin/bash
# Harness scaffolding for this script's test scenarios: fixtures, the run wrapper, assertions.

failures="${failures:-0}"
ROOT="${ROOT:-}"
STUB="${STUB:-}"
UTMCTL_STUB="${UTMCTL_STUB:-}"
LOG="${LOG:-}"
SCRIPT_LOG="${SCRIPT_LOG:-}"
VMS_FILE="${VMS_FILE:-}"
COUNTER="${COUNTER:-}"
SEQUENCE="${SEQUENCE:-}"
IP_SEQUENCE="${IP_SEQUENCE:-}"
SHARES_FILE="${SHARES_FILE:-}"
STDIN_FILE="${STDIN_FILE:-}"
STATE_DIR="${STATE_DIR:-}"
STATE_FILE="${STATE_FILE:-}"
SCRIPT="${SCRIPT:-}"
SCRIPT_UNDER_TEST="${SCRIPT_UNDER_TEST:-}"
SCRIPT_SOURCE_DIR="${SCRIPT_SOURCE_DIR:-}"

#shellcheck disable=SC2329
fail() {
  failures=$((failures + 1))
  printf 'FAIL: %s\n' "$*" >&2
  return 0
}

#shellcheck disable=SC2329
assert_status() {
  local actual="$1" expected="$2" label="$3"
  if [[ "$actual" != "$expected" ]]; then
    fail "$label: expected exit $expected, got $actual"
  fi
  return 0
}

#shellcheck disable=SC2329
assert_output_contains() {
  local file="$1" needle="$2" label="$3"
  if ! grep -q -F -- "$needle" "$file"; then
    fail "$label: expected '$needle' in the output; it was:"
    cat -- "$file" >&2
  fi
  return 0
}

#shellcheck disable=SC2329
assert_output_lacks() {
  local file="$1" needle="$2" label="$3"
  if grep -q -F -- "$needle" "$file"; then
    fail "$label: '$needle' must not appear in the output; it was:"
    cat -- "$file" >&2
  fi
  return 0
}

#shellcheck disable=SC2329
assert_output_is() {
  local file="$1" expected="$2" label="$3" actual
  actual="$(cat -- "$file")"
  if [[ "$actual" != "$expected" ]]; then
    fail "$label: expected the output to be exactly '$expected', got '$actual'"
  fi
  return 0
}

#shellcheck disable=SC2329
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

#shellcheck disable=SC2329
assert_no_action() {
  local action="$1" label="$2"
  if grep -q -x -F -- "ACTION $action" "$LOG"; then
    fail "$label: unexpected $action call"
  fi
  return 0
}

#shellcheck disable=SC2329
assert_arg() {
  local value="$1" label="$2"
  if ! grep -q -x -F -- "ARG $value" "$LOG"; then
    fail "$label: expected the literal argument '$value'; recorded:"
    cat -- "$LOG" >&2
  fi
  return 0
}

#shellcheck disable=SC2329
assert_script_contains() {
  local needle="$1" label="$2"
  if ! grep -q -F -- "$needle" "$SCRIPT_LOG"; then
    fail "$label: expected UTM to be sent AppleScript containing '$needle'; it was sent:"
    cat -- "$SCRIPT_LOG" >&2
  fi
  return 0
}

#shellcheck disable=SC2329
assert_state_has() {
  local line="$1" label="$2"
  if ! grep -q -x -F -- "$line" "$STATE_FILE" 2>/dev/null; then
    fail "$label: state lacks '$line'"
  fi
  return 0
}

#shellcheck disable=SC2329
assert_state_lacks() {
  local line="$1" label="$2"
  if grep -q -x -F -- "$line" "$STATE_FILE" 2>/dev/null; then
    fail "$label: state still holds '$line'"
  fi
  return 0
}

#shellcheck disable=SC2329
assert_vm_ids() {
  local expected="$1" label="$2" actual
  actual="$(cut -f1 "$VMS_FILE" | tr '\n' ' ' || true)"
  if [[ "${actual% }" != "$expected" ]]; then
    fail "$label: UTM fixture VM ids differ: expected '$expected', got '${actual% }'"
  fi
  return 0
}

#shellcheck disable=SC2329
assert_file_is() {
  local file="$1" expected="$2" label="$3" actual
  actual="$(cat -- "$file" 2>/dev/null)"
  if [[ "$actual" != "$expected" ]]; then
    fail "$label: expected $file to hold '$expected', got '$actual'"
  fi
  return 0
}

# A refused clone: nothing is recorded, deleted or started, and the outcome is
# never reported as "the VM was not created".
#shellcheck disable=SC2329
assert_clone_refused() {
  local label="$1" needle="$2" vms="$3" state="$4" out="$ROOT/clone.out" status
  shift 4
  fixture "$vms" "false:1" "$state"
  status="$(run_script "$out" "" "$@" -- create-vm)"
  assert_status "$status" 1 "$label"
  assert_output_contains "$out" "$needle" "$label: the refusal"
  assert_output_lacks "$out" "was not created" "$label: no claim that the clone was not created"
  assert_no_action delete "$label: nothing is deleted"
  assert_no_action start "$label: nothing is started"
  if grep -q -e '^test_id=' -e '^test_provision=' "$STATE_FILE" 2>/dev/null; then
    fail "$label: a clone was recorded"
  fi
  return 0
}

#shellcheck disable=SC2329
harness_cleanup() {
  rm -rf -- "$ROOT"
}

#shellcheck disable=SC2329
harness_init() {
  if [[ -z "${SCRIPT_UNDER_TEST:-}" || -z "${SCRIPT_SOURCE_DIR:-}" ]]; then
    printf '%s\n' 'utm-macos-test: the harness needs SCRIPT_UNDER_TEST and SCRIPT_SOURCE_DIR' >&2
    exit 1
  fi
  SCRIPT="${SCRIPT_UNDER_TEST}/bin/utm-macos-test"
  ROOT="$(mktemp -d)"
  STUB="$ROOT/osascript"
  UTMCTL_STUB="$ROOT/utmctl"
  LOG="$ROOT/calls.log"
  SCRIPT_LOG="$ROOT/scripts.log"
  VMS_FILE="$ROOT/vms"
  COUNTER="$ROOT/counter"
  SEQUENCE="$ROOT/sequence"
  IP_SEQUENCE="$ROOT/ip-sequence"
  SHARES_FILE="$ROOT/shares"
  STDIN_FILE="$ROOT/utmctl-stdin"
  STATE_DIR="$ROOT/state"
  STATE_FILE="$STATE_DIR/state"
  trap harness_cleanup EXIT
  mkdir -p "$STATE_DIR"
  {
    printf '#!%s\n' "$BASH"
    cat -- "$SCRIPT_SOURCE_DIR/osascript-mock"
  } >"$STUB"
  chmod 0755 "$STUB"
  {
    printf '#!%s\n' "$BASH"
    cat -- "$SCRIPT_SOURCE_DIR/utmctl-mock"
  } >"$UTMCTL_STUB"
  chmod 0755 "$UTMCTL_STUB"
  export UTM_MACOS_TEST_OSASCRIPT="$STUB"
  export UTM_MACOS_UTMCTL="$UTMCTL_STUB"
  export UTM_MACOS_TEST_STATE_DIR="$STATE_DIR"
  export UTM_MACOS_TEST_INSTALL_POLL_SECONDS=0
  export UTM_MACOS_TEST_INSTALL_POLL_ATTEMPTS=3
  export UTM_MACOS_TEST_INSTALL_QUIET_CHECKS=2
  export UTM_MACOS_TEST_STOP_POLL_SECONDS=0
  export UTM_MACOS_TEST_STOP_POLL_ATTEMPTS=2
  export UTM_MACOS_TEST_START_POLL_SECONDS=0
  export UTM_MACOS_TEST_START_POLL_ATTEMPTS=2
  export UTM_MACOS_TEST_IP_POLL_SECONDS=0
  export UTM_MACOS_TEST_IP_POLL_ATTEMPTS=2
  export FAKE_UTM_LOG="$LOG"
  export FAKE_UTM_SCRIPT_LOG="$SCRIPT_LOG"
  export FAKE_UTM_VMS_FILE="$VMS_FILE"
  export FAKE_UTM_COUNTER_FILE="$COUNTER"
  export FAKE_UTM_SEQUENCE_FILE="$SEQUENCE"
  export FAKE_UTM_IP_SEQUENCE_FILE="$IP_SEQUENCE"
  export FAKE_UTM_SHARES_FILE="$SHARES_FILE"
  export FAKE_UTMCTL_STDIN_FILE="$STDIN_FILE"
  export FAKE_UTM_ARCH="arm64"
  export FAKE_UTM_CPUS="8"
  export FAKE_UTM_PRODUCT="macOS"
  export FAKE_UTM_OS_VERSION="27.0"
  export FAKE_UTM_UTM_VERSION="5.0.9"
}

#shellcheck disable=SC2329
fixture() {
  local vms="$1" sequence="$2" state="${3:-}" ip_sequence="${4:-}" step
  : >"$LOG"
  : >"$SCRIPT_LOG"
  : >"$COUNTER"
  : >"$VMS_FILE"
  : >"$SEQUENCE"
  : >"$IP_SEQUENCE"
  : >"$SHARES_FILE"
  : >"$STDIN_FILE"
  rm -f "$STATE_FILE"
  mkdir -p "$STATE_DIR"
  if [[ -n "$vms" ]]; then printf '%s\n' "$vms" >"$VMS_FILE"; fi
  for step in $sequence; do printf '%s\n' "$step" >>"$SEQUENCE"; done
  for step in $ip_sequence; do printf '%s\n' "$step" >>"$IP_SEQUENCE"; done
  if [[ -n "$state" ]]; then printf '%s\n' "$state" >"$STATE_FILE"; fi
}

#shellcheck disable=SC2329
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
  : >"$SCRIPT_LOG"
  if printf '%s' "$input" | env ${overrides[@]+"${overrides[@]}"} "$SCRIPT" "$@" >"$out" 2>"$out.stderr"; then
    status=0
  else
    status=$?
  fi
  printf '%s\n' "$status"
}

#shellcheck disable=SC2329
run_script_traced() {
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
  : >"$SCRIPT_LOG"
  if printf '%s' "$input" | env ${overrides[@]+"${overrides[@]}"} "$BASH" -x "$SCRIPT" "$@" >"$out" 2>"$out.stderr"; then
    status=0
  else
    status=$?
  fi
  printf '%s\n' "$status"
}

#shellcheck disable=SC2329
harness_report() {
  if [[ "$failures" -ne 0 ]]; then
    printf '%s assertion(s) failed\n' "$failures" >&2
    exit 1
  fi
  printf '%s\n' 'utm-macos-test: all assertions passed'
}
