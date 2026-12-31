#!/bin/bash

#include printing-and-output

set -euo pipefail

# One-time, human-invoked migration of the legacy work-persona agent state onto
# the standard per-persona directory name.
#
# The persona hierarchy names a persona's PI_CODING_AGENT_DIR after the persona
# (`/var/lib/pi/.pi/agent-<persona>`), but the work persona predates the
# hierarchy and lives in `/var/lib/pi/.pi/agent`. Both names have to resolve to
# the same state, so this script makes the STANDARD name an alias of the legacy
# directory instead of moving anything: it creates exactly one symlink and
# changes nothing else. No file is copied, moved, merged, overwritten or
# deleted, and pi's own files (auth.json included) are never read, printed or
# modified.
#
# Nothing in nix/agentic-ai-stack runs this: the stack keeps no migration logic
# of its own, so the rename is a single explicit step a human performs once,
# before the first launch against the renamed tree.

# The pi sandbox user, whose ownership of the state tree is the safety property
# checked here. PI_STACK_PI_USER is a test-only override, the same way
# PI_STACK_NONO_STATE_ROOT and PI_STACK_SESSIONS_ROOT are in
# nix/agentic-ai-stack's scripts/libs: a build user cannot create a directory
# owned by another user, so its harness points the expectation at its own user.
readonly PI_USER="${PI_STACK_PI_USER:-pi}"

# FIXED_PI_HOME in nix/agentic-ai-stack's scripts/libs/agent-dirs: the one
# directory holding every persona's persistent agent tree. PI_STACK_PI_HOME is a
# test-only override, so a harness migrates a throwaway tree instead of the live
# one.
readonly PI_HOME="${PI_STACK_PI_HOME:-/var/lib/pi/.pi}"

# The legacy work directory (FIXED_AGENT_DIR, i.e. agent_dir_for work) and the
# standard per-persona name every other persona already uses.
readonly LEGACY_AGENT_DIR="$PI_HOME/agent"
readonly PERSONA_AGENT_DIR="$PI_HOME/agent-work"

# The literal target of the created link: a sibling directory name, so the two
# names stay valid together, the link records no absolute host path, and a
# non-symlinked tree can be relocated without repointing it.
readonly LINK_TARGET="agent"

# What the live-session probe prints from inside the pi account's context when
# the shared nono state dir does not exist at all: the one answer that means "no
# session of this stack has ever registered". Only that program produces it and
# it is never a nono answer, so the two cannot be mistaken for one another.
readonly NO_STATE_DIRECTORY="no-state-directory"

# Filled in by classify_state: the action this run takes, and the one-line
# explanation printed with it.
STATE_ACTION=""
STATE_MESSAGE=""

