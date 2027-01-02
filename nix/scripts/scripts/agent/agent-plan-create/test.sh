#!/bin/bash
# Harness for agent-plan-create, run as the flake check
# "agent-plan-create-test" (see mkTest in nix/scripts/flake.nix). It runs the
# REAL built script against a throwaway agents dir and plan dir and asserts on
# what that script writes; nothing is stubbed and no permission logic is
# reimplemented here. It never invokes Nix, Git, agent-validate, or a formatter
# or linter. See README.md for what is faked, and why the fixture cannot touch
# the live /tmp/pi-agent-plans.

#include agent-plan-create-test-support

# A placeholder's <name> is a pkgs attribute path, with "_" in a segment
# falling back to "-" -- so yq_go is pkgs.yq-go (mikefarah/yq), which is what
# run.sh's `yq eval -i` syntax needs; pkgs.yq is kislyuk's python yq instead.
: "${EXE_git:=}"   # runtime-dependency placeholder, substituted at build time
: "${EXE_jq:=}"    # runtime-dependency placeholder, substituted at build time
: "${EXE_yq_go:=}" # runtime-dependency placeholder, substituted at build time
# A .sh in --paths makes the required-tool preflight ask for the bash profile's
# tools (shfmt for FORMAT, shellcheck for legacy LINT), so the fixture's PATH
# has to provide them exactly as it provides git/jq/yq.
: "${EXE_shfmt:=}"      # runtime-dependency placeholder, substituted at build time
: "${EXE_shellcheck:=}" # runtime-dependency placeholder, substituted at build time
GIT="${EXE_git}"
JQ="${EXE_jq}"
YQ="${EXE_yq_go}"
SHFMT="${EXE_shfmt}"
SHELLCHECK="${EXE_shellcheck}"

# The script preflights its baseline tools (git, jq, yq, and coreutils) with
# `command -v`, so those binaries must be on PATH for it. The check's own
# build environment already provides the coreutils ones; git/jq/yq are
# provided through the placeholders above, which is also how they end up used
# for real (yq does the frontmatter merge). shfmt and shellcheck are needed
# only because one fixture passes a .sh in --paths, which makes the file-type
# preflight require the bash profile's tools; they are never executed here.
TOOL_PATH="$(dirname "$GIT"):$(dirname "$JQ"):$(dirname "$YQ"):$(dirname "$SHFMT"):$(dirname "$SHELLCHECK")"

failures=0
shopt -s nullglob

if [[ -z "${SCRIPT_PACKAGE:-}" ]]; then
  printf '%s\n' 'agent-plan-create: SCRIPT_PACKAGE is empty; this harness needs the built script' >&2
  exit 1
fi

# --- fixture ---------------------------------------------------------------

ROOT="$(mktemp -d)"
PLAN_DIR="$ROOT/plans"
# A fresh agents dir has no per-dispatch definitions, so the script allocates
# the first slot.
EXPECTED_SLOT=1
PREDICTED_PLAN_FILE="$PLAN_DIR/IMPLEMENT-$EXPECTED_SLOT.md"
AGENT_PLAN_CREATE="${SCRIPT_PACKAGE:-}/bin/agent-plan-create"

FIXTURE_REPO="$ROOT/repo"
AGENTS_ROOT="$ROOT/agent-root"
AGENTS_DIR="$AGENTS_ROOT/agents"
DEFINITION="$AGENTS_DIR/IMPLEMENT-$EXPECTED_SLOT.md"

# The plan file this run writes lives inside the throwaway ROOT/plans.
plan_file=""

cleanup() {
  # The per-dispatch agent definition lives inside the throwaway
  # PI_CODING_AGENT_DIR and the plan file inside the throwaway AGENT_PLAN_DIR,
  # so removing $ROOT takes both with it.
  rm -rf -- "$ROOT"
}
trap cleanup EXIT

mkdir -p "$FIXTURE_REPO/.git" "$AGENTS_DIR" "$PLAN_DIR"
# notes.md is documentation, and script.sh is a classified shell file, so the
# preflight needs the bash profile's tools (provided through the placeholders
# above) and nothing else.
: >"$FIXTURE_REPO/notes.md"
: >"$FIXTURE_REPO/script.sh"

