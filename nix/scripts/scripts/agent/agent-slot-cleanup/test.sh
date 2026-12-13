#!/bin/bash
# Harness for agent-slot-cleanup, run as the flake check
# "agent-slot-cleanup-test" (see mkTest in nix/scripts/flake.nix).
#
# It runs the REAL built script ($SCRIPT_PACKAGE/bin/agent-slot-cleanup) and
# asserts on the files that script actually removed; nothing is stubbed and no
# permission or path logic is reimplemented here. Only the ambient environment
# is faked:
#
#   - PI_CODING_AGENT_DIR points at a throwaway tree, so the per-dispatch
#     agent definitions the script targets are fixtures, never the live
#     ~/.pi/agent/agents ones.
#   - The plan directory is deliberately NOT redirected: /tmp/pi-agent-plans
#     is hardcoded in the script, and "the plan file for that slot is
#     removed" is part of the contract being tested. Because that directory
#     is shared with live dispatches, a plan file this run would displace is
#     backed up first and put back on exit in one rename, and a plan file it
#     created is removed: a harness cleans up what it allocated.
#
# Nothing here invokes Nix, Git, agent-validate, or a project formatter or
# linter. Assertion helpers always return 0 and only count failures, so one
# broken expectation cannot hide the rest under the builder's errexit.

failures=0

# --- assertion helpers -----------------------------------------------------

fail() {
  failures=$((failures + 1))
  printf 'FAIL: %s\n' "$*" >&2
  return 0
}

assert_status() {
  # assert_status <actual> <expected> <label>
  local actual="$1" expected="$2" label="$3"
  if [[ "$actual" != "$expected" ]]; then
    fail "$label: expected exit $expected, got $actual"
  fi
  return 0
}

assert_file_exists() {
  local path="$1" label="$2"
  if [[ ! -e "$path" ]]; then
    fail "$label: expected '$path' to still exist"
  fi
  return 0
}

assert_file_absent() {
  local path="$1" label="$2"
  if [[ -e "$path" ]]; then
    fail "$label: expected '$path' to be gone"
  fi
  return 0
}

assert_output_contains() {
  # assert_output_contains <file> <literal> <label>
  local file="$1" needle="$2" label="$3"
  if ! grep -q -F -- "$needle" "$file"; then
    fail "$label: expected '$needle' in the output; output was:"
    cat -- "$file" >&2
  fi
  return 0
}

# --- fixture ---------------------------------------------------------------

if [[ -z "${SCRIPT_PACKAGE:-}" ]]; then
  printf '%s\n' 'agent-slot-cleanup: SCRIPT_PACKAGE is empty; this harness needs the built script' >&2
  exit 1
fi

ROOT="$(mktemp -d)"
PLAN_DIR="/tmp/pi-agent-plans"
# The slot this harness exercises. It must stay in range, and it is chosen to
# be a slot no live dispatch is expected to hold; whatever is at that plan
# path is backed up below and restored on exit regardless.
SLOT=10

AGENTS_ROOT="$ROOT/agent-root"
AGENTS_DIR="$AGENTS_ROOT/agents"
TEMPLATE="$AGENTS_DIR/IMPLEMENT.md"
DEFINITION="$AGENTS_DIR/IMPLEMENT-$SLOT.md"
# Another slot's definition, to prove the script only ever touches the one
# slot it was asked for (IMPLEMENT.md itself is the other half of that check).
OTHER_DEFINITION="$AGENTS_DIR/IMPLEMENT-2.md"
PLAN_FILE="$PLAN_DIR/IMPLEMENT-$SLOT.md"
SLOT_CLEANUP="${SCRIPT_PACKAGE:-}/bin/agent-slot-cleanup"

mkdir -p "$AGENTS_DIR" "$PLAN_DIR"

# Cleanup state: the plan file this run displaced, if any.
plan_backup=""
if [[ -f "$PLAN_FILE" ]]; then
  plan_backup="$ROOT/plan-backup.md"
  cp -p -- "$PLAN_FILE" "$plan_backup"
fi

cleanup() {
  if [[ -n "$plan_backup" && -f "$plan_backup" ]]; then
    # Puts back the plan file this run displaced, replacing whatever this run
    # left there in one rename.
    mv -f -- "$plan_backup" "$PLAN_FILE"
  elif [[ -f "$PLAN_FILE" ]]; then
    rm -f -- "$PLAN_FILE"
  fi
  rm -rf -- "$ROOT"
}
trap cleanup EXIT

# A minimal dispatch template plus one other slot's definition. Neither may be
# removed by any invocation below.
printf '%s\n' \
  '---' \
  'name: IMPLEMENT' \
  'description: fixture dispatch template' \
  '---' \
  'Fixture body.' >"$TEMPLATE"
printf '%s\n' 'Fixture definition for another slot.' >"$OTHER_DEFINITION"

