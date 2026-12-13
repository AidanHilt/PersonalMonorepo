#!/bin/bash

#include printing-and-output

set -euo pipefail

# Where agent-plan-create writes plan files. The default is the shared /tmp
# location, which is what makes a plan file readable from a dispatched
# subagent's isolated worktree. AGENT_PLAN_DIR is a test-only override: the
# flake check harnesses point both this script and agent-plan-create at a
# throwaway directory, because the live one is 0600 and belongs to whoever
# dispatched -- a build user cannot read (or safely remove) another user's plan
# file there. Nothing but the tests should set it.
readonly PLAN_DIR="${AGENT_PLAN_DIR:-/tmp/pi-agent-plans}"

# Upper bound of the dispatch slot pool: agent-plan-create picks the first free
# slot n in 1..MAX_SLOTS and allocates ${agents_dir}/IMPLEMENT-<n>.md plus
# ${PLAN_DIR}/IMPLEMENT-<n>.md for it. That script declares MAX_SLOTS
# as its own local literal (there is no shared copy between the two scripts,
# so it is mirrored here, like agent-stage's own use of the same range), and
# it must also stay in sync with the worktreeAgents list in
# nix/agentic-ai-stack/config/agent/subagents-worktrees.json, which is what
# gives IMPLEMENT-1..IMPLEMENT-<MAX_SLOTS> their own isolated worktrees.
MAX_SLOTS=10

# The 1..10 range spelled out in this help text is MAX_SLOTS above; keep the
# two in sync when the slot pool changes.
show_help() {
  # The help text names the plan directory, so it is templated on the value this
  # run actually uses (PLAN_DIR above) instead of restating the default.
  local help
  help="$(
    cat <<'EOF'
Usage: agent-slot-cleanup --slot <n>

Frees one dispatch slot by removing the two files agent-plan-create allocates
for it, and nothing else:

  ${PI_CODING_AGENT_DIR:-$HOME/.pi/agent}/agents/IMPLEMENT-<n>.md
      The per-dispatch agent definition: a copy of the IMPLEMENT.md template
      carrying only that dispatch's permission rules.

  __PLAN_DIR__/IMPLEMENT-<n>.md
      The dispatch's plan file, read by the IMPLEMENT-<n> subagent.

Each of the two paths is reported as either "removed: <path>" or
"absent: <path>". Both being absent is NOT an error: the slot is already free,
one status line says so, and the script exits 0. That is what lets it
purge a completely clean slot, or one where an interrupted dispatch left
only a single file behind.

This is exactly the file-level cleanup `agent-stage --slot <n>` performs as a
side effect of a successful stage, exposed on its own so a slot leaked by an
interrupted pre-dispatch or by a stage step that errored before its cleanup
can be freed by hand. It is purely file hygiene: it never touches git (no
branches, no worktrees, no working tree or index changes) and never touches
the @gotgenes/pi-subagents-worktrees extension's own records. Leftover
pi-agent-* branches are agent-clean-branches' business, not this script's.

    --slot <n>   Required. The dispatch slot to free: an integer in 1..10,
                 the same slot pool agent-plan-create allocates from.
                 Anything else (missing value, non-numeric, out of range)
                 is an error and removes nothing.

Only those two paths are ever removed. The IMPLEMENT.md template and every
other slot's files are never touched.

When it is safe to run:

  SAFE    No agent is currently working in that slot. The slot is idle --
          its dispatch never started, already finished, or is a stale leak
          left behind by an interrupted dispatch or a broken stage step.

  UNSAFE  An agent for that slot is actively working. Its worktree and
          branch are still live, the worktree extension is tracking them,
          and `agent-stage --slot <n>` owns clearing the slot once the work
          is staged. Let it finish first: removing the definition and plan
          mid-run destroys the dispatch's own permission rules and plan
          while its work continues.
EOF
  )"
  printf '%s\n' "${help//__PLAN_DIR__/$PLAN_DIR}"
}

main() {
  local slot=""

  if [[ $# -eq 0 ]]; then
    print_error "Missing required --slot <n> argument"
    show_help
    exit 1
  fi

  while [[ $# -gt 0 ]]; do
    case "$1" in
    --slot)
      if [[ $# -lt 2 || -z "${2:-}" ]]; then
        print_error "--slot requires a value: the dispatch slot to free (an integer in 1..$MAX_SLOTS)"
        exit 1
      fi
      slot="$2"
      shift 2
      ;;
    --help | -h)
      show_help
      exit 0
      ;;
    *)
      print_error "Unknown option: $1"
      exit 1
      ;;
    esac
  done

  if [[ -z "$slot" ]]; then
    print_error "Missing required --slot <n> argument"
    show_help
    exit 1
  fi

  # The slot number is interpolated into exactly two paths below and nowhere
  # else, so it has to be a canonical integer: at most two digits keeps the
  # arithmetic range check below trivially safe, and the leading-digit class
  # rejects "0", "01" and friends rather than silently aiming at
  # IMPLEMENT-01.md, a name no dispatch ever allocates.
  if [[ ! "$slot" =~ ^[1-9][0-9]{0,1}$ ]]; then
    print_error "Invalid --slot value '$slot': must be an integer in 1..$MAX_SLOTS"
    exit 1
  fi

  if ((slot < 1 || slot > MAX_SLOTS)); then
    print_error "Invalid --slot value '$slot': out of range, must be an integer in 1..$MAX_SLOTS"
    exit 1
  fi

  local agents_dir def_file plan_dir plan_file
  agents_dir="${PI_CODING_AGENT_DIR:-$HOME/.pi/agent}/agents"
  def_file="$agents_dir/IMPLEMENT-$slot.md"
  plan_dir="$PLAN_DIR"
  plan_file="$plan_dir/IMPLEMENT-$slot.md"

  # rm -f, not plain rm: purging a slot that is already clean (or half-clean,
  # i.e. exactly one of the two files survived) must never error. The [ -e ]
  # test in front of each removal exists only so the per-path outcome can be
  # reported as removed vs. absent; -f additionally keeps a file that
  # disappears between that test and the removal -- e.g. a concurrent
  # `agent-stage --slot <n>` finishing at the same time -- from turning a
  # successful purge into a failure.
  local removed=0
  if [[ -e "$def_file" ]]; then
    rm -f -- "$def_file"
    print_status "removed: $def_file"
    removed=$((removed + 1))
  else
    print_status "absent: $def_file"
  fi

  if [[ -e "$plan_file" ]]; then
    rm -f -- "$plan_file"
    print_status "removed: $plan_file"
    removed=$((removed + 1))
  else
    print_status "absent: $plan_file"
  fi

  if [[ "$removed" -eq 0 ]]; then
    print_status "dispatch slot IMPLEMENT-$slot already free (nothing to remove)"
  else
    print_status "freed dispatch slot IMPLEMENT-$slot"
  fi
}

main "$@"