# The model the fixture template carries. --model has to land on top of an
# existing, allow-listed template model, because omitting it is the path that
# must leave that value (and the lock) strictly alone.
TEMPLATE_MODEL="ollama-cloud/deepseek-v4.1-flash"

# The turn budget the fixture template carries. --max-turns has to land on top
# of an existing value, because omitting it is the path that must leave that
# value strictly alone.
TEMPLATE_MAX_TURNS=160

# A minimal dispatch template, shaped like the global IMPLEMENT.md: a
# frontmatter block carrying a model, its lock, and an existing permission rule
# (which the merge must leave alone), plus a body.
printf '%s\n' \
  '---' \
  'name: IMPLEMENT' \
  'description: fixture dispatch template' \
  "model: ${TEMPLATE_MODEL}" \
  "max_turns: ${TEMPLATE_MAX_TURNS}" \
  'locked: true' \
  'permission:' \
  '  bash:' \
  '    "some-other-command": allow' \
  '---' \
  'Fixture body.' >"$AGENTS_DIR/IMPLEMENT.md"

# A pristine copy of the template: no run may ever rewrite the base template
# itself, only a per-dispatch copy of it.
TEMPLATE_COPY="$ROOT/IMPLEMENT.template.md"
cp -- "$AGENTS_DIR/IMPLEMENT.md" "$TEMPLATE_COPY"

# --- scenarios -------------------------------------------------------------

# --allow-bash with no value is an argument error, and an argument error must
# not have allocated anything yet: a dispatch slot leaked on a typo would stay
# leaked until someone cleaned it up by hand.
scenario_allow_bash_requires_value() {
  local out="$ROOT/missing-value.out" err="$ROOT/missing-value.err" status=0

  if invoke_plan_create --paths "$FIXTURE_REPO/notes.md" \
    --context context --steps steps --out-of-scope scope \
    --allow-bash >"$out" 2>"$err"; then
    status=0
  else
    status=$?
  fi

  if [[ "$status" -eq 0 ]]; then
    fail "missing value: --allow-bash with no value must exit non-zero"
  fi
  # The script's status/error lines come from printing-and-output, which
  # echoes to stdout, so the message may be on either stream.
  if ! grep -q -F -- "--allow-bash" "$out" "$err"; then
    fail "missing value: the error must name --allow-bash; output was:"
    cat "$out" "$err" >&2
  fi
  if [[ "$(definitions_count)" != "0" ]]; then
    fail "missing value: an argument error must not allocate a dispatch slot, found $(definitions_count) definition(s)"
  fi
}

# The primary invocation with user-granted rules: the per-dispatch definition
# ends up with the always-on plain `agent-validate` rule plus every
# --allow-bash rule, in the order given, all as single-line double-quoted
# mapping keys (including a rule whose text needs escaping), and the plan file
# lands in the fixture plan directory with its path printed on its own line
# last (printing-and-output echoes status lines to stdout too, so stdout is not
# just the path).
scenario_grants() {
  local out="$ROOT/grants.out" err="$ROOT/grants.err" status=0
  local simple_rule='git status'
  local quoted_rule='git log --format="%H %s"'
  # The exact line the escaping path must produce for quoted_rule: one line,
  # double-quoted key, embedded double quotes escaped (independent of how the
  # script builds it).
  local quoted_rule_line='"git log --format=\"%H %s\"": allow'

  if invoke_plan_create --paths "$FIXTURE_REPO/notes.md" \
    --context "fixture context" \
    --steps "fixture steps" \
    --out-of-scope "fixture scope" \
    --allow-bash "$simple_rule" \
    --allow-bash "$quoted_rule" >"$out" 2>"$err"; then
    status=0
  else
    status=$?
  fi

  if [[ "$status" -ne 0 ]]; then
    fail "grants: agent-plan-create exited $status; output was:"
    cat "$out" "$err" >&2
    return 0
  fi

  plan_file="$(tail -n 1 -- "$out")"

  # The plan path is the last stdout line, and appears exactly once.
  if [[ "$plan_file" != "$PREDICTED_PLAN_FILE" ]]; then
    fail "grants: expected the plan path '$PREDICTED_PLAN_FILE' as the last stdout line, got '$plan_file'"
  fi
  if [[ "$(grep -c -x -F -- "$PREDICTED_PLAN_FILE" "$out" || true)" != "1" ]]; then
    fail "grants: the plan path must be printed on exactly one stdout line; output was:"
    cat "$out" >&2
  fi
  if [[ -z "$plan_file" || ! -f "$plan_file" ]]; then
    fail "grants: the plan file '$plan_file' printed on stdout was not written"
  else
    assert_exact_line_once "$plan_file" '# Plan' "grants: the plan file has a title"
  fi

  # The per-dispatch definition: allocated, and granted exactly the validate
  # rule plus the two user rules, on top of the template's own rule.
  if [[ ! -f "$DEFINITION" ]]; then
    fail "grants: per-dispatch definition '$DEFINITION' was not created"
    return 0
  fi
  assert_line_once "$DEFINITION" '"agent-validate": allow' \
    "grants: the plain agent-validate rule is merged exactly once"
  assert_line_once "$DEFINITION" '"git status": allow' \
    "grants: a user --allow-bash rule is merged exactly once"
  assert_line_once "$DEFINITION" "$quoted_rule_line" \
    "grants: a user rule containing quotes and spaces survives the rewriting step"
  assert_line_once "$DEFINITION" 'some-other-command' \
    "grants: the merge preserves the template's existing rules"
  assert_allow_rule_count "$DEFINITION" 4 \
    "grants: no rule is merged twice and none is dropped"
  assert_no_explicit_key "$DEFINITION" "grants: no YAML explicit-key line"
  assert_before "$DEFINITION" '"agent-validate": allow' '"git status": allow' \
    "grants: the validate rule is merged before the user rules"
  assert_before "$DEFINITION" '"git status": allow' "$quoted_rule_line" \
    "grants: user rules keep the order they were given in"
}

