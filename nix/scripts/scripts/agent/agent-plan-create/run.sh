#!/bin/bash

#include printing-and-output
#include agent-plan-classify
#include agent-plan-create-help
#include agent-plan-create-frontmatter

set -euo pipefail

# Where the plan files live. The default is the shared /tmp location, which is
# what makes a plan file readable from the dispatched subagent's isolated
# worktree (uncommitted repository files are not). AGENT_PLAN_DIR is a
# test-only override: the flake check harnesses point both this script and
# agent-slot-cleanup at a throwaway directory, because the live one is 0600 and
# belongs to whoever dispatched -- a build user cannot read (or safely write)
# another user's plan file there. Nothing but the tests should set it.
readonly PLAN_DIR="${AGENT_PLAN_DIR:-/tmp/pi-agent-plans}"

# Dispatch slots IMPLEMENT-1..IMPLEMENT-$MAX_DISPATCH_SLOTS: one per-dispatch
# agent definition (and one isolated worktree) each. Must stay in sync with
# the worktreeAgents list in
# nix/agentic-ai-stack/personas/work/agent/subagents-worktrees.json -- that's what
# actually gives each slot its own worktree.
MAX_DISPATCH_SLOTS=10

# --- per-dispatch agents dir ---------------------------------------------

resolve_agents_dir() {
  # The default mirrors FIXED_AGENT_DIR in nix/agentic-ai-stack
  # scripts/lib-common.sh (/var/lib/pi/.pi/agent): this flake deploys the
  # persistent, per-profile agent tree under the pi sandbox user's home, not
  # under $HOME of whoever runs this script, so a HOME-based fallback would
  # allocate slots in the wrong tree -- and agent-stage/agent-slot-cleanup,
  # which resolve the same default, would then free them from a different
  # one. PI_CODING_AGENT_DIR still overrides it; the test harnesses rely on
  # exactly that to keep their fixtures throwaway.
  local dir="${PI_CODING_AGENT_DIR:-/var/lib/pi/.pi/agent}/agents"
  local resolved

  # cd -P / pwd -P follow symlinks (e.g. /var -> /private/var) physically.
  if resolved=$(cd -P -- "$dir" 2>/dev/null && pwd -P); then
    printf '%s\n' "$resolved"
  elif resolved=$(cd -P -- "${dir%/agents}" 2>/dev/null && pwd -P); then
    # agents/ doesn't exist yet: resolve the parent and append.
    printf '%s/agents\n' "$resolved"
  else
    printf '%s\n' "$dir"
  fi
}

# --- primary mode: build the plan file ----------------------------------

