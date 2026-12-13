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
#   - The plan directory is redirected through the scripts' test-only
#     AGENT_PLAN_DIR override: /tmp/pi-agent-plans is the LIVE directory for
#     this machine's dispatches, its files are 0600 and owned by whoever
#     dispatched, and a build user can neither read nor remove them. The plan
#     file lives under the throwaway tree below instead, and "the plan file for
#     that slot is removed" is still the contract being tested.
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
PLAN_DIR="$ROOT/plans"
# The slot this harness exercises. Any in-range slot works: the plan directory
# is a throwaway one created below, so there is no live dispatch to avoid.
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

cleanup() {
  # Everything this harness wrote lives under $ROOT -- the fixture agents dir
  # and the AGENT_PLAN_DIR plan directory included -- so one removal is enough.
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
  # throwaway PI_CODING_AGENT_DIR and AGENT_PLAN_DIR on stdout/stderr and prints
  # its exit status. Both streams are captured because printing-and-output
  # echoes status lines to stdout.
  local out="$1" err="$2"
  shift 2
  local status=0
  if PI_CODING_AGENT_DIR="$AGENTS_ROOT" AGENT_PLAN_DIR="$PLAN_DIR" "$SLOT_CLEANUP" "$@" >"$out" 2>"$err"; then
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
  # part of what the help text has to state. The plan path is asserted against
  # the redirected AGENT_PLAN_DIR, which is also what proves the help text is
  # templated on the directory the script actually uses.
  assert_output_contains "$out" "$PLAN_DIR/IMPLEMENT-<n>.md" "--help: the plan file target"
  assert_output_contains "$out" "already free" "--help: the both-absent success case"
}

# The agents dir defaults to the deployment's persistent tree
# (/var/lib/pi/.pi/agent, mirroring FIXED_AGENT_DIR in
# nix/agentic-ai-stack scripts/lib-common.sh), NOT to $HOME/.pi/agent: the
# live definition the planner leaked lived there, and a HOME-based default
# aimed the cleanup at a tree nobody was using. Asserted on --help only, which
# exits before any path is touched -- no fixture file and, above all, no live
# agents tree is read or removed to prove it.
scenario_default_agents_dir() {
  local out="$ROOT/default.out" err="$ROOT/default.err" status=0

  # Deliberately NOT run_cleanup: that helper exports PI_CODING_AGENT_DIR, and
  # this scenario is about what the script does without it.
  if (
    unset PI_CODING_AGENT_DIR
    AGENT_PLAN_DIR="$PLAN_DIR" "$SLOT_CLEANUP" --help >"$out" 2>"$err"
  ); then
    status=0
  else
    status=$?
  fi
  assert_status "$status" 0 "default agents dir: --help"

  # The help spells the default as ${PI_CODING_AGENT_DIR:-<default>}, so the
  # literal path -- not path + "/agents" -- is what the text contains.
  assert_output_contains "$out" "/var/lib/pi/.pi/agent" "default agents dir: the built-in default"
  if grep -q -F -- "\$HOME/.pi/agent" "$out" "$err"; then
    fail "default agents dir: the help still states a \$HOME-based default; output was:"
    cat -- "$out" "$err" >&2
  fi

  assert_fixture_intact "default agents dir"
}

# The live agents tree belongs to the pi sandbox user, while the sanctioned
# runners (agent-command-run, the user's own shell) execute as the HOST user.
# So the removal legitimately fails with EACCES and the script has to name the
# path and its owner and then escalate through sudo -- ONCE, never in a loop.
#
# That boundary is simulated without a second user and without ever elevating:
# the fixture agents dir is made non-writable for the duration, so the
# unprivileged rm fails exactly as it does against the live tree. In the flake
# build sandbox sudo is not installed, which is the path asserted here: a
# non-zero exit, a message naming sudo and the by-hand command, and NEITHER
# fixture file removed (the definition is attempted first, so the plan file is
# never even reached). If sudo IS on PATH -- a dev shell on a host that has it
# -- the script legitimately goes on to re-exec itself, so only the escalation
# diagnostic is asserted; with passwordless sudo that re-exec really can free
# the slot, so nothing asserts the fixture files survive on that branch.
scenario_removal_escalation_is_bounded() {
  local out="$ROOT/escalate.out" err="$ROOT/escalate.err" status

  seed_slot_files
  chmod 0555 "$AGENTS_DIR"
  # stdin from /dev/null so an unexpected sudo prompt fails fast instead of
  # waiting on a terminal the build sandbox does not have.
  status="$(run_cleanup "$out" "$err" --slot "$SLOT" </dev/null)"
  # Restore before asserting anything, so the EXIT trap's rm -rf still works.
  chmod 0755 "$AGENTS_DIR"

  if [[ "$EUID" -eq 0 ]]; then
    # Root ignores the directory's mode bits, so the removal cannot fail and
    # the escalation path is unreachable: assert the plain purge instead.
    assert_status "$status" 0 "privilege boundary (running as root)"
    assert_file_absent "$DEFINITION" "privilege boundary (running as root)"
    assert_file_absent "$PLAN_FILE" "privilege boundary (running as root)"
    assert_fixture_intact "privilege boundary (running as root)"
    return 0
  fi

  if grep -q -F -- 'sudo' "$out" "$err"; then
    : # escalation diagnostic present; see the comment above
  else
    fail "privilege boundary: expected a diagnostic naming sudo; output was:"
    cat -- "$out" "$err" >&2
  fi

  if command -v sudo >/dev/null 2>&1; then
    return 0
  fi

  if [[ "$status" -eq 0 ]]; then
    fail "privilege boundary: expected a non-zero exit when the removal cannot be escalated, got 0"
  fi
  assert_output_contains "$out" "$DEFINITION" "privilege boundary: the by-hand command names the file"
  assert_output_contains "$out" "sudo rm -f" "privilege boundary: the by-hand command"
  assert_file_exists "$DEFINITION" "privilege boundary"
  assert_file_exists "$PLAN_FILE" "privilege boundary"
  assert_fixture_intact "privilege boundary"
}

scenario_argument_errors_remove_nothing
scenario_frees_the_slot
scenario_already_free_is_success
scenario_help
scenario_default_agents_dir
scenario_removal_escalation_is_bounded

if [[ "$failures" -ne 0 ]]; then
  printf '%s assertion(s) failed\n' "$failures" >&2
  exit 1
fi

printf 'agent-slot-cleanup: all assertions passed\n'
