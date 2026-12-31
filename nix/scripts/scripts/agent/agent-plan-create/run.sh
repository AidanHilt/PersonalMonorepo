#!/bin/bash

#include printing-and-output
#include agent-plan-classify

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

show_help() {
  # The help text names the plan directory, so it is templated on the value this
  # run actually uses (PLAN_DIR above) instead of restating the default.
  local help
  help="$(
    cat <<'EOF'
Usage:
  agent-plan-create --paths <list> --context <text> --steps <text> --out-of-scope <text> \
                     [--new-paths <list>] [--style-guide <text>] [--notes <text>] \
                     [--research <text>] [--tools <comma-list>] \
                     [--allow-bash <cmd>]... [--model <id>]

Primary mode: writes a self-contained IMPLEMENT-subagent plan file to
__PLAN_DIR__/IMPLEMENT-<n>.md and prints ONLY that absolute path to
stdout (status/diagnostics, plus the slot number n on its own line, go to
stderr). The write is atomic (temporary file in the same directory, then
rename), so a reader never sees a half-written plan. /tmp is shared with
the subagent's isolated worktree, so the plan file is readable there even
though uncommitted repository files are not. Dispatch subagent_type
IMPLEMENT-n with a short prompt telling it to read the printed path before
doing anything else, e.g.:

  Read __PLAN_DIR__/IMPLEMENT-<n>.md before doing anything else. It
  contains your complete implementation plan and validation command.

It also allocates a per-dispatch agent definition: it picks the first free
slot n in 1..MAX_DISPATCH_SLOTS for which ${agents_dir}/IMPLEMENT-n.md does not
already exist (agents_dir resolves to
${PI_CODING_AGENT_DIR:-/var/lib/pi/.pi/agent}/agents -- the persistent
agent tree this deployment keeps under the pi sandbox user's home, not
under the invoking user's home), copies the global
${agents_dir}/IMPLEMENT.md template to ${agents_dir}/IMPLEMENT-n.md, and
grants that copy permission to run exactly one bash command: plain
`agent-validate` (no arguments), via an exact-match permission.bash allow
rule. If the frontmatter rewrite or the plan-file write fails after a slot
is allocated, that per-dispatch agent definition is removed
again so the slot is not leaked. `agent-stage --slot <n>` removes both the
agent definition and the plan file on a successful stage.

  --paths <list>           Required. Space- and/or comma-separated list of
                            files/directories that will be touched. Every
                            entry is resolved relative to the CURRENT
                            WORKING DIRECTORY (or used as-is if absolute),
                            NOT relative to the repo root, then converted
                            to a repo-relative path. It is a HARD ERROR
                            (exit non-zero, before any slot is allocated)
                            for a --paths entry to not exist on disk --
                            double-check your cwd if you hit this. Planning
                            metadata only: it picks the required tools and
                            is recorded as a repo-relative list in the
                            generated plan. It is NOT turned into
                            agent-validate arguments -- the dispatched
                            subagent runs plain `agent-validate`, which
                            discovers the actual changed files itself at
                            run time.
  --new-paths <list>       Optional. Same comma/space separated syntax as
                            --paths, also cwd-relative or absolute: paths
                            the dispatched subagent is expected to CREATE,
                            so they are not required to exist yet. They
                            skip --paths' existence check, are converted to
                            repo-relative paths the same way, and are
                            recorded in the generated plan as a separate
                            expected-to-be-created list. Like --paths they
                            are planning metadata, never agent-validate
                            arguments. --paths is still required;
                            --new-paths alone is not sufficient to dispatch.
  --context <text>         Required. Free text for the "Context" section.
  --steps <text>           Required. Free text for the "Steps" section.
  --out-of-scope <text>    Required. Free text for the "Out of scope" section.
  --style-guide <text>     Optional. Adds a "Style guide" section.
  --notes <text>           Optional. Adds a "Notes" section.
  --research <text>        Optional. Adds a "Research" section.
  --tools <comma-list>     Optional. Extra tool names (besides the ones
                            inferred from --paths/--new-paths) required on
                            PATH.
  --allow-bash <cmd>       Optional, repeatable. An extra exact-match bash
                            allow rule for the dispatched subagent, on top
                            of the plain `agent-validate` rule every
                            dispatch gets. <cmd> is granted verbatim (the
                            whole command string must match exactly), and
                            rules are merged into the per-dispatch agent
                            definition in the order the flags are given --
                            last match wins, so a specific allow lands after
                            the template's broader denies. These are
                            planning metadata: decide the grants while
                            writing the plan, because there is deliberately
                            no after-the-fact amendment mode.
  --model <id>             Optional. Pin the dispatched subagent to <id>
                            instead of the template's own model. The
                            template carries `locked: true`, and a locked
                            agent ignores dispatch-time model overrides,
                            so the model has to be written into the
                            per-dispatch definition before pi loads it --
                            which is all this flag does. <id> is validated
                            against an explicit allow-list BEFORE any slot
                            is allocated (a rejected value exits non-zero
                            with no agent definition and no plan file):
                            `ollama-cloud/deepseek-v4.1-flash`,
                            `bbd-local/qwen3.5-35b-a3b`,
                            `ollama-cloud/glm-5.3-flash` (the work
                            persona's failover model). Omitting the flag
                            leaves the template's model and its lock
                            untouched; giving it rewrites only `.model` in
                            the per-dispatch definition, so `locked: true`
                            and every permission rule are kept.

Required-tools handling: the tool list is computed from the file-type
profiles detected in --paths, plus --tools. Every tool is checked with
`command -v` in THIS environment (the one the subagent worktree will
share). If any are missing, they are printed to stderr as a list and the
command exits non-zero WITHOUT writing a plan file or allocating a slot --
ask the user to add them to nix/mono-flake (host system packages) and run
update, then retry.

Unlike the old generated-validate.sh flow, `agent-validate` discovers which
files to validate AT RUN TIME when the subagent runs it: the dispatched
subagent is granted exactly plain `agent-validate`, which asks Git for the
files changed or created since HEAD and validates those. So files the
subagent creates during the work are covered too -- not just what existed at
dispatch time -- and the --paths/--new-paths lists never become runtime
arguments.

Permission grants: the per-dispatch definition is granted exactly plain
`agent-validate` (no arguments), plus one exact-match bash allow rule per
`--allow-bash <cmd>` flag occurrence, merged into its frontmatter in the
order given -- the validate rule first, then the user rules. Each rule is
written as a single-line double-quoted mapping key (`.permission.bash[
"<cmd>"] = "allow"`, then rewritten in place -- see the --allow-bash case
in run_frontmatter for why), so the pi permission system can parse it.
Requires the "yq" (mikefarah/yq) binary on PATH. There is no separate
amendment mode: grants are planning metadata, so they belong in the same
invocation that writes the plan, and only the per-dispatch definition this
run allocated is ever written to.

Model pinning: `--model <id>` rewrites only the `model` key of the
per-dispatch definition, leaving the template's `locked: true` and every
permission rule in place; the base template itself is never modified, and
an omitted --model leaves the copy's model exactly as the template has it.
<id> is checked against the allow-list before a slot is allocated.
EOF
  )"
  printf '%s\n' "${help//__PLAN_DIR__/$PLAN_DIR}"
}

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
  local research="" extra_tools="" model=""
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

  # --model is passed through only when given, so an omission cannot rewrite
  # anything the template already says about the model or its lock.
  local -a model_args=()
  if [[ -n "$model" ]]; then
    model_args=(--model "$model")
  fi

  if ! run_frontmatter "$per_dispatch_file" "${merge_args[@]+"${merge_args[@]}"}" "${model_args[@]+"${model_args[@]}"}"; then
    print_error "Could not rewrite '$per_dispatch_file'; releasing dispatch slot IMPLEMENT-$slot (removing it); nothing was dispatched."
    rm -f -- "$per_dispatch_file"
    exit 1
  fi

  if [[ -n "$model" ]]; then
    print_status "Pinned model $model in $per_dispatch_file"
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

# --- per-dispatch frontmatter rewrite (internal helper) --------------------

run_frontmatter() {
  # Internal to run_create ONLY: it merges the dispatch's exact-match bash
  # allow rules, and an optional model pin, into the per-dispatch agent
  # definition run_create just created. The target is never caller-supplied (it
  # is always the ${agents_dir}/IMPLEMENT-<n>.md this run allocated), so there
  # is no outside-the-agents-dir write path here and no public subcommand that
  # reaches this helper: both are planning metadata, supplied on the same
  # invocation that writes the plan.
  #
  # Every rule arrives as `--allow-bash <cmd>`, in merge order: the always-on
  # plain `agent-validate` rule first, then any user rules in the order they
  # were given (so a more specific allow lands after a broader one).
  # `--model <id>` writes `.model` and nothing else.
  #
  # Returns non-zero on failure instead of exiting: a failed merge must not
  # leak the slot run_create just allocated, so the caller removes the
  # definition.
  local agent_file="$1"
  shift

  if ! command -v yq >/dev/null 2>&1; then
    print_error "'yq' (mikefarah/yq) is required on PATH for frontmatter merging but was not found"
    return 1
  fi

  if [[ ! -f "$agent_file" ]]; then
    print_error "Internal error: per-dispatch agent definition '$agent_file' does not exist"
    return 1
  fi

  # Locate the frontmatter delimiters: line 1 must be exactly "---", and
  # the next bare "---" line closes the block.
  local first_line
  first_line="$(sed -n '1p' "$agent_file")"
  if [[ "$first_line" != "---" ]]; then
    print_error "'$agent_file' does not start with a '---' frontmatter delimiter"
    return 1
  fi

  local end_line
  end_line="$(awk 'NR>1 && $0=="---" {print NR; exit}' "$agent_file")"
  if [[ -z "$end_line" ]]; then
    print_error "'$agent_file' has no closing '---' frontmatter delimiter"
    return 1
  fi

  local tmp_dir
  tmp_dir="$(mktemp -d)"
  # shellcheck disable=SC2064 # intentional: expand tmp_dir now so cleanup
  # does not depend on the local variable's scope at EXIT time
  trap "rm -rf '$tmp_dir'" EXIT

  local frontmatter_file="$tmp_dir/frontmatter.yaml"
  local body_file="$tmp_dir/body.md"

  sed -n "2,$((end_line - 1))p" "$agent_file" >"$frontmatter_file"
  sed -n "$((end_line + 1)),\$p" "$agent_file" >"$body_file"

  local cmd escaped_cmd expected_allow_line model=""
  local -a expected_allow_lines=()
  local placeholder_key='__AGENT_PLAN_ALLOW_PLACEHOLDER__'
  while [[ $# -gt 0 ]]; do
    case "$1" in
    --allow-bash)
      if [[ $# -lt 2 || -z "$2" ]]; then
        print_error "--allow-bash requires a non-empty value"
        return 1
      fi
      cmd="$2"
      print_debug "Allowing bash command '$cmd'"

      # go-yaml's emitter (mikefarah/yq v4) switches to YAML's explicit-key
      # form ('? key' / ': allow') for any mapping key longer than 128
      # chars, which the pi permission system does not parse, silently
      # falling through to deny. A user --allow-bash rule can be arbitrarily
      # long (plain `agent-validate` never is, but every merged rule goes
      # through the same path so none can slip through), so we can't let yq
      # write a long key directly: set a short placeholder key instead (short
      # keys keep yq's plain one-line form), then hand-rewrite that one line
      # into a single-line double-quoted key via awk, with the real command
      # value passed through the environment (never interpolated into the awk
      # program text).
      yq eval -i ".permission.bash[\"${placeholder_key}\"] = \"allow\"" "$frontmatter_file" || {
        print_error "Could not merge the allow rule '$cmd' into '$frontmatter_file'"
        return 1
      }

      if ! grep -q -F -- "$placeholder_key" "$frontmatter_file"; then
        print_error "Internal error: placeholder key '$placeholder_key' not found in '$frontmatter_file' after yq merge"
        return 1
      fi

      # Escape backslash then double-quote for a YAML double-quoted scalar.
      escaped_cmd="${cmd//\\/\\\\}"
      escaped_cmd="${escaped_cmd//\"/\\\"}"

      PLACEHOLDER="$placeholder_key" ESCAPED_CMD="$escaped_cmd" awk '
        index($0, ENVIRON["PLACEHOLDER"]) {
          match($0, /^[ \t]*/)
          indent = substr($0, RSTART, RLENGTH)
          print indent "\"" ENVIRON["ESCAPED_CMD"] "\": allow"
          next
        }
        { print }
      ' "$frontmatter_file" >"$frontmatter_file.tmp"
      mv "$frontmatter_file.tmp" "$frontmatter_file"

      expected_allow_lines+=("\"${escaped_cmd}\": allow")
      shift 2
      ;;
    --model)
      if [[ $# -lt 2 || -z "$2" ]]; then
        print_error "--model requires a non-empty value"
        return 1
      fi
      model="$2"
      shift 2
      ;;
    *)
      print_error "Internal error: unexpected argument '$1' (run_frontmatter accepts only --allow-bash <cmd> and --model <id>)"
      return 1
      ;;
    esac
  done

  for expected_allow_line in "${expected_allow_lines[@]+"${expected_allow_lines[@]}"}"; do
    if ! grep -q -F -- "$expected_allow_line" "$frontmatter_file"; then
      print_error "Internal error: expected allow rule line not found in '$frontmatter_file' after merge"
      return 1
    fi
  done
  if grep -q '^[[:space:]]*? ' "$frontmatter_file"; then
    print_error "Internal error: '$frontmatter_file' contains a YAML explicit-key ('? ') line after merge -- the allow rule would not be parsed by the permission system"
    return 1
  fi

  if [[ -n "$model" ]]; then
    print_debug "Pinning model '$model'"
    # The lock is what makes the pin stick -- a locked agent ignores
    # dispatch-time overrides -- so it has to survive the rewrite untouched.
    local locked_before written_model
    locked_before="$(yq eval '.locked' "$frontmatter_file" 2>/dev/null || true)"
    # strenv keeps the value in the environment instead of the yq expression,
    # so an id containing quotes or spaces cannot change the expression.
    if ! AGENT_MODEL="$model" yq eval -i '.model = strenv(AGENT_MODEL)' "$frontmatter_file"; then
      print_error "Could not pin model '$model' in '$frontmatter_file'"
      return 1
    fi
    written_model="$(yq eval '.model' "$frontmatter_file" 2>/dev/null || true)"
    if [[ "$written_model" != "$model" ]]; then
      print_error "Internal error: model '$model' was not written to '$frontmatter_file' (read back '$written_model')"
      return 1
    fi
    if [[ "$(yq eval '.locked' "$frontmatter_file" 2>/dev/null || true)" != "$locked_before" ]]; then
      print_error "Internal error: the 'locked' key of '$frontmatter_file' changed while pinning the model"
      return 1
    fi
  fi

  {
    printf -- '---\n'
    cat "$frontmatter_file"
    printf -- '---\n'
    cat "$body_file"
  } >"$tmp_dir/merged.md"

  mv "$tmp_dir/merged.md" "$agent_file"

  print_status "Merged frontmatter into $agent_file"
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
