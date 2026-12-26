#!/bin/bash
# Harness for agent-plan-create's frontmatter mode, run as the flake check
# "agent-plan-create-test" (see mkTest in nix/scripts/flake.nix). Every
# scenario invokes the built package through SCRIPT_PACKAGE, so it exercises
# the real assembled script -- #include inlining and the yq merge included --
# rather than a re-declaration of its functions.
#
# Nothing here invokes Nix, Git, agent-validate, or a project formatter or
# linter. The frontmatter target is always a throwaway agent definition inside
# a fixture PI_CODING_AGENT_DIR, which is the one location the script writes
# without requiring a repository, so no fixture needs a working tree.

# frontmatter mode merges with yq, which the built script only finds because
# this harness declares the dependency: writeShellApplication exports it onto
# PATH and the child process inherits that. Referenced below so the
# substitution (and therefore runtimeInputs) actually happens.
: "${PKG_yq_go:=}"
# The leaf's built package, set by the check builder (mkTest): shellcheck does
# not assume an all-caps name comes from the environment.
: "${SCRIPT_PACKAGE:=}"

AGENT_PLAN_CREATE="$SCRIPT_PACKAGE/bin/agent-plan-create"
ROOT="$(realpath -m -- "$(mktemp -d)")"
PI_AGENT_DIR="$ROOT/pi-agent"
AGENTS_DIR="$PI_AGENT_DIR/agents"

failures=0
RUN_STATUS=0
RUN_OUTPUT=""

cleanup() {
  rm -rf "$ROOT"
}
trap cleanup EXIT

# --- assertion helpers -----------------------------------------------------
#
# Helpers always return 0 and only count failures, so one broken expectation
# cannot hide the rest under the builder's errexit.

fail() {
  failures=$((failures + 1))
  printf 'FAIL: %s\n' "$*" >&2
}

assert_executable() {
  local path="$1" label="$2"
  if [[ ! -x "$path" ]]; then
    fail "$label: '$path' is not an executable binary"
  fi
  return 0
}

assert_ok() {
  local label="$1"
  if [[ "$RUN_STATUS" -ne 0 ]]; then
    fail "$label: expected exit status 0, got $RUN_STATUS; output:"
    printf '%s\n' "$RUN_OUTPUT" >&2
  fi
  return 0
}

assert_failed() {
  local label="$1"
  if [[ "$RUN_STATUS" -eq 0 ]]; then
    fail "$label: expected a non-zero exit status, got 0"
    printf '%s\n' "$RUN_OUTPUT" >&2
  fi
  return 0
}

assert_output_contains() {
  local needle="$1" label="$2"
  if [[ "$RUN_OUTPUT" != *"$needle"* ]]; then
    fail "$label: expected output to mention '$needle'; got:"
    printf '%s\n' "$RUN_OUTPUT" >&2
  fi
  return 0
}

assert_file_line() {
  local file="$1" line="$2" label="$3"
  if ! grep -qxF -- "$line" "$file"; then
    fail "$label: expected the line $(printf '%q' "$line") in $file; got:"
    cat "$file" >&2
  fi
  return 0
}

assert_file_contains() {
  local file="$1" needle="$2" label="$3"
  if ! grep -qF -- "$needle" "$file"; then
    fail "$label: expected $(printf '%q' "$needle") in $file; got:"
    cat "$file" >&2
  fi
  return 0
}

assert_no_explicit_key() {
  local file="$1" label="$2"
  if grep -qE '^[[:space:]]*\? ' "$file"; then
    fail "$label: a YAML explicit-key ('? ') line in $file would not be parsed by the permission system"
    cat "$file" >&2
  fi
  return 0
}

assert_delimiter_count() {
  local file="$1" label="$2" count
  count="$(grep -cxF -- '---' "$file" || true)"
  if [[ "$count" -ne 2 ]]; then
    fail "$label: expected exactly 2 frontmatter delimiters in $file, found ${count:-0}"
  fi
  return 0
}

