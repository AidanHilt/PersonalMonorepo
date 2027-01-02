#!/bin/bash
# Harness scaffolding for the end-to-end UTM scenarios: fixtures, the run
# wrapper, assertions.

e2e_failures="${e2e_failures:-0}"
e2e_messages=()
E2E_ROOT="${E2E_ROOT:-}"
E2E_SCRIPT="${E2E_SCRIPT:-}"
E2E_LOG="${E2E_LOG:-}"
E2E_SCRIPT_LOG="${E2E_SCRIPT_LOG:-}"
E2E_VMS="${E2E_VMS:-}"
E2E_COUNTER="${E2E_COUNTER:-}"
E2E_NETWORKS="${E2E_NETWORKS:-}"
E2E_GUEST_ADDRESS="${E2E_GUEST_ADDRESS:-}"
E2E_SHARES="${E2E_SHARES:-}"
E2E_STDIN="${E2E_STDIN:-}"
E2E_SAY_LOG="${E2E_SAY_LOG:-}"
E2E_SSH_SEQ="${E2E_SSH_SEQ:-}"
E2E_SSH_LAST="${E2E_SSH_LAST:-}"
E2E_STATE_DIR="${E2E_STATE_DIR:-}"
E2E_STATE_FILE="${E2E_STATE_FILE:-}"
E2E_SHARE_ROOT="${E2E_SHARE_ROOT:-}"
E2E_GUEST_COUNTER="${E2E_GUEST_COUNTER:-}"
E2E_TIMEOUT="${E2E_TIMEOUT:-}"
E2E_RUN_LIMIT_SECONDS="${E2E_RUN_LIMIT_SECONDS:-60}"
E2E_RUN_CWD="${E2E_RUN_CWD:-}"
SCRIPT_UNDER_TEST="${SCRIPT_UNDER_TEST:-}"
SCRIPT_SOURCE_DIR="${SCRIPT_SOURCE_DIR:-}"

#shellcheck disable=SC2329
e2e_fail() {
  e2e_failures=$((e2e_failures + 1))
  e2e_messages+=("$*")
  printf 'FAIL: %s\n' "$*" >&2
  return 0
}

#shellcheck disable=SC2329
e2e_assert_status() {
  local actual="$1" expected="$2" label="$3"
  if [[ "$actual" != "$expected" ]]; then
    e2e_fail "$label: expected exit $expected, got $actual"
  fi
  return 0
}

#shellcheck disable=SC2329
e2e_assert_output_contains() {
  local file="$1" needle="$2" label="$3"
  if ! grep -q -F -- "$needle" "$file"; then
    e2e_fail "$label: expected '$needle' in the output; it was:"
    sed -n "1,120p" "$file" >&2
  fi
  return 0
}

#shellcheck disable=SC2329
e2e_assert_output_lacks() {
  local file="$1" needle="$2" label="$3"
  if [[ -f "$file" ]] && grep -q -F -- "$needle" "$file"; then
    e2e_fail "$label: '$needle' must not appear in the output"
  fi
  return 0
}

#shellcheck disable=SC2329
e2e_assert_actions() {
  local expected="$1" label="$2" actual
  actual="$(grep '^ACTION ' "$E2E_LOG" | cut -d' ' -f2- || true)"
  if [[ "$actual" != "$expected" ]]; then
    e2e_fail "$label: recorded actions differ
--- expected ---
$expected
--- actual ---
$actual"
  fi
  return 0
}

# One recorded call per line group: the ACTION line and the ARG lines that
# followed it, groups separated by a blank line.
#shellcheck disable=SC2329
e2e_action_records() {
  awk -v want="ACTION $1" '
    /^ACTION / { inblock = ($0 == want); if (inblock && seen) printf "\n"; if (inblock) seen = 1 }
    inblock { print }
  ' "$E2E_LOG"
}

#shellcheck disable=SC2329
e2e_assert_action_records() {
  local action="$1" expected="$2" label="$3" actual
  actual="$(e2e_action_records "$action")"
  if [[ "$actual" != "$expected" ]]; then
    e2e_fail "$label: recorded $action calls differ
--- expected ---
$expected
--- actual ---
$actual"
  fi
  return 0
}

