#!/bin/bash
# Harness for agent-command-run, run as the flake check
# "agent-command-run-test" (see mkTest in nix/scripts/flake.nix).
#
# It runs the REAL built script ($SCRIPT_PACKAGE/bin/agent-command-run) against
# fixture command scripts and asserts on the .out result files and inbox
# messages that script actually wrote; nothing is stubbed and no permission or
# naming logic is reimplemented here. Only the ambient environment is faked, and
# only through the runner's own documented test-only overrides:
#
#   - AGENT_COMMAND_DIR points at a throwaway handoff directory, so the fixture
#     command scripts and their .out results are never the live
#     /tmp/pi-agent-commands tree.
#   - AGENT_MESSAGE_INBOX_DIR points at a throwaway inbox, so no build reads or
#     writes the LIVE /tmp/pi-agent-messages directory the Pi extension owns
#     (pi-owned, mode 2770, unreadable to a build user).
#
# Nothing here invokes Nix, Git, agent-validate, or a project formatter or
# linter. Assertion helpers always return 0 and only count failures, so one
# broken expectation cannot hide the rest under the builder's errexit.

# The runner's baseline tools are coreutils plus bash and grep, all of which the
# build environment already provides, so this harness declares no runtime
# dependencies. (Nothing here may spell a dependency placeholder out, not even
# in a comment: the flake substitutes placeholder-shaped text in the assembled
# harness verbatim, comments included, and an example would be resolved as a
# real package reference.)
failures=0
shopt -s nullglob

if [[ -z "${SCRIPT_PACKAGE:-}" ]]; then
  printf '%s\n' 'agent-command-run: SCRIPT_PACKAGE is empty; this harness needs the built script' >&2
  exit 1
fi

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
  if [[ ! -f "$path" ]]; then
    fail "$label: expected '$path' to exist"
  fi
  return 0
}

assert_file_absent() {
  local path="$1" label="$2"
  if [[ -e "$path" ]]; then
    fail "$label: expected '$path' to be absent"
  fi
  return 0
}

assert_output_contains() {
  # assert_output_contains <file> <literal> <label>
  local file="$1" needle="$2" label="$3"
  if ! grep -q -F -- "$needle" "$file"; then
    fail "$label: expected '$needle' in $file; contents were:"
    cat -- "$file" >&2
  fi
  return 0
}

assert_contents_equal() {
  # assert_contents_equal <file> <expected-file> <label>: a message already in
  # the inbox must come out of a later publication byte-for-byte unchanged.
  local file="$1" expected="$2" label="$3"
  if ! cmp -s -- "$file" "$expected"; then
    fail "$label: '$file' was modified by a later publication"
  fi
  return 0
}

assert_last_line_matches() {
  # assert_last_line_matches <file> <ERE> <label>: the result file's final line
  # is the runner's own EXIT STATUS line, i.e. nothing was appended after it.
  local file="$1" pattern="$2" label="$3" last=""
  if [[ -f "$file" ]]; then
    last="$(tail -n 1 -- "$file")"
  fi
  if [[ ! "$last" =~ $pattern ]]; then
    fail "$label: expected the last line of '$file' to match /$pattern/, got '$last'"
  fi
  return 0
}

assert_mode() {
  # assert_mode <path> <octal> <label>
  local path="$1" expected="$2" label="$3" actual=""
  if [[ -e "$path" ]]; then
    actual="$(file_mode "$path")"
  fi
  if [[ "$actual" != "$expected" ]]; then
    fail "$label: expected mode $expected on '$path', got '$actual'"
  fi
  return 0
}

# Prints <path>'s permission bits in octal (e.g. "644"). GNU and BSD stat
# disagree on both the flag and the format string, so try GNU first and fall
# back to BSD: the probe's own failure is what selects the branch.
file_mode() {
  local path="$1"
  if stat -c '%a' -- "$path" >/dev/null 2>&1; then
    stat -c '%a' -- "$path"
  else
    stat -f '%Lp' -- "$path"
  fi
}