show_help() {
  local help
  help="$(
    cat <<'EOF'
Usage: agent-migrate-persona-state [--dry-run]

One-time migration of this deployment's legacy work-persona agent state onto
the standard per-persona directory name. Run it by hand, once, with every
session of this stack stopped.

__LEGACY__ -- the legacy work directory
    The pre-hierarchy PI_CODING_AGENT_DIR of the work persona
    (FIXED_AGENT_DIR, i.e. agent_dir_for work, in nix/agentic-ai-stack).

__PERSONA__ -- the standard per-persona name
    Where the persona hierarchy puts every persona's agent tree, i.e.
    'agent-<persona>'. It does not exist on a host configured before the
    hierarchy, which is what this migration fixes.

What it does: creates ONE symlink, __PERSONA__ -> 'agent', and only when
__LEGACY__ is a real directory owned by the pi user and __PERSONA__ contains
nothing at all. Both names then refer to the same data, so nothing is copied,
moved, merged, overwritten or deleted, and pi's own files (auth.json included)
are never read, printed or modified.

Safety rules, each of which stops the run WITHOUT modifying either location:

  - __PI_HOME__ is a symlink, is not a directory, or is owned by a user other
    than __PI_USER__.
  - __LEGACY__ is a symlink, is not a directory, is owned by a user other than
    __PI_USER__, or does not resolve to __PI_HOME__/agent.
  - __PERSONA__ already holds independent state (a real file or directory
    rather than a link), so both locations have data of their own. Deciding
    which one is authoritative is a human decision; this script never merges,
    overwrites or deletes either.
  - __PERSONA__ already is a symlink but does not resolve to __LEGACY__: a
    foreign target, or a dangling link.
  - __LEGACY__ is absent while __PERSONA__ exists. On a fresh installation no
    link is created at all, because a link to a directory that does not exist
    is worse than no link.

Idempotent: when __PERSONA__ is already the correct link, the run succeeds and
changes nothing, so running it twice -- or again after an interrupted run -- is
safe.

Live sessions:

  The migration is a pre-launch step, so it refuses to change anything while
  any session of this stack may be live. It runs 'nono ps --json' against the
  shared nono state dir and reads the answer as a JSON array: ONLY an empty
  array means "no session". A populated array is reported as a live session,
  while malformed output, a non-array document, a second JSON value, a missing
  nono binary, a failing 'nono ps --json', or a probe that cannot be run as
  __PI_USER__ is "cannot establish" and stops the run as well -- an unreadable
  answer is never consent. The probe always runs as __PI_USER__: in place when
  this run already is that account, and once through 'sudo -u __PI_USER__'
  otherwise, root included. nono validates the caller's ownership of its session
  state, so any other caller is answered about that account instead of about
  this stack's sessions, and whether the state dir is readable here decides
  nothing. 'nono ps' does not report a persona, so the check covers every
  persona rather than just work.

  Stop every session first: 'nono stop <name>' for each name 'nono ps --json'
  lists. The probe is a snapshot taken just before the link is created, not a
  lock: do not start a session of this stack in between.


Privileges:

  Reads run as the invoking user, except the 'nono ps' probe, which runs once as
  __PI_USER__ when this run is not that account. The one write -- the symlink --
  is attempted directly, and only if that fails is it retried ONCE through
  'sudo -u __PI_USER__', because the state tree belongs to the pi sandbox user.
  If sudo is not on PATH the exact command to run by hand is printed instead. No
  ownership, group or mode is ever changed, and the link is created without -f,
  so a target that appears concurrently is never overwritten.

    --dry-run, -n  Report what would happen and change nothing. A dry run never
                   escalates, so it does not evaluate the live-session check;
                   the real run refuses while any session is running.
    --help, -h     Show this help.

Exit status: 0 when the link was created, when it was already correct, or when
there is nothing to migrate; 1 when the run refused to change anything, with a
message naming what to fix.

Requires bash and coreutils (stat, readlink, ln, id), plus 'sudo' to ask the
live-session probe as __PI_USER__ (and to create the link when this run cannot
write the state tree), and nono itself -- set NONO_BIN to its path when it is
not on PATH. The JSON answer is parsed with jq, which the flake build embeds, so
nothing else has to be on PATH.

Test-only overrides, never needed on a real host:
  PI_STACK_PI_HOME           state tree to migrate (default __PI_HOME__)
  PI_STACK_PI_USER           user expected to own it (default __PI_USER__)
  PI_STACK_NONO_STATE_ROOT   shared nono state dir (default per platform)
  NONO_BIN                   nono binary to run 'ps' with
EOF
  )"
  help="${help//__LEGACY__/$LEGACY_AGENT_DIR}"
  help="${help//__PERSONA__/$PERSONA_AGENT_DIR}"
  help="${help//__PI_HOME__/$PI_HOME}"
  help="${help//__PI_USER__/$PI_USER}"
  printf '%s\n' "$help"
}

# --- read-only inspection --------------------------------------------------

# file_owner PATH: the name of PATH's owner, or nothing at all when it cannot be
# determined. -c is GNU stat, -f is BSD stat, and an unknown owner is a safer
# answer than aborting on the diagnostic itself. Only metadata is read: never a
# file's contents.
file_owner() {
  local path="$1"
  stat -c '%U' "$path" 2>/dev/null || stat -f '%Su' "$path" 2>/dev/null || printf ''
}

# canonical_path DIR: DIR's symlink-free absolute path, or nothing when DIR
# cannot be entered (missing, dangling, unreadable). 'cd -P' + 'pwd -P' rather
# than realpath keeps the answer identical on Linux and macOS.
canonical_path() {
  local dir="$1"
  (cd -- "$dir" 2>/dev/null && pwd -P)
}

