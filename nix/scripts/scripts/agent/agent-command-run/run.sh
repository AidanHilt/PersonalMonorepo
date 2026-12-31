#!/bin/bash

#include printing-and-output

set -euo pipefail

# The HUMAN half of the host-command handoff. The sandboxed agent cannot run
# anything outside its sandbox, so it writes the commands it wants run into a
# command script via agent-command-suggest; this script is what a human runs to
# review that script and execute it.
#
# The trust model is explicit and non-negotiable: the agent SUGGESTS, the human
# REVIEWS and EXECUTES. This runner therefore always prints the complete
# command script first and asks for confirmation before running it (--yes skips
# only the confirmation, for scripted flows). It never edits the command
# script, and it always runs it with bash.

# Shared handoff directory, as created by agent-command-suggest. See that
# script's header for the full mode matrix. AGENT_COMMAND_DIR overrides it for
# the flake harness only: the live directory is shared machine state a build
# must neither read nor write.
readonly COMMAND_DIR="${AGENT_COMMAND_DIR:-/tmp/pi-agent-commands}"

# Message inbox the Pi extension watches: every non-hidden regular file in it is
# one message, its file name is the message header and its UTF-8 contents are
# the body. The extension owns the directory (pi-owned, pi group, mode 2770), and
# producers are trusted pi-group members that only ever add files. Absence is
# normal -- nothing creates it here -- and only ever downgrades a publication to
# a warning. AGENT_MESSAGE_INBOX_DIR overrides it for the flake harness only.
readonly MESSAGE_INBOX_DIR="${AGENT_MESSAGE_INBOX_DIR:-/tmp/pi-agent-messages}"

# Umask for the .out result file: 0644, i.e. world-readable, so the sandboxed
# agent (a different uid) can read the output back.
readonly RESULT_UMASK="022"

# Mode of a published completion message: world-readable, so the agent can read
# it whatever group it happens to belong to.
readonly MESSAGE_FILE_MODE="0644"

# Numeric suffixes one completion header may gain before publication is given
# up, so a pathological inbox cannot spin.
readonly MAX_PUBLISH_ATTEMPTS="50"

# Header marker agent-command-suggest writes into every command script; it is
# how the description gets back out for the review banner.
readonly DESCRIPTION_MARKER="# DESCRIPTION: "

show_help() {
  local help
  help="$(
    cat <<'EOF'
Usage: agent-command-run [<NNN | path>] [--yes]

Shows a command script from __COMMAND_DIR__ for review, asks for confirmation,
then runs it with bash and captures everything it printed.

This is the human half of the host-command handoff: the sandboxed agent
SUGGESTS commands (agent-command-suggest) and YOU review and execute them.
Nothing is ever run without the script being printed first, and nothing is run
without an explicit confirmation unless --yes is given.

  <NNN | path>  Optional. Which command script to run:
                  <NNN>   a number, one to three digits, e.g. 1 or 001 --
                          selects __COMMAND_DIR__/001-<slug>.sh
                  <name>  a file name inside __COMMAND_DIR__, e.g.
                          001-fix-dns.sh (the .sh suffix is optional)
                  <path>  any path containing a '/', taken as-is
                Exactly one file must match; zero or several is an error.
                When omitted, the highest-numbered command script in
                __COMMAND_DIR__ (NNN-<slug>.sh) is selected, and named in a
                status line before the review.

  --yes         Optional. Skip the confirmation prompt. Intended for scripted
                flows; the review output is still printed either way.

On confirmation it runs `bash -x <file>` and tees both stdout and stderr into
__COMMAND_DIR__/<NNN>-<slug>.out (mode 0644 via umask 022), then appends a
final line recording the exit status and the wall time. The command script
itself is never modified, and it is never run with a shell other than bash.

Once that result file is complete, ONE completion message is published into the
Pi message inbox __MESSAGE_INBOX_DIR__, which the Pi extension watches: every
non-hidden regular file there is a message, its name is the header and its UTF-8
contents are the body. The name is derived from the result file, the exit
status and the UTC completion time, so a rerun of the same command with the
same status publishes under a fresh name; the body says the command completed
and names the exact result file to read. It is written to a hidden temporary
file in the inbox and renamed into place, so a reader never sees a partial
message and an existing message is never replaced. Publication is announced on
the status lines.

The inbox belongs to the extension -- this script never creates it -- so a
missing or unwritable inbox only produces a warning naming the manual fallback
(read the result file directly). Notification never changes the command's own
exit status, and nothing is published when the command does not run: declining,
or failing before execution, publishes no message.

Declining (anything but y/yes) prints "declined; nothing was run" and exits 0.
When an interactive terminal is unavailable, agent-command-run refuses to run
rather than guessing: pass --yes in that case if the command really should run.

After running, the .out path and the exit status are printed. agent-command-run
exits with the command's own status.

Requires only bash and coreutils (grep, cat, tee, date, basename, mktemp, mv,
chmod, tr).
EOF
  )"
  help="${help//__COMMAND_DIR__/$COMMAND_DIR}"
  printf '%s\n' "${help//__MESSAGE_INBOX_DIR__/$MESSAGE_INBOX_DIR}"
}

