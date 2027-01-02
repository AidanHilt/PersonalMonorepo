#!/bin/bash

set -uo pipefail

if [[ -z "${SCRIPT_UNDER_TEST:-}" ]]; then
  printf '%s\n' 'docker-reset: SCRIPT_UNDER_TEST is empty; this harness needs the built script' >&2
  exit 1
fi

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

assert_calls() {
  local expected="$1" label="$2" actual=""
  if [[ -f "$RECORD" ]]; then
    actual="$(<"$RECORD")"
  fi
  if [[ "$actual" != "$expected" ]]; then
    fail "$label: docker invocations differ"
    printf 'expected:\n%s\ngot:\n%s\n' "$expected" "$actual" >&2
  fi
  return 0
}

assert_output_contains() {
  local needle="$1" label="$2"
  if ! grep -q -F -- "$needle" "$ROOT/out" "$ROOT/err"; then
    fail "$label: expected output to contain '$needle'"
  fi
  return 0
}

ROOT="$(mktemp -d)"
STUB_DIR="$ROOT/stub"
RECORD="$ROOT/record"
RESET="${SCRIPT_UNDER_TEST}/bin/docker-reset"

mkdir -p "$STUB_DIR"

cat >"$STUB_DIR/docker" <<'STUB'
#!/bin/bash
printf '%s\n' "$*" >>"$DOCKER_STUB_RECORD"
if [[ -n "${DOCKER_STUB_FAIL_ON:-}" ]] && [[ "$(wc -l <"$DOCKER_STUB_RECORD")" -eq "$DOCKER_STUB_FAIL_ON" ]]; then
  exit 1
fi
STUB
chmod 0755 "$STUB_DIR/docker"

cleanup() {
  rm -rf -- "$ROOT"
}
trap cleanup EXIT

run_reset() {
  local status=0
  if PATH="$STUB_DIR:$PATH" DOCKER_STUB_RECORD="$RECORD" "$RESET" "$@" >"$ROOT/out" 2>"$ROOT/err"; then
    status=0
  else
    status=$?
  fi
  printf '%s\n' "$status"
}

scenario_help() {
  local status
  status="$(run_reset --help)"
  assert_status "$status" 0 "help"
  assert_output_contains 'Usage:' "help"
  assert_output_contains 'prunes' "help"
  if [[ -f "$RECORD" ]]; then
    fail "help: no docker command may run"
  fi
  return 0
}

scenario_prunes_in_order() {
  local status expected
  rm -f "$RECORD"
  status="$(run_reset)"
  assert_status "$status" 0 "prune order"
  expected="$(printf '%s\n' 'container prune --force' 'image prune -a --force' 'builder prune --force')"
  assert_calls "$expected" "prune order"
  return 0
}

scenario_stops_at_first_failure() {
  local status expected
  rm -f "$RECORD"
  export DOCKER_STUB_FAIL_ON=2
  status="$(run_reset)"
  unset DOCKER_STUB_FAIL_ON
  if [[ "$status" -eq 0 ]]; then
    fail "stop on first failure: expected a non-zero exit, got 0"
  fi
  expected="$(printf '%s\n' 'container prune --force' 'image prune -a --force')"
  assert_calls "$expected" "stop on first failure"
  return 0
}

scenario_help
scenario_prunes_in_order
scenario_stops_at_first_failure

if [[ "$failures" -ne 0 ]]; then
  printf '%s assertion(s) failed\n' "$failures" >&2
  exit 1
fi

printf '%s\n' 'docker-reset: all assertions passed'
