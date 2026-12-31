#!/bin/bash
# Harness for agent-migrate-persona-state, run as the flake check
# "agent-migrate-persona-state-test" (see mkTest in nix/scripts/flake.nix).
#
# It runs the REAL built script ($SCRIPT_PACKAGE/bin/agent-migrate-persona-state)
# against throwaway fixture trees and asserts on what that script actually did:
# no path or permission logic is reimplemented here. Only the ambient
# environment is faked:
#
#   - PI_STACK_PI_HOME points at a fixture tree, so the "state directory" the
#     script migrates is never the live /var/lib/pi/.pi.
#   - PI_STACK_PI_USER is the user running this harness, because a build user
#     cannot create a directory owned by another user; the ownership REFUSAL is
#     still exercised, by pointing the expectation at a name nothing is owned by.
#   - PI_STACK_NONO_STATE_ROOT is a fixture directory and NONO_BIN is a fixture
#     stub, so no real nono process and no real sudo are ever involved.
#
# Every fixture directory is writable by this user, so the script's one write
# succeeds unprivileged and its sudo escalation path is never entered here.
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

assert_absent() {
  local path="$1" label="$2"
  if [[ -e "$path" ]] || [[ -L "$path" ]]; then
    fail "$label: expected '$path' to be absent"
  fi
  return 0
}

assert_real_dir() {
  local path="$1" label="$2"
  if [[ -L "$path" ]] || [[ ! -d "$path" ]]; then
    fail "$label: expected '$path' to be a real directory"
  fi
  return 0
}

assert_link_text() {
  # assert_link_text <path> <expected-target-text> <label>
  local path="$1" expected="$2" label="$3" actual=""
  if [[ ! -L "$path" ]]; then
    fail "$label: expected '$path' to be a symlink"
    return 0
  fi
  actual="$(readlink "$path" 2>/dev/null || true)"
  if [[ "$actual" != "$expected" ]]; then
    fail "$label: expected '$path' -> '$expected', got '$actual'"
  fi
  return 0
}

resolve_dir() {
  # resolve_dir <path>: the symlink-free path of a directory, or nothing when
  # it cannot be entered (missing, dangling, unreadable).
  local dir="$1" resolved=""
  if resolved="$(cd -- "$dir" 2>/dev/null && pwd -P)"; then
    printf '%s\n' "$resolved"
  fi
  return 0
}

assert_alias() {
  # assert_alias <label>: the standard name is a link resolving to the legacy
  # directory, which is the whole contract of a successful migration.
  local label="$1" resolved="" legacy_resolved=""
  assert_link_text "$PERSONA" "agent" "$label"
  resolved="$(resolve_dir "$PERSONA")"
  legacy_resolved="$(resolve_dir "$LEGACY")"
  if [[ -z "$legacy_resolved" ]]; then
    fail "$label: the fixture legacy directory '$LEGACY' does not resolve"
    return 0
  fi
  if [[ "$resolved" != "$legacy_resolved" ]]; then
    fail "$label: expected '$PERSONA' to resolve to '$legacy_resolved', got '${resolved:-<unresolved>}'"
  fi
  return 0
}

assert_legacy_intact() {
  # The legacy directory and its (fixture) credential file survive every
  # invocation: the migration aliases state, it never rewrites it.
  local label="$1"
  assert_real_dir "$LEGACY" "$label: the legacy work directory"
  if [[ ! -f "$LEGACY/auth.json" ]]; then
    fail "$label: expected the legacy credential file to survive"
    return 0
  fi
  if ! grep -q -F -- 'fixture credential placeholder' "$LEGACY/auth.json"; then
    fail "$label: the legacy credential file's contents changed"
  fi
  return 0
}

assert_output_contains() {
  # assert_output_contains <file> <literal> <label>
  local file="$1" needle="$2" label="$3"
  if ! grep -q -F -- "$needle" "$file"; then
    fail "$label: expected '$needle' in the output; output was:"
    cat -- "$file" >&2 || true
  fi
  return 0
}

# --- fixture ---------------------------------------------------------------

if [[ -z "${SCRIPT_PACKAGE:-}" ]]; then
  printf '%s\n' 'agent-migrate-persona-state: SCRIPT_PACKAGE is empty; this harness needs the built script' >&2
  exit 1