assert_same() {
  local actual="$1" expected="$2" label="$3"
  if [[ "$actual" != "$expected" ]]; then
    fail "$label: content changed unexpectedly"
    diff <(printf '%s\n' "$expected") <(printf '%s\n' "$actual") >&2 || true
  fi
  return 0
}

assert_after() {
  # assert_after <file> <earlier> <later> <label>: YAML mapping order decides
  # last-match-wins, so a granted rule must land after the template's denies.
  local file="$1" earlier="$2" later="$3" label="$4"
  local earlier_line later_line
  earlier_line="$(grep -nF -- "$earlier" "$file" | head -n1 | cut -d: -f1 || true)"
  later_line="$(grep -nF -- "$later" "$file" | head -n1 | cut -d: -f1 || true)"
  if [[ -z "$earlier_line" || -z "$later_line" || "$later_line" -le "$earlier_line" ]]; then
    fail "$label: expected '$later' after '$earlier' (lines '${earlier_line:-}' and '${later_line:-}'); got:"
    cat "$file" >&2
  fi
  return 0
}

# --- fixtures -------------------------------------------------------------

# The part of an agent definition below its closing "---" delimiter.
body_of() {
  awk 'seen == 2 { print } /^---$/ { seen++ }' "$1"
}

# write_agent_file <slot>: a per-dispatch definition with the shape the real
# template has -- top-level keys, a nested permission mapping with a nested
# bash rule map, and a body -- so a merge can be checked for preservation of
# everything it does not target.
write_agent_file() {
  local slot="$1"
  mkdir -p "$AGENTS_DIR"
  printf '%s\n' \
    '---' \
    'description: fixture implementation agent' \
    'display_name: Implement' \
    'permission:' \
    '  read: allow' \
    '  write: allow' \
    '  bash:' \
    '    "git *": allow' \
    '    "git push*": deny' \
    '---' \
    '' \
    'Fixture body line one.' \
    '' \
    'Fixture body line two.' >"$AGENTS_DIR/IMPLEMENT-$slot.md"
}

# run_frontmatter <args...>: invoke the built script's frontmatter mode against
# the fixture agents directory, capturing status and combined output.
run_frontmatter() {
  RUN_STATUS=0
  RUN_OUTPUT="$(PI_CODING_AGENT_DIR="$PI_AGENT_DIR" "$AGENT_PLAN_CREATE" frontmatter "$@" 2>&1)" || RUN_STATUS=$?
}

# --- scenarios ------------------------------------------------------------

# --slot <n> resolves the per-dispatch definition the primary mode would have
# allocated, and merges into it in place.
scenario_slot_merges_key() {
  write_agent_file 2
  local file="$AGENTS_DIR/IMPLEMENT-2.md" before_body
  before_body="$(body_of "$file")"

  run_frontmatter --slot 2 thinking=high
  assert_ok "slot: merging a key=value pair"
  assert_file_line "$file" 'thinking: high' "slot: the key=value pair is written"
  assert_file_line "$file" 'description: fixture implementation agent' "slot: an existing top-level key is preserved"
  assert_file_line "$file" 'display_name: Implement' "slot: an existing key keeps its value"
  assert_file_line "$file" '  write: allow' "slot: a nested permission key is preserved"
  assert_file_contains "$file" 'git push*' "slot: a nested bash rule is preserved"
  assert_same "$(body_of "$file")" "$before_body" "slot: the body is untouched"
  assert_delimiter_count "$file" "slot: the frontmatter block stays delimited"
}

# A granted allow rule is a plain single-line double-quoted mapping key, and it
# lands after the template's broad denies so last-match-wins keeps it.
scenario_slot_allow_bash() {
  write_agent_file 3
  local file="$AGENTS_DIR/IMPLEMENT-3.md"

  run_frontmatter --slot 3 --allow-bash "agent-validate"
  assert_ok "allow-bash: granting a rule by slot"
  assert_file_contains "$file" '"agent-validate": allow' "allow-bash: the rule is a double-quoted single-line key"
  assert_no_explicit_key "$file" "allow-bash: no explicit-key line"
  assert_file_contains "$file" 'git push*' "allow-bash: the template's denies are preserved"
  assert_after "$file" 'git push*' '"agent-validate": allow' "allow-bash: the rule lands after the broad denies"

  # Repeated flags in one invocation both land, and the first survives.
  run_frontmatter --slot 3 --allow-bash "agent-validate" --allow-bash "kommit *"
  assert_ok "allow-bash: two rules in one invocation"
  assert_file_contains "$file" '"agent-validate": allow' "allow-bash: the first rule survives the second"
  assert_file_contains "$file" '"kommit *": allow' "allow-bash: the second rule is granted"
}