# --- fixture ---------------------------------------------------------------

# The runner appends these as the result file's final line, so the "the .out
# file was complete before the message was written" assertion can pin the whole
# line, wall time included.
PATTERN_STATUS_0='^EXIT STATUS: 0 \(wall time: [0-9]+s\)$'
PATTERN_STATUS_7='^EXIT STATUS: 7 \(wall time: [0-9]+s\)$'

ROOT="$(mktemp -d)"
CMD_DIR="$ROOT/commands"
INBOX="$ROOT/inbox"
RUNNER="${SCRIPT_PACKAGE:-}/bin/agent-command-run"

# The two fixture command scripts, one that succeeds and one that fails, so both
# notification paths are exercised. Neither is ever the live handoff directory.
SCRIPT_OK="$CMD_DIR/001-ok.sh"
SCRIPT_FAIL="$CMD_DIR/002-fail.sh"
OUT_OK="$CMD_DIR/001-ok.out"
OUT_FAIL="$CMD_DIR/002-fail.out"

# The names the runner must publish under: the header names the result file's
# stem, the exit status, and the UTC completion time to the second, so a rerun
# never reuses a name a reader already handled. The exact second is the clock's,
# so these pin the shape; scenario_rerun_gets_a_fresh_name asserts the freshness
# itself, and PATTERN_HEADER_OK_RERUN also allows the numeric suffix a rerun that
# lands in the same second gains.
PATTERN_HEADER_OK='^command-complete-001-ok-exit-0-[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}-[0-9]{2}-[0-9]{2}Z$'
PATTERN_HEADER_FAIL='^command-complete-002-fail-exit-7-[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}-[0-9]{2}-[0-9]{2}Z$'
PATTERN_HEADER_OK_RERUN='^command-complete-001-ok-exit-0-[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}-[0-9]{2}-[0-9]{2}Z(\.[0-9]+)?$'

# The completion message each of the first two scenarios published, so a later
# scenario can prove it survived untouched.
MESSAGE_OK=""
MESSAGE_FAIL=""

cleanup() {
  # Everything this harness wrote lives under $ROOT -- both fixture directories
  # included -- so one removal is enough.
  rm -rf -- "$ROOT"
}
trap cleanup EXIT

mkdir -p "$CMD_DIR"

printf '%s\n' \
  '#!/bin/bash' \
  'printf "fixture-stdout-line\n"' >"$SCRIPT_OK"
printf '%s\n' \
  '#!/bin/bash' \
  'printf "fixture-fail-stdout\n"' \
  'printf "fixture-fail-stderr\n" >&2' \
  'exit 7' >"$SCRIPT_FAIL"
chmod 0755 "$SCRIPT_OK" "$SCRIPT_FAIL"

# Prints every published message, i.e. every non-hidden regular file in the
# inbox. Hidden files are the runner's in-flight temporary files, which must
# never be observable as messages.
message_files() {
  local f
  for f in "$INBOX"/*; do
    if [[ -f "$f" ]]; then
      printf '%s\n' "$f"
    fi
  done
}

message_count() {
  local -a files=()
  local f
  for f in "$INBOX"/*; do
    if [[ -f "$f" ]]; then
      files+=("$f")
    fi
  done
  printf '%s\n' "${#files[@]}"
}

assert_message_count() {
  # assert_message_count <expected> <label>
  local expected="$1" label="$2" actual
  actual="$(message_count)"
  if [[ "$actual" != "$expected" ]]; then
    fail "$label: expected $expected message(s) in $INBOX, got $actual:"
    message_files >&2
  fi
  return 0
}

assert_no_temporary_files() {
  # The runner publishes through a hidden temporary file inside the inbox, so a
  # leftover one is an orphan in a directory the extension watches.
  local label="$1"
  local -a leftovers=("$INBOX/.message."*)
  if [[ ${#leftovers[@]} -ne 0 ]]; then
    fail "$label: the inbox kept temporary file(s) behind: ${leftovers[*]}"
  fi
  return 0
}

# Prints the name (not the path) of every published message in the inbox.
message_names() {
  local f
  for f in "$INBOX"/*; do
    if [[ -f "$f" ]]; then
      printf '%s\n' "${f##*/}"
    fi
  done
}

