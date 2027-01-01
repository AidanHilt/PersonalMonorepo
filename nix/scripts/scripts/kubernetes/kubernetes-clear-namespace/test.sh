#!/bin/bash
# Harness for kubernetes-clear-namespace: the kubectl stub below is the only
# cluster it talks to.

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
    fail "$label: expected '$needle' in $file; contents were:"
    cat -- "$file" >&2
  fi
  return 0
}

assert_output_lacks() {
  local file="$1" needle="$2" label="$3"
  if grep -q -F -- "$needle" "$file"; then
    fail "$label: expected '$needle' to be absent from $file; contents were:"
    cat -- "$file" >&2
  fi
  return 0
}

assert_unchanged_nothing_recorded() {
  local file="$1" label="$2"
  if [[ -s "$file" ]]; then
    fail "$label: expected no call, but ${file##*/} holds:"
    cat -- "$file" >&2
  fi
  return 0
}

assert_call_count() {
  local expected="$1" label="$2" actual
  actual="$(wc -l <"$CALL_LOG")"
  actual="${actual//[[:space:]]/}"
  if [[ "$actual" != "$expected" ]]; then
    fail "$label: expected $expected kubectl call(s), got $actual:"
    cat -- "$CALL_LOG" >&2
  fi
  return 0
}

assert_deleted() {
  local expected="$1" label="$2" actual=""
  if [[ -f "$DELETE_LOG" ]]; then
    actual="$(<"$DELETE_LOG")"
  fi
  if [[ "$actual" != "$expected" ]]; then
    fail "$label: deleted resource types differ
--- expected ---
$expected
--- actual ---
$actual"
  fi
  return 0
}

assert_calls_pin_context() {
  local label="$1" line seen=0
  while IFS= read -r line; do
    [[ -n "$line" ]] || continue
    if [[ "$line" == "config current-context" ]]; then
      continue
    fi
    seen=$((seen + 1))
    if [[ "$line" != *"--context fixture-context"* ]]; then
      fail "$label: call did not pin the confirmed context: $line"
    fi
  done <"$CALL_LOG"
  if [[ "$seen" -eq 0 ]]; then
    fail "$label: no cluster call was recorded"
  fi
  return 0
}

assert_delete_calls_shaped() {
  local label="$1" line seen=0
  while IFS= read -r line; do
    if [[ "$line" != delete\ * ]]; then
      continue
    fi
    seen=$((seen + 1))
    case "$line" in
    *"--all "*"--namespace my-ns"*"--context fixture-context"*)
      ;;
    *)
      fail "$label: unexpected delete call: $line"
      ;;
    esac
  done <"$CALL_LOG"
  if [[ "$seen" -ne 4 ]]; then
    fail "$label: expected 4 delete calls, got $seen"
  fi
  return 0
}

ROOT="$(mktemp -d)"
STUB_DIR="$ROOT/bin"
STUB="$STUB_DIR/kubectl"
CALL_LOG="$ROOT/calls.log"
DELETE_LOG="$ROOT/deletes.log"
SCRIPT="${SCRIPT_UNDER_TEST:-}/bin/kubernetes-clear-namespace"

cleanup() {
  rm -rf -- "$ROOT"
}
trap cleanup EXIT

if [[ -z "${SCRIPT_UNDER_TEST:-}" ]]; then
  printf '%s\n' 'kubernetes-clear-namespace: SCRIPT_UNDER_TEST is empty; this harness needs the built script' >&2
  exit 1
fi

mkdir -p "$STUB_DIR"
cat >"$STUB" <<'STUB'
#!/bin/bash
set -uo pipefail

printf '%s\n' "$*" >>"${STUB_CALL_LOG:?}"

case "$1" in
config)
  if [[ -n "${STUB_CONTEXT_STATUS:-}" ]]; then
    printf 'fixture kubectl: forced current-context failure\n' >&2
    exit "$STUB_CONTEXT_STATUS"
  fi
  printf '%s\n' "${STUB_CONTEXT-fixture-context}"
  ;;
get)
  exit "${STUB_GET_STATUS:-0}"
  ;;
api-resources)
  if [[ -n "${STUB_DISCOVERY_STATUS:-}" ]]; then
    printf 'fixture kubectl: forced api-resources failure\n' >&2
    exit "$STUB_DISCOVERY_STATUS"
  fi
  printf '%s\n' "${STUB_API_RESOURCES:-}"
  ;;
delete)
  printf '%s\n' "$3" >>"${STUB_DELETE_LOG:?}"
  if [[ "${STUB_DELETE_FAIL_ON:-}" == "$3" ]]; then
    printf 'fixture kubectl: forced delete failure for %s\n' "$3" >&2
    exit 1
  fi
  ;;
*)
  printf 'fixture kubectl: unexpected verb %s\n' "$1" >&2
  exit 90
  ;;
esac
STUB
chmod 0755 "$STUB"

export KUBERNETES_CLEAR_NAMESPACE_KUBECTL="$STUB"
export STUB_CALL_LOG="$CALL_LOG"
export STUB_DELETE_LOG="$DELETE_LOG"
export STUB_CONTEXT="fixture-context"
export STUB_API_RESOURCES=$'pods\nsecrets\ndeployments.apps\nconfigmaps'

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
  : >"$CALL_LOG"
  : >"$DELETE_LOG"
  if printf '%s' "$input" | env "${overrides[@]}" "$SCRIPT" "$@" >"$out" 2>&1; then
    status=0
  else
    status=$?
  fi
  printf '%s\n' "$status"
}