fi

MIGRATE="${SCRIPT_PACKAGE}/bin/agent-migrate-persona-state"
RUN_USER="$(id -un)"

ROOT="$(mktemp -d)"
PI_HOME="$ROOT/pihome"
LEGACY="$PI_HOME/agent"
PERSONA="$PI_HOME/agent-work"
NONO_STATE="$ROOT/nono-state"
IDLE_NONO="$ROOT/nono-idle"

# Fixture `nono ps`: prints $FAKE_NONO_PS_OUTPUT when that is set and nothing at
# all otherwise (which the script reads as "no live session").
cat >"$IDLE_NONO" <<'STUB'
#!/bin/bash
if [[ -n "${FAKE_NONO_PS_OUTPUT:-}" ]]; then
  printf '%s\n' "$FAKE_NONO_PS_OUTPUT"
fi
exit 0
STUB
chmod 0755 "$IDLE_NONO"

export PI_STACK_PI_HOME="$PI_HOME"
export PI_STACK_PI_USER="$RUN_USER"
export PI_STACK_NONO_STATE_ROOT="$NONO_STATE"
export NONO_BIN="$IDLE_NONO"

cleanup() {
  rm -rf -- "$ROOT"
}
trap cleanup EXIT

reset_fixture() {
  # A host configured before the persona hierarchy: the pi state tree exists,
  # the legacy work agent dir holds state (including a credential file this
  # script must never touch), and the standard per-persona name does not exist.
  rm -rf -- "$PI_HOME" "$NONO_STATE" "$ROOT/elsewhere" "$ROOT/real-agent"
  mkdir -p "$LEGACY" "$NONO_STATE"
  printf '%s\n' '{"fixture":"fixture credential placeholder"}' >"$LEGACY/auth.json"
  export PI_STACK_PI_USER="$RUN_USER"
  export NONO_BIN="$IDLE_NONO"
  unset FAKE_NONO_PS_OUTPUT
}

run_migrate() {
  # run_migrate <outfile> <errfile> [args...]: runs the real script with the
  # fixture environment on stdout/stderr and prints its exit status. stdin is
  # /dev/null so an unexpected prompt fails fast instead of waiting on a
  # terminal the build sandbox does not have.
  local out="$1" err="$2"
  shift 2
  local status=0
  if "$MIGRATE" "$@" >"$out" 2>"$err" </dev/null; then
    status=0
  else
    status=$?
  fi
  printf '%s\n' "$status"
}

# --- scenarios -------------------------------------------------------------

scenario_help() {
  local out="$ROOT/help.out" err="$ROOT/help.err" status

  status="$(run_migrate "$out" "$err" --help)"
  assert_status "$status" 0 "--help"

  # The migration is meaningless without naming the two paths it relates, and
  # --dry-run is the only way to see the decision without changing anything.
  assert_output_contains "$out" "--dry-run" "--help: the dry-run flag"
  assert_output_contains "$out" "$LEGACY" "--help: the legacy work directory"
  assert_output_contains "$out" "$PERSONA" "--help: the standard per-persona name"
}

scenario_dry_run_changes_nothing() {
  local out="$ROOT/dry.out" err="$ROOT/dry.err" status

  reset_fixture

  status="$(run_migrate "$out" "$err" --dry-run)"
  assert_status "$status" 0 "dry run"
  assert_output_contains "$out" "would create: '$PERSONA' -> 'agent'" "dry run: the planned link"
  assert_output_contains "$out" "Dry run" "dry run: the nothing-was-changed line"
  assert_absent "$PERSONA" "dry run"
  assert_legacy_intact "dry run"

  status="$(run_migrate "$out" "$err" -n)"
  assert_status "$status" 0 "dry run (-n)"
  assert_absent "$PERSONA" "dry run (-n)"
  assert_legacy_intact "dry run (-n)"
}

