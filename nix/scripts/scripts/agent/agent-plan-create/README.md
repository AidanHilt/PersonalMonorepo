# agent-plan-create

Allocates a dispatch slot and writes the plan file for it. One invocation
copies the global `IMPLEMENT.md` agent template to the per-dispatch
`IMPLEMENT-<n>.md`, rewrites that copy's frontmatter (the dispatch's
exact-match bash allow rules, plus any `--model`/`--max-turns` override), and
atomically writes `IMPLEMENT-<n>.md` into the plan directory (`/tmp` by
default, so the dispatched subagent can read it from inside its isolated
worktree, where uncommitted repository files do not exist). Only the plan
path goes to stdout; the slot number and every diagnostic go to stderr.

The workflow this fits into -- plan, dispatch, validate, stage, review,
commit -- is described in
`nix/agentic-ai-stack/personas/work/agent/AGENTS.md`; `agent-plan-create
--help` is the reference for each flag.

## Files

- `run.sh` -- flag parsing, validation, tool preflight, slot allocation, and
  plan-file emission.
- `agent-plan-create-help` (a lib) -- the `--help` text.
- `agent-plan-create-frontmatter` (a lib) -- the frontmatter rewrite: the
  allow rules, `--model`, `--max-turns`, and the checks that the lock, the
  allow rules and the YAML shape survive it.
- `test.sh` -- the `agent-plan-create-test` harness, with its assertion and
  fixture-inspection helpers in the `agent-plan-create-test-support` lib.

## The standard

- **Slot pool.** `IMPLEMENT-1`..`IMPLEMENT-10`; the first slot whose
  definition does not exist is allocated. Keep the count in sync with the
  `worktreeAgents` list in
  `nix/agentic-ai-stack/personas/work/agent/subagents-worktrees.json`, which
  is what gives each slot its own worktree. The base template and every other
  slot's definition are never touched.
- **Validate before allocating.** Argument errors, a rejected `--model`, a
  rejected `--max-turns`, missing `--paths` entries and the required-tool
  preflight all exit before a slot exists. A failure *after* allocation
  (frontmatter rewrite, plan-file write) removes the definition again, so no
  slot is ever leaked.
- **Permissions are planning metadata.** Every dispatch is granted exactly
  plain `agent-validate` (no arguments), plus one exact-match rule per
  `--allow-bash <cmd>`, merged in the order given so a specific allow lands
  after the template's broader denies. There is no after-the-fact amendment
  mode. Each rule is a single-line double-quoted mapping key, because
  mikefarah/yq would otherwise emit YAML's explicit-key form for a key over
  128 characters, which the permission system cannot parse.
- **`--model <id>`** pins the dispatch's model. The template carries `locked:
  true`, so pi ignores a dispatch-time model override and the value has to be
  written into the definition before pi loads it. `<id>` is checked against an
  explicit allow-list first.
- **`--max-turns <n>`** sets the dispatch's turn budget, which is overridden
  for the same reason and has to arrive the same way. `<n>` must be a positive
  integer no greater than 2147483647: no sign, no leading zero, no fraction, no
  exponent, and 0 is rejected rather than meaning "unlimited" -- there is no
  unlimited mode. It is written as a YAML integer and nothing else, so the
  model, `locked: true` and every permission rule stay as they were.
- **Omission changes nothing.** Without `--model` or `--max-turns` the copy
  keeps the template's own values exactly.
- **Requires** `yq` (mikefarah/yq) for the frontmatter rewrite; the flag's
  value always reaches it through the environment, never through the
  expression text.

## Testing

`test.sh` runs the built script against a throwaway `PI_CODING_AGENT_DIR` and
`AGENT_PLAN_DIR` and asserts on what it writes; nothing is stubbed and no
permission logic is reimplemented. The redirects are what keep a build away
from live state: `/tmp/pi-agent-plans` is the LIVE plan directory, 0600 and
owned by whoever dispatched, so a build user can neither read nor displace it.
The fixture cwd is a directory holding only a `.git` entry, which is a marker
for `find_repo_root` -- no git command runs. Nothing in the harness invokes
Nix, Git, `agent-validate`, or a formatter or linter.

A newly added `test.sh` or lib is not covered by the check the dispatch runs on
itself: Nix reads a local flake path by its tracked files only, so an untracked
harness never reaches `builtins.readDir` and an untracked lib is not found by
`#include`. Both are covered from the next run after they are staged, or
immediately with `nix build .#checks.<system>.agent-plan-create-test`.