# A Markdown path in --paths must be recognized as check-free documentation
# rather than reported as an unrecognized file type. Without that, every plan
# allocation that touches a README printed "No checks generated for:
# <path>/README.md" -- and docs paths are deliberately check-free, so the
# warning said nothing about the change. The .sh is there to prove the docs line
# is not merely the "no recognized file types" path: real checks are in play and
# the unknown-path warning still stays silent.
scenario_docs_paths_status() {
  local out="$ROOT/docs.out" err="$ROOT/docs.err" status=0 docs_line

  if invoke_plan_create --paths "$FIXTURE_REPO/notes.md,$FIXTURE_REPO/script.sh" \
    --context context --steps steps --out-of-scope scope >"$out" 2>"$err"; then
    status=0
  else
    status=$?
  fi

  if [[ "$status" -ne 0 ]]; then
    fail "docs paths: agent-plan-create exited $status; output was:"
    cat "$out" "$err" >&2
    return 0
  fi

  # The status line names the docs paths, and only them.
  docs_line="$(grep -m 1 -F -- 'docs paths (no checks apply):' "$out" || true)"
  if [[ -z "$docs_line" ]]; then
    fail "docs paths: expected a docs status line; output was:"
    cat "$out" "$err" >&2
    return 0
  fi
  if [[ "$docs_line" != *notes.md* ]]; then
    fail "docs paths: the docs status line must name the Markdown path, got '$docs_line'"
  fi
  if [[ "$docs_line" == *script.sh* ]]; then
    fail "docs paths: a classified shell file must not be listed as docs, got '$docs_line'"
  fi

  if grep -q -F -- 'No checks generated for' "$out" "$err"; then
    fail "docs paths: a docs path must not be reported as an unrecognized file type; output was:"
    cat "$out" "$err" >&2
  fi
}

# Without --model the per-dispatch copy must keep the template's model and its
# lock exactly: omission is the unchanged-behaviour path, and a copy rewritten
# there would silently change what every default dispatch runs.
scenario_model_default() {
  local out="$ROOT/model-default.out" err="$ROOT/model-default.err" status=0 definition

  if invoke_plan_create --paths "$FIXTURE_REPO/notes.md" \
    --context context --steps steps --out-of-scope scope >"$out" 2>"$err"; then
    status=0
  else
    status=$?
  fi

  if [[ "$status" -ne 0 ]]; then
    fail "model default: agent-plan-create exited $status; output was:"
    cat "$out" "$err" >&2
    return 0
  fi

  definition="$(latest_definition)"
  if [[ -z "$definition" || ! -f "$definition" ]]; then
    fail "model default: no per-dispatch definition was allocated"
    return 0
  fi
  assert_frontmatter_scalar "$definition" model "$TEMPLATE_MODEL" \
    "model default: omitting --model keeps the template's model"
  assert_frontmatter_scalar "$definition" locked true \
    "model default: omitting --model keeps the template's lock"
  assert_frontmatter_scalar "$definition" max_turns "$TEMPLATE_MAX_TURNS" \
    "model default: omitting --max-turns keeps the template's limit"
  assert_line_once "$definition" '"agent-validate": allow' \
    "model default: the validate rule is still merged"
  assert_line_once "$definition" 'some-other-command' \
    "model default: the template's own rules are still preserved"
}