scenario_fresh_installation_is_a_noop() {
  local out="$ROOT/fresh.out" err="$ROOT/fresh.err" status

  # The pi state tree exists but holds no work agent dir: nothing to alias, and
  # creating the standard name here would only make a dangling link.
  reset_fixture
  rm -rf -- "$LEGACY"
  status="$(run_migrate "$out" "$err")"
  assert_status "$status" 0 "fresh installation"
  assert_output_contains "$out" "nothing to migrate" "fresh installation"
  assert_absent "$PERSONA" "fresh installation"

  # A tree that does not exist at all is equally fresh.
  rm -rf -- "$PI_HOME"
  status="$(run_migrate "$out" "$err")"
  assert_status "$status" 0 "absent state tree"
  assert_output_contains "$out" "nothing to migrate" "absent state tree"
  assert_absent "$PERSONA" "absent state tree"

  # A leftover alias with no legacy directory behind it is reported instead of
  # being blessed or silently removed.
  reset_fixture
  rm -rf -- "$LEGACY"
  ln -s agent "$PERSONA"
  status="$(run_migrate "$out" "$err")"
  assert_status "$status" 1 "leftover alias"
  assert_output_contains "$out" "is absent while '$PERSONA' exists" "leftover alias"
  assert_link_text "$PERSONA" "agent" "leftover alias: left untouched"
}

scenario_migrates_and_is_repeatable() {
  local out="$ROOT/migrate.out" err="$ROOT/migrate.err" status

  reset_fixture

  status="$(run_migrate "$out" "$err")"
  assert_status "$status" 0 "migrate"
  assert_output_contains "$out" "Created '$PERSONA' -> 'agent'" "migrate: the created link"
  assert_output_contains "$out" "Migration complete" "migrate: the completion line"
  assert_alias "migrate"
  assert_legacy_intact "migrate"
  # Both names now reach the same data: the fixture credential file is visible
  # through the standard name too.
  if [[ ! -f "$PERSONA/auth.json" ]]; then
    fail "migrate: expected the legacy state to be reachable through '$PERSONA'"
  fi

  # A second run is a successful no-op that leaves the link exactly as it was.
  status="$(run_migrate "$out" "$err")"
  assert_status "$status" 0 "repeated run"
  assert_output_contains "$out" "already migrated" "repeated run"
  assert_alias "repeated run"
  assert_legacy_intact "repeated run"
}

scenario_independent_target_conflict() {
  local out="$ROOT/conflict.out" err="$ROOT/conflict.err" status

  reset_fixture
  mkdir -p "$PERSONA"
  printf '%s\n' '{"fixture":"independent state"}' >"$PERSONA/settings.json"

  # The refusal is the same whether or not the run may write at all, so both
  # spellings are exercised on one fixture.
  status="$(run_migrate "$out" "$err")"
  assert_status "$status" 1 "independent target conflict"
  assert_output_contains "$out" "both locations hold independent state" "independent target conflict"

  status="$(run_migrate "$out" "$err" --dry-run)"
  assert_status "$status" 1 "independent target conflict (dry run)"
  assert_output_contains "$out" "both locations hold independent state" "independent target conflict (dry run)"

  # Neither side is merged, overwritten or deleted.
  assert_real_dir "$PERSONA" "independent target conflict: the target"
  if [[ ! -f "$PERSONA/settings.json" ]]; then
    fail "independent target conflict: the target's own state was removed"
  fi
  assert_legacy_intact "independent target conflict"
}

scenario_foreign_symlink() {
  local out="$ROOT/foreign.out" err="$ROOT/foreign.err" status

  reset_fixture
  mkdir -p "$ROOT/elsewhere"
  ln -s "$ROOT/elsewhere" "$PERSONA"

  status="$(run_migrate "$out" "$err")"
  assert_status "$status" 1 "foreign symlink"
  assert_output_contains "$out" "not to the legacy work directory" "foreign symlink"
  assert_link_text "$PERSONA" "$ROOT/elsewhere" "foreign symlink: left untouched"
  assert_legacy_intact "foreign symlink"
}

scenario_dangling_symlink() {
  local out="$ROOT/dangling.out" err="$ROOT/dangling.err" status

  reset_fixture
  ln -s "$ROOT/no-such-directory" "$PERSONA"

  status="$(run_migrate "$out" "$err")"
  assert_status "$status" 1 "dangling symlink"
  assert_output_contains "$out" "does not resolve to a directory" "dangling symlink"
  assert_link_text "$PERSONA" "$ROOT/no-such-directory" "dangling symlink: left untouched"
  assert_legacy_intact "dangling symlink"
}

