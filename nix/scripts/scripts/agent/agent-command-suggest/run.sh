#!/bin/bash

#include printing-and-output

set -euo pipefail

# The AGENT half of the host-command handoff. The sandboxed agent cannot run
# anything outside its own sandbox -- ssh to a homelab host, a host rebuild, a
# local git command it is denied -- so instead of asking the human to copy and
# paste commands by hand it writes the commands into a reviewable file here,
# and the human executes them with agent-command-run, which streams the output
# back into a file the agent can read.
#
# The trust model is explicit and non-negotiable: the agent SUGGESTS, the human
# REVIEWS and EXECUTES. This script only ever writes a file -- it never runs
# the commands it is given, and nothing it writes is committed to the repo.

# Shared handoff directory. It lives outside the repository on purpose: /tmp is
# the one place both the sandboxed agent (uid pi) and the human running
# agent-command-run can reach, exactly like /tmp/pi-agent-plans for dispatch
# plan files. It is created on demand here, so no other wiring is needed.
readonly COMMAND_DIR="/tmp/pi-agent-commands"

# Mode of COMMAND_DIR: sticky and world-writable, like /tmp itself. The agent
# owns the directory, but the HUMAN's agent-command-run has to create the .out
# result file next to the command script, so 0700 or 0755 would break the
# handoff. The sticky bit still keeps either side from deleting the other's
# files.
readonly COMMAND_DIR_MODE="1777"

# Mode of a suggested command script: owner-writable (the agent may correct its
# own suggestion), world-readable and world-executable (the human runs it).
readonly COMMAND_FILE_MODE="0755"

# Highest number the allocator will try. Allocation takes the LOWEST free
# number, so removing a command script reuses its number instead of leaving a
# permanent hole.
readonly MAX_COMMANDS=999

# Longest slug derived from --description, so a path stays readable in a
# terminal and can never grow unbounded.
readonly MAX_SLUG_LENGTH=40

show_help() {
  local help
  help="$(
    cat <<'EOF'
Usage: agent-command-suggest --description <text> --body <text>

Writes a command script into the shared handoff directory __COMMAND_DIR__ and
prints its path, so a HUMAN can review it and run it with agent-command-run.

This is the agent half of the host-command handoff: the agent SUGGESTS, the
human REVIEWS and EXECUTES. agent-command-suggest never runs the commands it
writes, and never modifies anything else.

  --description <text>, -d <text>
                  Required. One line explaining what the commands do. It is
                  recorded in the script's header (so agent-command-run can
                  display it during review) and slugified into the file name.

  --body <text>, -b <text>
                  Required, must not be empty. The COMPLETE command script,
                  verbatim, as a single shell argument -- so multi-line
                  content (including heredocs) is fine. It is written under a
                  generated header and run as-is by agent-command-run; it is
                  never executed here.

Files and modes:

  __COMMAND_DIR__                        mode 1777 (sticky, world-writable)
      Lowest free number 001..999, so the file created is
      __COMMAND_DIR__/<NNN>-<slug>.sh, mode 0755. The slug comes from
      --description (lowercased, non-alphanumerics collapsed to '-', at most
      40 chars).

The command script's header records the description, the suggestion date, and
that it was suggested by the pi-sandbox agent, then `set -euo pipefail` and the
--body text verbatim.

Output: the created path on the first line and the description on the second,
followed by the agent-command-run instruction naming the number to use.

Requires only bash and coreutils (mkdir, chmod, stat, date, tr).
EOF
  )"
  printf '%s\n' "${help//__COMMAND_DIR__/$COMMAND_DIR}"
}

# Prints <path>'s permission bits in octal (e.g. "1777"). GNU and BSD stat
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

# Creates COMMAND_DIR when it is missing and repairs a wrong mode when it is
# not, so the directory always ends up at $COMMAND_DIR_MODE -- including when
# it already existed with a drifted mode; a correct directory is left
# untouched. The mode is applied by chmod AFTER 'mkdir -p', never by mkdir -m:
# with -p, -m only reaches the deepest directory mkdir actually creates, so it
# says nothing about the directory we care about. An explicit chmod is what
# guarantees the mode on $COMMAND_DIR itself, matching the sticky,
# world-writable mode the human side needs.
ensure_command_dir() {
  local mode=""

  if [[ ! -d "$COMMAND_DIR" ]]; then
    if ! mkdir -p -- "$COMMAND_DIR"; then
      print_error "Could not create the handoff directory '$COMMAND_DIR'"
      exit 1
    fi
    if ! chmod "$COMMAND_DIR_MODE" -- "$COMMAND_DIR"; then
      print_error "Could not chmod '$COMMAND_DIR' to $COMMAND_DIR_MODE"
      exit 1
    fi
    print_status "Created handoff directory $COMMAND_DIR (mode $COMMAND_DIR_MODE)"
    return 0
  fi

  if [[ ! -w "$COMMAND_DIR" ]]; then
    print_error "'$COMMAND_DIR' exists but is not writable by this user; fix its ownership or permissions and retry"
    exit 1
  fi

  mode="$(file_mode "$COMMAND_DIR")"
  if [[ "$mode" != "$COMMAND_DIR_MODE" ]]; then
    print_warning "'$COMMAND_DIR' has mode $mode, expected $COMMAND_DIR_MODE; correcting it so the human side can write the result file"
    if ! chmod "$COMMAND_DIR_MODE" -- "$COMMAND_DIR"; then
      print_error "Could not chmod '$COMMAND_DIR' to $COMMAND_DIR_MODE"
      exit 1
    fi
  fi
}