# Anything outside the 1..MAX_DISPATCH_SLOTS pool, and any valid slot whose
# definition was never allocated, is refused before the file is touched.
scenario_slot_validation() {
  write_agent_file 4
  local file="$AGENTS_DIR/IMPLEMENT-4.md" before bad
  before="$(<"$file")"

  for bad in 0 11 abc -1 1.5; do
    run_frontmatter --slot "$bad" thinking=high
    assert_failed "slot: rejecting '$bad'"
    assert_output_contains "Invalid slot" "slot: '$bad' is reported as an invalid slot"
  done

  run_frontmatter --slot ""
  assert_failed "slot: an empty value"
  assert_output_contains "--slot requires a value" "slot: an empty value names the flag"

  run_frontmatter --slot 4
  assert_failed "slot: no merge arguments"
  assert_output_contains "at least one key=value" "slot: a bare slot refuses to rewrite the file"

  run_frontmatter --slot
  assert_failed "slot: a bare --slot flag"
  assert_output_contains "Usage:" "slot: a bare --slot prints the usage"

  assert_same "$(<"$file")" "$before" "slot: a refused slot never modifies the definition"

  # A slot in range with no definition: refused, and nothing is created.
  run_frontmatter --slot 7 thinking=high
  assert_failed "slot: an unallocated slot"
  assert_output_contains "IMPLEMENT-7" "slot: the error names the unallocated slot"
  if [[ -e "$AGENTS_DIR/IMPLEMENT-7.md" ]]; then
    fail "slot: frontmatter mode must never create a dispatch definition"
  fi
}

# The explicit path form is unchanged, and produces the same result as --slot
# on an identical definition.
scenario_path_mode() {
  write_agent_file 5
  write_agent_file 6
  local file="$AGENTS_DIR/IMPLEMENT-5.md" slot_file="$AGENTS_DIR/IMPLEMENT-6.md" before_body
  before_body="$(body_of "$file")"

  run_frontmatter "$file" thinking=high --allow-bash "agent-validate"
  assert_ok "path: merging by explicit path"
  assert_file_line "$file" 'thinking: high' "path: the key=value pair is written"
  assert_file_contains "$file" '"agent-validate": allow' "path: the allow rule is granted"
  assert_file_line "$file" 'description: fixture implementation agent' "path: existing keys are preserved"
  assert_same "$(body_of "$file")" "$before_body" "path: the body is untouched"

  run_frontmatter --slot 6 thinking=high --allow-bash "agent-validate"
  assert_ok "path: the same merge by slot"
  assert_same "$(<"$slot_file")" "$(<"$file")" "path: --slot and the path form agree byte for byte"

  # A non-.md target is still refused, before anything is written.
  local txt="$ROOT/not-an-agent.txt"
  printf '%s\n' 'not frontmatter' >"$txt"
  run_frontmatter "$txt" thinking=high
  assert_failed "path: a non-.md target"
  assert_output_contains "not a .md file" "path: the refusal names the extension rule"
  assert_file_line "$txt" 'not frontmatter' "path: the refused target is left alone"
}

assert_executable "${PKG_yq_go}/bin/yq" "harness: yq is substituted from PKG_yq_go"
assert_executable "$AGENT_PLAN_CREATE" "harness: the built script is invoked from SCRIPT_PACKAGE"

scenario_slot_merges_key
scenario_slot_allow_bash
scenario_slot_validation
scenario_path_mode

if [[ "$failures" -ne 0 ]]; then
  printf '%s assertion(s) failed\n' "$failures" >&2
  exit 1
fi

printf 'agent-plan-create: all assertions passed\n'