# An allowed --model is written into the per-dispatch definition -- the only
# place a locked agent can be given one -- while the lock and every permission
# rule survive untouched.
scenario_model_override() {
  local model="$1" label="$2"
  local out="$ROOT/model-override-$label.out" err="$ROOT/model-override-$label.err" status=0 definition

  if invoke_plan_create --paths "$FIXTURE_REPO/notes.md" \
    --context context --steps steps --out-of-scope scope \
    --model "$model" >"$out" 2>"$err"; then
    status=0
  else
    status=$?
  fi

  if [[ "$status" -ne 0 ]]; then
    fail "model override ($label): agent-plan-create exited $status; output was:"
    cat "$out" "$err" >&2
    return 0
  fi

  definition="$(latest_definition)"
  if [[ -z "$definition" || ! -f "$definition" ]]; then
    fail "model override ($label): no per-dispatch definition was allocated"
    return 0
  fi
  assert_frontmatter_scalar "$definition" model "$model" \
    "model override ($label): the requested model is written into the definition"
  assert_frontmatter_scalar "$definition" locked true \
    "model override ($label): the lock survives the model pin"
  assert_line_once "$definition" '"agent-validate": allow' \
    "model override ($label): the validate rule is still merged"
  assert_line_once "$definition" 'some-other-command' \
    "model override ($label): the template's own rules are still preserved"
  assert_no_explicit_key "$definition" "model override ($label): no YAML explicit-key line"
}

# A model outside the allow-list is rejected before a slot exists, so nothing is
# left behind -- a slot leaked on a typo would stay leaked until someone
# cleaned it up by hand.
scenario_model_invalid() {
  local out="$ROOT/model-invalid.out" err="$ROOT/model-invalid.err" status=0
  local unlisted="some-provider/some-model"
  local definitions_before plans_before
  definitions_before="$(definitions_count)"
  plans_before="$(plan_files_count)"

  if invoke_plan_create --paths "$FIXTURE_REPO/notes.md" \
    --context context --steps steps --out-of-scope scope \
    --model "$unlisted" >"$out" 2>"$err"; then
    status=0
  else
    status=$?
  fi

  if [[ "$status" -eq 0 ]]; then
    fail "model invalid: an unlisted --model must exit non-zero"
  fi
  if ! grep -q -F -- "$unlisted" "$out" "$err"; then
    fail "model invalid: the error must name the rejected value; output was:"
    cat "$out" "$err" >&2
  fi
  if ! grep -q -F -- "Allowed models:" "$out" "$err"; then
    fail "model invalid: the error must list the allowed models; output was:"
    cat "$out" "$err" >&2
  fi
  assert_nothing_allocated "model invalid" "$definitions_before" "$plans_before"
}

# A flag that takes a value has to reject its absence, and an argument error
# must not allocate anything.
scenario_flag_requires_value() {
  local flag="$1" label="$2" status=0 out err
  local definitions_before plans_before
  out="$ROOT/$label-missing-value.out"
  err="$ROOT/$label-missing-value.err"
  definitions_before="$(definitions_count)"
  plans_before="$(plan_files_count)"

  if invoke_plan_create --paths "$FIXTURE_REPO/notes.md" \
    --context context --steps steps --out-of-scope scope \
    "$flag" >"$out" 2>"$err"; then
    status=0
  else
    status=$?
  fi

  if [[ "$status" -eq 0 ]]; then
    fail "$label missing value: $flag with no value must exit non-zero"
  fi
  # The script's status/error lines come from printing-and-output, which
  # echoes to stdout, so the message may be on either stream.
  if ! grep -q -F -- "$flag" "$out" "$err"; then
    fail "$label missing value: the error must name $flag; output was:"
    cat "$out" "$err" >&2
  fi
  assert_nothing_allocated "$label missing value" "$definitions_before" "$plans_before"
}