run_create() {
  local paths="" new_paths="" context="" steps="" out_of_scope="" style_guide="" notes=""
  local research="" extra_tools="" model="" max_turns=""
  # Extra exact-match bash allow rules for this dispatch, in the order the
  # --allow-bash flags were given. Merged after the always-on plain
  # `agent-validate` rule, so a later, more specific allow wins.
  local -a user_allow_bash=()

  while [[ $# -gt 0 ]]; do
    case "$1" in
    --paths)
      paths="$2"
      shift 2
      ;;
    --new-paths)
      new_paths="$2"
      shift 2
      ;;
    --context)
      context="$2"
      shift 2
      ;;
    --steps)
      steps="$2"
      shift 2
      ;;
    --out-of-scope)
      out_of_scope="$2"
      shift 2
      ;;
    --style-guide)
      style_guide="$2"
      shift 2
      ;;
    --notes)
      notes="$2"
      shift 2
      ;;
    --research)
      research="$2"
      shift 2
      ;;
    --tools)
      extra_tools="$2"
      shift 2
      ;;
    --allow-bash)
      if [[ $# -lt 2 || -z "$2" ]]; then
        print_error "--allow-bash requires a non-empty value"
        exit 1
      fi
      user_allow_bash+=("$2")
      shift 2
      ;;
    --model)
      if [[ $# -lt 2 || -z "$2" ]]; then
        print_error "--model requires a non-empty value"
        exit 1
      fi
      model="$2"
      shift 2
      ;;
    --max-turns)
      if [[ $# -lt 2 || -z "$2" ]]; then
        print_error "--max-turns requires a positive integer value"
        exit 1
      fi
      max_turns="$2"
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

  if [[ -z "$paths" || -z "$context" || -z "$steps" || -z "$out_of_scope" ]]; then
    print_error "--paths, --context, --steps, and --out-of-scope are all required"
    exit 1
  fi

  # The models a dispatch may be pinned to. An unlisted id is rejected here,
  # before a slot exists, because it would otherwise fail at the provider as a
  # broken dispatch rather than as the bad flag it is.
  local -a allowed_models=(
    "ollama-cloud/deepseek-v4.1-flash"
    "bbd-local/qwen3.5-35b-a3b"
    "ollama-cloud/glm-5.3-flash"
  )
  if [[ -n "$model" ]] && ! array_contains "$model" "${allowed_models[@]}"; then
    print_error "Unsupported --model value: $model"
    print_error "Allowed models: ${allowed_models[*]}. Omit --model to keep the template's own model."
    exit 1
  fi

  # A turn limit is written into the per-dispatch definition as a plain YAML
  # integer, so anything that would not survive that (or would mean "no limit")
  # is rejected here, before a slot exists.
  if [[ -n "$max_turns" ]] && ! is_positive_turn_limit "$max_turns"; then
    print_error "Unsupported --max-turns value: $max_turns"
    print_error "Allowed values: one positive integer no greater than 2147483647 (no sign, leading zero, fraction or exponent; there is no unlimited mode). Omit --max-turns to keep the template's own max_turns."
    exit 1
  fi

  local repo_root
  if ! repo_root="$(find_repo_root "$(pwd)")"; then
    print_error "Current directory is not inside a git repository (no .git found walking up)"
    exit 1
  fi

  local -a path_args=()
  read -r -a path_args <<<"${paths//,/ }"
  local missing_paths=() p resolved
  for p in "${path_args[@]+"${path_args[@]}"}"; do
    [[ -z "$p" ]] && continue
    resolved="$(resolve_path "$p")"
    [[ -e "$resolved" ]] || missing_paths+=("$p" "(resolved to $resolved)")
  done
  if [[ ${#missing_paths[@]} -gt 0 ]]; then
    print_error "The following --paths entries do not exist on disk: ${missing_paths[*]}"
    print_error "--paths entries are resolved relative to the current working directory (or used as-is if absolute), not relative to the repo root -- double-check your cwd, or use --new-paths for paths the subagent is expected to create."
    exit 1
  fi

  classify_paths "$repo_root" "${path_args[@]+"${path_args[@]}"}"
  relativize_paths "$repo_root"

  if [[ ${#UNKNOWN_PATHS[@]} -gt 0 ]]; then
    print_warning "No checks generated for: ${UNKNOWN_PATHS[*]}"
  fi

  # Markdown is recognized as check-free documentation, not as an unrecognized
  # file type: a docs path in --paths is reported here for visibility and never
  # reaches the UNKNOWN_PATHS warning above. Docs paths emit no checks by
  # design, so nothing else about them changes -- their enclosing flake is
  # still recorded as affected.
  if [[ ${#DOCS_FILES[@]} -gt 0 ]]; then
    print_status "docs paths (no checks apply): ${DOCS_FILES[*]}"
  fi

  # JavaScript has no checker here, so a flake-owned .js/.mjs/.cjs path emits no
  # check of its own -- the enclosing flake's aggregate covers the change. It is
  # reported for visibility rather than left to look like an unrecognized file
  # type, and a JavaScript path outside any flake still reaches the
  # UNKNOWN_PATHS warning above.
  if [[ ${#FLAKE_OWNED_ASSETS[@]} -gt 0 ]]; then
    print_status "flake-owned JavaScript (covered by the enclosing flake's agent-validate aggregate): ${FLAKE_OWNED_ASSETS[*]}"
  fi

  if ! any_checks_emitted; then
    print_warning "No recognized file types in --paths; the dispatched agent-validate run will have no checks beyond the artifact write unless the actual changes differ."
  fi

  local tools_list extra_list all_tools=()
  mapfile -t tools_list < <(required_tools_for_profiles)
  if [[ -n "$extra_tools" ]]; then
    IFS=',' read -r -a extra_list <<<"${extra_tools// /,}"
  else
    extra_list=()
  fi
  # Baseline tools agent-validate itself always relies on (failcount/artifact
  # bookkeeping, tree_sha computation, tool-version reporting), plus yq
  # (needed below to write the per-dispatch agent definition), regardless
  # of which file-type profiles were detected in --paths.
  local baseline_tools=(git jq yq sha256sum cut head tail grep mktemp date cat)
  local t
  for t in "${tools_list[@]+"${tools_list[@]}"}" "${extra_list[@]+"${extra_list[@]}"}" "${baseline_tools[@]}"; do
    [[ -z "$t" ]] && continue
    array_contains "$t" "${all_tools[@]+"${all_tools[@]}"}" || all_tools+=("$t")
  done

  local missing=()
  for t in "${all_tools[@]+"${all_tools[@]}"}"; do
    command -v "$t" >/dev/null 2>&1 || missing+=("$t")
  done

  if [[ ${#missing[@]} -gt 0 ]]; then
    print_error "Missing required tools on PATH: ${missing[*]}"
    print_error "Ask the user to add ${missing[*]} to nix/mono-flake (host system packages) and run update, then retry."
    exit 1
  fi

  print_status "Required tools: ${all_tools[*]+"${all_tools[*]}"}"

  local ordered_paths=() rel
  for p in "${path_args[@]+"${path_args[@]}"}"; do
    [[ -z "$p" ]] && continue
    resolved="$(resolve_path "$p")"
    rel="$(realpath -m --relative-to="$repo_root" -- "$resolved")"
    array_contains "$rel" "${ordered_paths[@]+"${ordered_paths[@]}"}" || ordered_paths+=("$rel")
  done

  if [[ ${#ordered_paths[@]} -eq 0 ]]; then
    print_error "No usable entries found in --paths"
    exit 1
  fi

  # --new-paths: files/dirs the subagent is expected to CREATE, so they are
  # not required to exist yet (unlike --paths above) and are never run
  # through classify_paths/UNKNOWN_PATHS -- there's nothing on disk yet for
  # it to classify. They are still resolved cwd-relative (or absolute) and
  # converted to repo-relative, then recorded as a separate list in the plan.
  local -a new_planned_paths=()
  if [[ -n "$new_paths" ]]; then
    local -a new_path_args=()
    read -r -a new_path_args <<<"${new_paths//,/ }"
    for p in "${new_path_args[@]+"${new_path_args[@]}"}"; do
      [[ -z "$p" ]] && continue
      resolved="$(resolve_path "$p")"
      rel="$(realpath -m --relative-to="$repo_root" -- "$resolved")"
      array_contains "$rel" "${new_planned_paths[@]+"${new_planned_paths[@]}"}" || new_planned_paths+=("$rel")
    done
  fi

  # The per-dispatch allow rule grants exactly this one command: plain
  # `agent-validate`, with no arguments. Discovery of the changed files is
  # agent-validate's own job at run time, so the rule stays short, stable, and
  # independent of the dispatch's expected paths.
  local validate_cmd="agent-validate"

  # --- allocate a dispatch slot and grant it the exact-match allow rule -----

  local agents_dir
  agents_dir="$(resolve_agents_dir)"

  local template="$agents_dir/IMPLEMENT.md"
  if [[ ! -f "$template" ]]; then
    print_error "Template '$template' not found; cannot allocate a dispatch slot"
    exit 1
  fi

  local slot="" n per_dispatch_file
  for ((n = 1; n <= MAX_DISPATCH_SLOTS; n++)); do
    if [[ ! -e "$agents_dir/IMPLEMENT-$n.md" ]]; then
      slot="$n"
      break
    fi
  done

  if [[ -z "$slot" ]]; then
    print_error "All dispatch slots (IMPLEMENT-1..IMPLEMENT-$MAX_DISPATCH_SLOTS) are taken. Wait for one to finish (its agent file and plan file are removed on completion by 'agent-stage --slot <n>'), or clean up a stale ${agents_dir}/IMPLEMENT-<n>.md yourself, then retry."
    exit 1
  fi

  per_dispatch_file="$agents_dir/IMPLEMENT-$slot.md"
  cp -- "$template" "$per_dispatch_file"

  # The validate rule always comes first; the user's --allow-bash rules follow
  # in the order they were given, so each one lands after any broader rule that
  # might otherwise shadow it.
  local -a merge_args=(--allow-bash "$validate_cmd")
  local rule
  for rule in "${user_allow_bash[@]+"${user_allow_bash[@]}"}"; do
    merge_args+=(--allow-bash "$rule")
  done

  # --model and --max-turns are passed through only when given, so an omission
  # cannot rewrite anything the template already says about either.
  local -a override_args=()
  if [[ -n "$model" ]]; then
    override_args+=(--model "$model")
  fi
  if [[ -n "$max_turns" ]]; then
    override_args+=(--max-turns "$max_turns")
  fi

  if ! run_frontmatter "$per_dispatch_file" "${merge_args[@]+"${merge_args[@]}"}" "${override_args[@]+"${override_args[@]}"}"; then
    print_error "Could not rewrite '$per_dispatch_file'; releasing dispatch slot IMPLEMENT-$slot (removing it); nothing was dispatched."
    rm -f -- "$per_dispatch_file"
    exit 1
  fi

  if [[ -n "$model" ]]; then
    print_status "Pinned model $model in $per_dispatch_file"
  fi
  if [[ -n "$max_turns" ]]; then
    print_status "Set max_turns $max_turns in $per_dispatch_file"
  fi

  print_status "Allocated dispatch slot IMPLEMENT-$slot ($per_dispatch_file)"
  printf '%s\n' "$slot" >&2

  # --- write the plan file ---------------------------------------------------

  # The complete plan goes to the shared plan directory (PLAN_DIR, /tmp by
  # default and therefore visible from the subagent's isolated worktree, unlike
  # uncommitted repo files). Only that path is printed to stdout, so the
  # dispatch prompt itself stays short. Written to a temp file in the same
  # directory and then renamed, so a reader never sees a partially written
  # plan.
  local plan_dir="$PLAN_DIR"
  local plan_file="$plan_dir/IMPLEMENT-$slot.md"
  local plan_tmp=""

  # Failing after the slot is allocated must not leak the slot: drop the
  # per-dispatch agent definition we just created and any partial plan file.
  abort_plan_write() {
    print_error "Failed to write plan file '$plan_file': $1"
    print_error "Releasing dispatch slot IMPLEMENT-$slot (removing '$per_dispatch_file'); nothing was dispatched."
    rm -f -- "$per_dispatch_file"
    if [[ -n "$plan_tmp" ]]; then
      rm -f -- "$plan_tmp"
    fi
    exit 1
  }

  if ! mkdir -p -- "$plan_dir"; then
    abort_plan_write "could not create '$plan_dir'"
  fi

  if ! plan_tmp="$(mktemp "$plan_dir/.IMPLEMENT-$slot.XXXXXX")"; then
    abort_plan_write "could not create a temporary file in '$plan_dir'"
  fi

  if ! {
    printf '# Plan\n\n'
    printf '## Dispatch\n\n'
    # shellcheck disable=SC2016
    printf -- 'You are subagent_type `IMPLEMENT-%s`. Your dispatcher sent a short prompt\n' "$slot"
    printf 'pointing at this file: read it in full before doing anything else. It IS\n'
    printf 'your complete plan.\n\n'
    printf 'That dispatch already granted you permission to run exactly one bash\n'
    printf 'command -- the following, and no other -- as your only validation step:\n\n'
    # shellcheck disable=SC2016
    printf '```\n%s\n```\n\n' "$validate_cmd"
    printf 'Run it verbatim from the worktree root, with no arguments. It discovers the\n'
    # shellcheck disable=SC2016
    printf 'files to validate itself, via Git (tracked changes against HEAD plus\n'
    # shellcheck disable=SC2016
    printf 'untracked files, excluding `.agent/`), so files you create during the work\n'
    printf 'are covered too. The planning paths below are metadata, never runtime\n'
    printf 'arguments.\n\n'
    printf '## Planning paths\n\n'
    printf 'Planning metadata only: these paths drove the required-tool preflight and\n'
    printf 'describe where the work is expected to happen. They are NOT passed to\n'
    # shellcheck disable=SC2016
    printf '`agent-validate`, which discovers the actual changed files itself. Every\n'
    printf 'path below is repo-relative -- resolved from the working directory the\n'
    printf 'dispatcher ran in, which is not necessarily the repo root.\n\n'
    # shellcheck disable=SC2016
    printf '`--paths` (expected to be touched):\n\n'
    for p in "${ordered_paths[@]}"; do
      # shellcheck disable=SC2016
      printf -- '- `%s`\n' "$p"
    done
    printf '\n'
    if [[ ${#new_planned_paths[@]} -gt 0 ]]; then
      # shellcheck disable=SC2016
      printf '`--new-paths` (expected to be created):\n\n'
      for p in "${new_planned_paths[@]}"; do
        # shellcheck disable=SC2016
        printf -- '- `%s`\n' "$p"
      done
      printf '\n'
    fi
    printf '## Context\n\n%s\n\n' "$context"
    printf '## Steps\n\n%s\n\n' "$steps"
    if [[ -n "$style_guide" ]]; then
      printf '## Style guide\n\n%s\n\n' "$style_guide"
    fi
    printf '## Out of scope\n\n%s\n' "$out_of_scope"
    if [[ -n "$notes" ]]; then
      printf '\n## Notes\n\n%s\n' "$notes"
    fi
    if [[ -n "$research" ]]; then
      printf '\n## Research\n\n%s\n' "$research"
    fi

    printf '\n## Network\n\n'
    printf 'Network access from the sandbox is mediated by the user'"'"'s interactive\n'
    printf 'approval prompts (nono approval). You cannot pre-grant domains yourself; if\n'
    printf 'you hit a network need, expect an approval prompt, or stop and report it if\n'
    printf 'denied.\n'

    printf '\n## Definition of Done\n\n'
    printf -- '- The plan above is implemented.\n'
    # shellcheck disable=SC2016
    printf -- '- `agent-validate` (run verbatim, with no arguments) exits 0 and `.agent/validated.json` exists.\n'
    # shellcheck disable=SC2016
    printf -- '- Your final report includes the exit code of the last `agent-validate` run, the failure count, and whether the artifact was written.\n'
  } >"$plan_tmp"; then
    abort_plan_write "writing to '$plan_tmp' failed"
  fi

  if ! mv -f -- "$plan_tmp" "$plan_file"; then
    abort_plan_write "could not move '$plan_tmp' into place"
  fi

  print_status "Plan written to $plan_file (slot IMPLEMENT-$slot)"
  print_status "Dispatch subagent_type IMPLEMENT-$slot with a short prompt telling it to read that file before doing anything else."
  printf '%s\n' "$plan_file"
}

# --- entry point -----------------------------------------------------------

if [[ $# -eq 0 ]]; then
  print_error "Missing arguments"
  show_help
  exit 1
fi

case "$1" in
--help | -h)
  show_help
  exit 0
  ;;
*)
  run_create "$@"
  ;;
esac