# Prints the candidate command files matching the argument, one per line.
resolve_candidates() {
  local arg="$1" number=""
  local -a matches=()

  # A slash makes it a path, taken as-is (absolute, or relative to the cwd).
  if [[ "$arg" == */* ]]; then
    if [[ -f "$arg" ]]; then
      printf '%s\n' "$arg"
    fi
    return 0
  fi

  # A bare number selects the <NNN>-*.sh file of that number.
  if [[ "$arg" =~ ^[0-9]{1,3}$ ]]; then
    printf -v number '%03d' "$((10#$arg))"
    matches=("$COMMAND_DIR/${number}-"*.sh)
    # With no match the pattern stays literal, so -e is what rejects it.
    if [[ -e "${matches[0]}" ]]; then
      printf '%s\n' "${matches[@]}"
    fi
    return 0
  fi

  # Otherwise a bare file name inside COMMAND_DIR, with or without the suffix.
  if [[ -f "$COMMAND_DIR/$arg" ]]; then
    printf '%s\n' "$COMMAND_DIR/$arg"
  elif [[ -f "$COMMAND_DIR/$arg.sh" ]]; then
    printf '%s\n' "$COMMAND_DIR/$arg.sh"
  fi
  return 0
}

# Prints the highest-numbered command script in COMMAND_DIR, or nothing when
# there is none. Suggestions are numbered 001..999 by agent-command-suggest, so
# the leading three digits are compared numerically (zero-padding would make a
# lexical sort work too, but a numeric compare does not depend on the locale).
# Result (.out) files and hand-written scripts without a number are ignored.
resolve_latest() {
  local -a files=("$COMMAND_DIR/"*.sh)
  local f base number best="" best_number=-1

  # With no match the pattern stays literal, so -e is what rejects it.
  if [[ ! -e "${files[0]}" ]]; then
    return 0
  fi

  for f in "${files[@]}"; do
    base="$(basename -- "$f")"
    # Only the numbered NNN-<slug>.sh shape counts; a hand-written script is
    # never picked automatically, and .out result files are not matched above.
    if [[ ! "$base" =~ ^[0-9]{3}- ]]; then
      continue
    fi
    number=$((10#${base:0:3}))
    if [[ -z "$best" ]] || ((number > best_number)); then
      best_number="$number"
      best="$f"
    fi
  done

  if [[ -n "$best" ]]; then
    printf '%s\n' "$best"
  fi
}

# Prints the command files that do exist, so a failed lookup is actionable.
list_available() {
  local -a files=("$COMMAND_DIR/"*.sh)
  local f
  if [[ ! -e "${files[0]}" ]]; then
    print_status "  (no command scripts in $COMMAND_DIR yet)"
    return 0
  fi
  for f in "${files[@]}"; do
    printf '  %s\n' "$(basename "$f")"
  done
}

# Reads the description back out of a command script's header, or a placeholder
# when the file carries none (e.g. one written by hand).
read_description() {
  local file="$1" line=""
  line="$(grep -m1 -F -- "$DESCRIPTION_MARKER" "$file" || true)"
  line="${line#*"$DESCRIPTION_MARKER"}"
  if [[ -z "$line" ]]; then
    line="(no description recorded)"
  fi
  printf '%s\n' "$line"
}

# Prints the file-name-safe stem of a result file: its name without the .out
# suffix, with every character that is not readable in a shared file name
# collapsed to a single '-'.
completion_stem() {
  local base="$1" stem=""
  base="$(basename -- "$base")"
  base="${base%.out}"
  stem="$(printf '%s' "$base" | tr -cs 'A-Za-z0-9._-' '-')"
  stem="${stem#-}"
  stem="${stem%-}"
  if [[ -z "$stem" ]]; then
    stem="command"
  fi
  printf '%s\n' "$stem"
}

# Prints the completion time as it appears in a completion header: UTC, second
# resolution, and free of ':' so the header is a portable file name everywhere.
completion_timestamp() {
  printf '%sZ\n' "$(date -u +%Y-%m-%dT%H-%M-%S)"
}

# Prints the completion header for <out_file> at <status>, i.e. the name the
# published message starts from: the file name IS the header a reader sees, so
# it names the finished command, how it finished, and when it finished. The
# completion time is what keeps a rerun with the same exit status from reusing a
# name a reader has already handled.
completion_header() {
  local out_file="$1" status="$2"
  printf 'command-complete-%s-exit-%s-%s\n' \
    "$(completion_stem "$out_file")" "$status" "$(completion_timestamp)"
}

# Publishes one completion message into MESSAGE_INBOX_DIR: <body> is written in
# full to a hidden temporary file in the inbox itself, made readable, then
# renamed onto a unique non-hidden name, so a reader watching the directory
# never sees a partial message. The rename never replaces an existing message:
# an occupied header gains an increasing numeric suffix. Returns non-zero after
# warning when the inbox is missing or anything else fails -- the caller must
# not let a notification failure change the command's own exit status.
publish_completion_message() {
  local header="$1" body="$2" tmp="" dest="" published=""
  local attempt=0

  if [[ ! -d "$MESSAGE_INBOX_DIR" ]]; then
    print_warning "No completion message published: the message inbox '$MESSAGE_INBOX_DIR' does not exist (the Pi extension creates it)"
    return 1
  fi
  if [[ ! -w "$MESSAGE_INBOX_DIR" ]]; then
    print_warning "No completion message published: '$MESSAGE_INBOX_DIR' is not writable by this user"
    return 1
  fi

  # The temporary file lives in the inbox itself, so the rename below stays a
  # same-directory rename, and its leading dot keeps it out of the set of
  # non-hidden files a reader treats as messages.
  if ! tmp="$(mktemp "$MESSAGE_INBOX_DIR/.message.XXXXXXXXXX")"; then
    print_warning "No completion message published: could not create a temporary file in '$MESSAGE_INBOX_DIR'"
    return 1
  fi

  # Every failure past this point has to remove the temporary file, so a broken
  # notification never leaves an orphan behind in a directory others watch.
  if ! printf '%s\n' "$body" >"$tmp" || ! chmod "$MESSAGE_FILE_MODE" -- "$tmp"; then
    rm -f -- "$tmp"
    print_warning "No completion message published: could not write '$tmp'"
    return 1
  fi

  for ((attempt = 0; attempt < MAX_PUBLISH_ATTEMPTS; attempt++)); do
    if [[ "$attempt" -eq 0 ]]; then
      dest="$MESSAGE_INBOX_DIR/$header"
    else
      dest="$MESSAGE_INBOX_DIR/$header.$attempt"
    fi
    if [[ -e "$dest" ]]; then
      continue
    fi
    # mv -n refuses to replace an existing file, and a move that happened is
    # what removed the temporary file: that, not mv's exit status (0 either
    # way), is the test for whether this name was published.
    if mv -n -- "$tmp" "$dest" && [[ ! -e "$tmp" ]]; then
      published="$dest"
      break
    fi
  done

  if [[ -z "$published" ]]; then
    rm -f -- "$tmp"
    print_warning "No completion message published: $MAX_PUBLISH_ATTEMPTS names derived from '$header' are already taken in '$MESSAGE_INBOX_DIR'"
    return 1
  fi

  print_status "Completion message published to $published"
  return 0
}

# Asks the human to confirm. Returns 0 for yes, 1 for a decline, and 2 when
# there is no interactive terminal to ask on -- an unusable terminal is not a
# decline, so the caller can tell them apart and refuse instead of silently
# doing nothing.
confirm_run() {
  local reply=""

  if [[ -t 0 ]]; then
    # Read errors (EOF, Ctrl-D) leave reply empty, which declines.
    read -r -p "Run it? [y/N] " reply || reply=""
  elif { : </dev/tty; } 2>/dev/null; then
    # stdin is piped or redirected, so ask on the controlling terminal.
    read -r -p "Run it? [y/N] " reply </dev/tty || reply=""
  else
    return 2
  fi

  case "$reply" in
  y | Y | yes | YES | Yes) return 0 ;;
  *) return 1 ;;
  esac
}

main() {
  local arg="" assume_yes=0 target="" out_file=""
  local started=0 ended=0 duration=0 rc=0 confirm_rc=0
  local header="" message=""

  if [[ "${1:-}" == "--help" || "${1:-}" == "-h" ]]; then
    show_help
    exit 0
  fi

  while [[ $# -gt 0 ]]; do
    case "$1" in
    --yes)
      assume_yes=1
      shift
      ;;
    -y)
      assume_yes=1
      shift
      ;;
    --help | -h)
      show_help
      exit 0
      ;;
    -*)
      print_error "Unknown option: $1"
      show_help
      exit 1
      ;;
    *)
      if [[ -n "$arg" ]]; then
        print_error "Only one command script can be run at a time (got '$arg' and '$1')"
        exit 1
      fi
      arg="$1"
      shift
      ;;
    esac
  done

  if [[ ! -d "$COMMAND_DIR" ]]; then
    print_error "The handoff directory '$COMMAND_DIR' does not exist yet: no command script has been suggested"
    exit 1
  fi

  # No argument means "the latest suggestion": the highest-numbered command
  # script. The pick is always announced, so the review banner never shows a
  # file the human did not ask for without saying why.
  if [[ -z "$arg" ]]; then
    arg="$(resolve_latest)"
    if [[ -z "$arg" ]]; then
      print_error "No numbered command script in $COMMAND_DIR, so there is no latest one to run"
      print_status "Available command scripts:"
      list_available
      exit 1
    fi
    print_status "No argument given; picked the latest command script: $(basename -- "$arg")"
  fi

  local -a candidates=()
  local candidate=""
  while IFS= read -r candidate; do
    if [[ -n "$candidate" ]]; then
      candidates+=("$candidate")
    fi
  done < <(resolve_candidates "$arg")

  if [[ ${#candidates[@]} -eq 0 ]]; then
    print_error "No command script matches '$arg' in $COMMAND_DIR"
    print_status "Available command scripts:"
    list_available
    exit 1
  fi

  if [[ ${#candidates[@]} -gt 1 ]]; then
    print_error "'$arg' is ambiguous: it matches ${#candidates[@]} command scripts:"
    local c=""
    for c in "${candidates[@]}"; do
      printf '  %s\n' "$c"
    done
    exit 1
  fi

  target="${candidates[0]}"
  if [[ ! -r "$target" ]]; then
    print_error "Command script '$target' is not readable by this user"
    exit 1
  fi

  # The review is the point of the whole channel, so it always happens --
  # --yes skips the prompt, never the review.
  print_status "REVIEW: $target"
  printf 'Description: %s\n' "$(read_description "$target")"
  printf 'Nothing has been run yet. This file was suggested by the pi-sandbox agent; read it before running it.\n\n'
  printf '%s\n' '---------- BEGIN COMMAND SCRIPT ----------'
  cat -- "$target"
  printf '%s\n' '---------- END COMMAND SCRIPT ----------'
  printf '\n'

  if [[ "$assume_yes" -eq 0 ]]; then
    confirm_run || confirm_rc=$?
    if [[ "$confirm_rc" -eq 2 ]]; then
      print_error "No interactive terminal to confirm on. Re-run it from a terminal, or pass --yes if the command really should run unattended."
      exit 1
    fi
    if [[ "$confirm_rc" -ne 0 ]]; then
      print_status "declined; nothing was run"
      exit 0
    fi
  fi

  out_file="${target%.sh}.out"

  # umask 022 gives the .out file mode 0644, i.e. world-readable, which is what
  # lets the sandboxed agent read the result back.
  umask "$RESULT_UMASK"

  started="$(date +%s)"
  print_status "Running $target (streaming into $out_file) ..."

  # pipefail (set above) is what makes this pipeline report the command's own
  # failure: bash -x traces to stderr, and 2>&1 folds that into the tee.
  bash -x -- "$target" 2>&1 | tee -- "$out_file" || rc=$?

  ended="$(date +%s)"
  duration=$((ended - started))

  printf '\nEXIT STATUS: %s (wall time: %ss)\n' "$rc" "$duration" >>"$out_file"

  print_status "Result written to $out_file"
  print_status "Exit status: $rc"

  # The announcement is strictly after the result file is complete, so a message
  # only ever says "this file is ready to read". It is best-effort by design: a
  # failure here warns and names the file to read by hand, and never touches the
  # command's own exit status.
  header="$(completion_header "$out_file" "$rc")"
  message="$(
    printf 'The command completed: %s\n' "$target"
    printf 'Exit status: %s (wall time: %ss)\n' "$rc" "$duration"
    printf 'Result file: %s\n' "$out_file"
    printf 'Read the result file for the complete output, including the bash trace.\n'
  )"
  if ! publish_completion_message "$header" "$message"; then
    print_status "Manual fallback: read '$out_file' directly."
  fi

  exit "$rc"
}

main "$@"