#shellcheck disable=SC2329
e2e_assert_arg() {
  local value="$1" label="$2"
  if ! grep -q -x -F -- "ARG $value" "$E2E_LOG"; then
    e2e_fail "$label: expected the literal argument '$value'; recorded:"
    sed -n "1,120p" "$E2E_LOG" >&2
  fi
  return 0
}

#shellcheck disable=SC2329
e2e_assert_no_arg() {
  local value="$1" label="$2"
  if grep -q -x -F -- "ARG $value" "$E2E_LOG"; then
    e2e_fail "$label: the argument '$value' must never be passed"
  fi
  return 0
}

#shellcheck disable=SC2329
e2e_assert_file_contains() {
  local file="$1" needle="$2" label="$3"
  if [[ ! -f "$file" ]] || ! grep -q -F -- "$needle" "$file"; then
    e2e_fail "$label: expected '$needle' in $file"
  fi
  return 0
}

#shellcheck disable=SC2329
e2e_assert_file_is() {
  local file="$1" expected="$2" label="$3" actual
  actual="$(cat -- "$file" 2>/dev/null)"
  if [[ "$actual" != "$expected" ]]; then
    e2e_fail "$label: expected $file to hold '$expected', got '$actual'"
  fi
  return 0
}

#shellcheck disable=SC2329
e2e_assert_state_has() {
  local line="$1" label="$2"
  if ! grep -q -x -F -- "$line" "$E2E_STATE_FILE" 2>/dev/null; then
    e2e_fail "$label: state lacks '$line'"
  fi
  return 0
}

#shellcheck disable=SC2329
e2e_assert_missing() {
  local path="$1" label="$2"
  if [[ -e "$path" || -L "$path" ]]; then
    e2e_fail "$label: $path still exists"
  fi
  return 0
}

#shellcheck disable=SC2329
e2e_assert_dir_exists() {
  local path="$1" label="$2"
  if [[ ! -d "$path" ]]; then
    e2e_fail "$label: $path is gone"
  fi
  return 0
}

#shellcheck disable=SC2329
e2e_assert_no_action() {
  local action="$1" label="$2"
  if grep -q -x -F -- "ACTION $action" "$E2E_LOG"; then
    e2e_fail "$label: unexpected $action call"
  fi
  return 0
}

#shellcheck disable=SC2329
e2e_assert_no_entries() {
  local dir="$1" prefix="$2" label="$3" found=""
  for found in "$dir/$prefix"*; do
    if [[ -e "$found" ]]; then
      e2e_fail "$label: $found is still there"
    fi
  done
  return 0
}

# The texts spoken, in order. The voice listing is not speech, and a message is
# everything after the voice selection.
#shellcheck disable=SC2329
e2e_spoken_messages() {
  awk '
    function flush() {
      if (!active || count == 0) return
      if (count == 2 && first == "-v" && second == "?") return
      print last
    }
    /^ACTION say$/ { flush(); active = 1; count = 0; first = ""; second = ""; last = ""; next }
    /^ACTION / { flush(); active = 0; count = 0; next }
    active && /^ARG / {
      count += 1
      value = substr($0, 5)
      if (count == 1) first = value
      if (count == 2) second = value
      last = value
    }
    END { flush() }
  ' "$E2E_SAY_LOG"
}

#shellcheck disable=SC2329
e2e_assert_last_spoken() {
  local expected="$1" label="$2" actual=""
  actual="$(e2e_spoken_messages | tail -n 1)"
  if [[ "$actual" != "$expected" ]]; then
    e2e_fail "$label: expected the last spoken text to be '$expected', got '$actual'"
  fi
  return 0
}

#shellcheck disable=SC2329
e2e_assert_nothing_spoken() {
  local label="$1"
  if [[ -s "$E2E_SAY_LOG" ]]; then
    e2e_fail "$label: nothing is spoken, the say log holds: $(cat -- "$E2E_SAY_LOG")"
  fi
  return 0
}

#shellcheck disable=SC2329
e2e_share_dir() {
  local found=""
  for candidate in "$E2E_SHARE_ROOT"/utm-macos-e2e.*; do
    if [[ -d "$candidate" ]]; then
      found="$candidate"
      break
    fi
  done
  printf '%s' "$found"
}