seed_slot_files() {
  # (Re)creates the two files a dispatch for $SLOT owns.
  printf '%s\n' '---' 'name: IMPLEMENT' '---' 'Fixture dispatch definition.' >"$DEFINITION"
  printf '%s\n' '# Plan' 'Fixture dispatch plan.' >"$PLAN_FILE"
}

assert_fixture_intact() {
  # The template and every other slot's files must survive every invocation.
  local label="$1"
  assert_file_exists "$TEMPLATE" "$label: the IMPLEMENT.md template"
  if ! grep -q -F -- 'Fixture body.' "$TEMPLATE"; then
    fail "$label: the IMPLEMENT.md template's contents changed"
  fi
  assert_file_exists "$OTHER_DEFINITION" "$label: another slot's definition"
}

run_cleanup() {
  # run_cleanup <outfile> <errfile> [args...]: runs the real script with the
  # throwaway PI_CODING_AGENT_DIR on stdout/stderr and prints its exit status.
  # Both streams are captured because printing-and-output echoes status lines
  # to stdout.
  local out="$1" err="$2"
  shift 2
  local status=0
  if PI_CODING_AGENT_DIR="$AGENTS_ROOT" "$SLOT_CLEANUP" "$@" >"$out" 2>"$err"; then
    status=0
  else
    status=$?
  fi
  printf '%s\n' "$status"
}

# --- scenarios -------------------------------------------------------------

# An invalid --slot (out of range, non-numeric, non-canonical) or a missing
# value is an argument error, and an argument error must remove nothing: it
# must not be possible to lose a dispatch's definition and plan to a typo.
scenario_argument_errors_remove_nothing() {
  local out="$ROOT/args.out" err="$ROOT/args.err" status bad

  seed_slot_files

  for bad in 11 0 01 abc; do
    status="$(run_cleanup "$out" "$err" --slot "$bad")"
    if [[ "$status" -eq 0 ]]; then
      fail "invalid --slot '$bad': expected a non-zero exit, got 0"
    fi
    if ! grep -q -F -- '1..10' "$out" "$err"; then
      fail "invalid --slot '$bad': the error must name the valid 1..10 range; output was:"
      cat -- "$out" "$err" >&2
    fi
  done

  status="$(run_cleanup "$out" "$err" --slot)"
  if [[ "$status" -eq 0 ]]; then
    fail "--slot with no value: expected a non-zero exit, got 0"
  fi

  status="$(run_cleanup "$out" "$err")"
  if [[ "$status" -eq 0 ]]; then
    fail "no arguments: expected a non-zero exit, got 0"
  fi

  # The seeded files survive an argument error and are consumed by the next
  # scenario.
  assert_file_exists "$DEFINITION" "argument errors"
  assert_file_exists "$PLAN_FILE" "argument errors"
  assert_fixture_intact "argument errors"
}

# A real purge: both files exist, both are reported as removed, both are gone.
scenario_frees_the_slot() {
  local out="$ROOT/free.out" err="$ROOT/free.err" status

  status="$(run_cleanup "$out" "$err" --slot "$SLOT")"
  assert_status "$status" 0 "frees the slot"

  assert_output_contains "$out" "removed: $DEFINITION" "frees the slot: the definition"
  assert_output_contains "$out" "removed: $PLAN_FILE" "frees the slot: the plan file"
  assert_output_contains "$out" "freed dispatch slot IMPLEMENT-$SLOT" "frees the slot: the summary line"

  assert_file_absent "$DEFINITION" "frees the slot"
  assert_file_absent "$PLAN_FILE" "frees the slot"
  assert_fixture_intact "frees the slot"
}

# Nothing left to remove is a successful no-op, not an error: that is what
# makes purging an already-clean slot safe.
scenario_already_free_is_success() {
  local out="$ROOT/free-again.out" err="$ROOT/free-again.err" status

  status="$(run_cleanup "$out" "$err" --slot "$SLOT")"
  assert_status "$status" 0 "already-free slot"

  assert_output_contains "$out" "absent: $DEFINITION" "already-free slot: the definition"
  assert_output_contains "$out" "absent: $PLAN_FILE" "already-free slot: the plan file"
  assert_output_contains "$out" "already free" "already-free slot: the summary line"

  assert_fixture_intact "already-free slot"
}

scenario_help() {
  local out="$ROOT/help.out" err="$ROOT/help.err" status

  status="$(run_cleanup "$out" "$err" --help)"
  assert_status "$status" 0 "--help"

  # Both file targets the script manages, and the both-absent semantics, are
  # part of what the help text has to state.
  assert_output_contains "$out" "/tmp/pi-agent-plans/IMPLEMENT-<n>.md" "--help: the plan file target"
  assert_output_contains "$out" "already free" "--help: the both-absent success case"
}

scenario_argument_errors_remove_nothing
scenario_frees_the_slot
scenario_already_free_is_success
scenario_help

if [[ "$failures" -ne 0 ]]; then
  printf '%s assertion(s) failed\n' "$failures" >&2
  exit 1
fi

printf 'agent-slot-cleanup: all assertions passed\n'