scenario_legacy_is_a_symlink() {
  local out="$ROOT/legacy-link.out" err="$ROOT/legacy-link.err" status

  reset_fixture
  mv "$LEGACY" "$ROOT/real-agent"
  ln -s "$ROOT/real-agent" "$LEGACY"

  status="$(run_migrate "$out" "$err")"
  assert_status "$status" 1 "legacy is a symlink"
  assert_output_contains "$out" "'$LEGACY' is a symlink" "legacy is a symlink"
  assert_link_text "$LEGACY" "$ROOT/real-agent" "legacy is a symlink: left untouched"
  assert_absent "$PERSONA" "legacy is a symlink"
}

scenario_foreign_owner() {
  local out="$ROOT/owner.out" err="$ROOT/owner.err" status

  reset_fixture
  # Nothing in these fixtures is owned by this name, which is exactly the
  # ownership refusal under test.
  export PI_STACK_PI_USER="not-a-user-on-this-host"

  status="$(run_migrate "$out" "$err")"
  assert_status "$status" 1 "foreign owner"
  assert_output_contains "$out" "not by 'not-a-user-on-this-host'" "foreign owner"
  assert_absent "$PERSONA" "foreign owner"
  assert_legacy_intact "foreign owner"

  export PI_STACK_PI_USER="$RUN_USER"
}

scenario_state_tree_is_a_symlink() {
  local out="$ROOT/home-link.out" err="$ROOT/home-link.err" status

  reset_fixture
  mv "$PI_HOME" "$ROOT/pihome-real"
  ln -s "$ROOT/pihome-real" "$PI_HOME"

  status="$(run_migrate "$out" "$err")"
  assert_status "$status" 1 "state tree is a symlink"
  assert_output_contains "$out" "'$PI_HOME' is a symlink" "state tree is a symlink"
  assert_absent "$ROOT/pihome-real/agent-work" "state tree is a symlink"
}

scenario_active_session_refusal() {
  local out="$ROOT/session.out" err="$ROOT/session.err" status

  reset_fixture
  export FAKE_NONO_PS_OUTPUT="pi-20260101T000000 work-shell running"

  status="$(run_migrate "$out" "$err")"
  assert_status "$status" 1 "active session"
  assert_output_contains "$out" "Refusing to migrate while a session may be live" "active session"
  assert_output_contains "$out" "work-shell" "active session: the session it reported"
  assert_absent "$PERSONA" "active session"
  assert_legacy_intact "active session"

  # A dry run reports the plan without evaluating the live-session check, so it
  # still succeeds while a session is supposedly live (and changes nothing).
  status="$(run_migrate "$out" "$err" --dry-run)"
  assert_status "$status" 0 "active session: dry run"
  assert_absent "$PERSONA" "active session: dry run"

  unset FAKE_NONO_PS_OUTPUT
}

scenario_unestablishable_session_status_refuses() {
  local out="$ROOT/nono.out" err="$ROOT/nono.err" status

  reset_fixture
  export NONO_BIN="$ROOT/no-such-nono"

  status="$(run_migrate "$out" "$err")"
  assert_status "$status" 1 "unusable nono"
  assert_output_contains "$out" "no usable nono binary" "unusable nono"
  assert_absent "$PERSONA" "unusable nono"
  assert_legacy_intact "unusable nono"

  export NONO_BIN="$IDLE_NONO"
}

scenario_help
scenario_dry_run_changes_nothing
scenario_fresh_installation_is_a_noop
scenario_migrates_and_is_repeatable
scenario_independent_target_conflict
scenario_foreign_symlink
scenario_dangling_symlink
scenario_legacy_is_a_symlink
scenario_foreign_owner
scenario_state_tree_is_a_symlink
scenario_active_session_refusal
scenario_unestablishable_session_status_refuses

if [[ "$failures" -ne 0 ]]; then
  printf '%s assertion(s) failed\n' "$failures" >&2
  exit 1
fi

printf 'agent-migrate-persona-state: all assertions passed\n'