#shellcheck disable=SC2329
e2e_known_hosts_dir() {
  local found=""
  for candidate in "$E2E_SHARE_ROOT"/ssh.*; do
    if [[ -d "$candidate" ]]; then
      found="$candidate"
      break
    fi
  done
  printf '%s' "$found"
}

# The last argument the fixture ssh was given, which is the remote command the
# monitor sends. A remote command may span several lines, so lines that are not
# their own ARG line continue the argument above them.
#shellcheck disable=SC2329
e2e_last_ssh_arg() {
  awk '
    /^ACTION / { inssh = ($0 == "ACTION ssh"); pending = ""; next }
    !inssh { next }
    /^ARG / { if (pending != "") last = pending; pending = substr($0, 5); next }
    { pending = pending "\n" $0 }
    END { if (pending != "") last = pending; print last }
  ' "$E2E_LOG"
}

# The physical form of a directory, for asserting what a run registered.
#shellcheck disable=SC2329
e2e_physical_path() {
  (
    cd -P -- "$1" >/dev/null 2>&1 || exit 1
    pwd -P
  )
}

# The path the fixture UTM last recorded for a VM's shared directories.
#shellcheck disable=SC2329
e2e_registered_share() {
  local _vm path
  [[ -f "$E2E_SHARES" ]] || return 1
  IFS=$'\t' read -r _vm path <"$E2E_SHARES"
  printf '%s' "$path"
}

# A directory shaped exactly like the one a run leaves behind: private, named
# for the workflow, and carrying the two-line marker the run writes.
#shellcheck disable=SC2329
e2e_managed_share() {
  local path="$1" run_id="${2:-run-1}" clone="${3:-fixture-vm-1}"
  mkdir -p "$path" || return 1
  chmod 700 "$path" || return 1
  printf 'run_id=%s\nclone=%s\n' "$run_id" "$clone" >"$path/run-marker" || return 1
  chmod 644 "$path/run-marker" || return 1
  return 0
}

# A directory shaped exactly like the per-run known_hosts directory a run
# leaves behind.
#shellcheck disable=SC2329
e2e_managed_known_hosts() {
  local path="$1" address="${2:-192.168.64.2}"
  mkdir -p "$path" || return 1
  chmod 700 "$path" || return 1
  printf '%s ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIImw5CsGmsR1WTunv5bvNcozmoUSgJf76RMvy6SZtA2R\n' "$address" >"$path/known_hosts" || return 1
  chmod 600 "$path/known_hosts" || return 1
  return 0
}

#shellcheck disable=SC2329
e2e_stub() {
  local name="$1" source="$2"
  {
    printf '#!%s\n' "$BASH"
    cat -- "$source"
  } >"$E2E_ROOT/$name"
  chmod 0755 "$E2E_ROOT/$name"
}

# A refused clone: nothing is recorded, deleted, shared or provisioned, and the
# outcome is never reported as "the VM was not created".
#shellcheck disable=SC2329
e2e_clone_refused() {
  local label="$1" needle="$2" vms="$3" state="$4" ssh_records="$5" out="$E2E_ROOT/clone.out" status
  shift 5
  e2e_fixture "$vms" "$state" "$ssh_records"
  status="$(e2e_run "$out" "" "$@" -- run --branch utm-test)"
  e2e_assert_status "$status" 1 "$label"
  e2e_assert_output_contains "$out" "$needle" "$label: the refusal"
  e2e_assert_output_lacks "$out" "was not created" "$label: no claim that the clone was not created"
  e2e_assert_no_action delete "$label: nothing is deleted"
  e2e_assert_no_action utmctl-start "$label: nothing is provisioned"
  e2e_assert_no_action set-share "$label: nothing is shared"
  e2e_assert_no_action set-bridge "$label: nothing is bridged"
  if grep -q '^test_id=' "$E2E_STATE_FILE" 2>/dev/null; then
    e2e_fail "$label: a clone was recorded"
  fi
  return 0
}

#shellcheck disable=SC2329
e2e_cleanup() {
  rm -rf -- "$E2E_ROOT"
}

