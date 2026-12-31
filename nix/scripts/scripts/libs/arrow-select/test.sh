#!/bin/bash
# Harness for the arrow-select lib, run as the flake check "arrow-select-test".
# No pty here, so it drives the picker's parts directly: key decoding through
# arrow_select_read_key reading a pipe, highlight and accept through
# arrow_select_apply_key, plus rendering and both refusal paths.

#include arrow-select

failures=0

fail() {
  failures=$((failures + 1))
  printf 'FAIL: %s\n' "$*" >&2
  return 0
}

assert_eq() {
  # assert_eq <actual> <expected> <label>
  local actual="$1" expected="$2" label="$3"
  if [[ "$actual" != "$expected" ]]; then
    fail "$label: expected '${expected}', got '${actual}'"
  fi
  return 0
}

WORK_DIR="$(mktemp -d)"
trap 'rm -rf "$WORK_DIR"' EXIT

# --- one key at a time -----------------------------------------------------

assert_eq "$(arrow_select_apply_key down 3 0)" "index:1" "Down moves the highlight down"
assert_eq "$(arrow_select_apply_key up 3 1)" "index:0" "Up moves the highlight up"
assert_eq "$(arrow_select_apply_key down 3 2)" "index:0" "Down past the last candidate wraps to the first"
assert_eq "$(arrow_select_apply_key up 3 0)" "index:2" "Up past the first candidate wraps to the last"
assert_eq "$(arrow_select_apply_key enter 3 1)" "accept" "Enter accepts the highlight"
assert_eq "$(arrow_select_apply_key down 1 0)" "index:0" "a single candidate keeps the highlight in place"
assert_eq "$(arrow_select_apply_key x 3 1)" "ignore" "an unknown key is ignored"
assert_eq "$(arrow_select_apply_key down 0 0)" "ignore" "no candidates means every key is ignored"

# --- a whole key sequence --------------------------------------------------

simulate_selection() {
  # simulate_selection <key>...: the index arrow_select_apply_key reaches after
  # those keys, walked the way the interactive loop walks them.
  local count=3 index=0 key action
  for key in "$@"; do
    action="$(arrow_select_apply_key "$key" "$count" "$index")"
    case "$action" in
    accept)
      printf '%s\n' "$index"
      return 0
      ;;
    index:*) index="${action#index:}" ;;
    esac
  done
  printf 'no-accept\n'
}

assert_eq "$(simulate_selection enter)" "0" "Enter alone selects the first candidate"
assert_eq "$(simulate_selection down enter)" "1" "Down then Enter selects the second candidate"
assert_eq "$(simulate_selection down down enter)" "2" "Two Downs then Enter select the third candidate"
assert_eq "$(simulate_selection up enter)" "2" "Up then Enter wraps back to the last candidate"
assert_eq "$(simulate_selection down down down enter)" "0" "Down through every candidate wraps to the first"
assert_eq "$(simulate_selection down x enter)" "1" "an ignored key does not move the highlight"

# --- key decoding ----------------------------------------------------------

assert_eq "$(printf '%s' $'\033[B' | arrow_select_read_key)" "down" "the down-arrow sequence decodes to Down"
assert_eq "$(printf '%s' $'\033[A' | arrow_select_read_key)" "up" "the up-arrow sequence decodes to Up"
assert_eq "$(printf '%s' $'\033[C' | arrow_select_read_key)" "other" "the right-arrow sequence is ignored"
assert_eq "$(printf '%s' $'\033' | arrow_select_read_key)" "other" "a bare ESC moves nothing"
assert_eq "$(printf '\n' | arrow_select_read_key)" "enter" "a newline decodes to Enter"
assert_eq "$(printf '%s' 'x' | arrow_select_read_key)" "other" "a plain character is ignored"

read_key_rc=0
arrow_select_read_key </dev/null >/dev/null || read_key_rc=$?
assert_eq "$read_key_rc" "1" "end of input ends the key read"

# --- rendering -------------------------------------------------------------

render_stdout="$(arrow_select_render 'Pick an image:' 3 1 alpha beta gamma 2>"$WORK_DIR/menu.txt")"
assert_eq "$render_stdout" "" "rendering writes nothing to stdout"
assert_eq "$(cat "$WORK_DIR/menu.txt")" \
  "$(printf '%s\n' 'Pick an image:' '  alpha' '> beta' '  gamma')" \
  "the menu draws one line per candidate and marks the highlight"

# --- failure paths ---------------------------------------------------------

empty_rc=0
empty_stdout="$(arrow_select 'Pick an image:' 2>"$WORK_DIR/empty.err")" || empty_rc=$?
assert_eq "$empty_rc" "1" "an empty candidate list fails instead of selecting"
assert_eq "$empty_stdout" "" "an empty candidate list prints nothing on stdout"
assert_eq "$(cat "$WORK_DIR/empty.err")" "arrow-select: no candidates to choose from" \
  "an empty candidate list says why it failed"

noninteractive_rc=0
noninteractive_stdout="$(arrow_select 'Pick an image:' alpha beta </dev/null 2>"$WORK_DIR/noninteractive.err")" || noninteractive_rc=$?
assert_eq "$noninteractive_rc" "2" "a non-terminal stdin refuses instead of selecting"
assert_eq "$noninteractive_stdout" "" "a refused prompt prints nothing on stdout"
assert_eq "$(cat "$WORK_DIR/noninteractive.err")" \
  "arrow-select: stdin is not a terminal, so there is nothing to prompt on" \
  "a refused prompt says why it failed"

if [[ "$failures" -ne 0 ]]; then
  printf '%s assertion(s) failed\n' "$failures" >&2
  exit 1
fi

printf 'arrow-select: all assertions passed\n'