refuse_state() {
  STATE_ACTION="error"
  STATE_MESSAGE="$1"
}

# classify_state: decide what this run has to do, using read-only probes only,
# and leave the decision in STATE_ACTION and STATE_MESSAGE.
#
#   error   refuse: STATE_MESSAGE says what to fix; neither location is touched
#   noop    nothing to migrate (fresh installation, or no legacy state)
#   ok      the standard name already aliases the legacy directory
#   create  the standard name is absent and may be created as the alias
#
# It never escalates, never writes, and never looks inside the directories
# beyond ownership and symlink questions, which is also why --dry-run can report
# the same decision without privileges.
classify_state() {
  STATE_ACTION=""
  STATE_MESSAGE=""

  local owner home_canonical legacy_canonical link_text link_resolved

  if [[ -L "$PI_HOME" ]]; then
    refuse_state "'$PI_HOME' is a symlink; the persona state tree has to be the real directory itself (FIXED_PI_HOME in nix/agentic-ai-stack). Nothing was changed"
    return 0
  fi

  if [[ ! -d "$PI_HOME" ]]; then
    STATE_ACTION="noop"
    STATE_MESSAGE="nothing to migrate: '$PI_HOME' does not exist, so neither '$LEGACY_AGENT_DIR' nor '$PERSONA_AGENT_DIR' does; a fresh installation gets no link"
    return 0
  fi

  owner="$(file_owner "$PI_HOME")"
  if [[ "$owner" != "$PI_USER" ]]; then
    refuse_state "'$PI_HOME' is owned by '${owner:-unknown}', not by '$PI_USER'; refusing to alias state in a tree this script cannot attribute to the pi sandbox user. Nothing was changed"
    return 0
  fi

  if [[ -L "$LEGACY_AGENT_DIR" ]]; then
    refuse_state "'$LEGACY_AGENT_DIR' is a symlink, but the legacy work directory has to be a real directory; refusing to follow it. Nothing was changed; migrate the directory it points at instead"
    return 0
  fi

  if [[ -e "$LEGACY_AGENT_DIR" && ! -d "$LEGACY_AGENT_DIR" ]]; then
    refuse_state "'$LEGACY_AGENT_DIR' exists but is not a directory, so it is not the legacy work state. Nothing was changed"
    return 0
  fi

  if [[ ! -d "$LEGACY_AGENT_DIR" ]]; then
    if [[ -L "$PERSONA_AGENT_DIR" || -e "$PERSONA_AGENT_DIR" ]]; then
      refuse_state "'$LEGACY_AGENT_DIR' is absent while '$PERSONA_AGENT_DIR' exists; a fresh installation gets no alias, because a link to a directory that does not exist is misleading. Nothing was changed; inspect '$PERSONA_AGENT_DIR' by hand and remove it if it is a leftover"
      return 0
    fi
    STATE_ACTION="noop"
    STATE_MESSAGE="nothing to migrate: '$LEGACY_AGENT_DIR' does not exist, so there is no legacy work state to alias, and '$PERSONA_AGENT_DIR' is absent as well; no link was created"
    return 0
  fi

  owner="$(file_owner "$LEGACY_AGENT_DIR")"
  if [[ "$owner" != "$PI_USER" ]]; then
    refuse_state "'$LEGACY_AGENT_DIR' is owned by '${owner:-unknown}', not by '$PI_USER'; a work agent dir this script cannot attribute to the pi sandbox user is not the state it may alias. Nothing was changed"
    return 0
  fi

  home_canonical="$(canonical_path "$PI_HOME" || true)"
  legacy_canonical="$(canonical_path "$LEGACY_AGENT_DIR" || true)"
  if [[ -z "$home_canonical" ]] || [[ "$legacy_canonical" != "$home_canonical/agent" ]]; then
    refuse_state "could not establish the real path of '$LEGACY_AGENT_DIR' (resolved: '${legacy_canonical:-<none>}', expected '$home_canonical/agent'); refusing to alias a directory whose real location cannot be established. Nothing was changed"
    return 0
  fi

  if [[ -L "$PERSONA_AGENT_DIR" ]]; then
    link_text="$(readlink "$PERSONA_AGENT_DIR" 2>/dev/null || true)"
    link_resolved=""
    if [[ -n "$link_text" ]]; then
      case "$link_text" in
      /*) link_resolved="$(canonical_path "$link_text" || true)" ;;
      *) link_resolved="$(canonical_path "$PI_HOME/$link_text" || true)" ;;
      esac
    fi
    if [[ -z "$link_resolved" ]]; then
      refuse_state "'$PERSONA_AGENT_DIR' is a symlink to '${link_text:-<nothing>}', which does not resolve to a directory (dangling or unreadable). Nothing was changed; remove or repoint it by hand once you have confirmed it holds no state"
      return 0
    fi
    if [[ "$link_resolved" != "$legacy_canonical" ]]; then
      refuse_state "'$PERSONA_AGENT_DIR' is a symlink to '$link_text' ('$link_resolved'), not to the legacy work directory '$legacy_canonical'; refusing to replace a link that points somewhere else. Nothing was changed"
      return 0
    fi
    STATE_ACTION="ok"
    STATE_MESSAGE="already migrated: '$PERSONA_AGENT_DIR' already aliases '$legacy_canonical'; nothing to do"
    return 0
  fi

  if [[ -e "$PERSONA_AGENT_DIR" ]]; then
    refuse_state "both locations hold independent state: '$PERSONA_AGENT_DIR' exists as a real file or directory, not as an alias of '$LEGACY_AGENT_DIR'. Deciding which one is authoritative is a human decision; nothing was merged, overwritten or deleted"
    return 0
  fi

  STATE_ACTION="create"
  STATE_MESSAGE="would create: '$PERSONA_AGENT_DIR' -> '$LINK_TARGET', aliasing the legacy work directory '$LEGACY_AGENT_DIR'"
}

# --- live sessions ---------------------------------------------------------

# nono's JSON answer is parsed rather than pattern-matched. Declared as a
# runtime dependency, so the flake build substitutes an absolute path and the
# installed script carries its own jq instead of trusting PATH.
: "${EXE_jq:=}" # runtime-dependency placeholder, substituted at build time

# nono_state_dir: the ONE nono XDG_STATE_HOME every session of this stack
# shares, so a single 'nono ps' sees all of them (see nix/agentic-ai-stack's
# scripts/libs/session).
nono_state_dir() {
  case "$(uname -s)" in
  Darwin) printf '%s\n' "${PI_STACK_NONO_STATE_ROOT:-/Users/Shared/pi-nono-state}" ;;
  *) printf '%s\n' "${PI_STACK_NONO_STATE_ROOT:-/var/lib/pi/nono-xdg-state}" ;;
  esac
}

# nono_bin: the nono binary to ask for 'ps', or a non-zero return when there is
# none. NONO_BIN wins when it is set, but only if it is executable: falling back
# to PATH after being handed a bad NONO_BIN would answer a question the caller
# did not ask.
nono_bin() {
  if [[ -n "${NONO_BIN:-}" ]]; then
    if [[ -x "$NONO_BIN" ]]; then
      printf '%s\n' "$NONO_BIN"
      return 0
    fi
    return 1
  fi
  command -v nono 2>/dev/null
}

# current_user: the name of the account this run is, or a non-zero return when
# it cannot be established. The probe has to know whether it already is the pi
# account, so an unanswerable identity fails the check closed instead of guessing
# which context the probe would run in.
current_user() {
  local name=""
  if ! name="$(id -un 2>/dev/null)"; then
    return 1
  fi
  if [[ -z "$name" ]]; then
    return 1
  fi
  printf '%s\n' "$name"
}

# report_no_state_dir: the one answer for "no session of this stack has ever
# registered", which is a successful no-op rather than a refusal.
report_no_state_dir() {
  print_status "No nono state directory at '$1', so no session of this stack has registered"
}

# require_no_live_sessions: returns only when every session of this stack can be
# shown to be gone, and exits 1 with the reason when it cannot. 'nono ps --json'
# answers with a JSON array, and only an empty one means no session, so a
# populated, malformed or non-array answer is never turned into consent.
#
# The probe always runs in the pi account's context, because nono validates the
# caller's ownership of its session state: asked as anyone else it answers about
# that account's uid instead of about this stack's sessions (seen as "state is
# owned by uid 10001, expected 501"). Readability from here decides nothing -- a
# state dir below a parent the invoking user cannot traverse looks absent rather
# than unreadable.
require_no_live_sessions() {
  local nono="" state_dir="" run_user="" output="" verdict="" probe_status=0

  if ! nono="$(nono_bin)"; then
    print_error "Cannot establish whether a session is running: no usable nono binary (set NONO_BIN to the nono executable, e.g. from the agentic stack's devShell). Nothing was changed"
    exit 1
  fi

  if ! run_user="$(current_user)"; then
    print_error "Cannot establish whether a session is running: this run cannot determine which account it is, so it cannot tell whether it already is '$PI_USER'. Nothing was changed"
    exit 1
  fi

  state_dir="$(nono_state_dir)"

  if [[ "$run_user" == "$PI_USER" ]]; then
    if [[ ! -d "$state_dir" ]]; then
      report_no_state_dir "$state_dir"
      return 0
    fi
    if ! output="$(env XDG_STATE_HOME="$state_dir" "$nono" ps --json 2>/dev/null)"; then
      print_error "Cannot establish whether a session is running: 'nono ps --json' against '$state_dir' failed. Nothing was changed"
      exit 1
    fi
  else
    if ! command -v sudo >/dev/null 2>&1; then
      print_error "Cannot establish whether a session is running: this run is '$run_user', not '$PI_USER', which owns '$state_dir', and sudo is not on PATH to ask as '$PI_USER'. Nothing was changed; run the probe by hand, then retry:"
      print_error "  sudo -u $PI_USER env XDG_STATE_HOME=$state_dir $nono ps --json"
      exit 1
    fi
    print_status "Asking 'nono ps --json' as '$PI_USER' (this run is '$run_user'): nono validates the caller's ownership of the session state"
    # One sh program, run once as the pi account: it answers with nono's JSON, or
    # with NO_STATE_DIRECTORY when the state dir does not exist, so that "nothing
    # has registered" is decided in the context that owns the state instead of
    # from what this user happens to see. A refused transition is a failing status
    # here, never an empty session list.
    # shellcheck disable=SC2016 # the program is sh's own, not this shell's
    output="$(sudo -u "$PI_USER" sh -c 'if [ ! -d "$1" ]; then printf "%s\n" "$3"; exit 0; fi; exec env XDG_STATE_HOME="$1" "$2" ps --json' sh "$state_dir" "$nono" "$NO_STATE_DIRECTORY" 2>/dev/null)" || probe_status=$?
    if [[ "$probe_status" -ne 0 ]]; then
      print_error "Cannot establish whether a session is running: 'nono ps --json' could not be run as '$PI_USER' against '$state_dir' (the probe failed, or the transition to '$PI_USER' was refused). Nothing was changed"
      exit 1
    fi
    if [[ "$output" == "$NO_STATE_DIRECTORY" ]]; then
      report_no_state_dir "$state_dir"
      return 0
    fi
  fi

  # One JSON array and nothing else. A second value, a non-array document or
  # output jq rejects is "cannot establish", never an empty session list.
  if ! verdict="$(printf '%s\n' "$output" | "${EXE_jq}" -r -s '
    if length != 1 or (.[0] | type) != "array" then "invalid"
    elif (.[0] | length) == 0 then "empty"
    else "live" end' 2>/dev/null)"; then
    verdict="invalid"
  fi

  case "$verdict" in
  empty)
    print_status "No live session reported by 'nono ps --json' against '$state_dir'"
    ;;
  live)
    print_error "Refusing to migrate while a session may be live; 'nono ps --json' against '$state_dir' reported:"
    printf '%s\n' "$output"
    print_error "Stop every session first ('nono stop <name>' for each name above), then run this again. Nothing was changed"
    exit 1
    ;;
  *)
    print_error "Cannot establish whether a session is running: 'nono ps --json' against '$state_dir' did not answer with a single JSON array. Nothing was changed"
    exit 1
    ;;
  esac
}

# --- the one write ---------------------------------------------------------

# create_alias: creates PERSONA_AGENT_DIR -> LINK_TARGET, escalating through
# sudo exactly once when the caller cannot write the pi-owned tree.
create_alias() {
  local owner=""

  if ln -s -- "$LINK_TARGET" "$PERSONA_AGENT_DIR" 2>/dev/null; then
    print_status "Created '$PERSONA_AGENT_DIR' -> '$LINK_TARGET'"
    return 0
  fi

  # Either the target appeared underneath us or the tree is not writable by this
  # user. A concurrent creation is never overwritten: the only acceptable
  # outcome is that it is already the alias this run would have made.
  if [[ -e "$PERSONA_AGENT_DIR" ]] || [[ -L "$PERSONA_AGENT_DIR" ]]; then
    classify_state
    if [[ "$STATE_ACTION" = "ok" ]]; then
      print_status "$STATE_MESSAGE"
      return 0
    fi
    if [[ "$STATE_ACTION" = "error" ]]; then
      print_error "Refusing to overwrite '$PERSONA_AGENT_DIR': it appeared while this run was in progress. $STATE_MESSAGE"
    else
      print_error "Refusing to overwrite '$PERSONA_AGENT_DIR': it appeared while this run was in progress and is not the alias this script would have made (a link to '$LEGACY_AGENT_DIR'). Nothing was changed"
    fi
    return 1
  fi

  owner="$(file_owner "$PI_HOME")"

  # Already root: there is no elevation left to try, so re-execing would loop
  # forever or prompt a second time.
  if [[ "$EUID" -eq 0 ]]; then
    print_error "Could not create '$PERSONA_AGENT_DIR' even though this script is already running as root; nothing else was attempted"
    return 1
  fi

  if ! command -v sudo >/dev/null 2>&1; then
    print_error "Cannot create '$PERSONA_AGENT_DIR': '$PI_HOME' is owned by '${owner:-unknown}' and sudo is not on PATH to escalate. Run this by hand, then retry:"
    print_error "  sudo -u $PI_USER ln -s -- '$LINK_TARGET' '$PERSONA_AGENT_DIR'"
    return 1
  fi

  print_status "Escalating via sudo (one attempt) to create '$PERSONA_AGENT_DIR' as '$PI_USER'"
  if sudo -u "$PI_USER" ln -s -- "$LINK_TARGET" "$PERSONA_AGENT_DIR"; then
    print_status "Created '$PERSONA_AGENT_DIR' -> '$LINK_TARGET'"
    return 0
  fi

  print_error "Failed to create '$PERSONA_AGENT_DIR' as '$PI_USER'; nothing else was attempted"
  return 1
}

main() {
  local dry_run=0

  while [[ $# -gt 0 ]]; do
    case "$1" in
    -n | --dry-run)
      dry_run=1
      shift
      ;;
    -h | --help)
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

  classify_state

  case "$STATE_ACTION" in
  error)
    print_error "$STATE_MESSAGE"
    exit 1
    ;;
  noop | ok)
    print_status "$STATE_MESSAGE"
    ;;
  create)
    if [[ "$dry_run" -eq 1 ]]; then
      print_status "$STATE_MESSAGE"
      print_status "Dry run: nothing was changed. A dry run never escalates, so it does not evaluate the live-session check; the real run refuses while any session is running"
      return 0
    fi
    require_no_live_sessions
    print_status "Creating '$PERSONA_AGENT_DIR' -> '$LINK_TARGET' (an alias of the legacy work directory '$LEGACY_AGENT_DIR')"
    if ! create_alias; then
      exit 1
    fi
    # Re-inspect with the same read-only probe instead of trusting the write, so
    # a link that does not actually resolve to the legacy directory is reported
    # rather than assumed.
    classify_state
    if [[ "$STATE_ACTION" != "ok" ]]; then
      print_error "Post-check failed: $STATE_MESSAGE"
      exit 1
    fi
    print_status "Migration complete: '$LEGACY_AGENT_DIR' and '$PERSONA_AGENT_DIR' now name the same state"
    ;;
  *)
    print_error "Internal error: unhandled state '$STATE_ACTION'"
    exit 1
    ;;
  esac
}

main "$@"