#shellcheck disable=SC2329
e2e_init() {
  if [[ -z "${SCRIPT_UNDER_TEST:-}" || -z "${SCRIPT_SOURCE_DIR:-}" ]]; then
    printf '%s\n' 'utm-macos-e2e: the harness needs SCRIPT_UNDER_TEST and SCRIPT_SOURCE_DIR' >&2
    exit 1
  fi
  E2E_SCRIPT="${SCRIPT_UNDER_TEST}/bin/utm-macos-e2e"
  E2E_ROOT="$(e2e_physical_path "$(mktemp -d)")"
  E2E_LOG="$E2E_ROOT/calls.log"
  E2E_SCRIPT_LOG="$E2E_ROOT/scripts.log"
  E2E_VMS="$E2E_ROOT/vms"
  E2E_COUNTER="$E2E_ROOT/counter"
  E2E_NETWORKS="$E2E_ROOT/networks"
  E2E_GUEST_ADDRESS="$E2E_ROOT/guest-address"
  E2E_SHARES="$E2E_ROOT/shares"
  E2E_STDIN="$E2E_ROOT/utmctl-stdin"
  E2E_SAY_LOG="$E2E_ROOT/say.log"
  E2E_SSH_SEQ="$E2E_ROOT/ssh-sequence"
  E2E_SSH_LAST="$E2E_ROOT/ssh-last"
  E2E_STATE_DIR="$E2E_ROOT/state"
  E2E_STATE_FILE="$E2E_STATE_DIR/state"
  E2E_SHARE_ROOT="$E2E_ROOT/share-root"
  E2E_GUEST_COUNTER="$E2E_ROOT/guest-counter"
  trap e2e_cleanup EXIT
  mkdir -p "$E2E_STATE_DIR" "$E2E_SHARE_ROOT"
  chmod 700 "$E2E_SHARE_ROOT"
  e2e_stub osascript "$SCRIPT_SOURCE_DIR/osascript-mock"
  e2e_stub utmctl "$SCRIPT_SOURCE_DIR/utmctl-mock"
  e2e_stub ssh "$SCRIPT_SOURCE_DIR/ssh-mock"
  e2e_stub say "$SCRIPT_SOURCE_DIR/say-mock"
  e2e_stub route "$SCRIPT_SOURCE_DIR/route-mock"
  cp -- "$SCRIPT_SOURCE_DIR/guest-mock" "$E2E_ROOT/guest-mock"
  export UTM_MACOS_E2E_OSASCRIPT="$E2E_ROOT/osascript"
  export UTM_MACOS_UTMCTL="$E2E_ROOT/utmctl"
  export UTM_MACOS_E2E_SSH="$E2E_ROOT/ssh"
  export UTM_MACOS_E2E_SAY="$E2E_ROOT/say"
  export UTM_MACOS_E2E_ROUTE="$E2E_ROOT/route"
  export UTM_MACOS_E2E_STATE_DIR="$E2E_STATE_DIR"
  export UTM_MACOS_E2E_SHARE_ROOT="$E2E_SHARE_ROOT"
  export UTM_MACOS_E2E_GUEST_SHARE_ROOT="/Volumes/My Shared Files"
  export UTM_MACOS_E2E_SETTLE_SECONDS=0
  export UTM_MACOS_E2E_GUI_SETTLE_SECONDS=0
  export UTM_MACOS_E2E_ENDPOINT_POLL_SECONDS=0
  export UTM_MACOS_E2E_ENDPOINT_POLL_ATTEMPTS=2
  export UTM_MACOS_E2E_STOP_POLL_SECONDS=0
  export UTM_MACOS_E2E_STOP_POLL_ATTEMPTS=2
  export UTM_MACOS_E2E_MONITOR_POLL_SECONDS=1
  export UTM_MACOS_E2E_MONITOR_TIMEOUT_SECONDS=8
  export FAKE_UTM_LOG="$E2E_LOG"
  export FAKE_UTM_SCRIPT_LOG="$E2E_SCRIPT_LOG"
  export FAKE_UTM_VMS_FILE="$E2E_VMS"
  export FAKE_UTM_COUNTER_FILE="$E2E_COUNTER"
  export FAKE_UTM_NETWORKS_FILE="$E2E_NETWORKS"
  export FAKE_UTM_GUEST_ADDRESS_FILE="$E2E_GUEST_ADDRESS"
  export FAKE_UTM_SHARES_FILE="$E2E_SHARES"
  export FAKE_UTMCTL_STDIN_FILE="$E2E_STDIN"
  export FAKE_SAY_LOG="$E2E_SAY_LOG"
  export FAKE_SSH_SEQUENCE_FILE="$E2E_SSH_SEQ"
  export FAKE_SSH_LAST_FILE="$E2E_SSH_LAST"
  export FAKE_UTM_GUEST_COUNTER_FILE="$E2E_GUEST_COUNTER"
  export FAKE_UTM_GUEST_SCRIPT="$E2E_ROOT/guest-mock"
  export FAKE_UTM_ARCH="arm64"
  export FAKE_UTM_CPUS="8"
  export FAKE_UTM_PRODUCT="macOS"
  export FAKE_UTM_OS_VERSION="27.0"
  export FAKE_UTM_UTM_VERSION="5.0.9"
}

