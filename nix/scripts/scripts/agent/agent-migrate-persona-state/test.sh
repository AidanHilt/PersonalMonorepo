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
#     stub that answers 'nono ps --json' with $FAKE_NONO_PS_JSON (an empty array
#     by default), so no real nono process is ever involved.
#   - a fixture directory is prepended to PATH, holding an `id` stub that decides
#     which account the script believes it runs as ($FAKE_ID_USER, this user by
#     default) and a `sudo` stub that records what it was asked to run and then
#     runs it here. That is what makes both contexts of the live-session probe
#     reachable without this harness changing its own identity or privileges: as
#     the pi account the probe runs in place, and as anyone else it is handed to
#     the pi account through the one sudo transition.
#
# Every fixture directory is writable by this user, so the script's one write
# succeeds unprivileged and its sudo escalation path for the LINK is never
# entered here; the probe's transition is the fixture above, never the real one.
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

assert_no_sudo() {
  # assert_no_sudo <label>: the probe ran in place, as this very account.
  local label="$1"
  if [[ -s "$SUDO_ARGV" ]]; then
    fail "$label: expected no privilege transition, but sudo was asked for: $(tr '\n' ';' <"$SUDO_ARGV")"
  fi
  return 0
}

assert_sudo_as_pi() {
  # assert_sudo_as_pi <label>: the probe was handed to the pi account through
  # exactly the transition under test, with the JSON flag intact. Recorded by the
  # fixture sudo, which then runs what it was given here.
  local label="$1"
  if [[ ! -s "$SUDO_ARGV" ]]; then
    fail "$label: expected the probe to run as '$RUN_USER' through sudo, but sudo was never asked"
    return 0
  fi
  if ! grep -q -F -- "-u $RUN_USER " "$SUDO_ARGV"; then
    fail "$label: expected sudo to be asked for '$RUN_USER', got: $(tr '\n' ';' <"$SUDO_ARGV")"
  fi
  if ! grep -q -F -- "--json" "$SUDO_ARGV"; then
    fail "$label: expected the transitioned probe to ask nono for JSON, got: $(tr '\n' ';' <"$SUDO_ARGV")"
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
STUB_BIN="$ROOT/stubbin"
SUDO_ARGV="$ROOT/sudo-argv"

# Fixture `nono ps --json`: prints $FAKE_NONO_PS_JSON verbatim (an empty array
# by default, which is what nono answers when no session exists), records the
# arguments it was given in $FAKE_NONO_ARGV_FILE when that is set, writes
# $FAKE_NONO_PS_ERROR to stderr, and exits with $FAKE_NONO_PS_STATUS. Every flag
# is accepted and ignored: which one the script passes is the script's business.
cat >"$IDLE_NONO" <<'STUB'
#!/bin/bash
if [[ -n "${FAKE_NONO_ARGV_FILE:-}" ]]; then
  printf '%s\n' "$*" >>"$FAKE_NONO_ARGV_FILE"
fi
if [[ -n "${FAKE_NONO_PS_ERROR:-}" ]]; then
  printf '%s\n' "$FAKE_NONO_PS_ERROR" >&2
fi
printf '%s\n' "${FAKE_NONO_PS_JSON-[]}"
exit "${FAKE_NONO_PS_STATUS:-0}"
STUB
chmod 0755 "$IDLE_NONO"

export PI_STACK_PI_HOME="$PI_HOME"
export PI_STACK_PI_USER="$RUN_USER"
export PI_STACK_NONO_STATE_ROOT="$NONO_STATE"
export NONO_BIN="$IDLE_NONO"

cleanup() {
  # The unreadable-state-dir fixture removes its own mode again, but a mode that
  # survives an aborted run must not keep the tree from being deleted.
  chmod -R u+rwX -- "$ROOT" 2>/dev/null || true
  rm -rf -- "$ROOT"
}
trap cleanup EXIT

install_stubs() {
  # The PATH prefix the script runs with. `id` reports whichever account the
  # scenario is about and `sudo` records the transition it was asked for and then
  # runs it here -- so a probe "as pi" really executes, just not as another user.
  # Either stub can be made to fail, which is how "cannot assume the pi identity"
  # is exercised without this harness changing its own identity or privileges.
  mkdir -p "$STUB_BIN"
  cat >"$STUB_BIN/id" <<'STUB'
#!/bin/bash
if [[ -n "${FAKE_ID_STATUS:-}" ]]; then
  exit "$FAKE_ID_STATUS"
fi
if [[ "${1:-}" != "-un" ]]; then
  printf 'fixture id: only -un is supported, got: %s\n' "$*" >&2
  exit 64
fi
printf '%s\n' "${FAKE_ID_USER:-}"
STUB
  cat >"$STUB_BIN/sudo" <<'STUB'
#!/bin/bash
if [[ -n "${FAKE_SUDO_ARGV_FILE:-}" ]]; then
  printf '%s\n' "$*" >>"$FAKE_SUDO_ARGV_FILE"
fi
if [[ -n "${FAKE_SUDO_ERROR:-}" ]]; then
  printf '%s\n' "$FAKE_SUDO_ERROR" >&2
fi
if [[ -n "${FAKE_SUDO_STATUS:-}" ]]; then
  exit "$FAKE_SUDO_STATUS"
fi
if [[ "${1:-}" != "-u" ]] || [[ -z "${2:-}" ]]; then
  printf 'fixture sudo: expected -u USER, got: %s\n' "$*" >&2
  exit 64
fi
shift 2
exec "$@"
STUB
  chmod 0755 "$STUB_BIN/id" "$STUB_BIN/sudo"
}

reset_fixture() {
  # A host configured before the persona hierarchy: the pi state tree exists,
  # the legacy work agent dir holds state (including a credential file this
  # script must never touch), and the standard per-persona name does not exist.
  rm -rf -- "$PI_HOME" "$NONO_STATE" "$ROOT/elsewhere" "$ROOT/real-agent"
  mkdir -p "$LEGACY" "$NONO_STATE"
  printf '%s\n' '{"fixture":"fixture credential placeholder"}' >"$LEGACY/auth.json"
  install_stubs
  : >"$SUDO_ARGV"
  export PI_STACK_PI_USER="$RUN_USER"
  export NONO_BIN="$IDLE_NONO"
  export FAKE_NONO_PS_JSON='[]'
  # The script runs as this account by default, i.e. already pi.
  export FAKE_ID_USER="$RUN_USER"
  export FAKE_SUDO_ARGV_FILE="$SUDO_ARGV"
  unset FAKE_NONO_ARGV_FILE FAKE_NONO_PS_ERROR FAKE_NONO_PS_STATUS
  unset FAKE_ID_STATUS FAKE_SUDO_STATUS FAKE_SUDO_ERROR
}

run_migrate() {
  # run_migrate <outfile> <errfile> [args...]: runs the real script with the
  # fixture environment on stdout/stderr and prints its exit status. stdin is
  # /dev/null so an unexpected prompt fails fast instead of waiting on a
  # terminal the build sandbox does not have.
  local out="$1" err="$2"
  shift 2
  local status=0
  if PATH="$STUB_BIN:$PATH" "$MIGRATE" "$@" >"$out" 2>"$err" </dev/null; then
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
  rm -f -- "$ROOT/nono-argv"
  export FAKE_NONO_ARGV_FILE="$ROOT/nono-argv"

  status="$(run_migrate "$out" "$err")"
  assert_status "$status" 0 "migrate"
  assert_output_contains "$out" "Created '$PERSONA' -> 'agent'" "migrate: the created link"
  assert_output_contains "$out" "Migration complete" "migrate: the completion line"
  # The probe has to ask nono for its JSON answer: the array is what tells an
  # empty session list apart from "could not run at all".
  assert_output_contains "$ROOT/nono-argv" "--json" "migrate: the probe asks for JSON"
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
  export FAKE_NONO_PS_JSON='[{"name":"pi-20260101T000000","status":"running","persona":"work"}]'

  status="$(run_migrate "$out" "$err")"
  assert_status "$status" 1 "active session"
  assert_output_contains "$out" "Refusing to migrate while a session may be live" "active session"
  assert_output_contains "$out" "pi-20260101T000000" "active session: the session it reported"
  assert_absent "$PERSONA" "active session"
  assert_legacy_intact "active session"

  # A dry run reports the plan without evaluating the live-session check, so it
  # still succeeds while a session is supposedly live (and changes nothing).
  status="$(run_migrate "$out" "$err" --dry-run)"
  assert_status "$status" 0 "active session: dry run"
  assert_absent "$PERSONA" "active session: dry run"

  # Two sessions are refused the same way as one, and both are reported.
  reset_fixture
  export FAKE_NONO_PS_JSON='[{"name":"pi-a","status":"running"},{"name":"pi-b","status":"detached"}]'
  status="$(run_migrate "$out" "$err")"
  assert_status "$status" 1 "two active sessions"
  assert_output_contains "$out" "pi-b" "two active sessions: the second session"
  assert_absent "$PERSONA" "two active sessions"

  export FAKE_NONO_PS_JSON='[]'
}

scenario_any_empty_json_array_is_quiet() {
  # An array with no entries is the only quiet answer, whatever whitespace nono
  # surrounds it with.
  local out="$ROOT/quiet.out" err="$ROOT/quiet.err" status variant

  for variant in '[]' '[ ]' $'[\n]'; do
    reset_fixture
    export FAKE_NONO_PS_JSON="$variant"
    status="$(run_migrate "$out" "$err")"
    assert_status "$status" 0 "empty array '$variant'"
    assert_alias "empty array '$variant'"
    assert_legacy_intact "empty array '$variant'"
  done

  export FAKE_NONO_PS_JSON='[]'
}

scenario_unreadable_session_answer_refuses() {
  # Every answer that is not a single JSON array is "cannot establish": the
  # probe fails closed instead of reading an unparsed answer as consent. The
  # bare-text line is what 'nono ps' prints on an empty state, so a probe that
  # silently lost its --json flag would be refused too.
  local out="$ROOT/answer.out" err="$ROOT/answer.err" status answer

  for answer in \
    '' \
    'No running or detached sessions. Use --all to include exited sessions.' \
    '{"sessions":[]}' \
    '[] []' \
    '[' \
    'null'; do
    reset_fixture
    export FAKE_NONO_PS_JSON="$answer"
    status="$(run_migrate "$out" "$err")"
    assert_status "$status" 1 "unreadable answer '$answer'"
    assert_output_contains "$out" "did not answer with a single JSON array" "unreadable answer '$answer'"
    assert_absent "$PERSONA" "unreadable answer '$answer'"
    assert_legacy_intact "unreadable answer '$answer'"
  done

  export FAKE_NONO_PS_JSON='[]'
}

scenario_failing_nono_probe_refuses() {
  local out="$ROOT/nono-fail.out" err="$ROOT/nono-fail.err" status

  reset_fixture
  export FAKE_NONO_PS_STATUS=1
  export FAKE_NONO_PS_ERROR='nono: Failed to write config to the state dir'

  status="$(run_migrate "$out" "$err")"
  assert_status "$status" 1 "failing nono probe"
  assert_output_contains "$out" "'nono ps --json' against '$NONO_STATE' failed" "failing nono probe"
  assert_output_contains "$out" "Nothing was changed" "failing nono probe: the reassurance"
  assert_absent "$PERSONA" "failing nono probe"
  assert_legacy_intact "failing nono probe"

  export FAKE_NONO_PS_STATUS=0
}

scenario_probe_runs_in_place_as_pi() {
  # The common case: this run already is the account that owns the session store,
  # so the probe runs directly and nothing is escalated -- not even for the probe.
  local out="$ROOT/inplace.out" err="$ROOT/inplace.err" status

  reset_fixture
  export FAKE_NONO_ARGV_FILE="$ROOT/nono-argv"
  rm -f -- "$ROOT/nono-argv"

  status="$(run_migrate "$out" "$err")"
  assert_status "$status" 0 "probe in place"
  assert_output_contains "$ROOT/nono-argv" "--json" "probe in place: the probe asks for JSON"
  assert_no_sudo "probe in place"
  assert_alias "probe in place"
  assert_legacy_intact "probe in place"
}

scenario_probe_runs_as_pi_when_the_caller_is_not_pi() {
  # The case this regression is about: the session state belongs to the pi account
  # while the caller is somebody else. nono answers about the caller's uid, so the
  # probe is handed to pi even when the state dir is perfectly readable here --
  # probing in place made nono report the state as "owned by uid 10001, expected
  # 501" instead of listing this stack's sessions.
  local out="$ROOT/aspi.out" err="$ROOT/aspi.err" status

  reset_fixture
  export FAKE_ID_USER="not-the-pi-account"
  export FAKE_NONO_ARGV_FILE="$ROOT/nono-argv"
  rm -f -- "$ROOT/nono-argv"

  status="$(run_migrate "$out" "$err")"
  assert_status "$status" 0 "probe as pi"
  assert_output_contains "$out" "Asking 'nono ps --json' as '$RUN_USER'" "probe as pi: the transition is announced"
  assert_sudo_as_pi "probe as pi"
  # The fixture nono is the only thing that can record the probe, and the fixture
  # sudo only forwards: this is the probe actually running, once, with --json.
  assert_output_contains "$ROOT/nono-argv" "--json" "probe as pi: the probe asks for JSON"
  assert_alias "probe as pi"
  assert_legacy_intact "probe as pi"

  # The escalated context decides exactly what the in-place one does: an empty
  # array is quiet, and a populated one is a refusal that reports its sessions.
  reset_fixture
  export FAKE_ID_USER="not-the-pi-account"
  export FAKE_NONO_PS_JSON='[{"name":"pi-20260101T000000","status":"running"}]'

  status="$(run_migrate "$out" "$err")"
  assert_status "$status" 1 "probe as pi: live session"
  assert_output_contains "$out" "Refusing to migrate while a session may be live" "probe as pi: live session"
  assert_output_contains "$out" "pi-20260101T000000" "probe as pi: the session it reported"
  assert_sudo_as_pi "probe as pi: live session"
  assert_absent "$PERSONA" "probe as pi: live session"
  assert_legacy_intact "probe as pi: live session"
}

scenario_probe_runs_as_pi_when_root() {
  # Root is not a special case for the probe: it is not the pi account either, so
  # the answer is still asked for as pi. Refusing outright instead left a host
  # where the migration ran as root unable to migrate at all.
  local out="$ROOT/root.out" err="$ROOT/root.err" status

  reset_fixture
  export FAKE_ID_USER="root"

  status="$(run_migrate "$out" "$err")"
  assert_status "$status" 0 "root context"
  assert_sudo_as_pi "root context"
  assert_alias "root context"
  assert_legacy_intact "root context"
}

scenario_probe_identity_unestablished_refuses() {
  # The probe has to know whether it already is pi. An identity that cannot be
  # established is "cannot establish whether a session is running", never a guess
  # at either context -- and the probe is not run at all.
  local out="$ROOT/identity.out" err="$ROOT/identity.err" status

  reset_fixture
  export FAKE_ID_STATUS=1
  export FAKE_NONO_ARGV_FILE="$ROOT/nono-argv"
  rm -f -- "$ROOT/nono-argv"

  status="$(run_migrate "$out" "$err")"
  assert_status "$status" 1 "unestablished identity"
  assert_output_contains "$out" "cannot determine which account it is" "unestablished identity"
  assert_absent "$ROOT/nono-argv" "unestablished identity: the probe never ran"
  assert_absent "$PERSONA" "unestablished identity"
  assert_legacy_intact "unestablished identity"

  # An identity that answers with nothing at all is just as unestablished.
  reset_fixture
  unset FAKE_ID_STATUS
  export FAKE_ID_USER=""

  status="$(run_migrate "$out" "$err")"
  assert_status "$status" 1 "empty identity"
  assert_output_contains "$out" "cannot determine which account it is" "empty identity"
  assert_absent "$PERSONA" "empty identity"
}

scenario_probe_refused_transition_refuses() {
  # A transition that is refused (no password, no such account, sudo's own error)
  # is not an empty session list: it stops the run like any other unreadable
  # answer, and nothing is written.
  local out="$ROOT/transition.out" err="$ROOT/transition.err" status

  reset_fixture
  export FAKE_ID_USER="not-the-pi-account"
  export FAKE_SUDO_STATUS=1
  export FAKE_SUDO_ERROR='sudo: a password is required'

  status="$(run_migrate "$out" "$err")"
  assert_status "$status" 1 "refused transition"
  assert_output_contains "$out" "could not be run as '$RUN_USER'" "refused transition"
  assert_output_contains "$out" "Nothing was changed" "refused transition: the reassurance"
  assert_absent "$PERSONA" "refused transition"
  assert_legacy_intact "refused transition"
}

scenario_absent_state_dir_is_answered_as_pi() {
  # "No session has registered yet" is an answer about the state, so it comes from
  # the pi account's context too. Deciding it here would turn a state dir this
  # caller cannot see into one that does not exist.
  local out="$ROOT/absent.out" err="$ROOT/absent.err" status

  reset_fixture
  rm -rf -- "$NONO_STATE"

  status="$(run_migrate "$out" "$err")"
  assert_status "$status" 0 "absent state dir, in place"
  assert_output_contains "$out" "No nono state directory" "absent state dir, in place"
  assert_no_sudo "absent state dir, in place"
  assert_alias "absent state dir, in place"

  reset_fixture
  rm -rf -- "$NONO_STATE"
  export FAKE_ID_USER="not-the-pi-account"

  status="$(run_migrate "$out" "$err")"
  assert_status "$status" 0 "absent state dir, as pi"
  assert_output_contains "$out" "No nono state directory" "absent state dir, as pi"
  assert_sudo_as_pi "absent state dir, as pi"
  assert_alias "absent state dir, as pi"
}

scenario_caller_readability_never_decides() {
  # A state dir this caller cannot enter is neither a reason to skip the probe nor
  # an answer on its own: the probe is asked as pi regardless, and its answer -- a
  # quiet empty array here -- is what decides.
  local out="$ROOT/readability.out" err="$ROOT/readability.err" status

  reset_fixture
  chmod 0000 "$NONO_STATE"
  status="$(run_migrate "$out" "$err")"
  chmod 0700 "$NONO_STATE"
  assert_status "$status" 0 "unreadable-by-caller state dir, in place"
  assert_alias "unreadable-by-caller state dir, in place"
  assert_legacy_intact "unreadable-by-caller state dir, in place"

  reset_fixture
  chmod 0000 "$NONO_STATE"
  export FAKE_ID_USER="not-the-pi-account"
  status="$(run_migrate "$out" "$err")"
  chmod 0700 "$NONO_STATE"
  assert_status "$status" 0 "unreadable-by-caller state dir, as pi"
  assert_sudo_as_pi "unreadable-by-caller state dir, as pi"
  assert_alias "unreadable-by-caller state dir, as pi"
  assert_legacy_intact "unreadable-by-caller state dir, as pi"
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
scenario_probe_runs_in_place_as_pi
scenario_probe_runs_as_pi_when_the_caller_is_not_pi
scenario_probe_runs_as_pi_when_root
scenario_probe_identity_unestablished_refuses
scenario_probe_refused_transition_refuses
scenario_absent_state_dir_is_answered_as_pi
scenario_caller_readability_never_decides
scenario_any_empty_json_array_is_quiet
scenario_unreadable_session_answer_refuses
scenario_failing_nono_probe_refuses
scenario_unestablishable_session_status_refuses

if [[ "$failures" -ne 0 ]]; then
  printf '%s assertion(s) failed\n' "$failures" >&2
  exit 1
fi

printf 'agent-migrate-persona-state: all assertions passed\n'
