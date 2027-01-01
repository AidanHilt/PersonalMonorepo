#!/bin/bash
# The `--help` text for agent-plan-create. Kept out of run.sh because it is the
# bulk of the prose in that script; it reads `PLAN_DIR`, which the including
# script assigns before it can be asked for help.

#shellcheck disable=SC2154
#shellcheck disable=SC2329
show_help() {
  # The help text names the plan directory, so it is templated on the value this
  # run actually uses (PLAN_DIR in run.sh) instead of restating the default.
  local help
  help="$(
    cat <<'EOF'
Usage:
  agent-plan-create --paths <list> --context <text> --steps <text> --out-of-scope <text> \
                     [--new-paths <list>] [--style-guide <text>] [--notes <text>] \
                     [--research <text>] [--tools <comma-list>] \
                     [--allow-bash <cmd>]... [--model <id>] [--max-turns <n>]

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
  --max-turns <n>          Optional. Set the dispatch's `max_turns` --
                            the per-turn budget the subagent runs with --
                            to the positive integer <n>. The template
                            carries `max_turns: 160`, and a locked agent
                            ignores dispatch-time overrides, so the limit
                            has to be written into the per-dispatch
                            definition before pi loads it. <n> is
                            validated BEFORE any slot is allocated (a
                            rejected value exits non-zero with no agent
                            definition and no plan file): only digits,
                            no sign, no fraction, no exponent, no leading
                            zero, and nothing above 2147483647 -- 0 is
                            rejected rather than meaning "unlimited",
                            because there is no unlimited mode. Giving the
                            flag rewrites only `.max_turns`, as a YAML
                            integer, so `locked: true`, the model and
                            every permission rule are kept; omitting it
                            leaves the copy's `max_turns` exactly as the
                            template has it.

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

Model and turn-limit pinning: `--model <id>` rewrites only the `model` key of
the per-dispatch definition and `--max-turns <n>` only its `max_turns` key,
leaving the template's `locked: true` and every permission rule in place; the
base template itself is never modified, and omitting either flag leaves the
copy exactly as the template has it. <id> is checked against the allow-list
and <n> against the positive-integer range before a slot is allocated.
EOF
  )"
  printf '%s\n' "${help//__PLAN_DIR__/$PLAN_DIR}"
}
