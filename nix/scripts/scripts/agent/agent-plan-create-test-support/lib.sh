#!/bin/bash
# Assertion and fixture-inspection helpers for the agent-plan-create harness.
# Included by that test.sh, which owns the fixture globals these functions read
# (ROOT, AGENTS_DIR, AGENT_PLAN_DIR, FIXTURE_REPO, AGENTS_ROOT, TOOL_PATH,
# AGENT_PLAN_CREATE, failures).

#shellcheck disable=SC2154

#shellcheck disable=SC2329
fail() {
  failures=$((failures + 1))
  printf 'FAIL: %s\n' "$*" >&2
  return 0
}

#shellcheck disable=SC2329
assert_line_once() {
  # assert_line_once <file> <literal line fragment> <label>: the fragment must
  # occur on exactly one line, so a rule merged twice is a failure.
  local file="$1" needle="$2" label="$3" count
  count="$(grep -c -F -- "$needle" "$file" || true)"
  if [[ "$count" != "1" ]]; then
    fail "$label: expected exactly one line containing '$needle' in $file, got $count"
  fi
  return 0
}

#shellcheck disable=SC2329
assert_no_explicit_key() {
  # assert_no_explicit_key <file> <label>: YAML's explicit-key form ('? key')
  # is what mikefarah/yq emits for keys longer than 128 chars, and the pi
  # permission system cannot parse it -- it falls through to deny.
  local file="$1" label="$2"
  if grep -q '^[[:space:]]*? ' "$file"; then
    fail "$label: '$file' contains a YAML explicit-key ('? ') line; the permission system cannot parse that"
  fi
  return 0
}

#shellcheck disable=SC2329
assert_allow_rule_count() {
  # assert_allow_rule_count <file> <expected> <label>
  local file="$1" expected="$2" label="$3" count
  count="$(grep -c -E -- ':[[:space:]]*allow[[:space:]]*$' "$file" || true)"
  if [[ "$count" != "$expected" ]]; then
    fail "$label: expected $expected allow rule line(s) in $file, got $count"
    printf '%s\n' '--- file ---' >&2
    cat "$file" >&2
  fi
  return 0
}

#shellcheck disable=SC2329
line_number_of() {
  # Prints the 1-based line number of the first line containing <literal>, or
  # nothing when absent.
  local file="$1" needle="$2"
  grep -n -F -m 1 -- "$needle" "$file" | cut -d: -f1 || true
  return 0
}

#shellcheck disable=SC2329
assert_exact_line_once() {
  # assert_exact_line_once <file> <literal line> <label>: the WHOLE line must
  # equal <literal>, so a longer line that merely contains it does not count --
  # the plan's title "# Plan" is a substring of its own "## Planning paths"
  # heading, which a substring assertion would double-count.
  local file="$1" needle="$2" label="$3" count
  count="$(grep -c -x -F -- "$needle" "$file" || true)"
  if [[ "$count" != "1" ]]; then
    fail "$label: expected exactly one line equal to '$needle' in $file, got $count"
  fi
  return 0
}

#shellcheck disable=SC2329
assert_before() {
  # assert_before <file> <first-literal> <second-literal> <label>: merge order
  # is part of the contract (last match wins, so the specific rules must land
  # after the broad ones).
  local file="$1" first="$2" second="$3" label="$4"
  local first_line second_line
  first_line="$(line_number_of "$file" "$first")"
  second_line="$(line_number_of "$file" "$second")"
  if [[ -z "$first_line" || -z "$second_line" ]]; then
    fail "$label: could not locate both rules in $file (first=$first_line second=$second_line)"
    return 0
  fi
  if [[ "$first_line" -ge "$second_line" ]]; then
    fail "$label: expected '$first' (line $first_line) before '$second' (line $second_line) in $file"
  fi
  return 0
}

#shellcheck disable=SC2329
assert_frontmatter_scalar() {
  # assert_frontmatter_scalar <file> <key> <expected> <label>: reads one
  # `key: value` pair out of the frontmatter block only (the body may carry
  # anything), tolerating the optional double quotes yq may put around a
  # scalar.
  local file="$1" key="$2" expected="$3" label="$4" actual
  actual="$(awk -v key="$key" '
    NR == 1 { next }
    $0 == "---" { exit }
    index($0, key ":") == 1 { sub("^[^:]*:[ ]*", ""); print; exit }
  ' "$file")"
  actual="${actual%\"}"
  actual="${actual#\"}"
  if [[ "$actual" != "$expected" ]]; then
    fail "$label: expected '${key}: ${expected}' in $file, got '${actual}'"
  fi
  return 0
}

#shellcheck disable=SC2329
assert_nothing_allocated() {
  # assert_nothing_allocated <label> <definitions-before> <plans-before>: an
  # argument error must neither leak a slot nor leave a plan file behind.
  local label="$1" definitions_before="$2" plans_before="$3"
  if [[ "$(definitions_count)" != "$definitions_before" ]]; then
    fail "$label: no dispatch slot may be allocated, found $(definitions_count) definition(s) (was $definitions_before)"
  fi
  if [[ "$(plan_files_count)" != "$plans_before" ]]; then
    fail "$label: no plan file may be written, found $(plan_files_count) plan file(s) (was $plans_before)"
  fi
  return 0
}

#shellcheck disable=SC2329
definitions_count() {
  # Prints how many per-dispatch definitions exist. Every slot definition is
  # named IMPLEMENT-<n>.md, so the template (IMPLEMENT.md) is the only match
  # to exclude.
  local count=0 f
  for f in "$AGENTS_DIR"/IMPLEMENT-*.md; do
    if [[ "$f" != "$AGENTS_DIR/IMPLEMENT.md" ]]; then
      count=$((count + 1))
    fi
  done
  printf '%s\n' "$count"
}

#shellcheck disable=SC2329
plan_files_count() {
  # Prints how many dispatch plan files exist in the fixture plan dir.
  local count=0 f
  for f in "$PLAN_DIR"/IMPLEMENT-*.md; do
    count=$((count + 1))
  done
  printf '%s\n' "$count"
}

#shellcheck disable=SC2329
latest_definition() {
  # Prints the per-dispatch definition with the highest slot number: a run
  # takes the first free slot, so that is the one the most recent successful
  # invocation allocated.
  local f name n latest="" latest_n=0
  for f in "$AGENTS_DIR"/IMPLEMENT-*.md; do
    name="${f##*/}"
    [[ "$name" =~ ^IMPLEMENT-([0-9]+)\.md$ ]] || continue
    n="${BASH_REMATCH[1]}"
    if [[ "$n" -gt "$latest_n" ]]; then
      latest_n="$n"
      latest="$f"
    fi
  done
  printf '%s\n' "$latest"
}

#shellcheck disable=SC2329
invoke_plan_create() {
  # invoke_plan_create <args...>: run the real script from the fixture repo,
  # with the throwaway PI_CODING_AGENT_DIR and AGENT_PLAN_DIR and the
  # placeholder-provided tools on PATH. The caller captures stdout/stderr.
  (
    cd "$FIXTURE_REPO" || exit 1
    PI_CODING_AGENT_DIR="$AGENTS_ROOT" \
      AGENT_PLAN_DIR="$PLAN_DIR" \
      PATH="$TOOL_PATH:$PATH" \
      "$AGENT_PLAN_CREATE" "$@"
  )
}