# Prints the lowest free NNN in 001..MAX_COMMANDS, i.e. the lowest number no
# <NNN>-*.sh file (and therefore no command/result pair) already uses.
next_command_number() {
  local n prefix
  local -a matches=()
  for ((n = 1; n <= MAX_COMMANDS; n++)); do
    printf -v prefix '%03d' "$n"
    # With no match the pattern stays literal, so the -e test is what answers
    # "is this number free?" -- never an empty array.
    matches=("$COMMAND_DIR/${prefix}-"*.sh)
    if [[ ! -e "${matches[0]}" ]]; then
      printf '%s\n' "$prefix"
      return 0
    fi
  done
  return 1
}

# Turns --description into a file-name-safe slug: lowercased, every run of
# non-alphanumeric characters collapsed to a single '-', trimmed, and cut to
# MAX_SLUG_LENGTH without leaving a trailing '-'.
slugify() {
  local text="$1" slug
  slug="$(printf '%s' "$text" | tr '[:upper:]' '[:lower:]' | tr -cs 'a-z0-9' '-' | tr -s '-')"
  slug="${slug#-}"
  slug="${slug%-}"
  slug="${slug:0:$MAX_SLUG_LENGTH}"
  slug="${slug%-}"
  if [[ -z "$slug" ]]; then
    slug="commands"
  fi
  printf '%s\n' "$slug"
}

# Writes the command script and makes it executable. <description> is already
# folded onto one line by main(), since agent-command-run reads it back with a
# single grep: a free-text description must not break the header block.
write_command_file() {
  local file="$1" number="$2" description="$3" body="$4"

  if ! {
    printf '#!/bin/bash\n'
    printf '#\n'
    printf '# DESCRIPTION: %s\n' "$description"
    printf '#\n'
    printf '# Suggested by the pi-sandbox agent on %s.\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
    printf '# Nothing in this file has been reviewed or run at suggestion time.\n'
    printf '# Read all of it, then run it through the runner:\n'
    printf '#\n'
    printf '#   agent-command-run %s\n' "$number"
    printf '#\n'
    printf '# The runner always shows this file again and asks for confirmation\n'
    printf '# before executing it.\n'
    printf 'set -euo pipefail\n'
    printf '\n'
    printf '%s\n' "$body"
  } >"$file"; then
    rm -f -- "$file"
    return 1
  fi

  if ! chmod "$COMMAND_FILE_MODE" -- "$file"; then
    rm -f -- "$file"
    return 1
  fi
  return 0
}

main() {
  local description="" body="" number="" slug="" file="" one_line=""

  if [[ "${1:-}" == "--help" || "${1:-}" == "-h" ]]; then
    show_help
    exit 0
  fi

  while [[ $# -gt 0 ]]; do
    case "$1" in
    -d | --description)
      if [[ $# -lt 2 ]]; then
        print_error "--description requires a value"
        exit 1
      fi
      description="$2"
      shift 2
      ;;
    -b | --body)
      if [[ $# -lt 2 ]]; then
        print_error "--body requires a value: the complete command script, as one argument"
        exit 1
      fi
      body="$2"
      shift 2
      ;;
    --help | -h)
      show_help
      exit 0
      ;;
    *)
      print_error "Unknown argument: $1"
      show_help
      exit 1
      ;;
    esac
  done

  if [[ -z "${description//[[:space:]]/}" ]]; then
    print_error "--description is required: one line explaining what the commands do"
    exit 1
  fi

  # A body of pure whitespace is as unusable as a missing one, so it is
  # rejected here rather than left for the human to discover during review.
  if [[ -z "${body//[[:space:]]/}" ]]; then
    print_error "--body is required and must not be empty: pass the complete command script as one argument"
    exit 1
  fi

  ensure_command_dir

  if ! number="$(next_command_number)"; then
    print_error "All $MAX_COMMANDS command numbers in '$COMMAND_DIR' are taken; remove some older command scripts and retry"
    exit 1
  fi

  # The description is reported back and recorded in the header as ONE line:
  # the output format is a plain path-then-description pair, and the header
  # marker has to stay a single grep-able line.
  one_line="${description//$'\n'/ }"
  one_line="${one_line//$'\r'/ }"

  slug="$(slugify "$one_line")"
  file="$COMMAND_DIR/$number-$slug.sh"

  if ! write_command_file "$file" "$number" "$one_line" "$body"; then
    print_error "Could not write the command script '$file'"
    exit 1
  fi

  # Machine-readable first, instruction last: the created path, then the
  # description, then how the human runs it and where the result lands.
  printf '%s\n' "$file"
  printf '%s\n' "$one_line"
  print_status "Review the script, then run: agent-command-run $number (output is captured in ${file%.sh}.out)"
}

main "$@"