scenario_help() {
  local out="$ROOT/help.out" status
  status="$(run_script "$out" "" -- --help)"
  assert_status "$status" 0 "--help"
  assert_output_contains "$out" "Usage:" "--help: usage line"
  assert_output_contains "$out" "NAMESPACE" "--help: the namespace argument"
  assert_output_contains "$out" "DESTRUCTIVE" "--help: the destructive scope"
  assert_unchanged_nothing_recorded "$CALL_LOG" "--help: no cluster call"
}

scenario_missing_namespace() {
  local out="$ROOT/missing.out" status
  status="$(run_script "$out" "")"
  assert_status "$status" 2 "missing namespace"
  assert_output_contains "$out" "Missing required argument: NAMESPACE" "missing namespace: the parse error"
  assert_unchanged_nothing_recorded "$CALL_LOG" "missing namespace: no cluster call"
}

scenario_refusal() {
  local out="$ROOT/refusal.out" status
  status="$(run_script "$out" $'n\n' -- my-ns)"
  assert_status "$status" 1 "refusal"
  assert_output_contains "$out" "Context: fixture-context" "refusal: the context is shown"
  assert_output_contains "$out" "Namespace: my-ns" "refusal: the namespace is shown"
  assert_output_contains "$out" "nothing was deleted" "refusal: the refusal says nothing was deleted"
  assert_call_count 1 "refusal: only the context lookup"
  assert_unchanged_nothing_recorded "$DELETE_LOG" "refusal: nothing deleted"
}

scenario_confirmation_eof() {
  local out="$ROOT/eof.out" status
  status="$(run_script "$out" "" -- my-ns)"
  assert_status "$status" 1 "end of input"
  assert_output_contains "$out" "No confirmation could be read" "end of input: the refusal"
  assert_unchanged_nothing_recorded "$DELETE_LOG" "end of input: nothing deleted"
}

scenario_absent_context() {
  local out="$ROOT/absent.out" status
  status="$(run_script "$out" $'y\n' STUB_CONTEXT_STATUS=1 -- my-ns)"
  assert_status "$status" 1 "absent context"
  assert_output_contains "$out" "nothing was deleted" "absent context: nothing was deleted"
  assert_output_lacks "$out" "Delete every deletable resource in 'my-ns'" "absent context: never prompted"
  assert_unchanged_nothing_recorded "$DELETE_LOG" "absent context: nothing deleted"

  status="$(run_script "$out" $'y\n' STUB_CONTEXT= -- my-ns)"
  assert_status "$status" 1 "empty context"
  assert_output_contains "$out" "empty current context" "empty context: the error"
  assert_unchanged_nothing_recorded "$DELETE_LOG" "empty context: nothing deleted"
}

scenario_unreadable_namespace() {
  local out="$ROOT/ns.out" status
  status="$(run_script "$out" $'y\n' STUB_GET_STATUS=1 -- my-ns)"
  assert_status "$status" 1 "unreadable namespace"
  assert_output_contains "$out" "Namespace 'my-ns' cannot be read" "unreadable namespace: the error"
  assert_output_contains "$out" "nothing was deleted" "unreadable namespace: nothing was deleted"
  assert_unchanged_nothing_recorded "$DELETE_LOG" "unreadable namespace: nothing deleted"
}

scenario_discovery_failure() {
  local out="$ROOT/discovery.out" status
  status="$(run_script "$out" $'y\n' STUB_DISCOVERY_STATUS=1 -- my-ns)"
  assert_status "$status" 1 "discovery failure"
  assert_output_contains "$out" "Resource discovery failed" "discovery failure: the error"
  assert_output_contains "$out" "nothing was deleted" "discovery failure: nothing was deleted"
  assert_unchanged_nothing_recorded "$DELETE_LOG" "discovery failure: nothing deleted"
}

scenario_success() {
  local out="$ROOT/success.out" status
  status="$(run_script "$out" $'y\n' -- my-ns)"
  assert_status "$status" 0 "success"
  assert_deleted $'configmaps\ndeployments.apps\npods\nsecrets' "success: sorted delete order"
  assert_output_contains "$out" "Cleared namespace my-ns on context fixture-context" "success: the summary"
  assert_calls_pin_context "success"
  assert_delete_calls_shaped "success"
  assert_output_lacks "$out" "delete namespace" "success: the namespace object is kept"
}

scenario_delete_failure() {
  local out="$ROOT/deletefail.out" status
  status="$(run_script "$out" $'y\n' STUB_DELETE_FAIL_ON=pods -- my-ns)"
  assert_status "$status" 1 "delete failure"
  assert_deleted $'configmaps\ndeployments.apps\npods\nsecrets' "delete failure: the remaining types are still attempted"
  assert_output_contains "$out" "Deleting pods in namespace my-ns failed" "delete failure: the failed type"
  assert_output_contains "$out" "Deletion failed for: pods" "delete failure: the summary"
  assert_output_lacks "$out" "Cleared namespace" "delete failure: no success is claimed"
}

scenario_help
scenario_missing_namespace
scenario_refusal
scenario_confirmation_eof
scenario_absent_context
scenario_unreadable_namespace
scenario_discovery_failure
scenario_success
scenario_delete_failure

if [[ "$failures" -ne 0 ]]; then
  printf '%s assertion(s) failed\n' "$failures" >&2
  exit 1
fi

printf '%s\n' 'kubernetes-clear-namespace: all assertions passed'