# Prints the path of the one published message that is absent from <before> (a
# snapshot of message_names) and whose name matches <ERE>, failing <label>
# otherwise. Excluding the messages that already existed is what lets a scenario
# assert on the message its own run published, not on an earlier one of the same
# shape.
only_new_message() {
  local before="$1" pattern="$2" label="$3"
  local -a matches=()
  local f
  for f in "$INBOX"/*; do
    [[ -f "$f" ]] || continue
    if grep -qxF -- "${f##*/}" <<<"$before"; then
      continue
    fi
    if [[ "${f##*/}" =~ $pattern ]]; then
      matches+=("$f")
    fi
  done
  if [[ ${#matches[@]} -ne 1 ]]; then
    fail "$label: expected exactly one new message matching /$pattern/, got ${#matches[@]}:"
    message_files >&2
    return 0
  fi
  printf '%s\n' "${matches[0]}"
}

run_runner() {
  # run_runner <outfile> <errfile> [args...]: runs the real script with the
  # throwaway handoff directory and inbox on stdout/stderr and prints its exit
  # status. Both streams are captured because printing-and-output echoes status
  # lines to stdout.
  local out="$1" err="$2"
  shift 2
  local status=0
  if env AGENT_COMMAND_DIR="$CMD_DIR" AGENT_MESSAGE_INBOX_DIR="$INBOX" "$RUNNER" "$@" >"$out" 2>"$err"; then
    status=0
  else
    status=$?
  fi
  printf '%s\n' "$status"
}

# --- scenarios -------------------------------------------------------------

# A command that runs to completion publishes exactly one message, and that
# message is only ever an announcement that the result file is ready: it names
# the exact .out path to read, and the .out's own final line is the runner's
# EXIT STATUS line, so nothing could have been appended after publication.
scenario_success_publishes_one_message() {
  local out="$ROOT/success.out" err="$ROOT/success.err" status before

  before="$(message_names)"
  mkdir -p "$INBOX"
  status="$(run_runner "$out" "$err" 1 --yes)"
  assert_status "$status" 0 "successful command"

  assert_file_exists "$OUT_OK" "successful command: the result file"
  assert_last_line_matches "$OUT_OK" "$PATTERN_STATUS_0" "successful command: the result file is complete"
  assert_output_contains "$OUT_OK" 'fixture-stdout-line' "successful command: the result file holds the command's output"

  assert_message_count 1 "successful command"
  MESSAGE_OK="$(only_new_message "$before" "$PATTERN_HEADER_OK" 'successful command')"
  assert_file_exists "$MESSAGE_OK" "successful command: the completion message"
  # The published name must be non-hidden: a reader treats non-hidden regular
  # files as messages, so a dot-prefixed name would be a silent no-op.
  if [[ "${MESSAGE_OK##*/}" == .* ]]; then
    fail "successful command: the message name is hidden"
  fi
  assert_mode "$MESSAGE_OK" 644 "successful command: the message is readable"
  assert_output_contains "$MESSAGE_OK" "The command completed: $SCRIPT_OK" "successful command: the message names the command script"
  assert_output_contains "$MESSAGE_OK" "Result file: $OUT_OK" "successful command: the message names the exact result file"
  assert_output_contains "$MESSAGE_OK" 'Exit status: 0' "successful command: the message reports the exit status"
  assert_no_temporary_files "successful command"
  assert_output_contains "$out" "Completion message published to $MESSAGE_OK" "successful command: the publication is announced"
}

# A command that fails still completed: its result file is written, its exit
# status is preserved, and its completion message is published just the same --
# an agent that only ever heard about successes would wait forever on a failure.
scenario_failure_still_publishes_and_keeps_status() {
  local out="$ROOT/failure.out" err="$ROOT/failure.err" status before

  before="$(message_names)"
  status="$(run_runner "$out" "$err" 2 --yes)"
  assert_status "$status" 7 "failed command"

  assert_file_exists "$OUT_FAIL" "failed command: the result file"
  assert_last_line_matches "$OUT_FAIL" "$PATTERN_STATUS_7" "failed command: the result file is complete"
  assert_output_contains "$OUT_FAIL" 'fixture-fail-stderr' "failed command: stderr is captured"

  assert_message_count 2 "failed command"
  MESSAGE_FAIL="$(only_new_message "$before" "$PATTERN_HEADER_FAIL" 'failed command')"
  assert_file_exists "$MESSAGE_FAIL" "failed command: the completion message"
  assert_output_contains "$MESSAGE_FAIL" "Result file: $OUT_FAIL" "failed command: the message names the exact result file"
  assert_output_contains "$MESSAGE_FAIL" 'Exit status: 7' "failed command: the message reports the failing status"
  assert_no_temporary_files "failed command"
}

# Publishing the same command twice must not replace the first message: an
# occupied header gains a numeric suffix, and the earlier message survives
# byte-for-byte. Re-running a suggestion is normal, so losing the first result
# would be silent data loss.
scenario_publication_never_overwrites() {
  local out="$ROOT/rerun.out" err="$ROOT/rerun.err" status before name
  local snapshot="$ROOT/first-message.snapshot"

  cp -- "$MESSAGE_OK" "$snapshot"

  before="$(message_names)"
  status="$(run_runner "$out" "$err" 1 --yes)"
  assert_status "$status" 0 "re-run"

  assert_message_count 3 "re-run: one more message, none replaced"
  assert_contents_equal "$MESSAGE_OK" "$snapshot" "re-run: the first message survives unchanged"

  # A re-run that completes in the same second as the first lands on an occupied
  # header, so the fresh message steps past it with the numeric suffix; in a
  # later second it gets a name of its own. Either way it is one new message and
  # the earlier one is untouched.
  name="$(only_new_message "$before" "$PATTERN_HEADER_OK_RERUN" 're-run')"
  assert_file_exists "$name" "re-run: the new message"
  assert_output_contains "$name" "Result file: $OUT_OK" "re-run: the new message is a complete completion message"
  assert_no_temporary_files "re-run"
}

# The completion time is part of the header, so a re-run of the same command with
# the same exit status publishes a name of its own instead of one a reader has
# already handled. Waiting out the second boundary is what makes the fresh name
# the only possible outcome rather than a coincidence.
scenario_rerun_gets_a_fresh_name() {
  local out="$ROOT/fresh.out" err="$ROOT/fresh.err" status before name

  before="$(message_names)"
  sleep 1

  status="$(run_runner "$out" "$err" 1 --yes)"
  assert_status "$status" 0 "fresh name: re-run"
  assert_message_count 4 "fresh name: one more message"

  name="$(only_new_message "$before" "$PATTERN_HEADER_OK" 'fresh name')"
  assert_file_exists "$name" "fresh name: the new message"
  if [[ "${name##*/}" == "${MESSAGE_OK##*/}" ]]; then
    fail "fresh name: the re-run reused the name of the message already published"
  fi
  assert_output_contains "$name" "Result file: $OUT_OK" "fresh name: the new message is a complete completion message"
  assert_no_temporary_files "fresh name"
}

# Everything that exits before the command runs publishes nothing: a lookup
# error, and (when there is no controlling terminal to answer on) the refusal to
# guess. Declining is the same early exit -- publication is only reachable after
# `bash -x` returns -- so it is not exercised here, since reaching it needs a
# terminal to answer "n" on.
scenario_nothing_published_when_command_does_not_run() {
  local out="$ROOT/norun.out" err="$ROOT/norun.err" status before

  before="$(message_count)"
  status="$(run_runner "$out" "$err" 999 --yes)"
  assert_status "$status" 1 "missing command script"
  assert_message_count "$before" "missing command script: nothing published"
  assert_file_absent "$CMD_DIR/999.out" "missing command script: nothing was run"

  if { : </dev/tty; } 2>/dev/null; then
    printf '%s\n' 'agent-command-run: skipping the no-terminal scenario (a controlling terminal is attached)'
    return 0
  fi

  # stdin from /dev/null so the runner cannot read an answer even if some
  # terminal existed; with no terminal it must refuse rather than guess.
  status="$(run_runner "$out" "$err" 1 </dev/null)"
  if [[ "$status" -eq 0 ]]; then
    fail "no terminal: expected a refusal (non-zero exit), got 0"
  fi
  assert_message_count "$before" "no terminal: nothing published"
  assert_no_temporary_files "no terminal"
}

# A missing inbox is normal -- the Pi extension creates and owns it -- so a
# notification must degrade to a warning that names the manual fallback, and the
# command's own exit status and result file must be exactly what they would have
# been. The runner must also never create the inbox itself.
scenario_missing_inbox_warns_and_keeps_status() {
  local out="$ROOT/noinbox.out" err="$ROOT/noinbox.err" status

  rm -rf -- "$INBOX"

  status="$(run_runner "$out" "$err" 2 --yes)"
  assert_status "$status" 7 "missing inbox: the command's own status"
  assert_last_line_matches "$OUT_FAIL" "$PATTERN_STATUS_7" "missing inbox: the result file is still complete"
  assert_output_contains "$out" 'does not exist' "missing inbox: the warning"
  assert_output_contains "$out" "$INBOX" "missing inbox: the warning names the inbox"
  assert_output_contains "$out" "Manual fallback: read '$OUT_FAIL' directly." "missing inbox: the warning names the manual fallback"
  assert_file_absent "$INBOX" "missing inbox: the runner never creates it"

  # The same warning path must leave a SUCCESSFUL command's status alone too.
  status="$(run_runner "$out" "$err" 1 --yes)"
  assert_status "$status" 0 "missing inbox: a successful command still exits 0"
  assert_output_contains "$out" "Manual fallback: read '$OUT_OK' directly." "missing inbox: a successful command still warns"
  assert_file_absent "$INBOX" "missing inbox: still never created"
}

# The help has to state the things a user (and the agent reading it) cannot
# discover from the status lines: where messages land, and that nothing is
# published when the command does not run. Both are asserted against the
# redirected inbox, which is what proves the text is templated on the directory
# the script actually uses.
scenario_help() {
  local out="$ROOT/help.out" err="$ROOT/help.err" status

  status="$(run_runner "$out" "$err" --help)"
  assert_status "$status" 0 "--help"
  assert_output_contains "$out" "$INBOX" "--help: the message inbox"
  assert_output_contains "$out" "$CMD_DIR" "--help: the handoff directory"
  assert_output_contains "$out" 'declined; nothing was run' "--help: the decline case"
  assert_output_contains "$out" 'publishes no message' "--help: nothing is published without a run"
  assert_output_contains "$out" 'UTC completion time' "--help: the header names the completion time"
}

scenario_success_publishes_one_message
scenario_failure_still_publishes_and_keeps_status
scenario_publication_never_overwrites
scenario_rerun_gets_a_fresh_name
scenario_nothing_published_when_command_does_not_run
scenario_missing_inbox_warns_and_keeps_status
scenario_help

if [[ "$failures" -ne 0 ]]; then
  printf '%s assertion(s) failed\n' "$failures" >&2
  exit 1
fi

printf '%s\n' 'agent-command-run: all assertions passed'