# Every form that is not a positive integer must be rejected before a slot
# exists: 0 is not an unlimited mode, and a value too large to survive as a
# YAML int is not a limit either.
scenario_max_turns_invalid() {
  local bad out="$ROOT/max-turns-invalid.out" err="$ROOT/max-turns-invalid.err" status
  local definitions_before plans_before

  for bad in 0 -1 1.5 1e3 +5 007 abc 2147483648 99999999999999999999; do
    definitions_before="$(definitions_count)"
    plans_before="$(plan_files_count)"
    status=0
    if invoke_plan_create --paths "$FIXTURE_REPO/notes.md" \
      --context context --steps steps --out-of-scope scope \
      --max-turns "$bad" >"$out" 2>"$err"; then
      status=0
    else
      status=$?
    fi
    if [[ "$status" -eq 0 ]]; then
      fail "max turns invalid ($bad): a rejected --max-turns must exit non-zero"
    fi
    assert_nothing_allocated "max turns invalid ($bad)" "$definitions_before" "$plans_before"
  done
}

# An explicit limit is written as a plain YAML integer and nothing else: the
# model, the lock and every permission rule have to survive it, it has to
# compose with --model and --allow-bash, and no other file may change.
scenario_max_turns_override() {
  local turns="$1" label="$2" definition
  local out="$ROOT/max-turns-$label.out" err="$ROOT/max-turns-$label.err" status=0

  if invoke_plan_create --paths "$FIXTURE_REPO/notes.md" \
    --context context --steps steps --out-of-scope scope \
    --model "ollama-cloud/glm-5.3-flash" --max-turns "$turns" \
    --allow-bash "git status" >"$out" 2>"$err"; then
    status=0
  else
    status=$?
  fi

  if [[ "$status" -ne 0 ]]; then
    fail "max turns ($label): agent-plan-create exited $status; output was:"
    cat "$out" "$err" >&2
    return 0
  fi

  definition="$(latest_definition)"
  if [[ -z "$definition" || ! -f "$definition" ]]; then
    fail "max turns ($label): no per-dispatch definition was allocated"
    return 0
  fi
  assert_frontmatter_scalar "$definition" max_turns "$turns" \
    "max turns ($label): the requested limit is written into the definition"
  assert_exact_line_once "$definition" "max_turns: $turns" \
    "max turns ($label): the limit is emitted as an unquoted YAML integer"
  assert_frontmatter_scalar "$definition" model "ollama-cloud/glm-5.3-flash" \
    "max turns ($label): a --model given alongside still lands"
  assert_frontmatter_scalar "$definition" locked true \
    "max turns ($label): the lock survives the rewrite"
  assert_line_once "$definition" '"agent-validate": allow' \
    "max turns ($label): the validate rule is still merged"
  assert_line_once "$definition" '"git status": allow' \
    "max turns ($label): a --allow-bash rule given alongside still lands"

  if ! cmp -s -- "$TEMPLATE_COPY" "$AGENTS_DIR/IMPLEMENT.md"; then
    fail "max turns ($label): the base template was modified"
  fi
  assert_frontmatter_scalar "$DEFINITION" max_turns "$TEMPLATE_MAX_TURNS" \
    "max turns ($label): an earlier slot keeps the template's limit"
}

scenario_allow_bash_requires_value
scenario_grants
scenario_docs_paths_status
scenario_model_default
scenario_model_override "$TEMPLATE_MODEL" "template"
scenario_model_override "bbd-local/qwen3.5-35b-a3b" "bbd-local"
scenario_model_override "ollama-cloud/glm-5.3-flash" "glm"
scenario_model_invalid
scenario_flag_requires_value --model model
scenario_max_turns_override 250 "250"
scenario_max_turns_override 2147483647 "bound"
scenario_max_turns_invalid
scenario_flag_requires_value --max-turns max-turns

if [[ "$failures" -ne 0 ]]; then
  printf '%s assertion(s) failed\n' "$failures" >&2
  exit 1
fi

printf 'agent-plan-create: all assertions passed\n'