#shellcheck disable=SC2329
e2e_fixture() {
  local vms="$1" state="$2" ssh_records="$3" address="${4:-192.168.64.2}"
  : >"$E2E_LOG"
  : >"$E2E_SCRIPT_LOG"
  : >"$E2E_VMS"
  : >"$E2E_COUNTER"
  : >"$E2E_NETWORKS"
  : >"$E2E_SHARES"
  : >"$E2E_STDIN"
  : >"$E2E_SAY_LOG"
  : >"$E2E_SSH_SEQ"
  : >"$E2E_GUEST_COUNTER"
  rm -f "$E2E_SSH_LAST" "$E2E_STATE_FILE"
  rm -rf "${E2E_SHARE_ROOT:?}"/*
  if [[ -n "$vms" ]]; then printf '%s\n' "$vms" >"$E2E_VMS"; fi
  if [[ -n "$state" ]]; then printf '%s\n' "$state" >"$E2E_STATE_FILE"; fi
  printf '%s\n' "$address" >"$E2E_GUEST_ADDRESS"
  local record
  while IFS= read -r record; do
    case "$record" in
    '') continue ;;
    '---') printf -- '---\n' >>"$E2E_SSH_SEQ" ;;
    *) printf '%s\n' "$record" >>"$E2E_SSH_SEQ" ;;
    esac
  done <<<"$ssh_records"
}

# Every run is under a hard wall-clock cap of its own, so a script that never
# returns fails its scenario here instead of hanging the build. E2E_RUN_CWD
# sets the directory the leaf is started from.
#shellcheck disable=SC2329
e2e_run() {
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
  if [[ -z "$E2E_TIMEOUT" ]]; then
    printf '%s\n' 'utm-macos-e2e: the harness needs E2E_TIMEOUT' >&2
    exit 1
  fi
  : >"$E2E_LOG"
  : >"$E2E_SCRIPT_LOG"
  if (
    cd -- "${E2E_RUN_CWD:-$PWD}" || exit 1
    printf '%s' "$input" | env ${overrides[@]+"${overrides[@]}"} "$E2E_TIMEOUT" -k 5 "$E2E_RUN_LIMIT_SECONDS" "$E2E_SCRIPT" "$@"
  ) >"$out" 2>&1; then
    status=0
  else
    status=$?
  fi
  printf '%s\n' "$status"
}

#shellcheck disable=SC2329
e2e_report() {
  local message="" count=0
  if [[ "$e2e_failures" -ne 0 ]]; then
    printf '%s assertion(s) failed\n' "$e2e_failures" >&2
    printf '%s\n' 'the failing assertions were:' >&2
    for message in "${e2e_messages[@]}"; do
      count=$((count + 1))
      if [[ "$count" -gt 10 ]]; then
        printf '  (and %s more)\n' "$((${#e2e_messages[@]} - 10))" >&2
        break
      fi
      printf 'FAIL: %s\n' "${message%%$'\n'*}" >&2
    done
    exit 1
  fi
  printf '%s\n' 'utm-macos-e2e: all assertions passed'
}
